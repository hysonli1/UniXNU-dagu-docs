#!/usr/bin/env python3
"""Single-entry diagnostics for the dagu USB CDC-ACM debug console, with PC symbolication.

Zero third-party dependencies (Python standard library only). One binary replaces the
"remember four hex masks / paste addresses into a disassembler" loop:

    status                     one-shot board state
    stats                      one-shot STATS line (the monitor ABI line)
    watch [--interval 1.0]     stream STATS live (like dagu-monitor.py, but minimal)
    fps [--interval 1.0] [--count 0] [--csv PATH]
                               two consecutive `STATS v=1` lines -> real panel FPS,
                               submit rate and GPU busy% (units verified, see below)
    replay [--out FILE]        dump the console's buffered log ring, optionally to a file
    loglevel <mod> <v|d|i|w|e> <sub1,sub2|all|0>
                               build the sub-module bitmask from DebugTags.def -- no more
                               hand-computed hex; --dry-run prints, does not send
    thr <pid> [--sym]          usb.thr <pid>, then symbolize every PC/LR
    sym <addr...>              offline batch symbolication (kernel + user addresses)

`fps` is delta-only arithmetic on the pinned monitor line:
`fps = d(disp_ret)/d(up_s)`, `sub/s = d(gpu_fence)/d(up_s)`,
`gpu_busy% = d(gpu_busy)/(d(up_s) * 19.2e6) * 100` -- `gpu_busy` counts GPU busy
cycles on the 19.2 MHz XO clock, it is not a percentage (see the section comment).

Symbolication deliberately shells out to the tools already on this host instead of
re-implementing Mach-O parsing:

    kernel (>= 0xfffffff000000000)   xcrun llvm-nm -n --defined-only <kernel.macho>
                                     cached in /tmp/dagu-ksym-<mtime>.json, then a
                                     Python bisect gives `symbol+0xoff` in microseconds
    user                             /usr/local/bin/ipsw dyld a2s <dsc> <addr>, which
                                     yields `dylib!symbol+off`; without a local
                                     dyld_shared_cache it degrades to a hint instead of
                                     guessing

Kernel discovery order: --kernel, $DAGU_KERNEL, UniXNU-dagu/build/*/kernel.macho,
out/ipsw/*/kernelcache*. dyld_shared_cache discovery: --dsc, $DAGU_DSC, then the usual
gen/ipsw, out/ipsw and ~/Desktop/data/ipsw spots.

Usage:
    python3 _work/tools/forensics/dagu-cdc.py status
    python3 _work/tools/forensics/dagu-cdc.py loglevel gpu i client,bo --dry-run
    python3 _work/tools/forensics/dagu-cdc.py loglevel display d all
    python3 _work/tools/forensics/dagu-cdc.py thr 72 --sym
    python3 _work/tools/forensics/dagu-cdc.py sym 0xfffffff007004000 0x100004a20
    python3 _work/tools/forensics/dagu-cdc.py fps --interval 0.5 --count 3
    python3 _work/tools/forensics/dagu-cdc.py --self-test
"""

import argparse
import bisect
import json
import os
import re
import select
import subprocess
import sys
import tempfile
import termios
import time
from pathlib import Path

IPSW = "/usr/local/bin/ipsw"
NM = ["xcrun", "llvm-nm"]
KERNEL_BASE = 0xFFFF_FFF0_0000_0000  # everything at/above this is a kernel (VA) address
LEVELS = {"v": 0, "d": 1, "i": 2, "w": 3, "e": 4}

TAG_RE = re.compile(
    r'MODULE_TAG\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*,\s*"([^"]*)"\s*,\s*"([^"]*)"\s*\)'
)
SUB_RE = re.compile(
    r'MODULE_SUB\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*,\s*"([^"]*)"\s*,\s*(\d+)\s*\)'
)
THR_RE = re.compile(
    r"\[usb\]\s+THR:\s+tid=(0x[0-9a-fA-F]+)\s+pc=(0x[0-9a-fA-F]+)\s+lr=(0x[0-9a-fA-F]+)"
    r"\s+sp=(0x[0-9a-fA-F]+)\s+cpsr=(0x[0-9a-fA-F]+)"
)


# ---------------------------------------------------------------------------
# DebugTags.def
# ---------------------------------------------------------------------------
class Tags:
    """The module/sub-module truth source, indexed every way the CLI needs it."""

    def __init__(self, path=None):
        self.path = path
        self.modules = []  # ordered, index == enum value
        self.by_enum = {}
        self.by_name = {}
        if path and Path(path).is_file():
            self._parse(Path(path))

    def _parse(self, path):
        cur = None
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            m = TAG_RE.search(line)
            if m:
                cur = {"enum": len(self.modules), "sym": m.group(1),
                       "name": m.group(2), "arg": m.group(3),
                       "subs": {}, "subs_sym": {}}
                self.modules.append(cur)
                self.by_enum[cur["enum"]] = cur
                self.by_name[cur["name"].upper()] = cur
                self.by_name.setdefault(cur["arg"].lower(), cur)
                continue
            m = SUB_RE.search(line)
            if m and cur is not None:
                bit = int(m.group(3))
                cur["subs"][bit] = m.group(2)
                cur["subs_sym"][m.group(1)] = m.group(2)

    def module(self, token):
        t = token.strip()
        return self.by_name.get(t.upper()) or self.by_name.get(t.lower())

    def mask(self, module, subs):
        """Sub-module names (or `all`/`0`) -> 64-bit mask; raises KeyError on a typo."""
        if subs in ("all", "*"):
            return (1 << 64) - 1
        if subs in ("0", "none", "-"):
            return 0
        mod = self.module(module)
        if mod is None:
            raise KeyError("unknown module %r" % module)
        by_name = {name.lower(): bit for bit, name in mod["subs"].items()}
        mask = 0
        for token in re.split(r"[,\s]+", subs.strip()):
            if not token:
                continue
            if token in ("all", "*"):
                return (1 << 64) - 1
            if token in ("0", "none"):
                continue
            if token.lower() not in by_name:
                raise KeyError("%s has no sub-module %r (have: %s)" %
                               (mod["name"], token,
                                ",".join(sorted(by_name)) or "-"))
            mask |= 1 << by_name[token.lower()]
        return mask


