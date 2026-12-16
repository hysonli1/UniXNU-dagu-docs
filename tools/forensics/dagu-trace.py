#!/usr/bin/env python3
"""DebugTrace v2 host-side forensics: Perfetto + FlameGraph + per-frame SQLite.

Zero third-party dependencies (Python standard library only).

Wire protocol (DebugTrace v2, paged dump over the dagu USB CDC-ACM console,
verified against the v115b device):

    log.off                     silence the text log so it cannot interleave
    stats.on 200                optional: STATS v=1 ... every 200 ms (counter track)
    trace.clear                 drop the ring
    trace.on                    arm the ring
    ... wait --duration seconds (reproduce the workload) ...
    stats.off                   MUST stop before status/dump: a live STATS / GPU-PERF
                                line lands inside a page and dirties the parse/CRC
    trace.off                   disarm (keeps contents)
    trace.status                [trace] v=2 enabled=0 cap=4096 count=2788 total=2788
                                        lost=0 dropped=0 freq=19200000
    trace.dump <first> 160      one page; `first` is 1-BASED (seq starts at 1 and a
                                `first=0` dump is rejected with a usage error)
    trace.clear                 drop this capture (never in --dump-only mode)
    log.on                      restore the text log (always, incl. on error)

Page shape (what the device actually prints):

    [trace] page v=2 cap=4096 freq=19200000 first=1 n=5 total=2788 lost=0 dropped=0
    E <seq> <ticks> <durUs> <mod> <sub> <ev> <phase> <pid> <tid> <cpu> <flags> <arg0>
    ...
    [trace] end n=5 crc=0xec13

    * the CRC16 lives on the `[trace] end` trailer, not the header (a header `crc=` from
      an earlier revision is still accepted);
    * the first page to ask for is `first = max(1, total - count + 1)`, then `first + n`;
    * `freq` (cntfrq_el0, 19200000 on dagu) is read from `trace.status` / the page header
      and drives the tick->microsecond scale, so `--ticks-hz` is only a fallback;
    * interleaved console lines (STATS / GPU-PERF) are ignored: the CRC covers the `E `
      lines only, each terminated by `\n` and carrying no `\r`.

Event line (fixed width; `seq` accepts 4 or 8 hex digits, other fields tolerate
short forms so a future firmware tweak cannot silently break the parser):

    E <seq:8h> <ticks:12h> <durUs:5h> <mod:2h> <sub:2h> <ev:4h> <phase:1c> \\
      <pid:8h> <tid:8h> <cpu:2h> <flags:4h> <arg0:16h>

    ticks   cntvct_el0 at record time (boot-based, therefore already on the same
            axis as STATS up_ms -- that is the "zero calibration" property)
    phase   X = timed span: ticks IS the span START and durUs its length (this is
            what the kernel's TRACE_SPAN_END emits; verified on the v115b dump --
            Submit ts=354959442 dur=7355 precisely encloses CacheMaint
            354959446..354966783). i = instant marker, durUs 0. Legacy B/E text
            dumps are still understood (there ticks is the END of the span).
    arg0    free-form; for Submit/SubmitIbs/FenceWait it carries the fence seq,
            which is what the perfetto flow arrows bind on

Artifacts written to --out (default gen/trace/<tag>-HHMMSS/):

    trace.json    Perfetto / Chrome Trace Format (open on ui.perfetto.dev)
    trace.folded  FlameGraph folded stacks (self time, microseconds)
    trace.svg     zero-dependency flame graph rendering of trace.folded
    trace.db      SQLite: events / counters / frames (per-frame GPU+display 数据)
    raw/page-NNN.txt, meta.json   the raw capture, replayable with --replay

Usage:
    python3 _work/tools/forensics/dagu-trace.py --duration 20
    python3 _work/tools/forensics/dagu-trace.py --port /dev/cu.usbmodemDAGUDBG01 --duration 8 --sql-summary
    python3 _work/tools/forensics/dagu-trace.py --dump-only     # read the frozen ring, never clear it
    python3 _work/tools/forensics/dagu-trace.py --replay gen/trace/dagu-143012/raw
    python3 _work/tools/forensics/dagu-trace.py --self-test
"""

import argparse
import json
import os
import re
import select
import shutil
import sqlite3
import sys
import tempfile
import termios
import time
import zlib
from pathlib import Path

TOOL_VERSION = "1.0"

# Trace ring geometry (package/Common/DebugUtil/DebugTrace.h: kTraceCapacity = 512).
PAGE_MAX = 160
MAX_PAGES = 64

# CRC16-CCITT (aka CCITT-FALSE): poly 0x1021, init 0xFFFF, MSB first.
CRC_POLY = 0x1021
CRC_INIT = 0xFFFF

# cntfrq_el0 on Apple silicon is 24 MHz; only a --ticks-hz mismatch scales the axis.
DEFAULT_TICKS_HZ = 24_000_000

EV_RE = re.compile(
    r"^E +([0-9a-fA-F]{4,8}) +([0-9a-fA-F]{1,12}) +([0-9a-fA-F]{1,5}) +"
    r"([0-9a-fA-F]{1,2}) +([0-9a-fA-F]{1,2}) +([0-9a-fA-F]{1,4}) +([A-Za-z]) +"
    r"([0-9a-fA-F]{1,8}) +([0-9a-fA-F]{1,8}) +([0-9a-fA-F]{1,2}) +([0-9a-fA-F]{1,4}) +"
    r"([0-9a-fA-F]{1,16})\s*$"
)
PAGE_HDR_RE = re.compile(r"^\[trace\]\s+(?:page|dump)\b(.*)$", re.I)
END_RE = re.compile(r"^\[trace\]\s+end\b(.*)$", re.I)
KV_RE = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)=([^\s]+)")
STATS_RE = re.compile(r"(?:^|\s)STATS\s+v=(\d+)\s+(.*)$")

TAG_RE = re.compile(
    r'MODULE_TAG\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*,\s*"([^"]*)"\s*,\s*"([^"]*)"\s*\)'
)
SUB_RE = re.compile(
    r'MODULE_SUB\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*,\s*"([^"]*)"\s*,\s*(\d+)\s*\)'
)

# Built-in fallback, byte-identical in intent to package/Common/DebugUtil/TraceEvents.def.
# A TraceEvents.def on disk always wins (it is the single source of truth).
DEFAULT_TRACE_EVENTS = {
    "GPU.client": {
        0x01: "BoAlloc", 0x02: "BoImport", 0x03: "BoMap", 0x04: "BoFree",
        0x05: "Submit", 0x06: "WaitFence", 0x07: "BoCpuMap",
        0x08: "RetirePass", 0x09: "StatusPagePub",
    },
    "GPU.bo": {
        0x10: "WalkPages", 0x11: "CacheMaint", 0x12: "LockWait",
        0x13: "MapBatch", 0x14: "Unmap", 0x15: "Free", 0x16: "CacheMaintSkip",
        0x17: "CacheMaintPub", 0x18: "CacheMaintAcq",
    },
    "GPU.smmu": {
        0x20: "MapBatch", 0x21: "Unmap", 0x22: "TLBI", 0x23: "ActivateVm", 0x24: "CreateVm",
    },
    "GPU.cp": {
        0x30: "DispatchLockWait", 0x31: "VmDrain", 0x32: "RingEnqueue",
        0x33: "WptrFenced", 0x34: "SubmitIbs", 0x35: "FenceWait", 0x36: "CpTableSwitch",
    },
    "GPU.irq": {0x40: "FenceRetire", 0x41: "HwError", 0x42: "HangDetect"},
    "DISPLAY.swap": {0x01: "Swap", 0x02: "SwapReject"},
    "DISPLAY.surf": {0x10: "DirectScanout", 0x11: "Copy"},
    "DISPLAY.vsync": {0x20: "Vsync"},
    "DISPLAY.paint": {0x30: "Retire"},
}

# Module/submodule enum fallbacks (order of MODULE_TAG in DebugTags.def at v10 baseline).
FALLBACK_MOD = {"CORE": 0, "UFS": 1, "GPU": 2, "CPU": 3, "DISPLAY": 4}
FALLBACK_SUB = {
    ("GPU", "client"): 11, ("GPU", "bo"): 10, ("GPU", "smmu"): 9, ("GPU", "cp"): 7,
    ("GPU", "irq"): 17, ("DISPLAY", "swap"): 1, ("DISPLAY", "paint"): 4,
    ("DISPLAY", "surf"): 3, ("DISPLAY", "vsync"): 2,
}


# ---------------------------------------------------------------------------
# small helpers
# ---------------------------------------------------------------------------
def crc16_ccitt(data, crc=CRC_INIT):
    """CRC16-CCITT, poly 0x1021, init 0xFFFF, MSB-first, no reflect, no final xor."""
    for byte in data:
        crc ^= byte << 8
        for _ in range(8):
            crc = ((crc << 1) ^ CRC_POLY) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
    return crc & 0xFFFF


def repo_root():
    return Path(__file__).resolve().parents[3]


def find_port():
    """Auto-detect the dagu USB CDC-ACM device on macOS (/dev/cu.usbmodem*)."""
    import glob

    candidates = sorted(glob.glob("/dev/cu.usbmodem*"))
    if not candidates:
        return None
    for path in candidates:
        if "DAGU" in path.upper():
            return path
    return candidates[0]


# ---------------------------------------------------------------------------
# DebugTags.def / TraceEvents.def
# ---------------------------------------------------------------------------
def parse_debug_tags(path):
    """Parse the X-Macro tag list -> {module_enum: {name, arg, subs: {bit: name}}}."""
    mods = {}
    cur = None
    index = 0
    for line in Path(path).read_text(encoding="utf-8", errors="replace").splitlines():
        m = TAG_RE.search(line)
        if m:
            cur = {"enum": index, "sym": m.group(1), "name": m.group(2),
                   "arg": m.group(3), "subs": {}, "subs_sym": {}}
            mods[index] = cur
            index += 1
            continue
        m = SUB_RE.search(line)
        if m and cur is not None:
            cur["subs"][int(m.group(3))] = m.group(2)
            cur["subs_sym"][m.group(1)] = m.group(2)
    return mods


