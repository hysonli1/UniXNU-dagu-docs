#!/usr/bin/env python3
"""dagu Hardware Lab - zero-dependency test-bench server.

    python3 server.py --port 8765 --cdc /dev/cu.usbmodemDAGUDBG011

Routes
  /                        index.html (static shell)
  /css/* /js/*             static, Cache-Control: no-cache
  /api/videos              json list of --videos media
  /videos/<f> /<f>.mp4     media stream with HTTP Range (206); also .mov .webm .mkv
                           (.webm -> video/webm, .mkv -> video/x-matroska)
  /encode-test.html        -> 302 /#encode
  /diag-h264.html          -> 302 /#encode
  POST /__log              append client log line to --log-file
  /api/ping                {"ok":true,"ts":ms}
  /api/speed/down?mb=16    stream N MiB
  POST /api/speed/up       drain N bytes, report elapsed
  /api/telemetry           200 JSON from in-memory snapshot (<2ms); background layered CDC poller
"""
import argparse
import json
import os
import re
import select
import socketserver
import termios
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, quote, unquote, urlparse

ROOT = os.path.dirname(os.path.abspath(__file__))
MEDIA_EXT = ('.mp4', '.mov', '.webm', '.mkv')
CHUNK = 256 * 1024
FAST_PERIOD = 1.5      # fast layer cadence (stats + video.status + video.opp)
SLOW_PERIOD = 10.0     # slow layer cadence (cpu.freq + chg.status)
IDLE_AFTER = 15.0      # pause serial traffic when no HTTP access for this long
COLD_WAIT = 1.2        # first-request wait for the very first snapshot
MIME = {
    '.html': 'text/html; charset=utf-8',
    '.css': 'text/css; charset=utf-8',
    '.js': 'application/javascript; charset=utf-8',
    '.json': 'application/json; charset=utf-8',
    '.md': 'text/markdown; charset=utf-8',
    '.svg': 'image/svg+xml',
    '.png': 'image/png',
    '.jpg': 'image/jpeg',
    '.ico': 'image/x-icon',
    '.mp4': 'video/mp4',
    '.mov': 'video/quicktime',
    '.webm': 'video/webm',
    '.mkv': 'video/x-matroska',
}