def repo_root():
    return Path(__file__).resolve().parents[3]


def default_tags():
    return Tags(repo_root() / "package/core/Common/debug/DebugTags.def")


def loglevel_command(tags, module, level, subs):
    """Return the console command line for `log.level`, mask computed from names."""
    mod = tags.module(module)
    if mod is None:
        raise KeyError("unknown module %r (have: %s)" %
                       (module, ",".join(m["arg"] for m in tags.modules)))
    if level.lower() not in LEVELS:
        raise KeyError("level must be one of v|d|i|w|e, got %r" % level)
    mask = tags.mask(module, subs)
    mask_tok = "all" if mask == (1 << 64) - 1 else "0x%x" % mask
    return "log.level %s %s %s" % (mod["arg"], level.lower(), mask_tok)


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

    def poll(self, quiet=0.30, timeout=5.0, on_line=None):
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
        return out

    def command(self, cmd, quiet=0.30, timeout=6.0):
        self.poll(quiet=0.05, timeout=0.25)  # drop stale bytes
        self.send(cmd)
        return self.poll(quiet=quiet, timeout=timeout)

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


def find_port():
    import glob

    candidates = sorted(glob.glob("/dev/cu.usbmodem*"))
    if not candidates:
        return None
    for path in candidates:
        if "DAGU" in path.upper():
            return path
    return candidates[0]


def open_port(args):
    port = args.port or find_port()
    if not port:
        sys.exit("[cdc] no /dev/cu.usbmodem* found; pass --port")
    return SerialPort(port, args.baud)


# ---------------------------------------------------------------------------
# fps: `STATS v=1` -> real panel FPS / submit rate
# ---------------------------------------------------------------------------
# Field provenance and UNITS, verified against the producers (do not re-guess):
#   up_ms      mach_absolute_time -> ms, monotonic (HWMonitor ABI, package/Common/hwmonitor).
#   disp_ret   display retirement count (UINT64, monotonic). One bump == one frame the
#              display really retired to the panel. NOT disp_cp/disp_tx (CPU copies -- 0
#              on the zero-copy scanout path) and NOT disp_vs (delivered vsync events).
#   gpu_fence  GPU fence counter, UINT32 (HWMonitor ABI). A650Publish reports `retired`
#              (CP really finished), never `issued`; 32-bit, so it wraps after ~4.29 G
#              submissions -- a wrap is a skipped sample, not a 4 GHz submit rate.
#   gpu_busy   A6XX_GMU_CX_GMU_POWER_COUNTER_XOCLK_0 (A650Publish.cpp): a cumulative
#              *tick* counter of GPU busy cycles on the 19.2 MHz XO clock
#              (19200000 Hz, 1 tick = 52.0833 ns). It is NOT a
#              percentage, NOT nanoseconds and NOT GPU core cycles, so
#              `d(gpu_busy) / (d(up_s) * 19.2e6)` is the only correct conversion -- the
#              same arithmetic package/Common/hwmonitor/hud/DaguHud.cpp uses for its busy bar.
#   disp_hz    nominal vsync rate (120 on dagu); gpu_mhz is the requested OPP.
#   mem_free   a FREE PAGE COUNT, not bytes: multiply by mem_pg (page size on the same
#              line, 4096 on dagu) before scaling to MiB.
XO_HZ = 19_200_000
STATS_RE = re.compile(r"\bSTATS v=(\d+)\b(.*)")
FPS_KEYS = ("up_ms", "gpu_mhz", "gpu_busy", "gpu_fence", "disp_ret", "disp_hz", "mem_free")
CSV_COLUMNS = ("ts", "up_s", "dup_s", "fps", "sub_per_s", "gpu_mhz", "disp_hz",
               "gpu_busy_pct", "gpu_busy_mhz", "mem_free_mib")
FPS_LEGEND = ("[cdc] fps = d(disp_ret)/d(up_s) | sub/s = d(gpu_fence)/d(up_s) | "
              "gpu_busy = d(ticks)/(d(up_s)*19.2e6) from GMU XOCLK_0 @19.2 MHz "
              "(1 tick = 52.083 ns)")


class SamplesReached(Exception):
    """`--count N` met: unwind out of the serial pump instead of polling forever."""


def parse_stats(line):
    """`STATS v=1 up_ms=... k=v ...` -> {field: int} (plus `_v`); None otherwise.

    Only v=1 is accepted: every field below is verified against its producer, so on any
    other version these deltas would be a guess. HWMonitor's `hw_mon_format_kv()` moved
    the live line to v=3 node-path KV (`sys.uptime_ms=... gpu.freq_mhz=...`), which
    `fps` does not decode yet -- see the note above. The `[usb] STATS: ...` human
    summary never matches; it has no `v=`.
    """
    m = STATS_RE.search(line)
    if not m or int(m.group(1)) != 1:
        return None
    vals = {"_v": 1}
    for tok in m.group(2).split():
        if "=" not in tok:
            continue
        key, value = tok.split("=", 1)
        try:
            vals[key] = int(value, 10)
        except ValueError:
            continue
    if any(key not in vals for key in FPS_KEYS):
        return None
    return vals


