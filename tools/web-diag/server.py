#!/usr/bin/env python3
"""dagu Hardware Lab - zero-dependency static bench server (no serial at all).

    python3 server.py --port 8765

硬件信息与系统日志全部由板内本机代理提供（默认 http://127.0.0.1:8766），
本服务器只负责页面 / 视频流 / 测速 / 客户端日志落盘，不打开任何串口。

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
  /api/telemetry           always {"connected":false,...} - 全本地采集，见 /api/nodes @8766
"""
import argparse
import json
from collections import deque
import os
import re
import shlex
import socket
import socketserver
import ssl
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qs, quote, unquote, urlparse
from urllib.request import Request, urlopen

ROOT = os.path.dirname(os.path.abspath(__file__))
MEDIA_EXT = ('.mp4', '.mov', '.webm', '.mkv')
CHUNK = 256 * 1024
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

CFG = {'videos': '', 'log_file': '', 'ca_cert': '', 'agent_proxy': ''}
LOG_LOCK = threading.Lock()

LOCAL_HINT = 'use local 127.0.0.1:8766'

ANSI_RE = re.compile(r'\x1b\[[0-9;]*m')
SYSLOG_RE = re.compile(
    r'^(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}(?:\.\d+)?)\s+'
    r'([^\[\{\s]+)(?:\{([^}]*)\})?\[(\d+)\]\s+<([^>]+)>:\s*(.*)$'
)
SYSLOG_LEVEL = {
    'DEBUG': 1, 'INFO': 2, 'NOTICE': 3, 'DEFAULT': 3,
    'WARNING': 4, 'WARN': 4, 'ERROR': 4, 'FAULT': 5, 'CRITICAL': 5,
}


class SyslogRing:
    """后台跑 USB syslog（如 pymobiledevice3 syslog live），在内存保留最新 2000 条。

    仅作为 `/agent/api/logs/userspace` 在板内返回 0 条时的热兜底；支持自动重连（拔插/重启）。
    """

    def __init__(self, cmd, maxlen=2000):
        self.argv = shlex.split(cmd)
        self.buf = deque(maxlen=maxlen)
        self.lock = threading.Lock()
        self.stop_ev = threading.Event()
        self.proc = None
        self.total = 0
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()

    def _run(self):
        while not self.stop_ev.is_set():
            proc = None
            try:
                env = dict(os.environ)
                env['PYTHONUNBUFFERED'] = '1'
                proc = subprocess.Popen(
                    self.argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                    text=True, encoding='utf-8', errors='replace', bufsize=1, env=env,
                )
                self.proc = proc
                for raw in proc.stdout:
                    if self.stop_ev.is_set():
                        break
                    line = ANSI_RE.sub('', raw).rstrip('\r\n')
                    if not line:
                        continue
                    m = SYSLOG_RE.match(line)
                    now = time.time()
                    if m:
                        ts, proc_name, sub, pid_s, lvl_s, msg = m.groups()
                        entry = {
                            'epoch': now,
                            'ts': ts.replace(' ', 'T'),
                            'pid': int(pid_s),
                            'process': proc_name,
                            'subsystem': sub or '',
                            'category': '',
                            'level': SYSLOG_LEVEL.get(lvl_s.upper(), 3),
                            'message': msg[:1024],
                        }
                    else:
                        entry = {
                            'epoch': now,
                            'ts': time.strftime('%Y-%m-%dT%H:%M:%S'),
                            'pid': 0,
                            'process': '',
                            'subsystem': '',
                            'category': '',
                            'level': 3,
                            'message': line[:1024],
                        }
                    with self.lock:
                        self.buf.append(entry)
                        self.total += 1
            except OSError:
                pass
            finally:
                self.proc = None
                if proc is not None:
                    try:
                        proc.terminate()
                        proc.wait(timeout=1.0)
                    except Exception:
                        try:
                            proc.kill()
                        except Exception:
                            pass
            if not self.stop_ev.is_set():
                self.stop_ev.wait(3.0)

    def query(self, query_str):
        qs = parse_qs(query_str or '')
        try:
            since_s = max(0, min(int((qs.get('since_s') or ['60'])[0]), 86400))
        except ValueError:
            since_s = 60
        try:
            limit = max(1, min(int((qs.get('limit') or ['300'])[0]), 2000))
        except ValueError:
            limit = 300
        proc_f = (qs.get('process') or [''])[0].strip().lower()
        sub_f = (qs.get('subsystem') or [''])[0].strip().lower()
        boot_rel = 'since_boot' in qs
        cutoff = 0.0 if (boot_rel or since_s <= 0) else (time.time() - since_s)

        with self.lock:
            snap = list(self.buf)
            ring_len = len(snap)
            total = self.total

        matched = []
        for e in snap:
            if cutoff > 0.0 and e['epoch'] < cutoff:
                continue
            if proc_f and proc_f not in e['process'].lower():
                continue
            if sub_f and sub_f not in e['subsystem'].lower():
                continue
            matched.append({
                'ts': e['ts'],
                'pid': e['pid'],
                'process': e['process'],
                'subsystem': e['subsystem'],
                'category': e['category'],
                'level': e['level'],
                'message': e['message'],
            })
        if len(matched) > limit:
            matched = matched[-limit:]
        return {
            'ok': True,
            'source': 'usb-syslog',
            'ring': ring_len,
            'total': total,
            'count': len(matched),
            'entries': matched,
        }

    def stop(self):
        self.stop_ev.set()
        proc = self.proc
        if proc is not None:
            try:
                proc.terminate()
            except Exception:
                pass