def load_trace_events(def_path, tags=None):
    """Load TraceEvents.def -> {(MODNAME.upper(), subname.lower()): {ev: name}}.

    The device-side def keys on the *enum symbols* from DebugTags.def
    (`TRACE_EVENT(TAG_GPU, GPU_CLIENT, 0x01, BoAlloc)`), so the symbols are
    translated back to (print name, sub name) here. Three spellings are accepted so
    the file can evolve without stranding the host tool:

        TRACE_EVENT(TAG_GPU, GPU_CLIENT, 0x01, BoAlloc)   # enum symbols (the real one)
        TRACE_EVENT(GPU, client, 0x01, BoAlloc)           # print names
        TRACE_EVENT(GPU.client, 0x01, BoAlloc) / GPU.client 0x01 BoAlloc
    """
    table = {}
    tags = tags or {}
    sym_mod, sym_sub = {}, {}
    for meta in tags.values():
        sym_mod[meta["sym"]] = meta["name"].upper()
        for sym, name in meta.get("subs_sym", {}).items():
            sym_sub[sym] = name
    if def_path is None:
        return table
    p = Path(def_path)
    if not p.is_file():
        return table

    def norm_mod(tok):
        tok = tok.strip()
        if tok in sym_mod:
            return sym_mod[tok]
        return tok.split(".", 1)[0].upper()

    def norm_sub(tok):
        tok = tok.strip()
        if tok in sym_sub:
            return sym_sub[tok].lower()
        return tok.lower()

    def add(mod_tok, sub_tok, ev, name):
        table.setdefault((norm_mod(mod_tok), norm_sub(sub_tok)), {})[ev] = name.strip()

    for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
        s = line.strip()
        if not s or s.startswith(("//", "/*", "*", "#")):
            continue
        m = re.search(r"TRACE_EVENT\s*\(\s*([^,]+?)\s*,\s*([^,]+?)\s*,"
                      r"\s*(0[xX][0-9a-fA-F]+|\d+)\s*,\s*([^)]+?)\s*\)", s)
        if m:
            add(m.group(1), m.group(2), int(m.group(3), 0), m.group(4))
            continue
        m = re.match(r"^([A-Za-z_][\w]*\.[A-Za-z_][\w]*)\s+(0[xX][0-9a-fA-F]+|\d+)\s+(\S+)", s)
        if m:
            add(m.group(1), m.group(1), int(m.group(2), 0), m.group(3))
    return table


def default_trace_table():
    return {(k.split(".", 1)[0].upper(), k.split(".", 1)[1].lower()): dict(v)
            for k, v in DEFAULT_TRACE_EVENTS.items()}


class EventNames:
    """Resolve (mod, sub, ev) -> human name, and the reverse mapping for classification."""

    def __init__(self, tags=None, table=None):
        self.tags = tags or {}
        self.table = table if table else default_trace_table()
        self._by_enum = {}
        for enum, meta in self.tags.items():
            self._by_enum[enum] = meta

    def module_names(self, mod):
        meta = self._by_enum.get(mod)
        return (meta["name"].upper(), meta["arg"]) if meta else ("M%d" % mod, "m%d" % mod)

    def sub_name(self, mod, sub):
        meta = self._by_enum.get(mod)
        if meta and sub in meta["subs"]:
            return meta["subs"][sub]
        return "s%d" % sub

    def resolve(self, mod, sub, ev):
        mod_name, _ = self.module_names(mod)
        sub_name = self.sub_name(mod, sub)
        table = self.table.get((mod_name, sub_name.lower()))
        if table and ev in table:
            return table[ev]
        return "%s.%s:0x%04x" % (mod_name, sub_name, ev)

    def enum_of(self, mod_name):
        for enum, meta in self.tags.items():
            if meta["name"].upper() == mod_name.upper() or meta["arg"].lower() == mod_name.lower():
                return enum
        return FALLBACK_MOD.get(mod_name.upper())

    def sub_of(self, mod_name, sub_name):
        enum = self.enum_of(mod_name)
        meta = self.tags.get(enum) if enum is not None else None
        if meta:
            for bit, name in meta["subs"].items():
                if name.lower() == sub_name.lower():
                    return bit
        return FALLBACK_SUB.get((mod_name.upper(), sub_name.lower()))


# ---------------------------------------------------------------------------
# events
# ---------------------------------------------------------------------------
class Event:
    __slots__ = ("seq", "ticks", "dur_us", "mod", "sub", "ev", "phase", "pid", "tid",
                 "cpu", "flags", "arg0", "ts_us", "name", "frame", "line")

    def __init__(self, seq, ticks, dur_us, mod, sub, ev, phase, pid, tid, cpu, flags,
                 arg0, line=""):
        self.seq = seq
        self.ticks = ticks
        self.dur_us = dur_us
        self.mod = mod
        self.sub = sub
        self.ev = ev
        self.phase = phase
        self.pid = pid
        self.tid = tid
        self.cpu = cpu
        self.flags = flags
        self.arg0 = arg0
        self.ts_us = 0
        self.name = ""
        self.frame = ""
        self.line = line

    def key(self):
        return (self.mod, self.sub, self.ev, self.frame)

    def is_isr(self):
        """kTraceFlagIsr (flags bit 0) or one of the ISR-only event names."""
        return bool(self.flags & 0x0001) or self.name in ISR_MSGS

    def start_us(self):
        """Start of this event's span.

        DebugTrace v2 `TRACE_SPAN_END` emits phase 'X' with ticks = span START and
        durUs = the duration (verified on the v115b dump: Submit starts at
        354959442 and precisely encloses CacheMaint 354959446..354966783).
        The older text dump emitted phase 'E' with ticks = END, so that shape keeps
        the `ts - dur` reading.
        """
        if self.phase == "X" or self.dur_us <= 0:
            return self.ts_us
        return self.ts_us - self.dur_us

    def end_us(self):
        return self.start_us() + self.dur_us


def scale_ticks(events, ticks_hz):
    for ev in events:
        ev.ts_us = (ev.ticks * 1_000_000) // max(1, ticks_hz)


def parse_event_line(line, ticks_hz):
    m = EV_RE.match(line.strip("\r\n"))
    if not m:
        return None
    (seq, ticks, dur, mod, sub, ev, phase, pid, tid, cpu, flags, arg0) = m.groups()
    e = Event(int(seq, 16), int(ticks, 16), int(dur, 16), int(mod, 16), int(sub, 16),
              int(ev, 16), phase.upper(), int(pid, 16), int(tid, 16), int(cpu, 16),
              int(flags, 16), int(arg0, 16), line.rstrip("\r\n"))
    e.ts_us = (e.ticks * 1_000_000) // max(1, ticks_hz)
    return e


class Page:
    """One `trace.dump` answer: v2 header + `E ` lines + `[trace] end` trailer."""

    def __init__(self, index):
        self.index = index
        self.v = None
        self.cap = None
        self.freq = None
        self.first = None
        self.declared_n = None
        self.crc_declared = None
        self.total = None
        self.lost = None
        self.dropped = None
        self.raw_lines = []
        self.events = []
        self.error = ""
        self.crc_ok = False
        self.crc_actual = 0
        self.end_seen = False

    def n(self):
        return self.declared_n if self.declared_n is not None else len(self.events)

    def payload(self):
        return "".join(l + "\n" for l in self.raw_lines).encode("utf-8")


def _kv_ints(text):
    """`k=v` pairs -> {k: int}; non-numeric values are dropped, never raised."""
    out = {}
    for key, value in KV_RE.findall(text):
        try:
            out[key.lower()] = int(value, 0)
        except ValueError:
            continue
    return out


def parse_page(lines, index, ticks_hz=DEFAULT_TICKS_HZ):
    """Parse one dump page and verify its count + CRC16.

    `ticks_hz` only affects the provisional ts_us; produce() rescales every event from
    the raw ticks with the final device `freq`, so a wrong guess here is harmless.
    """
    page = Page(index)
    ev_lines = []
    hdr_seen = False
    for line in lines:
        line = line.rstrip("\r")
        stripped = line.strip()
        if not stripped:
            continue
        m = PAGE_HDR_RE.match(stripped)
        if m and not hdr_seen:
            hdr_seen = True
            kv = _kv_ints(m.group(1))
            page.v = kv.get("v")
            page.cap = kv.get("cap")
            page.freq = kv.get("freq")
            page.first = kv.get("first")
            page.total = kv.get("total")
            page.lost = kv.get("lost")
            page.dropped = kv.get("dropped")
            if "n" in kv:
                page.declared_n = kv["n"]
            if "crc" in kv:  # pre-v2 placement, kept for old raw dumps
                page.crc_declared = kv["crc"]
            continue
        m = END_RE.match(stripped)
        if m:
            page.end_seen = True
            kv = _kv_ints(m.group(1))
            if "n" in kv:
                page.declared_n = kv["n"]
            if "crc" in kv:
                page.crc_declared = kv["crc"]
            continue
        if stripped.startswith("E "):
            ev_lines.append(stripped)
    page.raw_lines = ev_lines
    page.events = [e for e in (parse_event_line(l, ticks_hz) for l in ev_lines) if e]
    page.crc_actual = crc16_ccitt(page.payload())
    problems = []
    if page.declared_n is None:
        problems.append("no-count")
    elif page.declared_n != len(page.events):
        problems.append("count %d!=%d" % (page.declared_n, len(page.events)))
    if page.crc_declared is None:
        problems.append("no-crc")
    elif (page.crc_declared & 0xFFFF) != page.crc_actual:
        problems.append("crc 0x%04x!=0x%04x" % (page.crc_declared & 0xFFFF, page.crc_actual))
    if len(page.events) != len(ev_lines):
        problems.append("unparsed %d" % (len(ev_lines) - len(page.events)))
    page.error = "; ".join(problems)
    page.crc_ok = not problems
    return page


def parse_status(lines):
    """Parse `[trace] v=2 enabled=0 cap=4096 count=2788 total=2788 ... freq=19200000`."""
    for line in lines:
        if "[trace]" not in line:
            continue
        kv = _kv_ints(line)
        if "count" in kv or "total" in kv:
            return kv
    return {}


def start_first(total, count):
    """First sequence number to ask for.

    DebugTrace seq numbers start at 1 and the kernel rejects `first=0`, while the ring
    only keeps the newest `count` of `total` recorded events -- so the oldest still
    readable event is `total - count + 1`.
    """
    if count and count > 0:
        return max(1, (total if total else count) - count + 1)
    return 1