def fps_sample(prev, cur):
    """Two consecutive STATS dicts -> (sample, None), or (None, reason) to skip.

    A sample is dropped, never guessed, when the clock did not advance or a counter went
    backwards: a reboot, a 32-bit `gpu_fence` wrap and a re-read of the same line all
    look like that, and pretending otherwise prints a fake 0 fps or a 4 GHz submit rate.
    """
    dup_ms = cur["up_ms"] - prev["up_ms"]
    if dup_ms <= 0:
        return None, "up_ms did not advance (%d -> %d)" % (prev["up_ms"], cur["up_ms"])
    dup_s = dup_ms / 1000.0
    for key in ("disp_ret", "gpu_fence", "gpu_busy"):
        if cur[key] < prev[key]:
            return None, "%s went backwards (%d -> %d: counter wrap or reboot)" % (
                key, prev[key], cur[key])
    d_ret = cur["disp_ret"] - prev["disp_ret"]
    d_sub = cur["gpu_fence"] - prev["gpu_fence"]
    d_busy = cur["gpu_busy"] - prev["gpu_busy"]
    page = cur.get("mem_pg") or 4096
    return {
        "up_s": cur["up_ms"] / 1000.0,
        "dup_s": dup_s,
        "frames": d_ret,
        "subs": d_sub,
        "fps": d_ret / dup_s,
        "sub_per_s": d_sub / dup_s,
        "gpu_mhz": cur["gpu_mhz"],
        "disp_hz": cur["disp_hz"],
        "busy_pct": 100.0 * d_busy / (dup_s * XO_HZ),
        "busy_mhz": d_busy / dup_s / 1e6,
        "busy_ticks_per_s": d_busy / dup_s,
        "mem_free_mib": cur["mem_free"] * page / float(1 << 20),
    }, None


def format_fps_row(index, sample, wall=None):
    """One self-describing line: every derived value carries its unit."""
    return ("[%3d] %s up=%9.3fs  fps=%7.2f  sub/s=%7.2f  gpu=%4dMHz  disp=%4dHz  "
            "gpu_busy=%6.2f%% (%.2fMHz of 19.2MHz XO)  mem_free=%5.0fMiB"
            % (index, wall or time.strftime("%H:%M:%S"), sample["up_s"], sample["fps"],
               sample["sub_per_s"], sample["gpu_mhz"], sample["disp_hz"],
               sample["busy_pct"], sample["busy_mhz"], sample["mem_free_mib"]))


def format_fps_summary(samples, skipped=0):
    """The exit line, one fixed shape: samples/avg_fps/min_fps/max_fps/avg_sub."""
    if not samples:
        return ("[cdc] summary: samples=0  avg_fps=--  min_fps=--  max_fps=--  "
                "avg_sub=--/s  (skipped=%d)" % skipped)
    fps = [s["fps"] for s in samples]
    sub = [s["sub_per_s"] for s in samples]
    return ("[cdc] summary: samples=%d  avg_fps=%.2f  min_fps=%.2f  max_fps=%.2f  "
            "avg_sub=%.2f/s  (skipped=%d)"
            % (len(samples), sum(fps) / len(fps), min(fps), max(fps),
               sum(sub) / len(sub), skipped))


def fps_csv_row(sample, stamp=None):
    """One CSV row in `CSV_COLUMNS` order (no quoting needed: no field has a comma)."""
    return ",".join([
        stamp or time.strftime("%Y-%m-%d %H:%M:%S"),
        "%.3f" % sample["up_s"],
        "%.3f" % sample["dup_s"],
        "%.2f" % sample["fps"],
        "%.2f" % sample["sub_per_s"],
        str(sample["gpu_mhz"]),
        str(sample["disp_hz"]),
        "%.2f" % sample["busy_pct"],
        "%.2f" % sample["busy_mhz"],
        "%.0f" % sample["mem_free_mib"],
    ])


# ---------------------------------------------------------------------------
# symbolication
# ---------------------------------------------------------------------------
def classify(addr):
    """kernel / user / null -- the only two address spaces dagu ever prints."""
    if addr >= KERNEL_BASE:
        return "kernel"
    if addr >= 0x1_0000_0000:
        return "user"  # arm64 user VAs in the dyld shared-cache range
    if addr == 0:
        return "null"
    return "user"


def find_kernel(explicit=None):
    if explicit:
        p = Path(explicit).expanduser()
        return p if p.is_file() else None
    env = os.environ.get("DAGU_KERNEL")
    if env and Path(env).is_file():
        return Path(env)
    root = repo_root()
    for pat in ("build/*/kernel.macho", "out/ipsw/*/kernelcache.decompressed",
                "out/ipsw/*/kernelcache*", "gen/*/kernel.macho"):
        found = sorted(root.glob(pat))
        if found:
            return found[0]
    return None


def find_dsc(explicit=None):
    if explicit:
        p = Path(explicit).expanduser()
        return p if p.exists() else None
    env = os.environ.get("DAGU_DSC")
    if env and Path(env).exists():
        return Path(env)
    spots = [repo_root() / "gen/ipsw", repo_root() / "out/ipsw",
             Path.home() / "Desktop/data/ipsw", Path.home() / "Desktop/data/tools"]
    for spot in spots:
        if not spot.is_dir():
            continue
        for pat in ("*/dyld_shared_cache*", "*/*/dyld_shared_cache*",
                    "dyld_shared_cache*"):
            found = sorted(p for p in spot.glob(pat) if p.is_file())
            if found:
                return found[0]
    return None


