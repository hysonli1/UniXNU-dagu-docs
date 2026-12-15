#!/usr/bin/env python3
"""dagu android diagd — Android Termux 本机采集守护进程（纯 Python 3 标准库）。

与 dagu-diagd v1.1 契约一致，监听 127.0.0.1:8766（--port 可改），供
web-diag 在 Android 上以「本机代理」方式获取真实硬件节点与系统日志。

    # 在 Android Termux 中（先从局域网网页服务器下载，server.py 直接提供站点根目录文件）
    curl -sk https://192.168.8.47:8765/android-diagd.py -o android-diagd.py
    python3 android-diagd.py                 # http://127.0.0.1:8766
    python3 android-diagd.py --port 8766

路由（全部带 CORS + Private-Network 头，OPTIONS → 204）
    GET  /api/health                      ok / pid / uptime_s / version / platform
    GET  /api/list                        节点元数据（kind / perms=r / level / enabled）
    GET  /api/nodes?prefix=               {ok,ts,platform,nodes,map}
    GET  /api/mask                         {ok,masks}
    POST /api/mask   {"group":"cpu"|"all","mask":3}
    POST /api/node                         只读 → {"ok":false,"errno":13,...}
    GET  /api/logs/*                      固定 {"ok":false,...}（Android 端不采集日志）
    POST /api/stop                        {"ok":true,"stopping":true} 后优雅退出

Mask 三档：BASIC=0x1（默认开）/ DETAIL=0x2（默认关）/ DEBUG=0x4（默认关）。
关闭档位的节点不采样、不输出（/api/list 中 enabled=false）。
所有 sysfs/proc 读取都对 SELinux PermissionError / OSError 静默降级，绝不抛异常。
"""
import argparse
import glob
import json
import os
import platform
import re
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

VERSION = '1.0'
PLATFORM = 'android-termux'
BASIC, DETAIL, DEBUG = 0x1, 0x2, 0x4
START = time.time()
MAX_BODY = 1 << 20


# --------------------------------------------------------------- 基础读取

def _read_text(path, maxb=65536):
    """读文本；SELinux / 权限 / 不存在 → 空串。"""
    try:
        with open(path, 'r', encoding='utf-8', errors='replace') as fh:
            return fh.read(maxb).strip()
    except (OSError, PermissionError):
        return ''


def _read_int(path):
    txt = _read_text(path, 64)
    if not txt:
        return None
    try:
        return int(txt.split()[0])
    except (ValueError, IndexError):
        return None


def _read_props():
    """一次性批量读 getprop（避免每次请求 fork 多次）。"""
    try:
        out = subprocess.run(['getprop'], capture_output=True, text=True, timeout=4)
    except (OSError, subprocess.SubprocessError):
        return {}
    props = {}
    for line in (out.stdout or '').splitlines():
        m = re.match(r'^\[([^\]]+)\]:\s*\[(.*)\]$', line.strip())
        if m:
            props[m.group(1)] = m.group(2)
    return props


PROPS = _read_props()
ANDROID = bool(PROPS.get('ro.build.version.release') or PROPS.get('ro.product.model'))


def _boot_epoch():
    try:
        with open('/proc/uptime', 'r', encoding='utf-8') as fh:
            return time.time() - float(fh.read().split()[0])
    except (OSError, ValueError, IndexError):
        pass
    try:
        out = subprocess.run(['sysctl', '-n', 'kern.boottime'], capture_output=True,
                             text=True, timeout=2).stdout
        m = re.search(r'sec\s*=\s*(\d+)', out or '')
        if m:
            return float(m.group(1))
    except (OSError, subprocess.SubprocessError):
        pass
    return time.time()


BOOT_EPOCH = _boot_epoch()


def _uptime_ms():
    try:
        with open('/proc/uptime', 'r', encoding='utf-8') as fh:
            return int(float(fh.read().split()[0]) * 1000)
    except (OSError, ValueError, IndexError):
        return int((time.time() - BOOT_EPOCH) * 1000)


def _cpu_ids():
    base = '/sys/devices/system/cpu'
    ids = []
    try:
        for name in os.listdir(base):
            m = re.fullmatch(r'cpu(\d+)', name)
            if m and os.path.isdir(os.path.join(base, name)):
                ids.append(int(m.group(1)))
    except OSError:
        ids = []
    if not ids:
        ids = list(range(os.cpu_count() or 1))
    return sorted(ids)