def parse_stats(line):
    """Parse `STATS v=1 up_ms=... k=v ...` -> dict of ints (None for other lines)."""
    m = STATS_RE.search(line)
    if not m:
        return None
    vals = {}
    for tok in m.group(2).split():
        if "=" not in tok:
            continue
        k, v = tok.split("=", 1)
        try:
            vals[k] = int(v, 10)
        except ValueError:
            try:
                vals[k] = int(v, 16)
            except ValueError:
                continue
    if "up_ms" not in vals:
        return None
    vals["_v"] = int(m.group(1))
    return vals


# ---------------------------------------------------------------------------
# serial
# ---------------------------------------------------------------------------
class SerialPort:
    """Zero-dependency POSIX/macOS serial line pump (same shape as dagu-monitor.py)."""

    def __init__(self, port, baud=115200):
        self.port = port
        self._fd = os.open(port, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
        attrs = termios.tcgetattr(self._fd)
        self._orig = list(attrs)
        attrs[0] = 0
        attrs[1] = 0
        attrs[2] = (attrs[2] & ~(termios.CSIZE | termios.PARENB | termios.CSTOPB)) \
            | termios.CS8 | termios.CREAD | termios.CLOCAL
        attrs[3] = 0
        baud_const = getattr(termios, "B%d" % baud, termios.B115200)
        attrs[4] = baud_const
        attrs[5] = baud_const
        attrs[6][termios.VMIN] = 0
        attrs[6][termios.VTIME] = 0
        termios.tcsetattr(self._fd, termios.TCSANOW, attrs)
        termios.tcflush(self._fd, termios.TCIOFLUSH)
        time.sleep(0.08)

    def send(self, cmd):
        try:
            os.write(self._fd, (cmd + "\r\n").encode("ascii", "ignore"))
        except OSError:
            pass

    def poll(self, quiet=0.30, timeout=4.0, on_line=None, keep_going=None):
        """Collect lines until `quiet` seconds of silence (or hard `timeout`)."""
        buf = bytearray()
        out = []
        t0 = time.time()
        last = t0
        while True:
            try:
                rlist, _, _ = select.select([self._fd], [], [], 0.05)
            except (OSError, ValueError):
                break
            got = False
            if rlist:
                try:
                    chunk = os.read(self._fd, 8192)
                except (BlockingIOError, OSError):
                    chunk = b""
                if chunk:
                    got = True
                    last = time.time()
                    buf.extend(chunk)
                    while True:
                        nl = buf.find(b"\n")
                        if nl < 0:
                            break
                        line = bytes(buf[:nl]).rstrip(b"\r").decode("utf-8", "replace")
                        del buf[: nl + 1]
                        out.append(line)
                        if on_line:
                            on_line(line)
            now = time.time()
            if not got and (now - last) >= quiet:
                break
            if (now - t0) >= timeout:
                break
            if keep_going and not keep_going():
                break
        return out

    def command(self, cmd, quiet=0.30, timeout=4.0, on_line=None):
        self.poll(quiet=0.05, timeout=0.30)  # drop stale bytes
        self.send(cmd)
        return self.poll(quiet=quiet, timeout=timeout, on_line=on_line)

    def close(self):
        if self._fd is None:
            return
        try:
            termios.tcsetattr(self._fd, termios.TCSANOW, self._orig)
        except (OSError, termios.error):
            pass
        try:
            os.close(self._fd)
        except OSError:
            pass
        self._fd = None


# ---------------------------------------------------------------------------
# capture
# ---------------------------------------------------------------------------
def capture(args, out_dir, ser=None):
    """Run the v2 collection sequence; returns (pages, stats, meta).

    `ser` is injectable so --self-test can drive the whole live path with a fake
    console (checking command ORDER) without touching /dev/cu.usbmodem*.
    """
    port = None
    if ser is None:
        port = args.port or find_port()
        if not port:
            sys.exit("[trace] no /dev/cu.usbmodem* found; pass --port or use --replay")
        print("[trace] port %s @ %d baud" % (port, args.baud))
        ser = SerialPort(port, args.baud)

    stats_lines, status_lines, pages = [], [], []
    retries = crc_failures = collected = 0
    status = {}
    stats_streaming = False
    t_start = time.time()
    try:
        ser.command("log.off", quiet=0.15, timeout=1.0)

        if args.dump_only:
            # The ring holds evidence we did not record: never clear it, never arm it.
            print("[trace] dump-only: reading the ring already on the device")
            ser.command("stats.off", quiet=0.15, timeout=1.0)
            ser.command("trace.off", quiet=0.15, timeout=1.5)
        else:
            if args.stats:
                ser.send("stats.on %d" % args.stats)
                stats_streaming = True
            ser.command("trace.clear", quiet=0.10, timeout=1.0)
            ser.command("trace.on", quiet=0.10, timeout=1.0)
            print("[trace] armed, recording %ds ..." % args.duration)

            def on_stat(line):
                if parse_stats(line):
                    stats_lines.append(line.strip())

            deadline = time.time() + max(0.0, args.duration)
            while time.time() < deadline:
                left = deadline - time.time()
                sys.stdout.write("\r[trace] %5.1fs / %ds  stats=%d   " %
                                 (max(0.0, args.duration - left), args.duration,
                                  len(stats_lines)))
                sys.stdout.flush()
                ser.poll(quiet=0.10, timeout=min(0.25, max(0.05, left)), on_line=on_stat)
                time.sleep(0.02)
            sys.stdout.write("\n")

            # STATS has to be silenced BEFORE status/dump: a line still streaming into
            # the reply ring interleaves with the page and either splits an `E ` row or
            # moves the CRC.
            ser.command("stats.off", quiet=0.15, timeout=1.0)
            stats_streaming = False
            ser.command("trace.off", quiet=0.15, timeout=1.5)

        status_lines = ser.command("trace.status", quiet=0.20, timeout=2.0)
        status = parse_status(status_lines)
        if status:
            print("[trace] status: count=%s total=%s cap=%s freq=%s lost=%s dropped=%s"
                  % (status.get("count"), status.get("total"), status.get("cap"),
                     status.get("freq"), status.get("lost"), status.get("dropped")))
        pages, retries, crc_failures, collected = dump_pages(ser, args, status,
                                                             stats_lines)
        if not args.dump_only:
            ser.command("trace.clear", quiet=0.10, timeout=1.0)
    finally:
        # Always hand the console back: log.on even on error, and never leave STATS on.
        try:
            if stats_streaming:
                ser.command("stats.off", quiet=0.10, timeout=1.0)
            ser.command("log.on", quiet=0.15, timeout=1.0)
        except Exception:  # recovery path: a dead port must not mask the real error
            pass
        ser.close()

    freq = status.get("freq") or next((pg.freq for pg in pages if pg.freq), None)
    meta = {
        "mode": "dump-only" if args.dump_only else "live",
        "port": port or "fake",
        "baud": args.baud,
        "tag": args.tag,
        "duration_s": args.duration,
        "stats_interval_ms": args.stats,
        "ticks_hz": freq or args.ticks_hz,
        "ticks_hz_source": "device" if freq else "flag",
        "started_at": time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime(t_start)),
        "elapsed_s": round(time.time() - t_start, 3),
        "pages": len(pages),
        "collected": collected,
        "page_retries": retries,
        "crc_failures": crc_failures,
        "status": status_lines,
        "status_kv": status,
    }
    return pages, stats_lines, meta


def dump_pages(ser, args, status, stats_lines):
    """Page through `trace.dump <first> <N>` with the v2 1-based cursor."""
    total = status.get("total")
    count = status.get("count")
    avail = count if count is not None else total
    first = start_first(total, count)
    pages, retries, crc_failures, collected = [], 0, 0, 0

    def on_line(line):
        if parse_stats(line):
            stats_lines.append(line.strip())

    for idx in range(MAX_PAGES):
        page = fetch_page(ser, idx, first, args.page, on_line)
        if page is None:
            break
        attempt = 0
        while not page.crc_ok and attempt < 3:
            attempt += 1
            retries += 1
            print("[trace] page first=%d bad (%s) retry %d/3" % (first, page.error, attempt))
            time.sleep(0.10)
            again = fetch_page(ser, idx, first, args.page, on_line)
            if again is None:
                break
            page = again
        if not page.crc_ok:
            crc_failures += 1
            print("[trace] WARN page first=%d kept with damage: %s" % (first, page.error))
        pages.append(page)
        n = page.n()
        collected += n
        if n <= 0:
            break
        if page.first is not None and page.first != first:
            print("[trace] WARN asked first=%d, page says first=%d" % (first, page.first))
        first += n
        if total is not None and first > total:
            break
        if avail is not None and collected >= avail:
            break
        if n < args.page:
            break
    return pages, retries, crc_failures, collected


def fetch_page(ser, idx, first=1, page_size=PAGE_MAX, on_line=None):
    """Ask for one page; tolerate `[trace] busy` with a short wait, retry a few times."""
    first = max(1, first)  # the kernel rejects first=0 with a usage error
    for _ in range(20):
        lines = ser.command("trace.dump %d %d" % (first, page_size),
                            quiet=0.28, timeout=6.0, on_line=on_line)
        if any("busy" in l.lower() for l in lines):
            time.sleep(0.12)
            continue
        if not any(PAGE_HDR_RE.match(l) or END_RE.match(l) or l.lstrip().startswith("E ")
                   for l in lines):
            return None
        return parse_page(lines, idx, DEFAULT_TICKS_HZ)
    return None


def replay_dir(raw_dir):
    """Offline rerun: read raw/page-*.txt back through the same validator."""
    raw_dir = Path(raw_dir)
    files = sorted(raw_dir.glob("page-*.txt")) or sorted(raw_dir.glob("*.txt"))
    if not files:
        sys.exit("[trace] replay: no page-*.txt in %s" % raw_dir)
    pages = []
    for idx, path in enumerate(files):
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        pages.append(parse_page(lines, idx, DEFAULT_TICKS_HZ))
    meta_path = raw_dir.parent / "meta.json"
    stats_lines = []
    if meta_path.is_file():
        try:
            meta = json.loads(meta_path.read_text(encoding="utf-8"))
        except (ValueError, OSError):
            meta = {}
        stats_lines = meta.get("stats_lines", [])
    meta = dict(meta) if isinstance(meta, dict) else {}
    meta.setdefault("mode", "replay")
    meta["source_dir"] = str(raw_dir)
    return pages, stats_lines, meta


