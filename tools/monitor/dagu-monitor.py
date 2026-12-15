#!/usr/bin/env python3
"""Real-time hardware & kernel telemetry dashboard for Xiaomi Pad 5 Pro 12.4 (dagu).

Zero third-party dependencies (pure Python 3 standard library).
Connects to the dagu USB CDC-ACM debug console (`/dev/cu.usbmodem*`), enables periodic
`STATS v=3` streaming (`stats.on <ms>`; full dotted node paths, KB memory units),
and visualizes live telemetry in either:
  * Terminal TUI mode (default): flicker-free ANSI dashboard with sparklines
  * Local Web dashboard (`--web [port]`, default 8765): HTML5 Canvas live charts over SSE

Examples:
  python3 _work/tools/monitor/dagu-monitor.py
  python3 _work/tools/monitor/dagu-monitor.py --port /dev/cu.usbmodemDAGUDBG01 --interval 500
  python3 _work/tools/monitor/dagu-monitor.py --web 8765 --csv run.csv
  python3 _work/tools/monitor/dagu-monitor.py --mock
  python3 _work/tools/monitor/dagu-monitor.py --mock --web 8765
"""

import argparse
import csv
import glob
import json
import math
import os
import queue
import random
import select
import signal
import sys
import termios
import threading
import time
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Deque, Dict, Iterator, List, Optional, Tuple

GPU_XO_HZ = 19_200_000.0
SPARK_CHARS = "▁▂▃▄▅▆▇█"

CSV_FIELDS = [
    "wall_ts",
    "up_ms",
    "cpu0_mhz",
    "cpu1_mhz",
    "cpu2_mhz",
    "gpu_on",
    "gpu_mhz",
    "gpu_busy_pct",
    "gpu_fences_s",
    "gpu_busy_ticks",
    "gpu_fence",
    "gpu_errors",
    "vpu_on",
    "vpu_mhz",
    "vpu_errors",
    "disp_fps",
    "vsync_fps",
    "disp_hz",
    "disp_cp_us",
    "disp_cp_avg_us",
    "disp_vs",
    "disp_cp",
    "mem_free_mb",
    "mem_act_mb",
    "mem_inact_mb",
    "mem_wire_mb",
    "mem_spec_mb",
    "mem_used_mb",
    "mem_total_mb",
    "mem_page_b",
    "bl_val",
    "bl_max",
    "bl_pct",
    "bat_soc",
    "bat_mv",
    "bat_ma",
    "bat_temp_c",
    "bat_mw",
]


STATS_VERSION = 3


def parse_stats_line(line: str) -> Optional[Dict[str, int]]:
    """Parse one `STATS v=3 <node>=<int> ...` line from HWMonitor.

    The v3 payload uses full dotted node paths (`sys.uptime_ms`,
    `cpu.4.freq_mhz`, `mem.free_kb`, `power.battery.current_ma`, ...) and signed
    decimal integers. Returns None for any other line / other protocol version.
    """
    idx = line.find("STATS ")
    if idx < 0:
        return None
    # Reject human summary lines like "[usb] STATS: ..."
    if idx > 0 and line[:idx].rstrip().endswith("]"):
        return None
    payload = line[idx + 6 :].strip()
    if not payload or payload.startswith(":"):
        return None
    parsed: Dict[str, int] = {}
    for tok in payload.split():
        if "=" not in tok:
            continue
        k, v = tok.split("=", 1)
        try:
            parsed[k] = int(v, 10)
        except ValueError:
            continue
    if parsed.get("v") != STATS_VERSION or "sys.uptime_ms" not in parsed:
        return None
    return parsed