SYSLOG_RING = None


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


_IP_RE = re.compile(r'^\d{1,3}(?:\.\d{1,3}){3}$')


def _udp_ip():
    """UDP 路由探测；开 VPN/TUN 时可能只拿到 198.18.*（所以不能单独用）。"""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(('8.8.8.8', 80))
        return s.getsockname()[0]
    except OSError:
        return ''
    finally:
        try:
            s.close()
        except OSError:
            pass


def _ifconfig_ips():
    """解析 ifconfig（macOS/Linux）里全部 inet IPv4；没有则退回 `ip -4 addr`。"""
    for cmd in (['ifconfig'], ['ip', '-4', 'addr']):
        try:
            out = subprocess.run(cmd, capture_output=True, text=True, timeout=5).stdout
        except (OSError, subprocess.SubprocessError):
            continue
        if not out:
            continue
        ips = re.findall(r'inet\s+(?:addr:)?(\d{1,3}(?:\.\d{1,3}){3})', out)
        if ips:
            return ips
    return []


def _ip_rank(ip):
    """越小越优先：真实私网 > 其它 > 回环 > VPN/TUN(198.18.*) / 链路本地。"""
    if ip.startswith(('192.168.', '10.')) or re.match(r'^172\.(1[6-9]|2\d|3[01])\.', ip):
        return 0
    if ip.startswith('127.'):
        return 2
    if ip.startswith(('198.18.', '169.254.')):
        return 4
    return 1


def lan_ip():
    """缺 Host 头时的 302 兜底：优先真实局域网 IP，避开 VPN TUN。"""
    cands = [ip for ip in [_udp_ip()] + _ifconfig_ips() if ip and _IP_RE.match(ip)]
    if not cands:
        return '127.0.0.1'
    cands.sort(key=_ip_rank)
    return cands[0]


def all_lan_ips():
    """本机全部 IPv4（去重、真实局域网在前）——用于证书 SAN。"""
    out = []
    for ip in [_udp_ip()] + _ifconfig_ips() + ['127.0.0.1']:
        if ip and _IP_RE.match(ip) and ip not in out:
            out.append(ip)
    out.sort(key=_ip_rank)
    return out