def save_raw(out_dir, pages, meta, stats_lines):
    raw = out_dir / "raw"
    raw.mkdir(parents=True, exist_ok=True)
    for page in pages:
        first = page.first if page.first is not None else 1
        text = ["[trace] page v=%s cap=%s freq=%s first=%d n=%d total=%s lost=%s dropped=%s" %
                (page.v if page.v is not None else 2,
                 page.cap if page.cap is not None else 0,
                 page.freq if page.freq is not None else 0,
                 first, len(page.events),
                 page.total if page.total is not None else len(page.events),
                 page.lost if page.lost is not None else 0,
                 page.dropped if page.dropped is not None else 0)]
        text.extend(page.raw_lines)
        text.append("[trace] end n=%d crc=0x%04x" %
                    (len(page.events), page.crc_actual))
        (raw / ("page-%03d.txt" % page.index)).write_text("\n".join(text) + "\n",
                                                          encoding="utf-8")
    meta = dict(meta)
    meta["stats_lines"] = stats_lines
    (out_dir / "meta.json").write_text(json.dumps(meta, indent=2, ensure_ascii=False) + "\n",
                                      encoding="utf-8")


# ---------------------------------------------------------------------------
# Perfetto / Chrome Trace Format
# ---------------------------------------------------------------------------
ISR_MSGS = ("FenceRetire", "HwError", "HangDetect")
FLOW_MSGS = ("Submit", "SubmitIbs", "FenceWait", "WaitFence")
SUBMIT_MSGS = ("Submit", "SubmitIbs")


def _track(ev):
    """(pid, tid, process name, thread name) for one event.

    * ISR entries (flags bit 0 / ISR-only names) are synthesised onto pid 0,
      tid 0x100+cpu -- they have no thread of their own.
    * The kernel side never fills pid, so a non-ISR event with pid 0 must NOT land in
      the ISR process; it gets a dedicated `dagu-kernel` process (pid 1). Otherwise
      every GPU/Display thread would be mixed into dagu-kernel-ISR.
    """
    if ev.is_isr():
        return 0, 0x100 + ev.cpu, "dagu-kernel-ISR", "cpu%d.irq" % ev.cpu
    if ev.pid == 0:
        return 1, ev.tid, "dagu-kernel", "tid-0x%x" % ev.tid
    return ev.pid, ev.tid, "pid-0x%x" % ev.pid, "tid-0x%x" % ev.tid