class MetricsTracker:
    """Computes differential rates (FPS, GPU busy %, copy avg us) and keeps rolling history.

    Input is the raw `STATS v=3` node map (full dotted paths). Memory nodes are
    already KiB, so MB conversion is a plain /1024; GPU busy ticks are counted
    against the 19.2 MHz XO.
    """

    def __init__(self, history_len: int = 180) -> None:
        self.prev: Optional[Dict[str, int]] = None
        self.history: Deque[Dict[str, float]] = deque(maxlen=history_len)
        self.samples: int = 0

    def update(self, raw: Dict[str, int]) -> Dict[str, float]:
        self.samples += 1
        up_ms = raw.get("sys.uptime_ms", 0)

        # mem.*_kb are KiB (v3) -> MiB.
        mem_free_mb = raw.get("mem.free_kb", 0) / 1024.0
        mem_act_mb = raw.get("mem.active_kb", 0) / 1024.0
        mem_inact_mb = raw.get("mem.inactive_kb", 0) / 1024.0
        mem_wire_mb = raw.get("mem.wired_kb", 0) / 1024.0
        mem_spec_mb = raw.get("mem.speculative_kb", 0) / 1024.0
        mem_used_mb = mem_act_mb + mem_inact_mb + mem_wire_mb
        mem_total_mb = mem_used_mb + mem_free_mb + mem_spec_mb

        bl_val = raw.get("disp.bl.level", 0)
        bl_max = raw.get("disp.bl.max", 0)
        bl_pct = round(bl_val * 100.0 / bl_max, 1) if bl_max > 0 else 0.0

        disp_hz = raw.get("disp.panel.hz", 0)
        disp_cp_us = raw.get("disp.panel.copy_us_last", 0)
        gpu_busy_ticks = raw.get("gpu.busy_ticks", 0)

        disp_fps = 0.0
        vsync_fps = 0.0
        gpu_busy_pct = 0.0
        gpu_fences_s = 0.0
        disp_cp_avg_us = float(disp_cp_us)

        if self.prev is not None:
            dt_ms = up_ms - self.prev.get("sys.uptime_ms", 0)
            if dt_ms > 0:
                dt_s = dt_ms / 1000.0
                d_cp = raw.get("disp.panel.copy_calls", 0) - self.prev.get("disp.panel.copy_calls", 0)
                d_vs = raw.get("disp.panel.vsync", 0) - self.prev.get("disp.panel.vsync", 0)
                d_cp_tot = raw.get("disp.panel.copy_us_total", 0) - self.prev.get("disp.panel.copy_us_total", 0)
                d_gpu_busy = gpu_busy_ticks - self.prev.get("gpu.busy_ticks", 0)
                d_gpu_fence = raw.get("gpu.fences", 0) - self.prev.get("gpu.fences", 0)

                if d_cp >= 0:
                    disp_fps = d_cp / dt_s
                if d_vs >= 0:
                    vsync_fps = d_vs / dt_s
                if d_cp > 0 and d_cp_tot >= 0:
                    disp_cp_avg_us = d_cp_tot / d_cp
                if d_gpu_busy >= 0:
                    gpu_busy_pct = min(100.0, max(0.0, (d_gpu_busy / (dt_s * GPU_XO_HZ)) * 100.0))
                if d_gpu_fence >= 0:
                    gpu_fences_s = d_gpu_fence / dt_s

        self.prev = dict(raw)

        bat_mv = raw.get("power.battery.voltage_mv", 0)
        bat_ma = raw.get("power.battery.current_ma", 0)

        frame: Dict[str, float] = {
            "wall_ts": round(time.time(), 3),
            "sample": self.samples,
            "up_ms": up_ms,
            "cpu0_mhz": raw.get("cpu.0.freq_mhz", 0),
            "cpu1_mhz": raw.get("cpu.4.freq_mhz", 0),
            "cpu2_mhz": raw.get("cpu.7.freq_mhz", 0),
            "gpu_on": raw.get("gpu.active", 0),
            "gpu_mhz": raw.get("gpu.freq_mhz", 0),
            "gpu_busy_pct": round(gpu_busy_pct, 1),
            "gpu_fences_s": round(gpu_fences_s, 1),
            "gpu_busy_ticks": gpu_busy_ticks,
            "gpu_fence": raw.get("gpu.fences", 0),
            "gpu_errors": raw.get("gpu.errors", 0),
            "vpu_on": raw.get("vpu.active", 0),
            "vpu_mhz": raw.get("vpu.freq_mhz", 0),
            "vpu_errors": raw.get("vpu.errors", 0),
            "disp_fps": round(disp_fps, 1),
            "vsync_fps": round(vsync_fps, 1),
            "disp_hz": disp_hz,
            "disp_cp_us": disp_cp_us,
            "disp_cp_avg_us": round(disp_cp_avg_us, 1),
            "disp_vs": raw.get("disp.panel.vsync", 0),
            "disp_cp": raw.get("disp.panel.copy_calls", 0),
            "mem_free_mb": round(mem_free_mb, 1),
            "mem_act_mb": round(mem_act_mb, 1),
            "mem_inact_mb": round(mem_inact_mb, 1),
            "mem_wire_mb": round(mem_wire_mb, 1),
            "mem_spec_mb": round(mem_spec_mb, 1),
            "mem_used_mb": round(mem_used_mb, 1),
            "mem_total_mb": round(mem_total_mb, 1),
            "mem_page_b": raw.get("mem.page_size", 0),
            "bl_val": bl_val,
            "bl_max": bl_max,
            "bl_pct": round(bl_pct, 1),
            "bat_soc": raw.get("power.battery.soc", 0),
            "bat_mv": bat_mv,
            "bat_ma": bat_ma,
            "bat_temp_c": round(raw.get("power.battery.temp_deci_c", 0) / 10.0, 1),
            "bat_mw": round(bat_mv * bat_ma / 1000.0, 1),
        }
        self.history.append(frame)
        return frame


class CsvLogger:
    def __init__(self, path: Path) -> None:
        self.path = path
        self.path.parent.mkdir(parents=True, exist_ok=True)
        need_header = not self.path.exists() or self.path.stat().st_size == 0
        self._fp = self.path.open("a", newline="", encoding="utf-8")
        self._writer = csv.DictWriter(self._fp, fieldnames=CSV_FIELDS, extrasaction="ignore")
        if need_header:
            self._writer.writeheader()
            self._fp.flush()

    def write(self, frame: Dict[str, float]) -> None:
        self._writer.writerow(frame)
        self._fp.flush()

    def close(self) -> None:
        try:
            self._fp.close()
        except OSError:
            pass