def _cpuinfo():
    txt = _read_text('/proc/cpuinfo', 262144)
    info = {}
    if not txt:
        return info
    for line in txt.splitlines():
        k, sep, v = line.partition(':')
        if not sep:
            continue
        key = k.strip()
        if key and key not in info:
            info[key] = v.strip()
    return info


CPUINFO = _cpuinfo()
CPU_IDS = _cpu_ids()


def _cpu_freq_mhz(i):
    """kHz → MHz；优先 scaling_cur_freq，其次 cpuinfo_cur_freq。"""
    base = '/sys/devices/system/cpu/cpu%d/cpufreq' % i
    for name in ('scaling_cur_freq', 'cpuinfo_cur_freq'):
        khz = _read_int(os.path.join(base, name))
        if khz and khz > 0:
            return int(round(khz / 1000.0))
    return None


def _cpu_khz_mhz(i, names):
    base = '/sys/devices/system/cpu/cpu%d/cpufreq' % i
    for name in names:
        khz = _read_int(os.path.join(base, name))
        if khz and khz > 0:
            return int(round(khz / 1000.0))
    return None


def _meminfo():
    txt = _read_text('/proc/meminfo', 131072)
    data = {}
    for line in txt.splitlines():
        key, sep, rest = line.partition(':')
        if not sep:
            continue
        parts = rest.split()
        if parts and parts[0].isdigit():
            data[key.strip()] = int(parts[0])
    return data


GPU_CANDIDATES = [
    '/sys/class/kgsl/kgsl-3d0/gpuclk',                    # Adreno（Hz）
    '/sys/class/kgsl/kgsl-3d0/devfreq/cur_freq',
    '/sys/class/devfreq/*gpu*/cur_freq',
    '/sys/class/misc/mali*/device/devfreq/*/cur_freq',    # Mali（Hz）
]


def _pick_gpu_path():
    for pattern in GPU_CANDIDATES:
        for path in sorted(glob.glob(pattern)):
            val = _read_int(path)
            if val and val > 0:
                return path
    return ''


POWER_CANDIDATES = [
    ('power.battery.soc', '/sys/class/power_supply/battery/capacity', '%', 'int', 1.0),
    ('power.battery.temp_deci_c', '/sys/class/power_supply/battery/temp', '0.1C', 'int', 1.0),
    ('power.battery.voltage_mv', '/sys/class/power_supply/battery/voltage_now', 'mV', 'int', 0.001),
    ('power.battery.current_ma', '/sys/class/power_supply/battery/current_now', 'mA', 'int', 0.001),
]


# ------------------------------------------------------------------- 节点表

class Node(object):
    __slots__ = ('path', 'group', 'unit', 'kind', 'level', 'read')

    def __init__(self, path, group, unit, kind, level, read):
        self.path = path
        self.group = group
        self.unit = unit
        self.kind = kind
        self.level = level
        self.read = read


NODES = []
MASKS = {}
GROUPS = []


def _add(path, group, unit, kind, level, read):
    NODES.append(Node(path, group, unit, kind, level, read))


def _static(path, group, unit, value, level=BASIC, kind='str'):
    if value in (None, ''):
        return
    _add(path, group, unit, kind, level, lambda v=value: v)