class KernelSymbols:
    """`llvm-nm` once, cached by mtime, bisected on every lookup."""

    def __init__(self, path):
        self.path = Path(path)
        self.symbols = []
        self._load()

    def _cache_path(self):
        st = self.path.stat()
        key = "%x-%x" % (st.st_mtime_ns, st.st_size)
        return Path(tempfile.gettempdir()) / ("dagu-ksym-%s.json" % key)

    def _load(self):
        cache = self._cache_path()
        if cache.is_file():
            try:
                doc = json.loads(cache.read_text(encoding="utf-8"))
                if doc.get("path") == str(self.path) and doc.get("symbols"):
                    self.symbols = [(int(a), n) for a, n in doc["symbols"]]
                    return
            except (ValueError, OSError, KeyError, TypeError):
                pass
        out = subprocess.run(NM + ["-n", "--defined-only", str(self.path)],
                             capture_output=True, text=True)
        if out.returncode != 0:
            raise RuntimeError("llvm-nm failed: %s" % (out.stderr.strip() or out.returncode))
        symbols = []
        for line in out.stdout.splitlines():
            parts = line.split(maxsplit=2)
            if len(parts) != 3:
                continue
            try:
                addr = int(parts[0], 16)
            except ValueError:
                continue
            symbols.append((addr, parts[2]))
        symbols.sort()
        self.symbols = symbols
        try:
            cache.write_text(json.dumps({"path": str(self.path),
                                         "symbols": [[a, n] for a, n in symbols]}),
                             encoding="utf-8")
        except OSError:
            pass

    def lookup(self, addr, slide=0):
        if not self.symbols:
            return None
        target = addr - slide
        addrs = [a for a, _ in self.symbols]
        idx = bisect.bisect_right(addrs, target) - 1
        if idx < 0:
            return None
        base, name = self.symbols[idx]
        return "%s+0x%x" % (name, target - base)


class UserSymbols:
    """`ipsw dyld a2s` when a dyld_shared_cache is around; honest hint otherwise."""

    def __init__(self, dsc=None):
        self.dsc = find_dsc(dsc)
        self._have_ipsw = Path(IPSW).exists()

    def available(self):
        return bool(self.dsc and self._have_ipsw)

    def lookup(self, addr, slide=0):
        if not self.dsc:
            return "(no dyld_shared_cache; pass --dsc)"
        if not self._have_ipsw:
            return "(ipsw tool missing at %s)" % IPSW
        cmd = [IPSW, "dyld", "a2s", str(self.dsc), hex(addr - slide)]
        if slide:
            cmd += ["-s", str(slide)]
        out = subprocess.run(cmd, capture_output=True, text=True)
        text = (out.stdout or "") + (out.stderr or "")
        if out.returncode != 0 or not text.strip():
            return "(ipsw a2s failed: %s)" % (text.strip()[:120] or out.returncode)
        image = symbol = None
        for line in text.splitlines():
            m = re.search(r"\bimage:\s*(\S+)", line)
            if m and not image:
                image = m.group(1)
            m = re.search(r"\bsymbol:\s*(\S+)", line)
            if m and not symbol:
                symbol = m.group(1)
        if symbol:
            return ("%s!%s" % (Path(image).name, symbol)) if image else symbol
        first = next((l.strip() for l in text.splitlines() if l.strip()), "")
        return first[:160] or "(no symbol)"


class Symbolizer:
    def __init__(self, kernel=None, kslide=0, dsc=None):
        self.kernel_path = find_kernel(kernel)
        self.kslide = kslide
        self._kernel = None
        self.user = UserSymbols(dsc)
        self.warnings = []

    def kernel(self):
        if self._kernel is None and self.kernel_path:
            try:
                self._kernel = KernelSymbols(self.kernel_path)
            except (RuntimeError, OSError) as exc:
                self.warnings.append("kernel symbols unavailable: %s" % exc)
                self._kernel = False
        return self._kernel or None

    def resolve(self, addr):
        kind = classify(addr)
        if kind == "null":
            return kind, "0x0 (no address)"
        if kind == "kernel":
            table = self.kernel()
            if not table:
                hint = ("(no kernel.macho; pass --kernel)" if not self.kernel_path
                        else "(kernel symbols unavailable)")
                return kind, hint
            return kind, table.lookup(addr, self.kslide) or "(outside kernel text)"
        return kind, self.user.lookup(addr)


def symbolicate_line(line, sym):
    """Rewrite the pc/lr of one `[usb] THR:` line with resolved symbols."""
    m = THR_RE.search(line)
    if not m:
        return line, []
    pc, lr = int(m.group(2), 16), int(m.group(3), 16)
    parts = []
    for label, addr in (("pc", pc), ("lr", lr)):
        kind, text = sym.resolve(addr)
        parts.append((label, addr, kind, text))
    detail = " ".join("%s=%s[%s]" % (label, text, kind) for label, _, kind, text in parts)
    return "%s\n    -> %s" % (line, detail), parts


# ---------------------------------------------------------------------------
# subcommands
# ---------------------------------------------------------------------------
def cmd_simple(args, command):
    ser = open_port(args)
    try:
        lines = ser.command(command, quiet=args.quiet, timeout=args.timeout)
    finally:
        ser.close()
    for line in lines:
        print(line)
    return 0 if lines else 1