def build_perfetto(events, stats):
    trace = []
    procs = {}
    threads = {}
    for ev in events:
        pid, tid, pname, tname = _track(ev)
        procs.setdefault(pid, pname)
        threads.setdefault((pid, tid), tname)

    for pid, name in procs.items():
        trace.append({"name": "process_name", "ph": "M", "pid": pid, "tid": 0,
                      "args": {"name": name}})
    for (pid, tid), name in threads.items():
        trace.append({"name": "thread_name", "ph": "M", "pid": pid, "tid": tid,
                      "args": {"name": name}})

    for ev in events:
        pid, tid, _, _ = _track(ev)
        args = {
            "seq": ev.seq,
            "mod": ev.mod,
            "sub": ev.sub,
            "ev": "0x%04x" % ev.ev,
            "cpu": ev.cpu,
            "flags": "0x%04x" % ev.flags,
            "arg0": "0x%x" % ev.arg0,
            "dur_us": ev.dur_us,
        }
        if ev.dur_us > 0:
            # Any event carrying a duration is a horizontal slice. For v2 ('X') the
            # ticks field IS the start; start_us() only subtracts for the legacy 'E'.
            trace.append({"name": ev.name, "cat": "trace", "ph": "X",
                          "ts": ev.start_us(), "dur": ev.dur_us,
                          "pid": pid, "tid": tid, "args": args})
        else:
            # Mark-only (v2 'i', or 'X' with dur 0): a zero-width instant, never a
            # 0 µs sliver that Perfetto would draw as an unreadable hairline.
            trace.append({"name": ev.name, "cat": "trace", "ph": "i", "s": "t",
                          "ts": ev.ts_us, "pid": pid, "tid": tid, "args": args})

    # Flow arrows: Submit / SubmitIbs / FenceWait share arg0 = fence_seq.
    groups = {}
    for idx, ev in enumerate(events):
        if ev.name in FLOW_MSGS and ev.arg0:
            # The arrow leaves when the submit COMPLETES and lands when the wait
            # begins, i.e. Submit -> [end] ~~~> FenceWait/FenceRetire -> [start].
            ts = ev.end_us() if ev.name in SUBMIT_MSGS else ev.start_us()
            groups.setdefault(ev.arg0, []).append((ts, idx, ev))
    for fence, items in groups.items():
        items.sort()
        for pos, (ts, idx, ev) in enumerate(items):
            pid, tid, _, _ = _track(ev)
            ph = "s" if pos == 0 else ("f" if pos == len(items) - 1 else "t")
            trace.append({"name": "fence-0x%x" % fence, "cat": "fence", "ph": ph,
                          "id": fence & 0xFFFFFFF, "ts": ts, "pid": pid, "tid": tid,
                          "args": {"fence": "0x%x" % fence, "stage": ev.name}})

    # STATS counters on the same axis: ts = up_ms * 1000 (zero calibration needed,
    # cntvct_el0 and up_ms are both boot-based).
    series = {}
    for line in stats:
        vals = parse_stats(line)
        if not vals:
            continue
        up = vals["up_ms"]
        for key, value in vals.items():
            if key in ("up_ms", "_v"):
                continue
            series.setdefault(key, []).append((up * 1000, value))
    for key, points in series.items():
        points.sort()
        for ts, value in points:
            trace.append({"name": "STATS.%s" % key, "cat": "stats", "ph": "C",
                          "ts": ts, "pid": 0, "tid": 0,
                          "args": {key: value, "up_ms": ts // 1000}})
    trace = [{k: v for k, v in e.items() if v is not None} for e in trace]
    return {"traceEvents": trace, "displayTimeUnit": "ms", "metadata": {
        "tool": "dagu-trace.py", "version": TOOL_VERSION,
        "events": len(events), "counters": sum(len(p) for p in series.values())}}


# ---------------------------------------------------------------------------
# FlameGraph: stack rebuild -> folded -> svg
# ---------------------------------------------------------------------------
class Span:
    __slots__ = ("start", "end", "name", "pid", "tid", "child", "parent")

    def __init__(self, start, end, name, pid, tid):
        self.start = start
        self.end = max(end, start)
        self.name = name
        self.pid = pid
        self.tid = tid
        self.child = 0
        self.parent = None

    def dur(self):
        return self.end - self.start

    def self_us(self):
        return max(0, self.dur() - self.child)


def collect_spans(events):
    """Rebuild per-(pid,tid) nesting from the dump.

    Three shapes are understood:
      * v2 timed span -- phase 'X' with durUs; ticks IS the start, so the span is
        [ts, ts + dur]. (Treating ticks as the end silently shifted every parent by
        its own duration and broke the nesting.)
      * legacy B/E pair -- 'B' opens, 'E' closes (ticks = end), no duration needed.
      * instant -- 'i', or 'X' with dur 0: no time, kept only for trace.json/db.
    """
    per_thread = {}
    for ev in events:
        pid, tid, _, _ = _track(ev)
        per_thread.setdefault((pid, tid), []).append(ev)

    spans = []
    for (pid, tid), evs in per_thread.items():
        evs.sort(key=lambda e: (e.start_us(), e.seq))
        open_stack = []
        for ev in evs:
            if ev.phase == "B":
                open_stack.append([ev, ev.ts_us, ev.key()])
                continue
            if ev.phase == "E":
                match = None
                for i in range(len(open_stack) - 1, -1, -1):
                    if open_stack[i][2] == ev.key():
                        match = i
                        break
                if match is None and open_stack:
                    match = len(open_stack) - 1
                if match is not None:
                    start = open_stack[match][1]
                    del open_stack[match:]
                else:
                    start = ev.ts_us - ev.dur_us
                end = ev.ts_us
                if ev.dur_us and (end - start) <= 0:
                    start = end - ev.dur_us
                if ev.dur_us and (end - start) > ev.dur_us + 1:
                    end = start + ev.dur_us
                spans.append(Span(start, end, ev.frame, pid, tid))
                continue
            if ev.dur_us > 0:
                spans.append(Span(ev.start_us(), ev.end_us(), ev.frame, pid, tid))
            # instant (dur 0) contributes no time; it lives in trace.db / perfetto only
        for entry in open_stack:  # unterminated begin: close at its own start
            spans.append(Span(entry[1], entry[1], entry[0].frame, pid, tid))
    return spans


def fold_spans(spans):
    """Compute self time per stack path -> {path tuple: self_us}."""
    spans = sorted(spans, key=lambda s: (s.pid, s.tid, s.start, -s.end))
    by_thread = {}
    for s in spans:
        by_thread.setdefault((s.pid, s.tid), []).append(s)

    folded = {}
    for (pid, tid), items in by_thread.items():
        stack = []
        for span in items:
            while stack and stack[-1].end <= span.start:
                stack.pop()
            if stack and span.end <= stack[-1].end:
                span.parent = stack[-1]
                stack[-1].child += span.dur()
            stack.append(span)
        for span in items:
            if span.self_us() <= 0:
                continue
            path = []
            node = span
            depth = 0
            while node is not None and depth < 64:
                path.append(node.name)
                node = node.parent
                depth += 1
            path.reverse()
            key = ("pid%x" % pid, "tid%x" % tid) + tuple(path)
            folded[key] = folded.get(key, 0) + span.self_us()

    # Roots with no children still need their own frame accounted for.
    for (pid, tid), items in by_thread.items():
        for span in items:
            if span.parent is None and span.self_us() <= 0 and span.dur() > 0:
                key = ("pid%x" % pid, "tid%x" % tid, span.name)
                folded.setdefault(key, 0)
    return folded


def write_folded(folded, path):
    lines = []
    for key, value in sorted(folded.items(), key=lambda kv: (-kv[1], kv[0])):
        if value <= 0:
            continue
        lines.append("%s %d" % (";".join(key), int(value)))
    Path(path).write_text("\n".join(lines) + ("\n" if lines else ""), encoding="utf-8")
    return len(lines)


COLORS = ["#d6a05a", "#c96f5e", "#8fae6b", "#6b9fb8", "#a485b7", "#c9a94f",
          "#79b8a1", "#b87f9e", "#9aa4b5", "#c08552"]


def render_svg(folded, out_path, title="dagu trace flame graph", width=1280, row_h=16):
    """Render a standard flame graph straight from folded stacks (no external tool)."""
    tree = {"name": "", "value": 0, "children": {}}
    total = 0
    for key, value in folded.items():
        if value <= 0:
            continue
        total += value
        node = tree
        for frame in key:
            node["value"] += value
            node = node["children"].setdefault(frame, {"name": frame, "value": 0,
                                                       "children": {}})
        node["value"] += value
    if total <= 0:
        Path(out_path).write_text(
            '<svg xmlns="http://www.w3.org/2000/svg" width="320" height="48">'
            '<text x="8" y="28" font-family="monospace" font-size="12">'
            'no timed spans</text></svg>\n', encoding="utf-8")
        return 0

    max_depth = [0]

    def depth_of(node, depth):
        max_depth[0] = max(max_depth[0], depth)
        for child in node["children"].values():
            depth_of(child, depth + 1)

    depth_of(tree, 0)
    height = (max_depth[0] + 1) * row_h + 44
    scale = (width - 16) / float(total)
    parts = ['<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" '
             'viewBox="0 0 %d %d" font-family="monospace" font-size="11">'
             % (width, height, width, height),
             '<rect width="100%" height="100%" fill="#1b1b1f"/>',
             '<text x="8" y="18" fill="#e6e6e6" font-size="13">%s (%d us, %d stacks)'
             '</text>' % (title, total, len(folded))]
    boxes = [0]

    def walk(node, x, depth):
        for child in sorted(node["children"].values(), key=lambda n: -n["value"]):
            w = child["value"] * scale
            y = 26 + depth * row_h
            # crc32, not hash(): colors must not change between runs (diffable SVGs).
            color = COLORS[zlib.crc32(child["name"].encode("utf-8")) % len(COLORS)]
            parts.append('<rect x="%.1f" y="%d" width="%.2f" height="%d" fill="%s" '
                         'stroke="#1b1b1f" stroke-width="1"><title>%s: %d us</title></rect>'
                         % (x, y, max(0.4, w - 0.6), row_h - 1, color,
                            child["name"].replace("&", "&amp;").replace("<", "&lt;"),
                            child["value"]))
            if w > 42:
                label = child["name"]
                max_chars = int(w / 6.2)
                if len(label) > max_chars:
                    label = label[:max(1, max_chars - 1)] + "."
                parts.append('<text x="%.1f" y="%d" fill="#17171a">%s</text>'
                             % (x + 2, y + row_h - 4,
                                label.replace("&", "&amp;").replace("<", "&lt;")))
            boxes[0] += 1
            walk(child, x, depth + 1)
            x += w

    walk(tree, 8, 0)
    parts.append("</svg>")
    Path(out_path).write_text("\n".join(parts) + "\n", encoding="utf-8")
    return boxes[0]


def read_folded(path):
    folded = {}
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line:
            continue
        head, _, tail = line.rpartition(" ")
        try:
            value = int(tail)
        except ValueError:
            continue
        folded[tuple(head.split(";"))] = folded.get(tuple(head.split(";")), 0) + value
    return folded


# ---------------------------------------------------------------------------
# SQLite per-frame database
# ---------------------------------------------------------------------------
FRAME_SQL = """
CREATE TABLE events (
    seq INTEGER, ts_us INTEGER, ticks INTEGER, dur_us INTEGER,
    mod INTEGER, sub INTEGER, ev INTEGER, phase TEXT,
    pid INTEGER, tid INTEGER, cpu INTEGER, flags INTEGER, arg0 INTEGER, name TEXT
);
CREATE TABLE counters (
    sample INTEGER, up_ms INTEGER, ts_us INTEGER, name TEXT, value INTEGER
);
CREATE TABLE frames (
    idx INTEGER PRIMARY KEY, t_start_us INTEGER, t_end_us INTEGER,
    frame_ms REAL, submit_cnt INTEGER, submit_us INTEGER, bo_map_us INTEGER,
    cache_us INTEGER, smmu_tlbi_us INTEGER, vm_drain_us INTEGER, wptr_us INTEGER,
    wait_fence_us INTEGER, irq_cnt INTEGER, boundary TEXT
);
CREATE INDEX events_ts ON events(ts_us);
CREATE INDEX events_name ON events(name);
CREATE INDEX counters_name ON counters(name, up_ms);
"""

class Classifier:
    """Numeric classifier built from the tag list, with the v10 baseline as fallback."""

    def __init__(self, names):
        def mod(name):
            value = names.enum_of(name)
            return FALLBACK_MOD.get(name.upper()) if value is None else value

        def sub(m, s):
            value = names.sub_of(m, s)
            return FALLBACK_SUB.get((m.upper(), s.lower())) if value is None else value

        self.gpu_client = mod("GPU")
        self.client = sub("GPU", "client")
        self.bo = sub("GPU", "bo")
        self.smmu = sub("GPU", "smmu")
        self.cp = sub("GPU", "cp")
        self.irq = sub("GPU", "irq")
        self.disp = mod("DISPLAY")
        self.disp_swap = sub("DISPLAY", "swap")
        self.disp_paint = sub("DISPLAY", "paint")

    def buckets(self, ev):
        out = set()
        if ev.phase == "B":
            return out  # open half of a span: the E half already carries dur_us
        if ev.name == "Submit" and ev.mod == self.gpu_client and ev.sub == self.client:
            out.add("submit")
        if ev.name in ("BoMap", "BoImport") and ev.sub == self.client:
            out.add("bo_map")
        if ev.name == "MapBatch" and ev.sub == self.bo:
            out.add("bo_map")
        # v118 split the one CacheMaint span into three: 0x11 stays the full-flush
        # fallback, 0x17/0x18 are the Submit-side and retire-side targeted flushes. All
        # three are the same cost line, so they share the `cache` bucket; 0x16
        # CacheMaintSkip is an instant `i` marker (BOs skipped), NOT a duration -- keep
        # it out or the bucket double-counts a saving as work.
        if ev.name in ("CacheMaint", "CacheMaintPub", "CacheMaintAcq") and ev.sub == self.bo:
            out.add("cache")
        if ev.name == "TLBI" and ev.sub == self.smmu:
            out.add("tlbi")
        if ev.name == "VmDrain" and ev.sub == self.cp:
            out.add("vm_drain")
        if ev.name == "WptrFenced" and ev.sub == self.cp:
            out.add("wptr")
        if ev.name in ("WaitFence", "FenceWait"):
            out.add("wait_fence")
        if ev.mod == self.gpu_client and ev.sub == self.irq:
            out.add("irq")
        if ev.mod == self.disp and (ev.sub == self.disp_paint and ev.name == "Retire"
                                    or ev.sub == self.disp_swap and ev.name == "Swap"):
            out.add("boundary")
        return out


def build_frames(events, clf):
    """Slice the timeline at consecutive Retire/Swap boundaries.

    A frame starts at the boundary event's span START (`start_us()`); on the real v2
    dump Retire/Swap are instants (dur 0), so this is exactly their timestamp, while a
    dur-carrying boundary still reports the moment its work began.
    """
    marks = [(ev.start_us(), ev.name)
             for ev in sorted(events, key=lambda e: (e.start_us(), e.seq))
             if "boundary" in clf.buckets(ev)]
    frames = []
    for i in range(len(marks) - 1):
        start, start_name = marks[i]
        end = marks[i + 1][0]
        row = {"idx": i, "t_start_us": start, "t_end_us": end,
               "frame_ms": round((end - start) / 1000.0, 3),
               "submit_cnt": 0, "submit_us": 0, "bo_map_us": 0, "cache_us": 0,
               "smmu_tlbi_us": 0, "vm_drain_us": 0, "wptr_us": 0, "wait_fence_us": 0,
               "irq_cnt": 0, "boundary": start_name}
        for ev in events:
            if ev.start_us() < start or ev.start_us() >= end:
                continue
            buckets = clf.buckets(ev)
            if "submit" in buckets:
                row["submit_cnt"] += 1
                row["submit_us"] += ev.dur_us
            if "bo_map" in buckets:
                row["bo_map_us"] += ev.dur_us
            if "cache" in buckets:
                row["cache_us"] += ev.dur_us
            if "tlbi" in buckets:
                row["smmu_tlbi_us"] += ev.dur_us
            if "vm_drain" in buckets:
                row["vm_drain_us"] += ev.dur_us
            if "wptr" in buckets:
                row["wptr_us"] += ev.dur_us
            if "wait_fence" in buckets:
                row["wait_fence_us"] += ev.dur_us
            if "irq" in buckets:
                row["irq_cnt"] += 1
        frames.append(row)
    return frames


FRAME_COLUMNS = ("idx", "t_start_us", "t_end_us", "frame_ms", "submit_cnt", "submit_us",
                 "bo_map_us", "cache_us", "smmu_tlbi_us", "vm_drain_us", "wptr_us",
                 "wait_fence_us", "irq_cnt", "boundary")


def write_db(path, events, stats, frames):
    if Path(path).exists():
        Path(path).unlink()
    conn = sqlite3.connect(str(path))
    try:
        conn.executescript(FRAME_SQL)
        conn.executemany(
            "INSERT INTO events VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            [(ev.seq, ev.ts_us, ev.ticks, ev.dur_us, ev.mod, ev.sub, ev.ev, ev.phase,
              ev.pid, ev.tid, ev.cpu, ev.flags, ev.arg0, ev.name) for ev in events])
        rows = []
        for sample, line in enumerate(stats):
            vals = parse_stats(line)
            if not vals:
                continue
            for key, value in vals.items():
                if key in ("up_ms", "_v"):
                    continue
                rows.append((sample, vals["up_ms"], vals["up_ms"] * 1000, key, value))
        conn.executemany("INSERT INTO counters VALUES (?,?,?,?,?)", rows)
        conn.executemany(
            "INSERT INTO frames (%s) VALUES (%s)" % (",".join(FRAME_COLUMNS),
                                                     ",".join("?" * len(FRAME_COLUMNS))),
            [tuple(row[c] for c in FRAME_COLUMNS) for row in frames])
        conn.commit()
        return len(rows)
    finally:
        conn.close()


def sql_summary(db_path, top_frames=10, top_hot=15):
    conn = sqlite3.connect(str(db_path))
    conn.row_factory = sqlite3.Row
    try:
        total = conn.execute("SELECT COUNT(*) FROM events").fetchone()[0]
        nframes = conn.execute("SELECT COUNT(*) FROM frames").fetchone()[0]
        ncounters = conn.execute("SELECT COUNT(*) FROM counters").fetchone()[0]
        print("\n=== trace.db: %d events / %d frames / %d counter samples ===" %
              (total, nframes, ncounters))
        if nframes:
            avg = conn.execute("SELECT AVG(frame_ms) FROM frames").fetchone()[0] or 0.0
            worst = conn.execute("SELECT MAX(frame_ms) FROM frames").fetchone()[0] or 0.0
            print("frame_ms avg=%.3f max=%.3f" % (avg, worst))
            print("\n-- Top %d slowest frames --" % top_frames)
            print("%4s %10s %7s %5s %8s %8s %8s %8s %8s %8s %8s %5s" %
                  ("idx", "t_start", "ms", "sub", "sub_us", "bomap", "cache", "tlbi",
                   "drain", "wptr", "wait", "irq"))
            for row in conn.execute(
                    "SELECT * FROM frames ORDER BY frame_ms DESC LIMIT ?", (top_frames,)):
                print("%4d %10d %7.2f %5d %8d %8d %8d %8d %8d %8d %8d %5d" % (
                    row["idx"], row["t_start_us"], row["frame_ms"], row["submit_cnt"],
                    row["submit_us"], row["bo_map_us"], row["cache_us"],
                    row["smmu_tlbi_us"], row["vm_drain_us"], row["wptr_us"],
                    row["wait_fence_us"], row["irq_cnt"]))
        print("\n-- Top %d hot functions (sum dur_us) --" % top_hot)
        print("%12s %6s %10s  %s" % ("total_us", "count", "avg_us", "function"))
        for row in conn.execute(
                "SELECT name, SUM(dur_us) AS total, COUNT(*) AS n, MAX(dur_us) AS mx "
                "FROM events WHERE dur_us > 0 GROUP BY name "
                "ORDER BY total DESC LIMIT ?", (top_hot,)):
            print("%12d %6d %10d  %s" % (row["total"], row["n"], row["total"] // row["n"],
                                         row["name"]))
    finally:
        conn.close()


# ---------------------------------------------------------------------------
# pipeline
# ---------------------------------------------------------------------------
def produce(pages, stats_lines, meta, out_dir, ticks_hz, tag):
    """Validate pages -> all four artifacts. Returns a dict of results/counters."""
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    tags_path = repo_root() / "package/core/Common/debug/DebugTags.def"
    events_def = repo_root() / "package/core/Common/debug/TraceEvents.def"
    tags = parse_debug_tags(tags_path) if tags_path.is_file() else {}
    table = load_trace_events(events_def, tags)
    if not table:
        table = default_trace_table()
    names = EventNames(tags, table)
    clf = Classifier(names)

    bad_pages = [p for p in pages if not p.crc_ok]
    events = []
    for page in pages:
        events.extend(page.events)
    events.sort(key=lambda e: (e.ts_us, e.seq))
    scale_ticks(events, ticks_hz)
    for ev in events:
        ev.name = names.resolve(ev.mod, ev.sub, ev.ev)
        mod_name, _ = names.module_names(ev.mod)
        # Flame-graph frames stay qualified: MapBatch/Unmap exist in both bo and smmu.
        ev.frame = "%s.%s:%s" % (mod_name, names.sub_name(ev.mod, ev.sub), ev.name)

    save_raw(out_dir, pages, meta, stats_lines)

    perfetto = build_perfetto(events, stats_lines)
    (out_dir / "trace.json").write_text(
        json.dumps(perfetto, ensure_ascii=False, separators=(",", ":")) + "\n",
        encoding="utf-8")

    spans = collect_spans(events)
    folded = fold_spans(spans)
    nfolded = write_folded(folded, out_dir / "trace.folded")
    boxes = render_svg(folded, out_dir / "trace.svg", "%s %s" % (tag, meta.get("started_at", "")))

    frames = build_frames(events, clf)
    counters = write_db(out_dir / "trace.db", events, stats_lines, frames)

    result = {
        "out": str(out_dir),
        "pages": len(pages),
        "bad_pages": len(bad_pages),
        "events": len(events),
        "spans": len(spans),
        "folded": nfolded,
        "svg_boxes": boxes,
        "frames": len(frames),
        "counters": counters,
        "perfetto_events": len(perfetto["traceEvents"]),
    }
    print("[trace] %s" % json.dumps(result, ensure_ascii=False))
    for page in bad_pages:
        print("[trace] WARN page %d damaged: %s" % (page.index, page.error))
    return result


# ---------------------------------------------------------------------------
# self test
# ---------------------------------------------------------------------------
def _ev(seq, ticks, dur, mod, sub, ev, phase, pid, tid, cpu, flags, arg0):
    return "E %08x %012x %05x %02x %02x %04x %s %08x %08x %02x %04x %016x" % (
        seq, ticks, dur, mod, sub, ev, phase, pid, tid, cpu, flags, arg0)


HZ_V115B = 19_200_000  # the freq= the v115b device reports (cntfrq_el0)


def _ev(seq, ticks, dur, mod, sub, ev, phase, pid, tid, cpu, flags, arg0):
    return "E %08x %012x %05x %02x %02x %04x %s %08x %08x %02x %04x %016x" % (
        seq, ticks, dur, mod, sub, ev, phase, pid, tid, cpu, flags, arg0)


def _synth_pages(hz=HZ_V115B, interleave=True):
    """Build the v2 page shape the device really prints, 3 pages / 11 events.

    Page layout: `[trace] page v=2 cap=.. freq=.. first=.. n=.. total=..` header, the
    `E ` lines, then the `[trace] end n=.. crc=0x....` trailer that carries the CRC.
    `interleave=True` drops a live STATS pair between the E lines of page 1 to prove a
    still-streaming console line cannot break the parse or the CRC.
    """
    def tk(us):
        return us * hz // 1_000_000

    GPU, DISPLAY = 2, 4
    CLIENT, BO, CP, IRQ, SMMU = 11, 10, 7, 17, 9
    SWAP, PAINT = 1, 4
    # v2 shape: phase X carries START ticks + durUs; phase i is a mark with dur 0.
    # Nesting: RingEnqueue(600) > Submit(100) > CacheMaint(40) -> self 500 / 60 / 40.
    ev = [
        _ev(0x00000001, tk(1_000_000), 8000, DISPLAY, SWAP, 0x01, "X", 0x0, 0x10, 3, 0x8000, 0x22),
        _ev(0x00000002, tk(1_001_000), 600, GPU, CP, 0x32, "X", 0x0, 0x10, 3, 0x8000, 0x11),
        _ev(0x00000003, tk(1_001_100), 100, GPU, CLIENT, 0x05, "X", 0x0, 0x10, 3, 0x8000, 0x11),
        _ev(0x00000004, tk(1_001_150), 40, GPU, BO, 0x11, "X", 0x0, 0x10, 3, 0x8000, 0x11),
        _ev(0x00000005, tk(1_002_500), 0, GPU, IRQ, 0x40, "i", 0x0, 0x0, 3, 0x8001, 0x11),
        _ev(0x00000006, tk(1_002_600), 0, GPU, CLIENT, 0x06, "i", 0x0, 0x10, 3, 0x8000, 0x11),
        _ev(0x00000007, tk(1_005_000), 300, GPU, CP, 0x31, "X", 0x0, 0x10, 3, 0x8000, 0x24),
        _ev(0x00000008, tk(1_005_400), 0, GPU, CP, 0x33, "i", 0x0, 0x10, 3, 0x8000, 0x24),
        _ev(0x00000009, tk(1_016_000), 2000, DISPLAY, PAINT, 0x30, "X", 0x0, 0x10, 3, 0x8000, 0x23),
        _ev(0x0000000a, tk(1_020_000), 120, GPU, SMMU, 0x22, "X", 0x0, 0x10, 3, 0x8000, 0x11),
        _ev(0x0000000b, tk(1_032_000), 3000, DISPLAY, PAINT, 0x30, "X", 0x0, 0x10, 3, 0x8000, 0x25),
    ]
    stats = [
        "STATS v=1 up_ms=1000 cpu0=1800 cpu1=2200 cpu2=1500 gpu_mhz=490 disp_fps=60",
        "STATS v=1 up_ms=1016 cpu0=1800 cpu1=2200 cpu2=1500 gpu_mhz=490 disp_fps=61",
    ]
    noise = ["[usb] STATS: up=1001.0s cpu=1800/2200/1500MHz gpu=on(490MHz,f=12)",
             stats[0]]
    chunks = [ev[0:4], ev[4:8], ev[8:11]]
    pages = []
    for idx, chunk in enumerate(chunks):
        crc = crc16_ccitt("".join(l + "\n" for l in chunk).encode())
        first = sum(len(c) for c in chunks[:idx]) + 1  # 1-based, like the device
        lines = ["[trace] page v=2 cap=4096 freq=%d first=%d n=%d total=%d "
                 "lost=0 dropped=0" % (hz, first, len(chunk), len(ev))]
        for pos, line in enumerate(chunk):
            lines.append(line)
            if interleave and idx == 1 and pos == 1:
                lines.extend(noise)
        lines.append("[trace] end n=%d crc=0x%04x" % (len(chunk), crc))
        pages.append(lines)
    return pages, stats


def _page(first, ev_lines, total, hz=HZ_V115B):
    """One synthetic v2 page in the exact device shape (header / E lines / end trailer)."""
    crc = crc16_ccitt("".join(l + "\n" for l in ev_lines).encode())
    return (["[trace] page v=2 cap=4096 freq=%d first=%d n=%d total=%d lost=0 dropped=0"
             % (hz, first, len(ev_lines), total)] + list(ev_lines) +
            ["[trace] end n=%d crc=0x%04x" % (len(ev_lines), crc)])


def _status_lines(total=11, count=11, cap=4096, hz=HZ_V115B):
    return ["[trace] v=2 enabled=0 cap=%d count=%d total=%d lost=0 dropped=0 freq=%d"
            % (cap, count, total, hz)]


class FakeSerial:
    """Records the console command sequence and replays canned v2 pages.

    Lets --self-test exercise the whole live path (order of log.off / stats.off /
    trace.status / paged trace.dump / log.on) without opening /dev/cu.usbmodem*.
    """

    def __init__(self, status_lines, pages_by_first):
        self.commands = []
        self.status_lines = status_lines
        self.pages = pages_by_first
        self.closed = False

    def send(self, cmd):
        self.commands.append(cmd)

    def command(self, cmd, quiet=0.0, timeout=0.0, on_line=None):
        self.commands.append(cmd)
        if cmd.startswith("trace.status"):
            return list(self.status_lines)
        if cmd.startswith("trace.dump"):
            lines = list(self.pages.get(int(cmd.split()[1]), []))  # <first> <count>
            if on_line:
                for line in lines:
                    on_line(line)
            return lines
        return []

    def poll(self, quiet=0.0, timeout=0.0, on_line=None):
        return []

    def close(self):
        self.closed = True

    def index(self, prefix):
        for i, cmd in enumerate(self.commands):
            if cmd.startswith(prefix):
                return i
        return -1

    def rindex(self, prefix):
        for i in range(len(self.commands) - 1, -1, -1):
            if self.commands[i].startswith(prefix):
                return i
        return -1


def _fake_args(page=4, dump_only=False, duration=0.0, stats=200):
    return build_parser().parse_args([
        "--page", str(page), "--duration", str(duration), "--stats", str(stats),
    ] + (["--dump-only"] if dump_only else []))


def self_test():
    failures = []

    def check(name, cond, detail=""):
        if cond:
            print("[self-test] PASS %s" % name)
        else:
            print("[self-test] FAIL %s %s" % (name, detail))
            failures.append(name)

    # 1. CRC16-CCITT known vector + damage detection.
    check("crc16 vector 123456789 == 0x29b1", crc16_ccitt(b"123456789") == 0x29B1,
          hex(crc16_ccitt(b"123456789")))
    check("crc16 empty == init", crc16_ccitt(b"") == CRC_INIT)

    # 2. Real v115b page shape: 1-based first, CRC on the `[trace] end` trailer.
    raw_pages, stats = _synth_pages()
    check("synthetic page count == 3", len(raw_pages) == 3)
    pages = [parse_page(lines, i, HZ_V115B) for i, lines in enumerate(raw_pages)]
    check("all pages crc/count ok", all(p.crc_ok for p in pages),
          "; ".join(p.error for p in pages))
    check("first page starts at seq 1 (kernel rejects 0)", pages[0].first == 1,
          "first=%s" % pages[0].first)
    check("page cursor is 1,5,9", [p.first for p in pages] == [1, 5, 9],
          str([p.first for p in pages]))
    check("freq read from the page header", all(p.freq == HZ_V115B for p in pages),
          str([p.freq for p in pages]))
    check("total read from the page header", all(p.total == 11 for p in pages))
    check("CRC comes from the [trace] end trailer", all(p.end_seen for p in pages))
    check("page event total == 11", sum(len(p.events) for p in pages) == 11)
    check("interleaved STATS lines do not enter the page or the CRC",
          len(pages[1].events) == 4 and pages[1].crc_ok,
          "events=%d err=%s" % (len(pages[1].events), pages[1].error))
    check("v2 version/cap parsed", pages[0].v == 2 and pages[0].cap == 4096,
          "%s/%s" % (pages[0].v, pages[0].cap))

    # 2b. v2 phase 'X': ticks is the span START and durUs the length -- measured on
    #     the v115b dump (Submit 354959442/7355 encloses CacheMaint 354959446..).
    def _xev(seq, us, dur, mod, sub, ev, name, frame, pid=1, tid=0x10, cpu=3,
             flags=0x8000):
        e = Event(seq, us, dur, mod, sub, ev, "X", pid, tid, cpu, flags, 0)
        e.ts_us = us
        e.name, e.frame = name, frame
        return e

    xevs = [
        _xev(1, 100, 50, 2, 11, 0x05, "Submit", "GPU.client:Submit"),
        _xev(2, 105, 40, 2, 10, 0x11, "CacheMaint", "GPU.bo:CacheMaint"),
    ]
    xdoc = build_perfetto(xevs, [])
    slices = {e["name"]: e for e in xdoc["traceEvents"] if e.get("ph") == "X"}
    check("v2 X: timed event renders as ph=X ts=100 dur=50 (not an instant)",
          slices.get("Submit", {}).get("ts") == 100 and
          slices["Submit"].get("dur") == 50, str(slices.get("Submit")))
    check("v2 X: nested CacheMaint ts=105 dur=40",
          slices.get("CacheMaint", {}).get("ts") == 105 and
          slices["CacheMaint"].get("dur") == 40, str(slices.get("CacheMaint")))
    check("v2 X: no timed event degrades to an instant",
          not any(e.get("ph") == "i" for e in xdoc["traceEvents"]
                  if e.get("cat") == "trace"))
    envelopes = [(sp.start, sp.end) for sp in collect_spans(xevs)]
    check("v2 X: span envelope is [start, start+dur]",
          envelopes == [(100, 150), (105, 145)], str(envelopes))
    xfold = fold_spans(collect_spans(xevs))
    check("v2 X: Submit self = 10 us (child subtracted once, no double count)",
          xfold.get(("pid1", "tid10", "GPU.client:Submit")) == 10, str(xfold))
    check("v2 X: CacheMaint self = 40 us",
          xfold.get(("pid1", "tid10", "GPU.client:Submit", "GPU.bo:CacheMaint")) == 40,
          str(xfold))
    zero = _xev(3, 300, 0, 2, 7, 0x31, "VmDrain", "GPU.cp:VmDrain")
    zdoc = build_perfetto([zero], [])
    check("v2 X with dur 0 renders as an instant, not a hairline slice",
          any(e.get("ph") == "i" and e.get("name") == "VmDrain"
              for e in zdoc["traceEvents"]))

    # 3. The trailer is authoritative: no trailer -> no CRC; tampered trailer -> mismatch.
    stripped = [l for l in raw_pages[0] if not l.startswith("[trace] end")]
    no_end = parse_page(stripped, 0, HZ_V115B)
    check("missing [trace] end is reported", not no_end.crc_ok and "no-crc" in no_end.error,
          no_end.error)
    tampered = list(raw_pages[0])
    tampered[-1] = tampered[-1][:-1] + ("2" if tampered[-1][-1] != "2" else "3")
    check("tampered trailer CRC is rejected",
          not parse_page(tampered, 0, HZ_V115B).crc_ok)
    damaged = list(raw_pages[0])
    damaged[1] = damaged[1][:-1] + ("2" if damaged[1][-1] != "2" else "3")
    check("crc rejects damaged E line", not parse_page(damaged, 0, HZ_V115B).crc_ok,
          parse_page(damaged, 0, HZ_V115B).error)

    # 4. 1-based cursor arithmetic (ring keeps the newest `count`).
    check("start_first(2788,2788) == 1 (nothing overwritten)",
          start_first(2788, 2788) == 1)
    check("start_first(100,64) == 37 (ring wrapped)", start_first(100, 64) == 37,
          str(start_first(100, 64)))
    check("start_first(5,0) == 1 (empty ring)", start_first(5, 0) == 1)
    check("trace.status parsed", parse_status(_status_lines()).get("total") == 11 and
          parse_status(_status_lines()).get("freq") == HZ_V115B,
          str(parse_status(_status_lines())))

    # 5. --dump-only flag parses (and the parser documents it).
    check("--dump-only parses", build_parser().parse_args(["--dump-only"]).dump_only is True)
    check("--dump-only defaults off", build_parser().parse_args([]).dump_only is False)
    check("--dump-only + --replay is accepted",
          build_parser().parse_args(["--dump-only", "--replay", "x"]).replay == "x")

    # 6. Live sequence with a fake console: dump-only must never clear or re-arm.
    tmp = Path(tempfile.mkdtemp(prefix="dagu-trace-selftest-"))
    try:
        canned = {1: raw_pages[0], 5: raw_pages[1], 9: raw_pages[2]}

        fake = FakeSerial(_status_lines(), canned)
        do_pages, do_stats, do_meta = capture(_fake_args(dump_only=True), tmp, ser=fake)
        cmds = fake.commands
        check("dump-only: 3 pages / 11 events",
              len(do_pages) == 3 and sum(p.n() for p in do_pages) == 11,
              "%d pages, %d events" % (len(do_pages), sum(p.n() for p in do_pages)))
        check("dump-only: never clears the ring",
              not any(c.startswith("trace.clear") for c in cmds), str(cmds))
        check("dump-only: never re-arms trace.on",
              not any(c.startswith("trace.on") for c in cmds), str(cmds))
        check("dump-only: log.off first / log.on last",
              cmds[0].startswith("log.off") and cmds[-1].startswith("log.on"),
              "%s ... %s" % (cmds[0], cmds[-1]))
        check("dump-only: stats.off before trace.off before trace.status",
              -1 < fake.index("stats.off") < fake.index("trace.off") <
              fake.index("trace.status"), str(cmds))
        check("dump-only: first dump is 1-based (never trace.dump 0)",
              "trace.dump 1 4" in cmds and not any(c == "trace.dump 0 4" for c in cmds),
              str([c for c in cmds if c.startswith("trace.dump")]))
        check("dump-only: cursor advances 1 -> 5 -> 9",
              [c for c in cmds if c.startswith("trace.dump")] ==
              ["trace.dump 1 4", "trace.dump 5 4", "trace.dump 9 4"],
              str([c for c in cmds if c.startswith("trace.dump")]))
        check("dump-only: freq taken from the device",
              do_meta["ticks_hz"] == HZ_V115B and do_meta["ticks_hz_source"] == "device",
              str(do_meta.get("ticks_hz")))
        check("dump-only: interleaved STATS harvested, not fatal",
              len(do_stats) >= 1, "%d stats" % len(do_stats))
        check("dump-only: meta mode", do_meta["mode"] == "dump-only")

        fake2 = FakeSerial(_status_lines(), canned)
        rec_pages, rec_stats, rec_meta = capture(_fake_args(dump_only=False, duration=0),
                                                tmp, ser=fake2)
        rcmds = fake2.commands
        check("record: stats.on / trace.clear / trace.on sent",
              any(c.startswith("stats.on") for c in rcmds) and
              any(c.startswith("trace.clear") for c in rcmds) and
              any(c.startswith("trace.on") for c in rcmds), str(rcmds))
        check("record: stats.off strictly before trace.status",
              -1 < fake2.index("stats.off") < fake2.index("trace.status"), str(rcmds))
        check("record: stats.off emitted exactly once (no duplicate in cleanup)",
              [c for c in rcmds if c.startswith("stats.off")].__len__() == 1,
              str([c for c in rcmds if c.startswith("stats.off")]))
        check("record: clears the ring after the dump (not in dump-only)",
              0 < fake2.rindex("trace.clear") < len(rcmds) - 1 and
              fake2.rindex("trace.clear") > fake2.index("trace.status"), str(rcmds))
        check("record: restores log.on", rcmds[-1].startswith("log.on"), rcmds[-1])
        check("record: same 11 events as dump-only",
              sum(p.n() for p in rec_pages) == 11)

        # Wrapped ring: total=100 count=6 -> oldest readable seq is 95, two pages.
        ev_lines = raw_pages[0][1:5] + raw_pages[1][1:4]
        wrapped = FakeSerial(_status_lines(total=100, count=6),
                             {95: _page(95, ev_lines[0:4], 100),
                              99: _page(99, ev_lines[4:6], 100)})
        wrap_pages, _, wrap_meta = capture(_fake_args(dump_only=True), tmp, ser=wrapped)
        dumps = [c for c in wrapped.commands if c.startswith("trace.dump")]
        check("wrapped ring starts at total-count+1 (95)",
              dumps and dumps[0] == "trace.dump 95 4", str(dumps))
        check("wrapped ring stops once count is reached", len(wrap_pages) <= 2,
              str(len(wrap_pages)))

        # 7. Full pipeline into the temp dir (real format, few artefacts reusing pages).
        meta = {"mode": "self-test", "tag": "selftest", "ticks_hz": HZ_V115B,
                "started_at": "2026-12-12T08:00:00", "pages": len(pages)}
        result = produce(pages, stats, meta, tmp, HZ_V115B, "selftest")
        check("artifacts written",
              all((tmp / n).is_file() for n in
                  ("trace.json", "trace.folded", "trace.svg", "trace.db", "meta.json")))

        # 8. Perfetto JSON shape.
        doc = json.loads((tmp / "trace.json").read_text(encoding="utf-8"))
        evs = doc["traceEvents"]
        kinds = {}
        for e in evs:
            kinds[e["ph"]] = kinds.get(e["ph"], 0) + 1
        check("perfetto complete events (X)", kinds.get("X", 0) >= 7, str(kinds))
        check("perfetto instant events (i)", kinds.get("i", 0) >= 2, str(kinds))
        check("perfetto counter track (C)", kinds.get("C", 0) >= 4, str(kinds))
        check("perfetto flow events (s/f)", kinds.get("s", 0) >= 1 and kinds.get("f", 0) >= 1,
              str(kinds))
        isr = [e for e in evs if e.get("pid") == 0 and e.get("tid") == 0x103]
        check("ISR synthesised onto pid=0 tid=0x100+cpu", bool(isr))
        check("non-ISR pid=0 events get their own dagu-kernel process",
              any(e.get("name") == "process_name" and e.get("pid") == 1 and
                  e["args"]["name"] == "dagu-kernel" for e in evs), "pid 1 missing")
        check("ISR-only process stays clean (all pid 0 rows are ISR names)",
              all(e.get("name") in ISR_MSGS for e in evs
                  if e.get("ph") == "X" and e.get("pid") == 0) and
              all(e.get("name") in ISR_MSGS for e in evs
                  if e.get("ph") == "i" and e.get("pid") == 0),
              "a non-ISR event leaked into pid 0")
        counters = [e for e in evs if e["ph"] == "C"]
        check("counter ts == up_ms*1000",
              all(e["ts"] % 1000 == 0 and e["ts"] >= 1_000_000 for e in counters))
        check("UI-readable JSON round trip", isinstance(doc.get("displayTimeUnit"), str))

        # 9. Folded stacks + SVG.
        folded = read_folded(tmp / "trace.folded")
        flat = [";".join(k) for k in folded]
        check("folded has Display Retire", any("Retire" in s for s in flat), str(flat[:3]))
        check("folded has GPU spans", any("GPU.cp:RingEnqueue" in s for s in flat))
        check("folded self totals > 0", sum(folded.values()) > 0, str(sum(folded.values())))
        ring = [v for k, v in folded.items() if any("RingEnqueue" in f for f in k)]
        check("nested span self time < total (child subtracted)",
              0 < min(ring) and max(v for v in ring) + 100 == 600, str(ring))
        svg = (tmp / "trace.svg").read_text(encoding="utf-8")
        check("svg is valid envelope", svg.startswith("<svg") and svg.rstrip().endswith("</svg>"))
        check("svg has boxes", svg.count("<rect") >= 4, str(svg.count("<rect")))

        # 10. SQLite frames query (16.6 ms frame cadence from the 19.2 MHz ticks).
        conn = sqlite3.connect(str(tmp / "trace.db"))
        try:
            nframes = conn.execute("SELECT COUNT(*) FROM frames").fetchone()[0]
            nev = conn.execute("SELECT COUNT(*) FROM events").fetchone()[0]
            ncnt = conn.execute("SELECT COUNT(*) FROM counters").fetchone()[0]
            check("frames sliced by Retire/Swap boundaries", nframes == 2, str(nframes))
            check("events table complete", nev == 11, str(nev))
            check("counters table populated", ncnt >= 8, str(ncnt))
            row = conn.execute(
                "SELECT frame_ms, submit_cnt, submit_us, vm_drain_us, irq_cnt "
                "FROM frames ORDER BY idx LIMIT 1").fetchone()
            check("frame 0 aggregates submit/vm_drain/irq",
                  row is not None and row[1] == 1 and row[3] == 300 and row[4] == 1, str(row))
            row = conn.execute("SELECT frame_ms FROM frames ORDER BY frame_ms DESC "
                               "LIMIT 1").fetchone()
            check("max frame_ms plausible", row is not None and 10.0 <= row[0] <= 20.0, str(row))
            hot = conn.execute("SELECT name, SUM(dur_us) total FROM events WHERE dur_us>0 "
                               "GROUP BY name ORDER BY total DESC LIMIT 1").fetchone()
            check("hot query returns Swap (8 ms)", hot is not None and "Swap" in hot[0], str(hot))
        finally:
            conn.close()
        check("sql summary renders", result["frames"] == 2 and result["folded"] >= 1,
              json.dumps(result))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    if failures:
        print("[self-test] %d FAILED: %s" % (len(failures), ", ".join(failures)))
        return 1
    print("[self-test] all checks PASSED")
    return 0


def build_parser():
    ap = argparse.ArgumentParser(
        description="DebugTrace v2 host forensics: perfetto + flamegraph + per-frame SQLite",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="examples:\n"
               "  dagu-trace.py --duration 20\n"
               "  dagu-trace.py --dump-only            # read the frozen ring as-is\n"
               "  dagu-trace.py --replay gen/trace/dagu-143012/raw\n"
               "  dagu-trace.py --self-test\n")
    ap.add_argument("--port", help="serial device (default: auto-detect /dev/cu.usbmodem*)")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("--duration", type=float, default=10.0, help="record seconds (default 10)")
    ap.add_argument("--stats", type=int, default=200,
                    help="STATS interval ms for the counter track (0 disables, default 200)")
    ap.add_argument("--page", type=int, default=PAGE_MAX, help="events per dump page (default 160)")
    ap.add_argument("--ticks-hz", type=int, default=DEFAULT_TICKS_HZ,
                    help="cntfrq_el0 fallback when the device does not report freq "
                         "(dagu reports 19200000)")
    ap.add_argument("--tag", default="dagu", help="artifact dir tag (default dagu)")
    ap.add_argument("--out", help="output dir (default gen/trace/<tag>-HHMMSS)")
    ap.add_argument("--replay", metavar="RAW_DIR", help="replay an existing raw/ directory")
    ap.add_argument("--dump-only", action="store_true",
                    help="read the ring already on the device: no trace.clear / trace.on / "
                         "wait; log.off -> stats.off -> trace.off -> trace.status -> paged "
                         "trace.dump -> log.on")
    ap.add_argument("--sql-summary", action="store_true",
                    help="print Top-10 slowest frames + Top-15 hot functions")
    ap.add_argument("--self-test", action="store_true", help="run built-in self test")
    return ap


def main(argv=None):
    args = build_parser().parse_args(argv)

    if args.self_test:
        return self_test()

    if args.out:
        out_dir = Path(args.out)
    else:
        stamp = time.strftime("%H%M%S")
        out_dir = repo_root() / "gen" / "trace" / ("%s-%s" % (args.tag, stamp))

    if args.replay:
        pages, stats, meta = replay_dir(args.replay)
        print("[trace] replay %s: %d pages" % (args.replay, len(pages)))
    else:
        pages, stats, meta = capture(args, out_dir)

    # The device's cntfrq_el0 (19200000 on dagu) wins over the flag: it is the clock the
    # ticks were actually taken with, so a mismatch would rescale the whole timeline.
    ticks_hz = int(meta.get("ticks_hz") or args.ticks_hz)
    if meta.get("ticks_hz_source") == "device":
        print("[trace] ticks: %d Hz (from device freq)" % ticks_hz)

    result = produce(pages, stats, meta, out_dir, ticks_hz, args.tag)
    if args.sql_summary:
        sql_summary(out_dir / "trace.db")
    print("\n[trace] artifacts in %s" % out_dir)
    print("  trace.json  -> https://ui.perfetto.dev")
    print("  trace.svg   -> flame graph")
    print("  trace.db    -> sqlite3 %s (tables: events, counters, frames)" % (out_dir / "trace.db"))
    failed = result["bad_pages"] and result["events"] == 0
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