def _build_nodes():
    """启动时一次性探测可用性，只注册本机真实可读的节点。"""
    stats = {'cpu_ok': 0, 'cpu_all': len(CPU_IDS), 'gpu': '', 'power': 0}

    # ---- sys（静态属性缓存 + uptime）
    board = PROPS.get('ro.product.marketname') or PROPS.get('ro.product.model') \
        or PROPS.get('ro.product.device') or ''
    soc = ' '.join([x for x in (PROPS.get('ro.soc.manufacturer'),
                                PROPS.get('ro.soc.model')) if x]) \
        or PROPS.get('ro.board.platform') or PROPS.get('ro.hardware') or ''
    os_name = ''
    if ANDROID:
        os_name = 'Android ' + PROPS.get('ro.build.version.release', '?')
        if PROPS.get('ro.build.version.sdk'):
            os_name += ' (API %s)' % PROPS['ro.build.version.sdk']
    else:
        os_name = (platform.system() + ' ' + platform.release()).strip()
    _static('sys.board', 'sys', '', board)
    _static('sys.soc', 'sys', '', soc)
    _static('sys.os', 'sys', '', os_name)
    _add('sys.uptime_ms', 'sys', 'ms', 'int', BASIC, _uptime_ms)

    # ---- cpu
    cpu_model = PROPS.get('ro.soc.model') or CPUINFO.get('Hardware') \
        or CPUINFO.get('model name') or platform.processor() or platform.machine() or ''
    _static('cpu.model', 'cpu', '', cpu_model)
    _static('cpu.count', 'cpu', '', len(CPU_IDS), kind='int')
    for i in CPU_IDS:
        if _cpu_freq_mhz(i) is None:
            continue                          # SELinux 拒绝：跳过该核
        stats['cpu_ok'] += 1
        _add('cpu.%d.freq_mhz' % i, 'cpu', 'MHz', 'int', BASIC,
             lambda i=i: _cpu_freq_mhz(i))
        if _cpu_khz_mhz(i, ('scaling_min_freq', 'cpuinfo_min_freq')) is not None:
            _add('cpu.%d.min_mhz' % i, 'cpu', 'MHz', 'int', DETAIL,
                 lambda i=i: _cpu_khz_mhz(i, ('scaling_min_freq', 'cpuinfo_min_freq')))
        if _cpu_khz_mhz(i, ('scaling_max_freq', 'cpuinfo_max_freq')) is not None:
            _add('cpu.%d.max_mhz' % i, 'cpu', 'MHz', 'int', DETAIL,
                 lambda i=i: _cpu_khz_mhz(i, ('scaling_max_freq', 'cpuinfo_max_freq')))
        online_path = '/sys/devices/system/cpu/cpu%d/online' % i
        if _read_text(online_path, 16):
            _add('cpu.%d.online' % i, 'cpu', '', 'int', DETAIL,
                 lambda p=online_path: _read_int(p))
        gov_path = '/sys/devices/system/cpu/cpu%d/cpufreq/scaling_governor' % i
        gov = _read_text(gov_path, 64)
        if gov:
            _add('cpu.%d.governor' % i, 'cpu', '', 'str', DEBUG, lambda p=gov_path: _read_text(p, 64))

    # ---- mem（/proc/meminfo，Termux 始终可读）
    mem = _meminfo()
    if mem.get('MemTotal'):
        def _available():
            m = _meminfo()
            return m.get('MemAvailable', m.get('MemFree'))
        _add('mem.free_kb', 'mem', 'KB', 'int', BASIC, _available)
        _add('mem.wired_kb', 'mem', 'KB', 'int', BASIC,
             lambda: (lambda m: (m.get('MemTotal', 0) - m.get('MemAvailable', m.get('MemFree', 0)))
                      if m.get('MemTotal') else None)(_meminfo()))
        _add('mem.total_kb', 'mem', 'KB', 'int', DETAIL, lambda: _meminfo().get('MemTotal'))
        _add('mem.active_kb', 'mem', 'KB', 'int', DETAIL, lambda: _meminfo().get('Active'))
        _add('mem.inactive_kb', 'mem', 'KB', 'int', DETAIL, lambda: _meminfo().get('Inactive'))
        _add('mem.cached_kb', 'mem', 'KB', 'int', DETAIL, lambda: _meminfo().get('Cached'))

    # ---- gpu（能读就注册频点；不写 gpu.model，让网页用 WebGL 真实型号）
    gpu_path = _pick_gpu_path()
    stats['gpu'] = gpu_path
    if gpu_path:
        _add('gpu.freq_mhz', 'gpu', 'MHz', 'int', BASIC,
             lambda p=gpu_path: (lambda v: int(round(v / 1000000.0)) if v else None)(_read_int(p)))

    # ---- power（仅可读项，BASIC，与内核 HWMonitor 对齐）
    for path, sysfs, unit, kind, scale in POWER_CANDIDATES:
        raw = _read_int(sysfs)
        if raw is None:
            continue
        stats['power'] += 1

        def _reader(p=sysfs, sc=scale, k=kind):
            v = _read_int(p)
            if v is None:
                return None
            val = v * sc
            return val if k == 'float' else int(round(val))

        _add(path, 'power', unit, kind, BASIC, _reader)

    return stats