def cmd_watch(args):
    ser = open_port(args)
    interval_ms = max(50, int(args.interval * 1000))
    sink = None
    if args.out:
        sink = Path(args.out)
        sink.parent.mkdir(parents=True, exist_ok=True)
        sink.write_text("", encoding="utf-8")
    count = 0
    print("[cdc] streaming STATS every %d ms (Ctrl-C to stop)" % interval_ms)
    try:
        ser.poll(quiet=0.05, timeout=0.2)
        ser.send("stats.on %d" % interval_ms)

        def on_line(line):
            nonlocal count
            if "STATS v=" not in line:
                return
            count += 1
            stamp = time.strftime("%H:%M:%S")
            print("%s  %s" % (stamp, line))
            if sink:
                with sink.open("a", encoding="utf-8") as fp:
                    fp.write(line + "\n")

        while True:
            ser.poll(quiet=0.40, timeout=0.50, on_line=on_line)
    except KeyboardInterrupt:
        print("\n[cdc] stopped after %d samples" % count)
    finally:
        try:
            ser.send("stats.off")
            time.sleep(0.05)
        except OSError:
            pass
        ser.close()
    return 0 if count else 1


def cmd_fps(args):
    """Live FPS/submit-rate from the STATS stream (two consecutive lines per sample)."""
    ser = open_port(args)
    interval_ms = max(50, int(round(args.interval * 1000)))
    limit = max(0, args.count)
    samples, skipped = [], []
    prev = {}
    sink = None
    if args.csv:
        path = Path(args.csv)
        path.parent.mkdir(parents=True, exist_ok=True)
        sink = path.open("w", encoding="utf-8", newline="")
        sink.write(",".join(CSV_COLUMNS) + "\n")
        sink.flush()
    print("[cdc] fps: `stats.on %d` -> %s" % (interval_ms, "until Ctrl-C" if not limit
                                              else "%d sample(s)" % limit))
    print(FPS_LEGEND)

    def on_line(line):
        nonlocal prev
        cur = parse_stats(line)
        if cur is None:
            return
        if prev:
            sample, reason = fps_sample(prev, cur)
            if sample is None:
                # Counter wrap / reboot / duplicate line: print why, keep streaming.
                skipped.append(reason)
                print("[skip] %s" % reason)
            else:
                samples.append(sample)
                wall = time.strftime("%H:%M:%S")
                print(format_fps_row(len(samples), sample, wall))
                if sink:
                    sink.write(fps_csv_row(sample) + "\n")
                    sink.flush()
                if limit and len(samples) >= limit:
                    raise SamplesReached()
        prev = cur

    try:
        ser.poll(quiet=0.05, timeout=0.2)
        ser.send("stats.on %d" % interval_ms)
        try:
            while True:
                ser.poll(quiet=0.40, timeout=0.50, on_line=on_line)
        except SamplesReached:
            pass
    except KeyboardInterrupt:
        print()
    finally:
        # `stats.off` must leave the board silent whatever ended the loop; a second
        # Ctrl-C during the drain must not skip the close.
        try:
            ser.send("stats.off")
            time.sleep(0.05)
            ser.poll(quiet=0.10, timeout=0.30)
        except (OSError, KeyboardInterrupt):
            pass
        ser.close()
        if sink:
            sink.close()
    print(format_fps_summary(samples, len(skipped)))
    return 0 if samples else 1


def cmd_replay(args):
    ser = open_port(args)
    try:
        lines = ser.command("replay", quiet=args.quiet, timeout=args.timeout)
    finally:
        ser.close()
    text = "\n".join(lines)
    if args.out:
        out = Path(args.out)
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(text + ("\n" if text else ""), encoding="utf-8")
        print("[cdc] %d lines -> %s" % (len(lines), out))
    else:
        print(text)
    return 0


def cmd_loglevel(args):
    tags = default_tags()
    if not tags.modules:
        sys.exit("[cdc] cannot read %s" % (repo_root() /
                                          "package/core/Common/debug/DebugTags.def"))
    try:
        command = loglevel_command(tags, args.module, args.level, args.subs)
    except KeyError as exc:
        sys.exit("[cdc] %s" % exc.args[0])
    if args.dry_run:
        print(command)
        return 0
    ser = open_port(args)
    try:
        lines = ser.command(command, quiet=args.quiet, timeout=args.timeout)
    finally:
        ser.close()
    print("[cdc] %s" % command)
    for line in lines:
        print(line)
    return 0 if any("[log]" in l for l in lines) else 1


def cmd_thr(args):
    ser = open_port(args)
    try:
        lines = ser.command("usb.thr %d" % args.pid, quiet=args.quiet, timeout=args.timeout)
    finally:
        ser.close()
    sym = Symbolizer(args.kernel, int(args.kslide, 0) if args.kslide else 0, args.dsc)
    for warning in sym.warnings:
        print("[cdc] WARN %s" % warning)
    for line in lines:
        if args.sym:
            text, _ = symbolicate_line(line, sym)
            print(text)
        else:
            print(line)
    if args.sym and sym.kernel_path:
        print("[cdc] kernel symbols: %s" % sym.kernel_path)
    return 0 if lines else 1


def cmd_sym(args):
    sym = Symbolizer(args.kernel, int(args.kslide, 0) if args.kslide else 0, args.dsc)
    for warning in sym.warnings:
        print("[cdc] WARN %s" % warning)
    rc = 0
    for token in args.addrs:
        try:
            addr = int(token, 0)
        except ValueError:
            print("%-20s  (not a number)" % token)
            rc = 2
            continue
        kind, text = sym.resolve(addr)
        print("%-20s  %-6s  %s" % (hex(addr), kind, text))
    if sym.kernel_path:
        print("[cdc] kernel symbols: %s" % sym.kernel_path)
    print("[cdc] dyld_shared_cache: %s" % (sym.user.dsc or "(not found)"))
    return rc