class DemoSource:
    """Offline synthetic SM8250-AC stream emitting real `STATS v=3` node paths."""

    def __init__(self, interval_ms: int) -> None:
        self.interval_ms = max(50, interval_ms)
        self.label = f"DEMO ({self.interval_ms}ms)"
        self._rng = random.Random(42)
        self._up_ms = 42_000
        self._gpu_busy = 120_000_000
        self._gpu_fence = 100
        self._disp_cp = 1_200
        self._disp_vs = 2_520
        self._disp_cp_tot = 480_000
        self._tick = 0
        self._closed = False

    def lines(self) -> Iterator[str]:
        little_opps = [691, 940, 1171, 1420, 1612, 1804]
        big_opps = [710, 1056, 1363, 1766, 2073, 2419]
        prime_opps = [844, 1286, 1747, 2227, 2649, 3187]
        total_kb = 8 * 1024 * 1024
        while not self._closed:
            t = self._tick
            wave = 0.5 + 0.5 * math.sin(t * 0.35)
            dt_s = self.interval_ms / 1000.0
            self._up_ms += self.interval_ms

            c_lo = little_opps[min(len(little_opps) - 1, int(wave * len(little_opps)))]
            c_big = big_opps[min(len(big_opps) - 1, int((0.3 + 0.7 * wave) * len(big_opps)))]
            c_prime = prime_opps[min(len(prime_opps) - 1, int((0.15 + 0.85 * wave) * len(prime_opps)))]

            busy_frac = 0.12 + 0.62 * wave + self._rng.uniform(-0.04, 0.04)
            busy_frac = max(0.02, min(0.95, busy_frac))
            self._gpu_busy += int(busy_frac * dt_s * GPU_XO_HZ)
            self._gpu_fence += max(1, int(round((25 + 45 * wave) * dt_s)))

            fps = 30.0 + 30.0 * wave
            d_cp = max(1, int(round(fps * dt_s)))
            d_vs = max(1, int(round(60.0 * dt_s)))
            cp_us = int(340 + 260 * wave + self._rng.uniform(-25, 25))
            self._disp_cp += d_cp
            self._disp_vs += d_vs
            self._disp_cp_tot += d_cp * cp_us

            mem_wired_kb = 1_150_000
            mem_act_kb = int(2_560_000 + 280_000 * wave)
            mem_inact_kb = 912_000
            mem_spec_kb = 61_440
            mem_free_kb = max(
                262_144, total_kb - mem_act_kb - mem_wired_kb - mem_inact_kb - mem_spec_kb
            )
            bl_level = int(1280 + 320 * math.sin(t * 0.15))

            soc = int(round(78 + 18 * wave))
            mv = int(4_180 + 60 * wave)
            ma = int(-320 + 40 * wave)
            temp_deci_c = int(296 + 6 * wave)

            yield (
                f"STATS v=3 sys.uptime_ms={self._up_ms} "
                f"cpu.0.freq_mhz={c_lo} cpu.1.freq_mhz={c_lo} cpu.2.freq_mhz={c_lo} cpu.3.freq_mhz={c_lo} "
                f"cpu.4.freq_mhz={c_big} cpu.5.freq_mhz={c_big} cpu.6.freq_mhz={c_big} "
                f"cpu.7.freq_mhz={c_prime} "
                f"gpu.active=1 gpu.freq_mhz=670 gpu.errors=0 gpu.fences={self._gpu_fence} "
                f"gpu.busy_ticks={self._gpu_busy} "
                f"vpu.active=1 vpu.freq_mhz=588 vpu.errors=0 "
                f"disp.panel.hz=60 disp.panel.vsync={self._disp_vs} "
                f"disp.panel.copy_calls={self._disp_cp} disp.panel.copy_us_last={cp_us} "
                f"disp.panel.copy_us_total={self._disp_cp_tot} "
                f"disp.bl.level={bl_level} disp.bl.max=2047 "
                f"mem.free_kb={mem_free_kb} mem.wired_kb={mem_wired_kb} mem.active_kb={mem_act_kb} "
                f"mem.inactive_kb={mem_inact_kb} mem.speculative_kb={mem_spec_kb} mem.page_size=16384 "
                f"power.battery.soc={soc} power.battery.voltage_mv={mv} "
                f"power.battery.current_ma={ma} power.battery.temp_deci_c={temp_deci_c}"
            )
            self._tick += 1
            time.sleep(dt_s)

    def close(self) -> None:
        self._closed = True


# Backwards-compatible alias: the offline generator used to be called MockSource.
MockSource = DemoSource


def detect_usb_port() -> Optional[str]:
    """Auto-detect dagu USB CDC-ACM device on macOS (/dev/cu.usbmodem*)."""
    candidates = sorted(glob.glob("/dev/cu.usbmodem*"))
    if not candidates:
        return None
    for path in candidates:
        if "DAGU" in path.upper():
            return path
    return candidates[0]