# --------------------------------------------------------------------------
# USB CDC console
# --------------------------------------------------------------------------
class Cdc:
    """Raw-mode CDC console shared by every request thread (fd is persistent)."""

    def __init__(self, path):
        self.path = path
        self.fd = None

    def _open(self):
        fd = os.open(self.path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
        try:
            iflag, oflag, cflag, lflag, ispeed, ospeed, cc = termios.tcgetattr(fd)
            iflag &= ~(termios.IGNBRK | termios.BRKINT | termios.PARMRK
                       | termios.ISTRIP | termios.INLCR | termios.IGNCR
                       | termios.ICRNL | termios.IXON | termios.IXOFF
                       | getattr(termios, 'IXANY', 0))
            oflag &= ~termios.OPOST
            lflag &= ~(termios.ECHO | termios.ECHONL | termios.ICANON
                       | termios.ISIG | termios.IEXTEN)
            cflag &= ~(termios.CSIZE | termios.PARENB)
            cflag &= ~getattr(termios, 'CRTSCTS', 0)
            cflag |= termios.CS8 | termios.CREAD | termios.CLOCAL
            cc[termios.VMIN] = 0
            cc[termios.VTIME] = 0
            termios.tcsetattr(fd, termios.TCSANOW,
                              [iflag, oflag, cflag, lflag, ispeed, ospeed, cc])
            try:
                termios.tcflush(fd, termios.TCIOFLUSH)
            except termios.error:
                pass
        except Exception:
            os.close(fd)
            raise
        self.fd = fd

    def ensure(self):
        if self.fd is None:
            self._open()
        return self.fd

    def close(self):
        if self.fd is not None:
            try:
                os.close(self.fd)
            except OSError:
                pass
            self.fd = None

    def drain(self, budget=0.06, cap=2 * 1024 * 1024):
        """Drop whatever is already queued (device spams a kernel log stream)."""
        if self.fd is None:
            return 0
        got, end = 0, time.time() + budget
        while got < cap and time.time() < end:
            try:
                r, _, _ = select.select([self.fd], [], [], 0)
            except (OSError, ValueError):
                break
            if not r:
                break
            try:
                chunk = os.read(self.fd, 262144)
            except BlockingIOError:
                continue
            except OSError:
                break
            if not chunk:
                break
            got += len(chunk)
        return got

    def _read_until(self, deadline, sig=None):
        """Read until `deadline`; stop ~70ms after `sig` shows up in the tail."""
        out = bytearray()
        hit = 0.0
        while True:
            now = time.time()
            if now >= deadline:
                break
            if sig is not None and hit and now - hit >= 0.07:
                break
            try:
                r, _, _ = select.select([self.fd], [], [],
                                        min(0.05, max(0.005, deadline - now)))
            except (OSError, ValueError):
                break
            if not r:
                continue
            try:
                chunk = os.read(self.fd, 65536)
            except BlockingIOError:
                continue
            except OSError:
                break
            if not chunk:
                break
            out += chunk
            if sig is not None and not hit and sig in out[-131072:]:
                hit = now
        return bytes(out)

    def cmd(self, name, sig, budget=0.35):
        payload = (name + '\n').encode()
        for attempt in (0, 1):
            try:
                self.ensure()
                os.write(self.fd, payload)
                break
            except OSError:
                self.close()
                if attempt:
                    raise
        return self._read_until(time.time() + budget, sig)


# --------------------------------------------------------------------------
# telemetry parsing (formats captured from DAGUDBG011)
# --------------------------------------------------------------------------
RE_MODE = re.compile(r'\[cpu\]\s+EPSS\s+mode=\d+\s*\(([^)]+)\)')
RE_CLUSTER = re.compile(
    r'\[cpu\]\s+\w+\s+([A-Z]):\s*idx=\d+\s+(\d+)MHz\s+(\d+)mV\s+'
    r'rows=\d+/\d+\s+(\d+)-(\d+)MHz[^()]*\((CPU[^()]*)\)')
RE_SERVICE = re.compile(r'\[vid\]\s+service=(\w+)\b([^\n]*)')
RE_SESS = re.compile(r'\[vid\]\s+sess\b([^\n]*)')
RE_ZC = re.compile(r'\[vid\]\s+zc\b([^\n]*)')
RE_HFI = re.compile(r'\[vid\]\s+hfi\b([^\n]*)')
RE_IRQ = re.compile(r'\[usb\]\s+GPU-IRQ:([^\n]*)')
RE_TEMP = re.compile(r'\btemp=([+-]?\d+(?:\.\d+)?)C')
# video.opp:  [vid] opp0 LOW_SVS rcg=720MHz vpu=240MHz ...
RE_OPP_ROW = re.compile(r'\[vid\]\s+opp(\d+)\s+(\w+)\s+rcg=(\d+)MHz\s+vpu=(\d+)MHz')
# video.opp:  [vid] opp=0 (LOW_SVS) mode=0x... lock=1 ...
RE_OPP_APPLIED = re.compile(r'\[vid\]\s+opp=(\d+)\s*\(([^)]*)\)')
# video.opp:  [vid] opp target=0 mode=auto hi_sess=0 ...
RE_OPP_TARGET = re.compile(r'\[vid\]\s+opp\s+target=(\d+)\s+mode=(\w+)')


def _num(s, key):
    m = re.search(r'\b' + re.escape(key) + r'=(-?\d+(?:\.\d+)?)', s or '')
    return float(m.group(1)) if m else None


def _int(s, key):
    v = _num(s, key)
    return None if v is None else int(v)


def _txt(s, key):
    m = re.search(r'\b' + re.escape(key) + r'=([^\s,;]+)', s or '')
    return m.group(1) if m else None


def _cpu_name(inner):
    m = re.match(r'CPU(\d+)\.\.CPU(\d+)$', inner or '')
    if not m:
        return inner or 'CPU'
    a, b = m.group(1), m.group(2)
    return 'CPU%s..%s' % (a, b) if a != b else 'CPU' + a


def parse_telemetry(text):
    mode = None
    clusters = {}
    stats = irq = sess = zc = hfi = None
    services = {}
    zone = templ = plug = icl = fcc = None
    opp_table = {}
    opp_applied = opp_target = None
    opp_applied_name = opp_mode = None

    for line in text.splitlines():
        m = RE_MODE.search(line)
        if m:
            mode = m.group(1).strip()
            continue
        m = RE_CLUSTER.search(line)
        if m:
            letter = m.group(1)
            clusters[letter] = {
                'name': _cpu_name(m.group(6)),
                'cluster': letter,
                'mhz': int(m.group(2)),
                'mv': int(m.group(3)),
                'min': int(m.group(4)),
                'max': int(m.group(5)),
            }
            continue
        if 'STATS v=' in line:
            stats = line
            continue
        if '[usb] GPU-IRQ' in line:
            irq = line
            continue
        m = RE_OPP_ROW.search(line)
        if m:
            opp_table[int(m.group(1))] = {
                'name': m.group(2),
                'rcg': int(m.group(3)),
                'vpu': int(m.group(4)),
            }
            continue
        m = RE_OPP_APPLIED.search(line)
        if m:
            opp_applied = int(m.group(1))
            opp_applied_name = m.group(2).strip() or None
            continue
        m = RE_OPP_TARGET.search(line)
        if m:
            opp_target = int(m.group(1))
            opp_mode = m.group(2)
            continue
        m = RE_SERVICE.search(line)
        if m:
            services[m.group(1)] = m.group(2)
            continue
        if '[vid] sess' in line:
            sess = line
            continue
        if '[vid] zc' in line:
            zc = line
            continue
        if '[vid] hfi' in line:
            hfi = line
            continue
        if '[chg]' in line:
            z = _txt(line, 'zone')
            if z:
                zone = z
            t = RE_TEMP.search(line)
            if t:
                templ = float(t.group(1))
            p = _int(line, 'plug')
            if p is not None:
                plug = bool(p)
            if 'icl=' in line or 'target' in line:
                i, f = _int(line, 'icl'), _int(line, 'fcc')
                if i is not None:
                    icl = i
                if f is not None:
                    fcc = f

    stats = stats or ''
    pg = _int(stats, 'mem_pg') or 4096

    def to_mb(pages):
        return None if pages is None else int(round(pages * pg / 1048576.0))

    bl, bl_max = _int(stats, 'bl'), _int(stats, 'bl_max')
    bl_pct = int(round(bl * 100.0 / bl_max)) if bl is not None and bl_max else None
    up_ms = _int(stats, 'up_ms')
    dec = _num(services.get('AppleD5500', ''), 'frames')
    enc = _num(services.get('VtParavirt', ''), 'frames')
    sessv = RE_SESS.sub(r'\1', sess or '') if sess else ''
    # applied OPP wins over the requested target; table gives vpu/rcg per level
    opp_idx = opp_applied if opp_applied is not None else opp_target
    opp_row = opp_table.get(opp_idx) if opp_idx is not None else None

    data = {
        'connected': bool(clusters or stats),
        'ts': int(time.time()),
        'uptime_s': round(up_ms / 1000.0, 1) if up_ms is not None else None,
        'cpu_mode': mode,
        'cpu': [clusters[k] for k in ('L', 'G', 'P') if k in clusters],
        'gpu': {
            'on': bool(_int(stats, 'gpu_on')),
            'mhz': _int(stats, 'gpu_mhz'),
            'fences': _int(stats, 'gpu_fence'),
            'errs': _int(irq, 'errs') if irq else None,
            'hangs': _int(irq, 'hangs') if irq else None,
        },
        'vpu': {
            'dec_frames': int(dec) if dec is not None else None,
            'dec_err': _int(services.get('AppleD5500', ''), 'err'),
            'enc_frames': int(enc) if enc is not None else None,
            'enc_err': _int(services.get('VtParavirt', ''), 'err'),
            'active': _txt(sessv, 'active'),
            'zc_hits': _int(zc, 'hits'),
            'hfi_to': _int(hfi, 'timeouts'),
            'mhz': opp_row['vpu'] if opp_row else None,
            'rcg_mhz': opp_row['rcg'] if opp_row else None,
            'opp': opp_idx,
            'opp_name': (opp_row['name'] if opp_row else None) or opp_applied_name,
            'opp_mode': opp_mode,
        },
        'npu': {'status': '未接入', 'mhz': None},
        'disp': {'hz': _int(stats, 'disp_hz'), 'bl_pct': bl_pct},
        'mem': {
            'free_mb': to_mb(_int(stats, 'mem_free')),
            'act_mb': to_mb(_int(stats, 'mem_act')),
            'wire_mb': to_mb(_int(stats, 'mem_wire')),
        },
        'power': {
            'temp_c': templ,
            'zone': zone,
            'icl_ma': icl,
            'fcc_ma': fcc,
            'plug': plug,
        },
    }
    if not data['connected']:
        data['reason'] = 'no-data'
    return data


# --------------------------------------------------------------------------
# global state
# --------------------------------------------------------------------------
CFG = {}
CDC = Cdc('/dev/nowhere')
POLLER = None
LOG_LOCK = threading.Lock()


class TelemetryPoller(threading.Thread):
    """Layer-0 collector: serial I/O lives here, never on an HTTP thread.

    fast layer (1.5s): stats + video.status (+ video.opp, every other round
    while the VPU is idle) — carries live per-cluster MHz, GPU, DPU, RAM.
    slow layer (10s): cpu.freq (cluster min/max + mode) and chg.status.
    No HTTP access for 15s -> the loop idles and stops talking to the port.
    """

    def __init__(self, cdc):
        super().__init__(name='telemetry-poller', daemon=True)
        self.cdc = cdc
        self.lock = threading.Lock()
        self.snap = None
        self.snap_at = 0.0
        # boot counts as an access: warm up once, then idle if nobody watches
        self.last_hit = time.time()
        self.wake = threading.Event()
        self.halt = threading.Event()
        self.round = 0
        self.fast_text = ''
        self.slow_text = ''
        self.slow_at = 0.0

    # -- HTTP side: sub-ms, no serial access ------------------------------
    def snapshot(self):
        self.last_hit = time.time()
        self.wake.set()
        with self.lock:
            snap = self.snap
            at = self.snap_at
        if snap is None:
            return None
        out = dict(snap)
        out['stale_ms'] = int(max(0.0, time.time() - at) * 1000)
        return out

    # -- collector -------------------------------------------------------
    def run(self):
        while not self.halt.is_set():
            if self.last_hit and (time.time() - self.last_hit) > IDLE_AFTER:
                self.wake.wait(1.0)
                self.wake.clear()
                continue
            t0 = time.time()
            try:
                self.poll_once()
            except (OSError, termios.error) as exc:
                self.cdc.close()
                self.publish_failure('cdc-unavailable', exc)
            except Exception as exc:                                # noqa: BLE001
                self.publish_failure('poller-error', exc)
            target = t0 + FAST_PERIOD
            while not self.halt.is_set():
                remain = target - time.time()
                if remain <= 0:
                    break
                self.halt.wait(min(remain, 0.25))

    def poll_once(self):
        self.cdc.ensure()
        self.cdc.drain()
        self.round += 1

        fast = bytearray()
        fast += self.cmd('stats', b'STATS v=')
        fast += self.cmd('video.status', b'zc enabled=')
        # video.opp is the expensive one: half rate while no session is running
        if self.vpu_busy() or self.round <= 2 or self.round % 2 == 0:
            fast += self.cmd('video.opp', b'outctrl=')
        self.fast_text = fast.decode('utf-8', 'replace')

        if not self.slow_text or (time.time() - self.slow_at) >= SLOW_PERIOD:
            slow = bytearray()
            slow += self.cmd('cpu.freq', b'prime P:')
            slow += self.cmd('chg.status', b'target icl=')
            self.slow_text = slow.decode('utf-8', 'replace')
            self.slow_at = time.time()

        data = parse_telemetry(self.slow_text + '\n' + self.fast_text)
        self.override_cpu_mhz(data)
        self.publish(data)

    def cmd(self, name, sig):
        try:
            return self.cdc.cmd(name, sig, 0.35)
        except OSError:
            self.cdc.close()
            self.cdc.ensure()
            return self.cdc.cmd(name, sig, 0.35)

    def vpu_busy(self):
        with self.lock:
            snap = self.snap
        active = ((snap or {}).get('vpu') or {}).get('active') or ''
        m = re.match(r'(\d+)/\d+$', active)
        return bool(m and int(m.group(1)) > 0)

    def override_cpu_mhz(self, data):
        """stats carries live cpu0/1/2 MHz; cpu.freq only gives min/max."""
        m = re.search(r'STATS v=[^\n]*', self.fast_text or '')
        if not m:
            return
        line = m.group(0)
        vals = [_int(line, 'cpu0'), _int(line, 'cpu1'), _int(line, 'cpu2')]
        for i, cluster in enumerate(data.get('cpu') or []):
            if i < len(vals) and vals[i] is not None:
                cluster['mhz'] = vals[i]

    def publish(self, data):
        data['stale_ms'] = 0
        with self.lock:
            self.snap = data
            self.snap_at = time.time()

    def publish_failure(self, reason, exc):
        now = time.time()
        with self.lock:
            base = dict(self.snap) if self.snap else {}
        base.update({'connected': False, 'ts': int(now),
                     'reason': reason, 'detail': str(exc), 'stale_ms': 0})
        with self.lock:
            self.snap = base
            self.snap_at = now


def get_telemetry(force=False):
    """Return the latest snapshot; only a cold first request may block."""
    if POLLER is None:
        return {'connected': False, 'ts': int(time.time()), 'reason': 'poller-down'}
    snap = POLLER.snapshot()
    if snap is not None:
        return snap
    deadline = time.time() + COLD_WAIT
    while time.time() < deadline:
        time.sleep(0.04)
        snap = POLLER.snapshot()
        if snap is not None:
            return snap
    return {'connected': False, 'ts': int(time.time()), 'reason': 'warming'}


def append_log(ip, body):
    path = CFG.get('log_file')
    if not path:
        return
    stamp = time.strftime('%H:%M:%S') + '.%03d' % int((time.time() % 1) * 1000)
    lines = body.splitlines() or ['']
    with LOG_LOCK:
        try:
            with open(path, 'a', encoding='utf-8') as fh:
                for line in lines:
                    fh.write('[%s] %s %s\n' % (stamp, ip, line))
                fh.flush()
        except OSError:
            pass


# --------------------------------------------------------------------------
# HTTP handler
# --------------------------------------------------------------------------
class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    server_version = 'daguLab/1.0'
    timeout = 60

    # -- helpers ----------------------------------------------------------
    def _json(self, obj, status=200, cache='no-store'):
        body = json.dumps(obj, ensure_ascii=False).encode('utf-8')
        self.send_response(status)
        self.send_header('Content-Type', 'application/json; charset=utf-8')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', cache)
        self.send_header('Access-Control-Allow-Origin', '*')
        self.end_headers()
        if self.command != 'HEAD':
            self._write(body)

    def _write(self, data):
        try:
            self.wfile.write(data)
            return True
        except (BrokenPipeError, ConnectionResetError, OSError):
            return False

    def _text(self, text, status=404):
        body = (text.rstrip() + '\n').encode('utf-8')
        self.send_response(status)
        self.send_header('Content-Type', 'text/plain; charset=utf-8')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        if self.command != 'HEAD':
            self._write(body)

    def _redirect(self, location):
        self.send_response(302)
        self.send_header('Location', location)
        self.send_header('Content-Length', '0')
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()

    @staticmethod
    def _range(header, size):
        """-> (start, end) | None (ignore) | 'invalid'."""
        if not header or ',' in header:
            return None
        m = re.match(r'^\s*bytes=(\d*)-(\d*)\s*$', header)
        if not m or (m.group(1) == '' and m.group(2) == ''):
            return None
        if m.group(1) == '':
            suffix = int(m.group(2))
            if suffix <= 0 or size == 0:
                return 'invalid'
            return max(0, size - suffix), size - 1
        start = int(m.group(1))
        if start >= size:
            return 'invalid'
        end = int(m.group(2)) if m.group(2) else size - 1
        end = min(end, size - 1)
        if end < start:
            return 'invalid'
        return start, end

    def _send_file(self, path, cache='no-cache', head_only=False):
        try:
            size = os.path.getsize(path)
        except OSError:
            self._text('not found', 404)
            return
        ctype = MIME.get(os.path.splitext(path)[1].lower(), 'application/octet-stream')
        rng = self._range(self.headers.get('Range'), size)
        if rng == 'invalid':
            self.send_response(416)
            self.send_header('Content-Range', 'bytes */%d' % size)
            self.send_header('Content-Length', '0')
            self.send_header('Accept-Ranges', 'bytes')
            self.end_headers()
            return
        start, end = rng if rng else (0, max(size - 1, 0))
        length = 0 if size == 0 else end - start + 1
        self.send_response(206 if rng else 200)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(length))
        self.send_header('Accept-Ranges', 'bytes')
        self.send_header('Cache-Control', cache)
        if rng:
            self.send_header('Content-Range', 'bytes %d-%d/%d' % (start, end, size))
        self.end_headers()
        if head_only or length == 0:
            return
        remain = length
        try:
            with open(path, 'rb') as fh:
                fh.seek(start)
                while remain > 0:
                    chunk = fh.read(min(CHUNK, remain))
                    if not chunk:
                        break
                    remain -= len(chunk)
                    if not self._write(chunk):
                        return
        except OSError:
            return

    @staticmethod
    def _safe(base, rel):
        path = os.path.normpath(os.path.join(base, rel.lstrip('/')))
        if path == base or path.startswith(base + os.sep):
            return path
        return None

    def _video(self, name, head_only=False):
        name = os.path.basename(unquote(name))
        if not name or name.startswith('.') or '..' in name:
            self._text('not found', 404)
            return
        path = os.path.join(CFG['videos'], name)
        if not os.path.isfile(path):
            self._text('not found', 404)
            return
        self._send_file(path, 'no-cache', head_only)

    # -- routing ----------------------------------------------------------
    def do_GET(self):
        self._route(False)

    def do_HEAD(self):
        self._route(True)

    def _route(self, head_only=False):
        parsed = urlparse(self.path)
        path = unquote(parsed.path)

        if path in ('/', '/index.html'):
            self._send_file(os.path.join(ROOT, 'index.html'), 'no-cache', head_only)
            return
        if path == '/favicon.ico':
            self.send_response(204)
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        if path in ('/encode-test.html', '/diag-h264.html'):
            self._redirect('/#encode')
            return

        if path == '/api/videos':
            self._json(list_videos())
            return
        if path == '/api/ping':
            self._json({'ok': True, 'ts': int(time.time() * 1000)})
            return
        if path == '/api/telemetry':
            force = parse_qs(parsed.query).get('force', ['0'])[0] in ('1', 'true', 'yes')
            self._json(get_telemetry(force))
            return
        if path == '/api/speed/down':
            self._speed_down(parsed.query, head_only)
            return

        if path.startswith('/videos/'):
            self._video(path[len('/videos/'):], head_only)
            return
        if path.startswith('/css/') or path.startswith('/js/'):
            target = self._safe(ROOT, path)
            if target and os.path.isfile(target):
                self._send_file(target, 'no-cache', head_only)
            else:
                self._text('not found', 404)
            return
        if os.path.splitext(path)[1].lower() in MEDIA_EXT:
            self._video(path, head_only)
            return
        self._text('not found', 404)

    def do_POST(self):
        parsed = urlparse(self.path)
        path = unquote(parsed.path)
        if path == '/__log':
            n = min(int(self.headers.get('Content-Length') or 0), 4 * 1024 * 1024)
            body = self.rfile.read(n).decode('utf-8', 'replace') if n > 0 else ''
            append_log(self.client_address[0], body)
            self.send_response(204)
            self.send_header('Content-Length', '0')
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
            return
        if path == '/api/speed/up':
            t0 = time.time()
            total = self._drain_body()
            self._json({'bytes': total,
                        'ms': int(round((time.time() - t0) * 1000))})
            return
        self._text('not found', 404)

    def _drain_body(self, cap=256 * 1024 * 1024):
        raw = self.headers.get('Content-Length')
        total = 0
        if raw is None:
            end = time.time() + 10
            while time.time() < end:
                chunk = self.rfile.read(65536)
                if not chunk:
                    break
                total += len(chunk)
                if total >= cap:
                    break
            return total
        remain = min(int(raw), cap)
        while remain > 0:
            chunk = self.rfile.read(min(CHUNK, remain))
            if not chunk:
                break
            total += len(chunk)
            remain -= len(chunk)
        return total

    def _speed_down(self, query, head_only=False):
        raw = parse_qs(query).get('mb', ['16'])[0]
        try:
            mb = int(float(raw))
        except ValueError:
            mb = 16
        mb = max(1, min(64, mb))
        total = mb * 1024 * 1024
        block = (b'dagu-speed-v1' * 20480)[:CHUNK].ljust(CHUNK, b'\0')
        self.send_response(200)
        self.send_header('Content-Type', 'application/octet-stream')
        self.send_header('Content-Length', str(total))
        self.send_header('Cache-Control', 'no-store')
        self.send_header('X-Speed-Bytes', str(total))
        self.end_headers()
        if head_only:
            return
        sent = 0
        while sent < total:
            n = min(CHUNK, total - sent)
            if not self._write(block[:n] if n < CHUNK else block):
                return
            sent += n

    def log_message(self, fmt, *args):
        pass