# --------------------------------------------------------------- 采样与掩码

def _enabled(node):
    return bool(MASKS.get(node.group, 0) & node.level)


def sample(prefix=''):
    nodes, mapping = [], {}
    for node in NODES:
        if prefix and not node.path.startswith(prefix):
            continue
        if not _enabled(node):
            continue
        try:
            val = node.read()
        except (OSError, PermissionError, ValueError, TypeError):
            val = None
        except Exception:                     # 任意读取异常都不让接口 500
            val = None
        if val is None:
            continue
        if node.kind == 'str':
            item = {'path': node.path, 'group': node.group, 'unit': node.unit,
                    'value': str(val)}
            mapping[node.path] = str(val)
        else:
            try:
                num = int(val) if node.kind == 'int' else round(float(val), 1)
            except (TypeError, ValueError):
                continue
            item = {'path': node.path, 'group': node.group, 'unit': node.unit,
                    'value': str(num), 'num': num}
            mapping[node.path] = num
        nodes.append(item)
    return nodes, mapping


def masks_payload():
    return {'ok': True, 'masks': dict(MASKS),
            'modules': [{'module': k, 'mask': v} for k, v in sorted(MASKS.items())]}


def set_mask(group, mask):
    try:
        mask = int(mask)
    except (TypeError, ValueError):
        mask = BASIC
    mask = max(0, min(BASIC | DETAIL | DEBUG, mask))
    group = str(group or 'all')
    if group in ('all', '*', ''):
        for key in list(MASKS):
            MASKS[key] = mask
    else:
        MASKS[group] = mask
    return masks_payload()


# ------------------------------------------------------------------- 日志
# Android 端只做基础硬件采集，不 fork 任何日志子进程（dmesg/logcat 全部移除）。
LOGS_DISABLED = {'ok': False, 'error': 'Android 端仅采集基础硬件信息，不采集日志'}


# ------------------------------------------------------------------- HTTP

def health():
    return {'ok': True, 'pid': os.getpid(), 'uptime_s': int(time.time() - START),
            'version': VERSION, 'platform': PLATFORM}


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    server_version = 'daguAndroidDiagd/' + VERSION

    # -- helpers ------------------------------------------------------
    def _cors(self):
        self.send_header('Access-Control-Allow-Origin', '*')
        self.send_header('Access-Control-Allow-Methods', 'GET, POST, OPTIONS')
        self.send_header('Access-Control-Allow-Headers', 'Content-Type')
        self.send_header('Access-Control-Allow-Private-Network', 'true')
        self.send_header('Cache-Control', 'no-store')

    def _send(self, code, obj, ctype='application/json; charset=utf-8'):
        body = json.dumps(obj, ensure_ascii=False).encode('utf-8')
        self.send_response(code)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(body)))
        self._cors()
        self.end_headers()
        if self.command != 'HEAD':
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

    def _body_json(self):
        try:
            length = int(self.headers.get('Content-Length') or 0)
        except ValueError:
            length = 0
        if length <= 0:
            return {}
        try:
            raw = self.rfile.read(min(length, MAX_BODY))
            return json.loads(raw.decode('utf-8'))
        except (ValueError, UnicodeDecodeError):
            return {}

    # -- verbs --------------------------------------------------------
    def do_OPTIONS(self):
        self.send_response(204)
        self._cors()
        self.send_header('Access-Control-Max-Age', '86400')
        self.send_header('Content-Length', '0')
        self.end_headers()

    def do_HEAD(self):
        self._route()

    def do_GET(self):
        self._route()

    def do_POST(self):
        self._route()

    # -- routing ------------------------------------------------------
    def _route(self):
        parsed = urlparse(self.path)
        path = parsed.path.rstrip('/') or '/'
        query = parse_qs(parsed.query)
        try:
            if path == '/api/health':
                return self._send(200, health())

            if path == '/api/list':
                return self._send(200, {'ok': True, 'nodes': [{
                    'path': n.path, 'group': n.group, 'unit': n.unit,
                    'kind': n.kind, 'perms': 'r', 'level': n.level,
                    'enabled': _enabled(n),
                } for n in NODES]})

            if path == '/api/nodes':
                prefixes = query.get('prefix', [''])
                nodes, mapping = sample((prefixes[0] or '').strip())
                return self._send(200, {
                    'ok': True, 'ts': int(time.time()), 'platform': PLATFORM,
                    'nodes': nodes, 'map': mapping,
                })

            if path == '/api/mask':
                if self.command == 'POST':
                    body = self._body_json()
                    group = body.get('group') or body.get('module') or 'all'
                    mask = body.get('mask', BASIC)
                    return self._send(200, set_mask(group, mask))
                return self._send(200, masks_payload())

            if path == '/api/node':
                # 本守护进程全部节点只读：统一 errno 13
                return self._send(200, {'ok': False, 'errno': 13,
                                        'error': 'read-only node'})

            if path.startswith('/api/logs/'):
                # 前端若误调日志接口：静态拒绝，不启动任何子进程
                return self._send(200, dict(LOGS_DISABLED))

            if path == '/api/stop':
                if self.command != 'POST':
                    return self._send(405, {'ok': False, 'error': 'use POST'})
                self._send(200, {'ok': True, 'stopping': True})
                _schedule_stop(self.server)
                return None

            return self._send(404, {'ok': False, 'error': 'not found'})
        except (BrokenPipeError, ConnectionResetError):
            return None
        except Exception as exc:              # 兜底：任何异常都返回 JSON
            try:
                self._send(500, {'ok': False, 'error': 'internal: %s' % exc})
            except (BrokenPipeError, ConnectionResetError, OSError):
                pass
            return None

    def finish(self):
        try:
            BaseHTTPRequestHandler.finish(self)
        except (ConnectionResetError, BrokenPipeError, OSError):
            pass

    def log_message(self, fmt, *args):
        pass