# ---------------------------------------------------------------------------
# self test
# ---------------------------------------------------------------------------
def self_test(args):
    failures = []

    def check(name, cond, detail=""):
        if cond:
            print("[self-test] PASS %s" % name)
        else:
            print("[self-test] FAIL %s %s" % (name, detail))
            failures.append(name)

    # 1. DebugTags.def parsing (the single source of truth).
    tags = default_tags()
    check("DebugTags.def loaded", len(tags.modules) >= 12, "%d modules" % len(tags.modules))
    gpu = tags.module("GPU")
    disp = tags.module("display")
    check("GPU is enum 2 / arg gpu", gpu is not None and gpu["enum"] == 2 and gpu["arg"] == "gpu",
          str(gpu and (gpu["enum"], gpu["arg"])))
    check("GPU.client is bit 11", tags.mask("GPU", "client") == 1 << 11,
          hex(tags.mask("GPU", "client")))
    check("DISPLAY.paint is bit 4", tags.mask("display", "paint") == 1 << 4,
          hex(tags.mask("display", "paint")))
    check("sub-name lookup is case-insensitive", tags.mask("gpu", "CLIENT,bo") ==
          (1 << 11) | (1 << 10), hex(tags.mask("gpu", "CLIENT,bo")))
    check("all -> 2^64-1", tags.mask("gpu", "all") == (1 << 64) - 1)
    check("0 -> empty mask", tags.mask("gpu", "0") == 0)
    try:
        tags.mask("gpu", "clinet")
        check("typo rejected", False, "no exception")
    except KeyError as exc:
        check("typo rejected", "no sub-module" in str(exc), str(exc))

    # 2. loglevel command construction (no hand-computed hex any more).
    check("loglevel gpu i client,bo",
          loglevel_command(tags, "gpu", "i", "client,bo") == "log.level gpu i 0xc00",
          loglevel_command(tags, "gpu", "i", "client,bo"))
    check("loglevel display d all",
          loglevel_command(tags, "display", "d", "all") == "log.level display d all")
    check("loglevel gpu w 0 -> 0x0",
          loglevel_command(tags, "gpu", "w", "0") == "log.level gpu w 0x0")
    cmdline = loglevel_command(tags, "GPU", "e", "cp,irq")
    check("loglevel GPU e cp,irq -> (1<<7)|(1<<17)",
          cmdline == "log.level gpu e 0x%x" % ((1 << 7) | (1 << 17)), cmdline)

    # 3. Address classification (kernel vs user vs null).
    check("classify kernel VA", classify(0xFFFFFFF007004000) == "kernel")
    check("classify dyld user VA", classify(0x100004A20) == "user")
    check("classify base 0x100000000", classify(0x1_0000_0000) == "user")
    check("classify 0", classify(0) == "null")

    # 4. thr line parsing + symbolisation plumbing (synthetic console output).
    line = ("[usb] THR: tid=0x1a2b pc=0xfffffff00700e514 lr=0x0000000100004a20 "
            "sp=0xffffffe0c1234560 cpsr=0x60000000")
    m = THR_RE.search(line)
    check("THR line parsed",
          bool(m) and int(m.group(2), 16) == 0xFFFFFFF00700E514)
    sym = Symbolizer(getattr(args, "kernel", None), 0, getattr(args, "dsc", None))
    rewritten, parts = symbolicate_line(line, sym)
    check("THR line rewritten with pc/lr symbols", "-> pc=" in rewritten and len(parts) == 2,
          rewritten)

    # 5. Kernel symbolication against the real kernelcache, when we have one.
    if sym.kernel_path:
        table = sym.kernel()
        check("kernel symbols loaded from %s" % sym.kernel_path.name,
              bool(table) and len(table.symbols) > 100,
              "%d symbols" % (len(table.symbols) if table else 0))
        if table and table.symbols:
            addr, name = table.symbols[0]
            check("first symbol resolves to itself",
                  table.lookup(addr) == "%s+0x0" % name, table.lookup(addr))
            check("mid-symbol offset resolves",
                  table.lookup(addr + 4).endswith("+0x4"), table.lookup(addr + 4))
            kind, text = sym.resolve(addr)
            check("bundle symbol is kernel-space", kind == "kernel", kind)
            check("symbolic text is symbol+0xoff", "+0x" in text, text)
        cache = table._cache_path() if table else None
        check("nm cache file written", bool(cache and cache.is_file()), str(cache))
        # A slide must move the window, not the symbol table.
        if table and table.symbols:
            addr = table.symbols[len(table.symbols) // 2][0]
            slid = KernelSymbols(sym.kernel_path)
            check("--kslide shifts the query", slid.lookup(addr + 0x4000, 0x4000) ==
                  slid.lookup(addr) if addr >= 0x4000 else True)
    else:
        print("[self-test] SKIP kernel symbolication (no kernel.macho; pass --kernel)")
        check("kernel hint is actionable",
              "kernel" in sym.resolve(0xFFFFFFF007004000)[1], "hint missing")

    # 6. User-mode degradation must be explicit, never guessed.
    if not sym.user.available():
        print("[self-test] SKIP user symbolication (no dyld_shared_cache locally)")
        check("user degrade mentions --dsc",
              "--dsc" in sym.resolve(0x100004A20)[1], sym.resolve(0x100004A20)[1])
    else:
        kind, text = sym.resolve(0x100004A20)
        check("ipsw a2s answers for a user VA", kind == "user" and bool(text), text)

    # 7. fps: `STATS v=1` -> real panel FPS. Both fixtures are VERBATIM device lines
    #    lifted from gen/trace/fps-check/meta.json (2026-12-12 19:27, v117 smoke):
    #    the first and the last line of that 2.836 s window, i.e. exactly the real
    #    73.70 FPS pacing being chased to 120 Hz -- no synthetic numbers invented here.
    stats_a = (
        "STATS v=1 up_ms=1719903 cpu0=1517 cpu1=1766 cpu2=1978 gpu_on=1 gpu_mhz=670 "
        "gpu_busy=452762374 gpu_fence=5782 disp_cp=0 disp_tx=0 disp_ret=5815 disp_vs=0 "
        "disp_hz=120 disp_cp_us=0 disp_cp_tot_us=0 bl=1024 bl_max=2047 mem_free=246788 "
        "mem_act=262813 mem_inact=261117 mem_wire=290288 mem_spec=371196 mem_pg=4096")
    stats_b = (
        "STATS v=1 up_ms=1722739 cpu0=1517 cpu1=1766 cpu2=1978 gpu_on=1 gpu_mhz=670 "
        "gpu_busy=475790174 gpu_fence=6010 disp_cp=0 disp_tx=0 disp_ret=6024 disp_vs=0 "
        "disp_hz=120 disp_cp_us=0 disp_cp_tot_us=0 bl=1024 bl_max=2047 mem_free=248503 "
        "mem_act=263208 mem_inact=261336 mem_wire=287995 mem_spec=371188 mem_pg=4096")
    a, b = parse_stats(stats_a), parse_stats(stats_b)
    check("fps: real `STATS v=1` line parsed",
          bool(a) and bool(b) and a["up_ms"] == 1719903 and a["disp_ret"] == 5815
          and a["gpu_busy"] == 452762374 and a["gpu_fence"] == 5782
          and a["disp_hz"] == 120 and a["mem_pg"] == 4096,
          str(a))
    check("fps: `[usb] STATS:` summary line ignored",
          parse_stats("[usb] STATS: up=1719.9s cpu=1517/1766/1978MHz gpu=on") is None)
    check("fps: STATS v=2 refused (ABI moved)",
          parse_stats("STATS v=2 up_ms=1 gpu_mhz=1 gpu_busy=0 gpu_fence=0 disp_ret=0 "
                      "disp_hz=60 mem_free=1") is None)
    check("fps: line without disp_ret refused",
          parse_stats("STATS v=1 up_ms=1 gpu_mhz=1 gpu_busy=0 gpu_fence=0 "
                      "disp_hz=60 mem_free=1") is None)

    first, reason = fps_sample(a, b)
    check("fps: real 73.70 FPS (209 frames / 2.836 s)",
          first is not None and "%.2f" % first["fps"] == "73.70",
          "%s %s" % (first and "%.4f" % first["fps"], reason))
    check("fps: sub/s = d(gpu_fence)/d(up_s) (228 / 2.836 s)",
          first is not None and "%.2f" % first["sub_per_s"] == "80.39",
          first and "%.4f" % first["sub_per_s"])
    check("fps: gpu_busy is XOCLK_0 ticks @19.2MHz (d=23027800 -> 42.29%)",
          first is not None and "%.2f" % first["busy_pct"] == "42.29",
          first and "%.4f" % first["busy_pct"])
    check("fps: 42.29% == 8.12MHz busy equivalent",
          first is not None and "%.2f" % first["busy_mhz"] == "8.12",
          first and "%.4f" % first["busy_mhz"])
    check("fps: mem_free pages -> MiB (248503 * 4096 B)",
          first is not None and "%.0f" % first["mem_free_mib"] == "971",
          first and "%.2f" % first["mem_free_mib"])
    check("fps: one-line row carries fps/sub/gpu_busy units",
          first is not None and "fps=  73.70" in format_fps_row(1, first, "19:27:00")
          and "sub/s=" in format_fps_row(1, first) and "19.2MHz XO" in format_fps_row(1, first)
          and "mem_free=" in format_fps_row(1, first),
          first and format_fps_row(1, first, "19:27:00"))

    # Same line twice, clock going backwards, and 32-bit `gpu_fence` wrapping: all three
    # must skip with a reason instead of printing a bogus rate.
    sample, reason = fps_sample(a, dict(a))
    check("fps: duplicate line skipped (dup_ms == 0)",
          sample is None and "did not advance" in reason, str(reason))
    back = dict(b)
    back["up_ms"] = a["up_ms"] - 5
    sample, reason = fps_sample(a, back)
    check("fps: uptime going backwards skipped",
          sample is None and "did not advance" in reason, str(reason))
    wrapped = dict(b)
    wrapped["gpu_fence"] = 7
    sample, reason = fps_sample(a, wrapped)
    check("fps: 32-bit gpu_fence wrap skipped",
          sample is None and "gpu_fence went backwards" in reason, str(reason))
    rebooted = dict(b)
    rebooted["disp_ret"], rebooted["gpu_busy"] = 12, 0
    sample, reason = fps_sample(a, rebooted)
    check("fps: reboot (disp_ret/gpu_busy reset) skipped",
          sample is None and "disp_ret went backwards" in reason, str(reason))

    # Summary + CSV plumbing on three samples with known rates: 73.70, 90.00, 40.00 fps.
    mid = dict(b)
    mid["up_ms"], mid["disp_ret"] = 1722939, 6042
    mid["gpu_fence"] = 6028
    mid["gpu_busy"] = 475790174 + 3_840_000   # 200 ms at full 19.2 MHz = 100%
    tail = dict(mid)
    tail["up_ms"], tail["disp_ret"] = 1723139, 6050
    tail["gpu_fence"] = 6044                   # +16 subs in 200 ms = 80/s
    tail["gpu_busy"] = mid["gpu_busy"]         # idle window
    s2, _ = fps_sample(b, mid)
    s3, _ = fps_sample(mid, tail)
    trio = [first, s2, s3]
    check("fps: 100%/0% busy windows from XO ticks",
          s2 is not None and s3 is not None and "%.2f" % s2["busy_pct"] == "100.00"
          and "%.2f" % s3["busy_pct"] == "0.00",
          "%s / %s" % (s2 and s2["busy_pct"], s3 and s3["busy_pct"]))
    summary = format_fps_summary(trio, skipped=2)
    check("fps: summary samples/avg/min/max/avg_sub",
          "samples=3" in summary and "avg_fps=67.90" in summary
          and "min_fps=40.00" in summary and "max_fps=90.00" in summary
          and "avg_sub=83.46/s" in summary and "skipped=2" in summary, summary)
    check("fps: empty summary stays parseable",
          format_fps_summary([], skipped=1).startswith(
              "[cdc] summary: samples=0  avg_fps=--  min_fps=--  max_fps=--  avg_sub=--/s"))
    with tempfile.TemporaryDirectory() as tmpdir:
        path = Path(tmpdir) / "fps.csv"
        path.write_text(",".join(CSV_COLUMNS) + "\n"
                        + "".join(fps_csv_row(s) + "\n" for s in trio), encoding="utf-8")
        rows = path.read_text(encoding="utf-8").strip().splitlines()
        cells = rows[1].split(",") if len(rows) > 1 else []
        check("fps: csv header + one row per sample",
              len(rows) == 4 and rows[0] == ",".join(CSV_COLUMNS), str(len(rows)))
        check("fps: csv row carries fps / busy% / mib",
              len(cells) == len(CSV_COLUMNS) and cells[3] == "73.70"
              and cells[7] == "42.29" and cells[9] == "971", str(cells))

    if failures:
        print("[self-test] %d FAILED: %s" % (len(failures), ", ".join(failures)))
        return 1
    print("[self-test] all checks PASSED")
    return 0


# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
def main(argv=None):
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--port", help="serial device (default: auto-detect)")
    common.add_argument("--baud", type=int, default=115200)
    common.add_argument("--quiet", type=float, default=0.30,
                        help="seconds of silence that ends a reply (default 0.30)")
    common.add_argument("--timeout", type=float, default=6.0, help="reply hard timeout")
    common.add_argument("--kernel", default=argparse.SUPPRESS,
                        help="kernel.macho / kernelcache for kernel symbols")
    common.add_argument("--kslide", default=argparse.SUPPRESS,
                        help="kernel slide, e.g. 0x1234000")
    common.add_argument("--dsc", default=argparse.SUPPRESS,
                        help="dyld_shared_cache path for user symbols")

    ap = argparse.ArgumentParser(
        description="dagu USB CDC diagnostics + automatic PC symbolication",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="examples:\n"
               "  dagu-cdc.py status\n"
               "  dagu-cdc.py loglevel gpu i client,bo --dry-run\n"
               "  dagu-cdc.py thr 72 --sym\n"
               "  dagu-cdc.py sym 0xfffffff007004000\n"
               "  dagu-cdc.py fps --interval 0.5 --count 3\n"
               "  dagu-cdc.py --self-test\n")
    ap.add_argument("--self-test", action="store_true", help="run built-in self test")
    ap.add_argument("--kernel", help="kernel.macho / kernelcache for kernel symbols")
    ap.add_argument("--kslide", help="kernel slide, e.g. 0x1234000")
    ap.add_argument("--dsc", help="dyld_shared_cache path for user symbols")
    sub = ap.add_subparsers(dest="cmd")

    for name, helptext in (("status", "one-shot board status"),
                           ("stats", "one-shot STATS line")):
        p = sub.add_parser(name, parents=[common], help=helptext)
        p.set_defaults(func=lambda a, c=name: cmd_simple(a, c))

    p = sub.add_parser("watch", parents=[common], help="stream STATS live")
    p.add_argument("--interval", type=float, default=1.0, help="seconds (default 1.0)")
    p.add_argument("--out", help="append samples to this file")
    p.set_defaults(func=cmd_watch)

    p = sub.add_parser("fps", parents=[common],
                       help="live panel FPS / submit rate from consecutive STATS lines")
    p.add_argument("--interval", type=float, default=1.0,
                   help="stats.on interval in seconds (default 1.0)")
    p.add_argument("--count", type=int, default=0,
                   help="stop after N samples (0 = until Ctrl-C)")
    p.add_argument("--csv", help="also write one row per sample to this CSV")
    p.set_defaults(func=cmd_fps)

    p = sub.add_parser("replay", parents=[common], help="dump the console log ring")
    p.add_argument("--out", help="write to this file instead of stdout")
    p.set_defaults(func=cmd_replay)

    p = sub.add_parser("loglevel", parents=[common],
                       help="set module log level with a name-computed mask")
    p.add_argument("module", help="module name (gpu / GPU / display / usb ...)")
    p.add_argument("level", help="v | d | i | w | e")
    p.add_argument("subs", help="sub-module names (client,bo), or all / 0")
    p.add_argument("--dry-run", action="store_true", help="print the command, do not send")
    p.set_defaults(func=cmd_loglevel)

    p = sub.add_parser("thr", parents=[common], help="usb.thr <pid> with PC/LR symbolication")
    p.add_argument("pid", type=int)
    p.add_argument("--sym", action="store_true", help="resolve every pc/lr")
    p.set_defaults(func=cmd_thr)

    p = sub.add_parser("sym", parents=[common], help="offline batch symbolication")
    p.add_argument("addrs", nargs="+", help="addresses (0x... or decimal)")
    p.set_defaults(func=cmd_sym)

    args = ap.parse_args(argv)
    for key in ("kernel", "kslide", "dsc"):
        if not hasattr(args, key):
            setattr(args, key, None)
    if args.self_test:
        return self_test(args)
    if not getattr(args, "func", None):
        ap.print_help()
        return 2
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
