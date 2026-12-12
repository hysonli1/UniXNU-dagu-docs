#!/usr/bin/env python3
"""Single-entry diagnostics for the dagu USB CDC-ACM debug console, with PC symbolication.

Zero third-party dependencies (Python standard library only). One binary replaces the
"remember four hex masks / paste addresses into a disassembler" loop:

    status                     one-shot board state
    stats                      one-shot STATS line (the monitor ABI line)
    watch [--interval 1.0]     stream STATS live (like dagu-monitor.py, but minimal)
    replay [--out FILE]        dump the console's buffered log ring, optionally to a file
    loglevel <mod> <v|d|i|w|e> <sub1,sub2|all|0>
                               build the sub-module bitmask from DebugTags.def -- no more
                               hand-computed hex; --dry-run prints, does not send
    thr <pid> [--sym]          usb.thr <pid>, then symbolize every PC/LR
    sym <addr...>              offline batch symbolication (kernel + user addresses)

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
    return Tags(repo_root() / "package/common/DebugUtil/DebugTags.def")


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
                                          "package/common/DebugUtil/DebugTags.def"))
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