def _openssl(args):
    subprocess.run(['openssl'] + args, check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def ensure_pki(cert_dir):
    """Persistent local Root CA + leaf server cert (single-port TLS).

    ca.key/ca.crt     本地 Root CA（安装一次，长期有效）
    server.key/.crt   由 CA 签发：SAN=IP:<lan>,IP:127.0.0.1,DNS:localhost,
                      extendedKeyUsage=serverAuth, basicConstraints=CA:FALSE
    server.*.pem 只在 LAN IP 变化时重签，CA 不重签（已安装的信任不失效）。
    """
    cert_dir = os.path.abspath(cert_dir)
    os.makedirs(cert_dir, exist_ok=True)
    ca_key = os.path.join(cert_dir, 'ca.key')
    ca_crt = os.path.join(cert_dir, 'ca.crt')
    srv_key = os.path.join(cert_dir, 'server.key')
    srv_crt = os.path.join(cert_dir, 'server.crt')
    csr = os.path.join(cert_dir, 'server.csr')
    ext = os.path.join(cert_dir, 'server.ext')
    stamp = os.path.join(cert_dir, 'server.san')

    if not (os.path.isfile(ca_key) and os.path.isfile(ca_crt)):
        _openssl(['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '3650',
                  '-keyout', ca_key, '-out', ca_crt,
                  '-subj', '/CN=dagu-webdiag Root CA',
                  '-addext', 'basicConstraints=critical,CA:TRUE',
                  '-addext', 'keyUsage=critical,keyCertSign,cRLSign'])

    san = 'subjectAltName=' + ','.join('IP:%s' % ip for ip in all_lan_ips()) + ',DNS:localhost'
    old = ''
    if os.path.isfile(stamp):
        try:
            with open(stamp, encoding='utf-8') as fh:
                old = fh.read().strip()
        except OSError:
            old = ''
    fresh = os.path.isfile(srv_key) and os.path.isfile(srv_crt) and old == san
    if not fresh:
        _openssl(['req', '-newkey', 'rsa:2048', '-nodes',
                  '-keyout', srv_key, '-out', csr, '-subj', '/CN=dagu-webdiag'])
        with open(ext, 'w', encoding='utf-8') as fh:
            fh.write('basicConstraints=CA:FALSE\n'
                     'keyUsage=critical,digitalSignature,keyEncipherment\n'
                     'extendedKeyUsage=serverAuth\n' + san + '\n')
        _openssl(['x509', '-req', '-in', csr, '-CA', ca_crt, '-CAkey', ca_key,
                  '-CAcreateserial', '-days', '825', '-out', srv_crt, '-extfile', ext])
        with open(stamp, 'w', encoding='utf-8') as fh:
            fh.write(san + '\n')
    return {'ca_key': ca_key, 'ca_cert': ca_crt, 'key': srv_key, 'cert': srv_crt}


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    server_version = 'daguLab/1.1'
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

    def _android_script(self, head_only=False):
        """Termux 一行拉取：curl http://<ip>:8765/android-diagd.py -o android-diagd.py"""
        path = os.path.join(ROOT, 'android-diagd.py')
        if not os.path.isfile(path):
            self._text('android-diagd.py not found', 404)
            return
        with open(path, 'rb') as fh:
            body = fh.read()
        self.send_response(200)
        self.send_header('Content-Type', 'text/x-python; charset=utf-8')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Content-Disposition', 'attachment; filename="android-diagd.py"')
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        if not head_only:
            self._write(body)

    def _ca_cert(self, head_only=False):
        path = CFG.get('ca_cert') or ''
        if not path or not os.path.isfile(path):
            self._text('ca unavailable', 404)
            return
        try:
            with open(path, 'rb') as fh:
                pem = fh.read()
        except OSError:
            self._text('ca unavailable', 404)
            return
        self.send_response(200)
        self.send_header('Content-Type', 'application/x-x509-ca-cert')
        self.send_header('Content-Length', str(len(pem)))
        self.send_header('Content-Disposition', 'attachment; filename="dagu-webdiag-ca.crt"')
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        if not head_only:
            self._write(pem)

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
        if path in ('/ca.crt', '/dagu-ca.crt'):
            self._ca_cert(head_only)
            return
        if path == '/android-diagd.py':
            self._android_script(head_only)
            return
        if path == '/favicon.ico':
            self.send_response(204)
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        if path in ('/encode-test.html', '/diag-h264.html'):
            self._redirect('/#encode')
            return

        if path.startswith('/agent/'):
            self._proxy_agent('GET', parsed)
            return
        if path == '/api/videos':
            self._json(list_videos())
            return
        if path == '/api/ping':
            self._json({'ok': True, 'ts': int(time.time() * 1000)})
            return
        if path == '/api/telemetry':
            # 硬件遥测已完全本地化：远端服不再持有串口/快照
            self._json({'connected': False, 'ts': int(time.time()),
                        'reason': LOCAL_HINT})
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
        if path.startswith('/agent/'):
            self._proxy_agent('POST', parsed)
            return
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

    def _proxy_agent(self, method, parsed):
        upstream = (CFG.get('agent_proxy') or '').rstrip('/')
        if not upstream:
            self._json({'ok': False, 'error': 'agent proxy disabled'}, 503)
            return
        sub = parsed.path[len('/agent'):] or '/'
        if not sub.startswith('/api/'):
            self._json({'ok': False, 'error': 'only /api/* allowed'}, 404)
            return
        url = upstream + sub + (('?' + parsed.query) if parsed.query else '')
        data = None
        headers = {}
        if method == 'POST':
            n = min(int(self.headers.get('Content-Length') or 0), 1024 * 1024)
            data = self.rfile.read(n) if n > 0 else b''
            ctype = self.headers.get('Content-Type')
            if ctype:
                headers['Content-Type'] = ctype
        req = Request(url, data=data, headers=headers, method=method)
        try:
            with urlopen(req, timeout=5.0) as resp:
                body = resp.read()
                code = resp.status
                ctype = resp.headers.get('Content-Type') or 'application/json; charset=utf-8'
        except HTTPError as exc:
            body = exc.read()
            code = exc.code
            ctype = exc.headers.get('Content-Type') if exc.headers else 'application/json; charset=utf-8'
        except (URLError, OSError) as exc:
            if method == 'GET' and sub == '/api/logs/userspace' and SYSLOG_RING is not None:
                self._json(SYSLOG_RING.query(parsed.query))
                return
            self._json({'ok': False, 'error': 'upstream unreachable: %s' % exc}, 502)
            return
        if method == 'GET' and sub == '/api/logs/userspace' and SYSLOG_RING is not None:
            try:
                j = json.loads(body.decode('utf-8', 'replace'))
                if not j.get('ok') or int(j.get('count') or 0) == 0:
                    self._json(SYSLOG_RING.query(parsed.query))
                    return
            except Exception:
                pass
        self.send_response(code)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self._write(body)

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

    def finish(self):
        try:
            BaseHTTPRequestHandler.finish(self)
        except (ConnectionResetError, BrokenPipeError, OSError):
            pass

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

    def handle_error(self, request, client_address):
        exc = sys.exc_info()[1]
        if isinstance(exc, (ConnectionResetError, BrokenPipeError, TimeoutError, ssl.SSLError)):
            return                      # 客户端提前断开：静默，不刷 traceback
        super().handle_error(request, client_address)


class DualServer(LabServer):
    """单端口同口双协议：首字节 0x16 = TLS，其余按明文 HTTP 处理。

    明文：
      /ca.crt        直接下发本地 Root CA（iPadOS/Android 一键安装）
      其它           302 → https://<Host><path>
    """

    def __init__(self, addr, handler, ssl_ctx, ca_cert):
        self.ssl_ctx = ssl_ctx
        self.ca_cert = ca_cert
        LabServer.__init__(self, addr, handler)

    def process_request(self, request, client_address):
        """accept 环只负责 fork：peek / TLS 握手 / 服务全部丢进工作线程。

        否则 Chrome 的预连接（先建连不发字节）或慢握手会把主 accept 线程
        卡在 recv(MSG_PEEK) / wrap_socket 上，直接阻塞其它并发请求。
        """
        threading.Thread(target=self._dispatch, args=(request, client_address),
                         daemon=True).start()

    @staticmethod
    def _close(sock):
        try:
            sock.close()
        except OSError:
            pass

    def _dispatch(self, request, client_address):
        try:
            request.settimeout(2.0)                 # 防空连接卡死（只在工作线程里等）
            first = request.recv(1, socket.MSG_PEEK)
        except OSError:
            self._close(request)
            return
        if not first:                               # 对端已关闭
            self._close(request)
            return
        try:
            request.settimeout(60)
        except OSError:
            pass
        if first == b'\x16':
            try:
                conn = self.ssl_ctx.wrap_socket(request, server_side=True)
            except (ssl.SSLError, OSError):
                self._close(request)                # 点“取消”证书警告的客户端
                return
            self._serve_tls(conn, client_address)
        else:
            self._serve_plain(request, client_address)

    def _serve_tls(self, conn, addr):
        try:
            self.RequestHandlerClass(conn, addr, self)
        except (ConnectionResetError, BrokenPipeError, ssl.SSLError, OSError):
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass

    def _serve_plain(self, conn, addr):
        # 明文 HTTP 直接走同一套 Handler（不再强制 302 跳 HTTPS），
        # 既允许 http://<ip>:8765/ca.crt & /android-diagd.py 免 -k 拉取，
        # 也允许 iPad Safari 在纯 Wi-Fi 场景用 http:// 直连板内 127.0.0.1:8766。
        try:
            self.RequestHandlerClass(conn, addr, self)
        except (ConnectionResetError, BrokenPipeError, OSError):
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass

    def _plain_file(self, conn, path, ctype, filename):
        try:
            with open(path, 'rb') as fh:
                body = fh.read()
        except OSError:
            body = b''
        if not body:
            conn.sendall(b'HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n'
                         b'Connection: close\r\n\r\n')
            return
        head = ('HTTP/1.1 200 OK\r\n'
                'Content-Type: %s\r\n'
                'Content-Length: %d\r\n'
                'Content-Disposition: attachment; filename="%s"\r\n'
                'Cache-Control: no-store\r\nConnection: close\r\n\r\n'
                % (ctype, len(body), filename))
        conn.sendall(head.encode('latin-1') + body)

    def _plain_ca(self, conn):
        self._plain_file(conn, self.ca_cert, 'application/x-x509-ca-cert',
                         'dagu-webdiag-ca.crt')


def main():
    ap = argparse.ArgumentParser(description='dagu Hardware Lab server (no serial)')
    ap.add_argument('--host', default='0.0.0.0')
    ap.add_argument('--port', type=int, default=8765)
    ap.add_argument('--videos', default=(
        '/Users/lihaisong/.gemini/antigravity-cli/brain/'
        '17a9b979-e726-4324-8bf6-c0b09bc18e53/scratch/test-videos'))
    ap.add_argument('--log-file', dest='log_file', default=(
        '/Users/lihaisong/.gemini/antigravity-cli/brain/'
        'ca82da19-3feb-42e5-8b7e-5d1f3253284e/scratch/web_encode.log'))
    # 遗留参数：保留兼容老命令行，但彻底不再打开串口
    ap.add_argument('--cdc', default='', help='deprecated, ignored (local agent only)')
    ap.add_argument('--https', dest='https', action='store_true',
                    help='single-port TLS on --port (same port serves https + http->https redirect)')
    ap.add_argument('--cert-dir', dest='cert_dir', default='/tmp/dagu-webdiag-cert',
                    help='local CA / server cert directory (default /tmp/dagu-webdiag-cert)')
    ap.add_argument('--agent-proxy', dest='agent_proxy', default='',
                    help='optional upstream dagu-diagd URL (e.g. http://127.0.0.1:18766) exposed at /agent/api/*')
    ap.add_argument('--syslog-cmd', dest='syslog_cmd', default='',
                    help='optional live syslog command (e.g. "pymobiledevice3 syslog live") for /agent/api/logs/userspace fallback')
    args = ap.parse_args()

    CFG.update(videos=os.path.abspath(args.videos), log_file=args.log_file,
               agent_proxy=(args.agent_proxy or '').strip())
    global SYSLOG_RING
    if (args.syslog_cmd or '').strip():
        SYSLOG_RING = SyslogRing(args.syslog_cmd.strip())

    log_dir = os.path.dirname(args.log_file)
    if log_dir:
        try:
            os.makedirs(log_dir, exist_ok=True)
        except OSError:
            pass

    httpd = None
    if args.https:
        try:
            pki = ensure_pki(args.cert_dir)
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(pki['cert'], pki['key'])
            CFG['ca_cert'] = pki['ca_cert']
            httpd = DualServer((args.host, args.port), Handler, ctx, pki['ca_cert'])
        except (OSError, ssl.SSLError, subprocess.CalledProcessError) as exc:
            print('  https : disabled (%s); falling back to plain HTTP' % exc, flush=True)
            httpd = None
    if httpd is None:
        httpd = LabServer((args.host, args.port), Handler)

    proto = 'https' if args.https and CFG.get('ca_cert') else 'http'
    print('dagu Hardware Lab  %s://%s:%d' % (proto, args.host, args.port), flush=True)
    if proto == 'https':
        print('  ca    : http://%s:%d/ca.crt  (install once → 免警告)'
              % (lan_ip(), args.port), flush=True)
        print('  cert  : %s' % args.cert_dir, flush=True)
    else:
        print('  https : off (--https 单端口 TLS，Android 局域网解锁 WebCodecs)', flush=True)
    print('  shell : %s' % ROOT, flush=True)
    print('  videos: %s%s' % (CFG['videos'],
                              '' if os.path.isdir(CFG['videos']) else '  (missing)'),
          flush=True)
    print('  nodes : 127.0.0.1:8766 (local agent; no serial here)', flush=True)
    if args.cdc:
        print('  --cdc : ignored (%s)' % args.cdc, flush=True)
    print('  log   : %s' % args.log_file, flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print('\nbye', flush=True)
    finally:
        if SYSLOG_RING is not None:
            SYSLOG_RING.stop()
        httpd.server_close()


if __name__ == '__main__':
    main()