def _schedule_stop(server):
    def worker():
        time.sleep(0.15)
        try:
            server.shutdown()
        except Exception:
            pass
    threading.Thread(target=worker, daemon=True).start()


# ------------------------------------------------------------------- 启动

def _print_banner(host, port, stats):
    device = ' / '.join([x for x in (
        PROPS.get('ro.product.marketname') or PROPS.get('ro.product.model'),
        PROPS.get('ro.soc.model') or '',
        ('Android ' + PROPS.get('ro.build.version.release', '')) if ANDROID else '') if x]) \
        or (platform.system() + ' ' + platform.release())
    print('dagu android diagd v%s  (Termux local agent)' % VERSION)
    print('  listen : http://%s:%d' % (host, port))
    print('  device : %s' % device)
    print('  nodes  : %d registered  (groups: %s)' % (len(NODES), ', '.join(GROUPS)))
    print('  CPU freq readable: %d/%d%s' % (
        stats['cpu_ok'], stats['cpu_all'],
        '' if stats['cpu_ok'] else '  (SELinux blocked)'))
    print('  GPU sysfs: %s' % (stats['gpu'] or 'not readable (网页用 WebGL 型号)'))
    print('  power    : %d 项可读' % stats['power'])
    print('  masks  : ' + ' '.join('%s=0x%x' % (g, MASKS.get(g, 0)) for g in GROUPS))
    print('  Ctrl+C 退出；或 POST /api/stop 让网页远程停止')
    sys.stdout.flush()


def main():
    ap = argparse.ArgumentParser(description='dagu android diagd (Termux local agent)')
    ap.add_argument('--host', default='127.0.0.1')
    ap.add_argument('--port', type=int, default=8766)
    args = ap.parse_args()

    stats = _build_nodes()
    global GROUPS
    GROUPS = sorted({n.group for n in NODES})
    MASKS.clear()
    MASKS.update({g: BASIC for g in GROUPS})   # BASIC 开，DETAIL/DEBUG 关

    server = ThreadingHTTPServer((args.host, args.port), Handler)
    server.daemon_threads = True
    _print_banner(args.host, args.port, stats)
    try:
        server.serve_forever(poll_interval=0.2)
    except KeyboardInterrupt:
        print('\nbye')
    else:
        print('stopped')
    finally:
        server.server_close()


if __name__ == '__main__':
    main()