def list_videos():
    base = CFG['videos']
    out = []
    try:
        for name in sorted(os.listdir(base)):
            if name.startswith('.') or os.path.splitext(name)[1].lower() not in MEDIA_EXT:
                continue
            full = os.path.join(base, name)
            if not os.path.isfile(full):
                continue
            out.append({'name': name,
                        'size': os.path.getsize(full),
                        'url': '/videos/' + quote(name)})
    except OSError:
        return []
    return out


class LabServer(socketserver.ThreadingMixIn, HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

def main():
    ap = argparse.ArgumentParser(description='dagu Hardware Lab server')
    ap.add_argument('--host', default='0.0.0.0')
    ap.add_argument('--port', type=int, default=8765)
    ap.add_argument('--videos', default=(
        '/Users/lihaisong/.gemini/antigravity-cli/brain/'
        '17a9b979-e726-4324-8bf6-c0b09bc18e53/scratch/test-videos'))
    ap.add_argument('--cdc', default='/dev/cu.usbmodemDAGUDBG011')
    ap.add_argument('--log-file', dest='log_file', default=(
        '/Users/lihaisong/.gemini/antigravity-cli/brain/'
        'ca82da19-3feb-42e5-8b7e-5d1f3253284e/scratch/web_encode.log'))
    args = ap.parse_args()

    CFG.update(videos=os.path.abspath(args.videos), cdc=args.cdc,
               log_file=args.log_file)
    global CDC, POLLER
    CDC = Cdc(args.cdc)
    POLLER = TelemetryPoller(CDC)
    POLLER.start()

    log_dir = os.path.dirname(args.log_file)
    if log_dir:
        try:
            os.makedirs(log_dir, exist_ok=True)
        except OSError:
            pass

    httpd = LabServer((args.host, args.port), Handler)
    print('dagu Hardware Lab  http://%s:%d' % (args.host, args.port), flush=True)
    print('  shell : %s' % ROOT, flush=True)
    print('  videos: %s%s' % (CFG['videos'],
                              '' if os.path.isdir(CFG['videos']) else '  (missing)'),
          flush=True)
    print('  cdc   : %s%s' % (args.cdc,
                              '' if os.path.exists(args.cdc) else '  (missing)'),
          flush=True)
    print('  log   : %s' % args.log_file, flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print('\nbye', flush=True)
    finally:
        if POLLER is not None:
            POLLER.halt.set()
        CDC.close()
        httpd.server_close()


if __name__ == '__main__':
    main()