class SerialSource:
    """Zero-dependency POSIX/macOS serial reader using os + termios + select."""

    def __init__(self, port: str, baud: int, interval_ms: int, log_off: bool = False) -> None:
        self.port = port
        self.baud = baud
        self.interval_ms = max(200, min(60000, interval_ms))
        self.log_off = log_off
        self.label = f"{port} ({self.interval_ms}ms)"
        self._fd: Optional[int] = None
        self._orig_termios = None
        self._closed = False
        self._open()

    def _open(self) -> None:
        fd = os.open(self.port, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
        self._fd = fd
        attrs = termios.tcgetattr(fd)
        self._orig_termios = list(attrs)
        # Raw 8N1, local receiver, no flow control
        attrs[0] = 0
        attrs[1] = 0
        attrs[2] = (attrs[2] & ~(termios.CSIZE | termios.PARENB | termios.CSTOPB)) | termios.CS8 | termios.CREAD | termios.CLOCAL
        attrs[3] = 0
        baud_const = getattr(termios, f"B{self.baud}", termios.B115200)
        attrs[4] = baud_const
        attrs[5] = baud_const
        attrs[6][termios.VMIN] = 0
        attrs[6][termios.VTIME] = 0
        termios.tcsetattr(fd, termios.TCSANOW, attrs)
        termios.tcflush(fd, termios.TCIOFLUSH)

        # Give USB CDC host-ready handshake a brief moment, then start stats streaming.
        time.sleep(0.08)
        if self.log_off:
            self._send("log.off\r\n")
            time.sleep(0.03)
        self._send(f"stats.on {self.interval_ms}\r\n")

    def _send(self, text: str) -> None:
        if self._fd is None:
            return
        data = text.encode("ascii", errors="ignore")
        try:
            os.write(self._fd, data)
        except OSError:
            pass

    def lines(self) -> Iterator[str]:
        buf = bytearray()
        while not self._closed and self._fd is not None:
            try:
                rlist, _, _ = select.select([self._fd], [], [], 0.25)
            except (OSError, ValueError):
                break
            if not rlist:
                continue
            try:
                chunk = os.read(self._fd, 4096)
            except BlockingIOError:
                continue
            except OSError:
                break
            if not chunk:
                time.sleep(0.05)
                continue
            buf.extend(chunk)
            while True:
                nl = buf.find(b"\n")
                if nl < 0:
                    break
                raw_line = bytes(buf[:nl]).rstrip(b"\r")
                del buf[: nl + 1]
                yield raw_line.decode("utf-8", errors="replace")

    def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        if self._fd is not None:
            self._send("stats.off\r\n")
            time.sleep(0.05)
            try:
                if self._orig_termios is not None:
                    termios.tcsetattr(self._fd, termios.TCSANOW, self._orig_termios)
            except OSError:
                pass
            try:
                os.close(self._fd)
            except OSError:
                pass
            self._fd = None


def sparkline(values: List[float], width: int = 28, vmin: float = 0.0, vmax: Optional[float] = None) -> str:
    if not values:
        return " " * width
    tail = values[-width:]
    hi = vmax if vmax is not None else max(tail)
    lo = vmin
    if hi <= lo:
        hi = lo + 1.0
    out = []
    scale = len(SPARK_CHARS) - 1
    for v in tail:
        norm = (v - lo) / (hi - lo)
        idx = max(0, min(scale, int(round(norm * scale))))
        out.append(SPARK_CHARS[idx])
    return "".join(out).rjust(width)


def bar_gauge(pct: float, width: int = 18) -> str:
    clamped = max(0.0, min(100.0, pct))
    filled = int(round((clamped / 100.0) * width))
    return "█" * filled + "░" * (width - filled)


def fmt_uptime(up_ms: float) -> str:
    sec = int(up_ms // 1000)
    h, rem = divmod(sec, 3600)
    m, s = divmod(rem, 60)
    return f"{h:02d}:{m:02d}:{s:02d}"


def render_tui(
    frame: Dict[str, float],
    history: Deque[Dict[str, float]],
    source_label: str,
    csv_path: Optional[str],
    first_frame: bool,
    use_clear: bool,
) -> str:
    hist = list(history)
    c0_h = [x["cpu0_mhz"] for x in hist]
    c1_h = [x["cpu1_mhz"] for x in hist]
    c2_h = [x["cpu2_mhz"] for x in hist]
    gpu_h = [x["gpu_busy_pct"] for x in hist]
    fps_h = [x["disp_fps"] for x in hist]
    cp_h = [x["disp_cp_avg_us"] for x in hist]
    mem_h = [x["mem_used_mb"] for x in hist]

    mem_tot = max(1.0, frame["mem_total_mb"])
    mem_pct = frame["mem_used_mb"] * 100.0 / mem_tot
    gpu_state = "ON " if frame["gpu_on"] else "OFF"
    csv_tag = f" | CSV: {csv_path}" if csv_path else ""

    def row(text: str) -> str:
        return f"║ {text[:76]:<76s} ║"

    lines = [
        "╔" + "═" * 78 + "╗",
        row(f"dagu Live Telemetry (SM8250-AC)  │  {source_label:<25.25s} │ up {fmt_uptime(frame['up_ms'])}"),
        "╠" + "═" * 78 + "╣",
        row("CPU Clusters (EPSS MHz)                                      Trend (last 28)"),
        row(f"  Little (C0-3): {int(frame['cpu0_mhz']):4d} MHz  [{bar_gauge(frame['cpu0_mhz']/18.04, 14)}]  {sparkline(c0_h, 28, 0, 1900)}"),
        row(f"  Big    (C4-6): {int(frame['cpu1_mhz']):4d} MHz  [{bar_gauge(frame['cpu1_mhz']/24.19, 14)}]  {sparkline(c1_h, 28, 0, 2500)}"),
        row(f"  Prime  (C7)  : {int(frame['cpu2_mhz']):4d} MHz  [{bar_gauge(frame['cpu2_mhz']/31.87, 14)}]  {sparkline(c2_h, 28, 0, 3200)}"),
        "╠" + "─" * 78 + "╣",
        row("GPU (Adreno 650)"),
        row(f"  State: {gpu_state} │ OPP: {int(frame['gpu_mhz']):3d} MHz │ Busy: {frame['gpu_busy_pct']:5.1f}% [{bar_gauge(frame['gpu_busy_pct'], 12)}] │ F/s:{frame['gpu_fences_s']:5.1f}"),
        row(f"  Load Trend   : {'':31s}{sparkline(gpu_h, 28, 0, 100)}"),
        row(f"  VPU (Venus)  : {('ON ' if frame['vpu_on'] else 'OFF')}  │ OPP: {int(frame['vpu_mhz']):3d} MHz │ Err: {int(frame['vpu_errors'])}"),
        "╠" + "─" * 78 + "╣",
        row("Display & Backlight"),
        row(f"  FPS (cp/vs)  : {frame['disp_fps']:5.1f} / {frame['vsync_fps']:5.1f} (nom {int(frame['disp_hz']):3d}Hz)   {sparkline(fps_h, 28, 0, max(60.0, float(frame['disp_hz'] or 60)))}"),
        row(f"  Copy Latency : last {int(frame['disp_cp_us']):5d}us │ avg {frame['disp_cp_avg_us']:6.1f}us  {sparkline(cp_h, 28, 0, max(1000.0, max(cp_h) if cp_h else 1000.0))}"),
        row(f"  Counters     : cp={int(frame['disp_cp'])} vs={int(frame['disp_vs'])}"),
        row(f"  Backlight    : {int(frame['bl_val']):4d} / {int(frame['bl_max']):4d} ({frame['bl_pct']:5.1f}%)  [{bar_gauge(frame['bl_pct'], 32)}]"),
        row(f"  Power        : {int(frame['bat_soc']):3d}% │ {frame['bat_mv'] / 1000.0:6.3f}V │ {int(frame['bat_ma']):+5d}mA │ {frame['bat_temp_c']:4.1f}°C │ {frame['bat_mw']:+8.1f}mW"),
        "╠" + "─" * 78 + "╣",
        row(f"Memory (XNU VM, tracked {frame['mem_total_mb']:6.0f} MB)"),
        row(f"  Used {frame['mem_used_mb']:6.1f} MB ({mem_pct:4.1f}%)  [{bar_gauge(mem_pct, 16)}]  {sparkline(mem_h, 28, 0, mem_tot)}"),
        row(f"  Free:{frame['mem_free_mb']:6.1f}M │ Act:{frame['mem_act_mb']:6.1f}M │ Inact:{frame['mem_inact_mb']:5.1f}M │ Wire:{frame['mem_wire_mb']:5.1f}M │ Spec:{frame['mem_spec_mb']:4.1f}M"),
        "╚" + "═" * 78 + "╝",
        f"  Samples: {int(frame['sample'])}{csv_tag}  (Ctrl-C to stop)",
    ]

    if not use_clear:
        return "\n".join(lines) + "\n"
    prefix = "\x1b[2J\x1b[H" if first_frame else "\x1b[H"
    return prefix + "\n".join(f"{ln}\x1b[K" for ln in lines) + "\n"


WEB_HTML = r"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>dagu Live Monitor (SM8250-AC)</title>
<style>
  :root {
    --bg: #0f1419; --card: #18202a; --border: #263241; --text: #e6edf3;
    --muted: #8b9bb4; --c0: #58a6ff; --c1: #f0883e; --c2: #f778ba;
    --gpu: #3fb950; --fps: #a371f7; --lat: #d29922; --mem: #39c5cf;
  }
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body { background: var(--bg); color: var(--text); font: 14px/1.45 -apple-system, BlinkMacSystemFont, "SF Pro Text", monospace; padding: 16px; }
  header { display: flex; justify-content: space-between; align-items: center; margin-bottom: 14px; border-bottom: 1px solid var(--border); padding-bottom: 10px; }
  h1 { font-size: 18px; font-weight: 600; }
  .pill { padding: 3px 10px; border-radius: 999px; background: #1f2d3d; color: var(--muted); font-size: 12px; }
  .pill.live { color: #3fb950; border: 1px solid #238636; }
  .kpis { display: grid; grid-template-columns: repeat(auto-fit, minmax(185px, 1fr)); gap: 10px; margin-bottom: 14px; }
  .card { background: var(--card); border: 1px solid var(--border); border-radius: 10px; padding: 12px; }
  .label { color: var(--muted); font-size: 11px; text-transform: uppercase; letter-spacing: 0.06em; }
  .val { font-size: 21px; font-weight: 700; margin-top: 4px; }
  .sub { color: var(--muted); font-size: 12px; margin-top: 3px; }
  .charts { display: grid; grid-template-columns: repeat(auto-fit, minmax(420px, 1fr)); gap: 12px; }
  .chart-card { background: var(--card); border: 1px solid var(--border); border-radius: 10px; padding: 12px; }
  .chart-head { display: flex; justify-content: space-between; align-items: center; margin-bottom: 8px; }
  .legend { display: flex; gap: 12px; font-size: 12px; color: var(--muted); }
  .dot { display: inline-block; width: 8px; height: 8px; border-radius: 50%; margin-right: 4px; }
  canvas { width: 100%; height: 180px; display: block; background: #111820; border-radius: 6px; }
</style>
</head>
<body>
<header>
  <h1>dagu Live Telemetry (SM8250-AC)</h1>
  <div><span id="status" class="pill">connecting...</span> <span id="uptime" class="pill">up --:--:--</span></div>
</header>
<section class="kpis">
  <div class="card"><div class="label">CPU Clusters (MHz)</div><div class="val" id="k-cpu">-- / -- / --</div><div class="sub">Little / Big / Prime</div></div>
  <div class="card"><div class="label">Adreno 650 GPU</div><div class="val" id="k-gpu">--</div><div class="sub" id="k-gpu-sub">OPP -- MHz</div></div>
  <div class="card"><div class="label">Display FPS</div><div class="val" id="k-fps">--</div><div class="sub" id="k-fps-sub">vsync -- / copy -- us</div></div>
  <div class="card"><div class="label">Memory Used</div><div class="val" id="k-mem">-- MB</div><div class="sub" id="k-mem-sub">free -- / wire -- MB</div></div>
  <div class="card"><div class="label">Backlight</div><div class="val" id="k-bl">--%</div><div class="sub" id="k-bl-sub">-- / 2047</div></div>
  <div class="card"><div class="label">Battery</div><div class="val" id="k-bat">--%</div><div class="sub" id="k-bat-sub">-- V / -- mA</div></div>
</section>
<section class="charts">
  <div class="chart-card">
    <div class="chart-head"><strong>CPU Frequency (MHz)</strong><div class="legend"><span><i class="dot" style="background:var(--c0)"></i>C0</span><span><i class="dot" style="background:var(--c1)"></i>C1</span><span><i class="dot" style="background:var(--c2)"></i>C2</span></div></div>
    <canvas id="ch-cpu" width="640" height="180"></canvas>
  </div>
  <div class="chart-card">
    <div class="chart-head"><strong>GPU Busy (%)</strong><div class="legend"><span><i class="dot" style="background:var(--gpu)"></i>Busy %</span></div></div>
    <canvas id="ch-gpu" width="640" height="180"></canvas>
  </div>
  <div class="chart-card">
    <div class="chart-head"><strong>Display FPS &amp; Copy (µs)</strong><div class="legend"><span><i class="dot" style="background:var(--fps)"></i>FPS</span><span><i class="dot" style="background:var(--lat)"></i>Copy µs/10</span></div></div>
    <canvas id="ch-disp" width="640" height="180"></canvas>
  </div>
  <div class="chart-card">
    <div class="chart-head"><strong>Memory (MB)</strong><div class="legend"><span><i class="dot" style="background:var(--mem)"></i>Used</span><span><i class="dot" style="background:var(--c1)"></i>Wired</span><span><i class="dot" style="background:var(--gpu)"></i>Free</span></div></div>
    <canvas id="ch-mem" width="640" height="180"></canvas>
  </div>
</section>
<script>
const MAX_PTS = 120;
const hist = [];

function fmtUp(ms) {
  const s = Math.floor(ms / 1000);
  const h = String(Math.floor(s / 3600)).padStart(2, '0');
  const m = String(Math.floor((s % 3600) / 60)).padStart(2, '0');
  const r = String(s % 60).padStart(2, '0');
  return `up ${h}:${m}:${r}`;
}

function drawChart(id, series, yMax) {
  const cv = document.getElementById(id);
  const ctx = cv.getContext('2d');
  const w = cv.width, h = cv.height;
  ctx.clearRect(0, 0, w, h);
  ctx.strokeStyle = '#1f2b38';
  ctx.lineWidth = 1;
  for (let i = 1; i <= 3; i++) {
    const y = (h * i) / 4;
    ctx.beginPath(); ctx.moveTo(0, y); ctx.lineTo(w, y); ctx.stroke();
  }
  ctx.fillStyle = '#6f8099';
  ctx.font = '11px monospace';
  ctx.fillText(String(Math.round(yMax)), 6, 13);
  ctx.fillText('0', 6, h - 5);

  if (hist.length < 2) return;
  for (const s of series) {
    ctx.strokeStyle = s.color;
    ctx.lineWidth = 2;
    ctx.beginPath();
    hist.forEach((pt, idx) => {
      const x = (idx / (MAX_PTS - 1)) * (w - 16) + 8;
      const v = Math.max(0, Math.min(yMax, s.fn(pt)));
      const y = h - 8 - (v / yMax) * (h - 18);
      if (idx === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
    });
    ctx.stroke();
  }
}

function render(f) {
  document.getElementById('uptime').textContent = fmtUp(f.up_ms || 0);
  document.getElementById('k-cpu').textContent = `${f.cpu0_mhz} / ${f.cpu1_mhz} / ${f.cpu2_mhz}`;
  document.getElementById('k-gpu').textContent = f.gpu_on ? `${f.gpu_busy_pct.toFixed(1)}%` : 'OFF';
  document.getElementById('k-gpu-sub').textContent = `OPP ${f.gpu_mhz} MHz · ${f.gpu_fences_s.toFixed(1)} fences/s`;
  document.getElementById('k-fps').textContent = `${f.disp_fps.toFixed(1)} FPS`;
  document.getElementById('k-fps-sub').textContent = `vsync ${f.vsync_fps.toFixed(1)}Hz (${f.disp_hz}) · copy ${f.disp_cp_avg_us.toFixed(0)} µs`;
  document.getElementById('k-mem').textContent = `${f.mem_used_mb.toFixed(0)} MB`;
  document.getElementById('k-mem-sub').textContent = `free ${f.mem_free_mb.toFixed(0)} · act ${f.mem_act_mb.toFixed(0)} · wire ${f.mem_wire_mb.toFixed(0)} MB`;
  document.getElementById('k-bl').textContent = `${f.bl_pct.toFixed(1)}%`;
  document.getElementById('k-bl-sub').textContent = `${f.bl_val} / ${f.bl_max}`;
  document.getElementById('k-bat').textContent = `${f.bat_soc}%`;
  document.getElementById('k-bat-sub').textContent = `${(f.bat_mv / 1000).toFixed(3)} V · ${f.bat_ma > 0 ? '+' : ''}${f.bat_ma} mA · ${f.bat_temp_c.toFixed(1)} °C`;

  drawChart('ch-cpu', [
    { color: '#58a6ff', fn: p => p.cpu0_mhz },
    { color: '#f0883e', fn: p => p.cpu1_mhz },
    { color: '#f778ba', fn: p => p.cpu2_mhz },
  ], 3400);
  drawChart('ch-gpu', [
    { color: '#3fb950', fn: p => p.gpu_busy_pct },
  ], 100);
  const dispMax = Math.max(120, ...hist.map(p => Math.max(p.disp_fps, p.disp_cp_avg_us / 10)));
  drawChart('ch-disp', [
    { color: '#a371f7', fn: p => p.disp_fps },
    { color: '#d29922', fn: p => p.disp_cp_avg_us / 10 },
  ], dispMax);
  const memMax = Math.max(1024, ...(hist.map(p => p.mem_total_mb || 4096)));
  drawChart('ch-mem', [
    { color: '#39c5cf', fn: p => p.mem_used_mb },
    { color: '#f0883e', fn: p => p.mem_wire_mb },
    { color: '#3fb950', fn: p => p.mem_free_mb },
  ], memMax);
}

function push(f) {
  hist.push(f);
  if (hist.length > MAX_PTS) hist.shift();
  render(f);
}

fetch('/api/history').then(r => r.json()).then(arr => {
  arr.slice(-MAX_PTS).forEach(push);
}).catch(() => {});

const es = new EventSource('/events');
const st = document.getElementById('status');
es.onopen = () => { st.textContent = 'LIVE (SSE)'; st.classList.add('live'); };
es.onerror = () => { st.textContent = 'reconnecting...'; st.classList.remove('live'); };
es.onmessage = ev => { try { push(JSON.parse(ev.data)); } catch (_) {} };
</script>
</body>
</html>
"""


class WebDashboardHub:
    """Thread-safe pub/sub hub backing the built-in HTTP + SSE web dashboard."""

    def __init__(self, history_len: int = 180) -> None:
        self._lock = threading.Lock()
        self._history: Deque[Dict[str, float]] = deque(maxlen=history_len)
        self._subscribers: List[queue.Queue] = []

    def publish(self, frame: Dict[str, float]) -> None:
        with self._lock:
            self._history.append(frame)
            subs = list(self._subscribers)
        for q in subs:
            try:
                q.put_nowait(frame)
            except queue.Full:
                try:
                    q.get_nowait()
                    q.put_nowait(frame)
                except queue.Empty:
                    pass

    def snapshot_history(self) -> List[Dict[str, float]]:
        with self._lock:
            return list(self._history)

    def latest(self) -> Optional[Dict[str, float]]:
        with self._lock:
            return self._history[-1] if self._history else None

    def subscribe(self) -> queue.Queue:
        q: queue.Queue = queue.Queue(maxsize=32)
        with self._lock:
            self._subscribers.append(q)
        return q

    def unsubscribe(self, q: queue.Queue) -> None:
        with self._lock:
            if q in self._subscribers:
                self._subscribers.remove(q)


def start_web_server(hub: WebDashboardHub, host: str, port: int) -> ThreadingHTTPServer:
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, format: str, *args) -> None:  # noqa: A002
            return

        def do_GET(self) -> None:  # noqa: N802
            path = self.path.split("?", 1)[0]
            if path in ("/", "/index.html"):
                body = WEB_HTML.encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return

            if path == "/api/latest":
                body = json.dumps(hub.latest() or {}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return

            if path == "/api/history":
                body = json.dumps(hub.snapshot_history()).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return

            if path == "/events":
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Connection", "keep-alive")
                self.end_headers()
                sub = hub.subscribe()
                try:
                    latest = hub.latest()
                    if latest is not None:
                        self.wfile.write(f"data: {json.dumps(latest)}\n\n".encode("utf-8"))
                        self.wfile.flush()
                    while True:
                        try:
                            item = sub.get(timeout=10.0)
                            self.wfile.write(f"data: {json.dumps(item)}\n\n".encode("utf-8"))
                            self.wfile.flush()
                        except queue.Empty:
                            self.wfile.write(b": keepalive\n\n")
                            self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError, OSError):
                    pass
                finally:
                    hub.unsubscribe(sub)
                return

            self.send_response(404)
            self.end_headers()

    ThreadingHTTPServer.allow_reuse_address = True
    server = ThreadingHTTPServer((host, port), Handler)
    server.daemon_threads = True
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server


def parse_args(argv: Optional[List[str]] = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="dagu real-time kernel telemetry monitor (TUI + Web SSE)")
    p.add_argument("--port", help="Serial device path (default: auto-detect /dev/cu.usbmodem*)")
    p.add_argument("--baud", type=int, default=115200, help="Baud rate (default: 115200)")
    p.add_argument("--interval", type=int, default=1000, help="Sampling interval in ms (default: 1000, min: 200)")
    p.add_argument("--csv", type=Path, help="Append telemetry rows to CSV file")
    p.add_argument("--mock", action="store_true", help="Offline synthetic v=3 telemetry mode (no tablet required)")
    p.add_argument("--demo", action="store_true", help="Alias of --mock (synthetic STATS v=3 frames)")
    p.add_argument("--web", nargs="?", const=8765, type=int, metavar="PORT",
                   help="Serve local HTML+Canvas SSE web dashboard on PORT (default: 8765)")
    p.add_argument("--host", default="127.0.0.1", help="Bind host for --web (default: 127.0.0.1)")
    p.add_argument("--log-off", action="store_true", help="Send `log.off` on connect to quiet kernel logs")
    p.add_argument("--count", type=int, default=0, help="Exit after N samples (0 = run until Ctrl-C)")
    p.add_argument("--no-clear", action="store_true", help="Do not emit ANSI clear-screen codes in TUI mode")
    return p.parse_args(argv)


def main(argv: Optional[List[str]] = None) -> int:
    args = parse_args(argv)
    offline = args.mock or args.demo
    interval_ms = max(50, args.interval) if offline else max(200, min(60000, args.interval))

    if offline:
        source = DemoSource(interval_ms)
    else:
        port = args.port or detect_usb_port()
        if not port:
            sys.stderr.write(
                "Error: no /dev/cu.usbmodem* device found. Connect dagu (dagu-usb=1) or pass --port / --mock.\n"
            )
            return 2
        try:
            source = SerialSource(port, args.baud, interval_ms, log_off=args.log_off)
        except OSError as exc:
            sys.stderr.write(f"Error: failed to open {port}: {exc}\n")
            return 2

    csv_logger = CsvLogger(args.csv) if args.csv else None
    tracker = MetricsTracker(history_len=180)
    hub: Optional[WebDashboardHub] = None
    server: Optional[ThreadingHTTPServer] = None

    if args.web is not None:
        hub = WebDashboardHub(history_len=180)
        server = start_web_server(hub, args.host, args.web)
        actual_port = server.server_address[1]
        print(f"[dagu-monitor] Web dashboard: http://{args.host}:{actual_port}/  (SSE: /events)")
        print(f"[dagu-monitor] Source: {source.label}" + (f" | CSV: {args.csv}" if args.csv else ""))
        sys.stdout.flush()

    stop_flag = False

    def handle_sig(_signum, _frame) -> None:
        nonlocal stop_flag
        stop_flag = True
        source.close()

    signal.signal(signal.SIGINT, handle_sig)
    signal.signal(signal.SIGTERM, handle_sig)

    use_clear = (not args.no_clear) and sys.stdout.isatty()
    first_frame = True

    try:
        for line in source.lines():
            if stop_flag:
                break
            raw = parse_stats_line(line)
            if raw is None:
                continue
            frame = tracker.update(raw)
            if csv_logger is not None:
                csv_logger.write(frame)
            if hub is not None:
                hub.publish(frame)
            else:
                sys.stdout.write(
                    render_tui(
                        frame,
                        tracker.history,
                        source.label,
                        str(args.csv) if args.csv else None,
                        first_frame=first_frame,
                        use_clear=use_clear,
                    )
                )
                sys.stdout.flush()
                first_frame = False
            if args.count > 0 and tracker.samples >= args.count:
                break
    finally:
        source.close()
        if csv_logger is not None:
            csv_logger.close()
        if server is not None:
            server.shutdown()
            server.server_close()

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
