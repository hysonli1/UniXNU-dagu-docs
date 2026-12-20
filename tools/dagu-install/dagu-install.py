#!/usr/bin/env python3
"""dagu-install -- host-side USB installer for dagu diag apps (dagu / iPadOS 17).

`adb install` for the dagu diagnostic stack: sign a bundle the trust cache can carry,
stage it over AFC, and let the on-device `dagu-diagd` register it.

Zero non-standard Python dependencies: this script is standard library only. The
device path reuses the stack already verified in this repo:

  pymobiledevice3 (AFC)        push the .app tree + manifest.json to diag/_stage/<id>
  iproxy <port> 8766           local tunnel to dagu-diagd's HTTP API (/api/app/*)
  codesign --pagesize 4096     ad-hoc signing whose CodeDirectory pages are 4 KiB

The script itself never writes to the input .app/.ipa: every bundle is copied or
unpacked into a private temporary directory first.

Commands (also see README.md next to this file):

  dagu-install.py install <MyApp.app|MyApp.ipa> [--no-overwrite] [--tc-type 0x10]
                            [--port 18766] [--entitlements <plist>] [--udid U]
  dagu-install.py uninstall <bundle_id> [--port 18766]
  dagu-install.py list [--port 18766]
  dagu-install.py push-config <config.json> [--remote diag/app-config.json]
  dagu-install.py --self-test
"""
from __future__ import annotations

import argparse
import hashlib
import http.server
import json
import os
import plistlib
import posixpath
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import zipfile
from pathlib import Path, PurePosixPath

# --------------------------------------------------------------------------------------------------
# Constants (the device-side contract; keep in one place)
# --------------------------------------------------------------------------------------------------
DEVICE_PORT = 8766                          # dagu-diagd's HTTP port on the device
DEFAULT_PORT = 18766                        # local end of `iproxy <port> 8766`
DEFAULT_TC_TYPE = 0x10                      # trust-cache type handed to /api/app/install
PAGE_SIZE = 4096                            # the trust cache only accepts 4 KiB CodeDirectory pages
# AFC is rooted at /var/mobile/Media: `diag/enable` there is the launchd PathState flag that
# starts dagu-diagd, and `diag/_stage/<bundle_id>` is the staging tree it installs from.
AFC_STAGE_ROOT = 'diag/_stage'
DEFAULT_CONFIG_REMOTE = 'diag/app-config.json'
DEVICE_MEDIA = '/var/mobile/Media'
MAX_INSTALL_BODY = 2048                     # the daemon only reads a < 2048 B JSON body

DEFAULT_ENTITLEMENTS = {
    'com.apple.private.security.no-container': True,
    'com.apple.private.security.no-sandbox': True,
    'com.apple.security.network.client': True,
    'com.apple.security.exception.iokit-user-client-class': [
        'AGXDeviceUserClient',
        'IOSurfaceRootUserClient',
        'IOMobileFramebufferUserClient',
    ],
}

BUNDLE_ID_RE = re.compile(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,199}$')
CDHASH_RE = re.compile(r'^CDHash=([0-9a-f]{40})$', re.M)
PAGE_RE = re.compile(r'^Page size=(\d+)$', re.M)
IDENT_RE = re.compile(r'^Identifier=(.+)$', re.M)
FORMAT_RE = re.compile(r'^Format=(.+)$', re.M)

# Mach-O / code-signing constants (same values build-dagulab.py reads back)
MH_MAGIC = 0xFEEDFACE
MH_MAGIC_64 = 0xFEEDFACF
MH_CIGAM = 0xCEFAEDFE
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
LC_CODE_SIGNATURE = 0x1D
CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
CSMAGIC_CODEDIRECTORY = 0xFADE0C02
CS_SLOT_CODE_DIRECTORY = 0
CSSLOT_ALTERNATE_CODEDIRECTORIES = 0x1000
CS_ALTERNATE_SLOTS = 6
CS_HASH_SHA1 = 1
CS_HASH_SHA256 = 2
CS_HASH_SHA256_TRUNCATED = 3
CS_HASH_SHA384 = 4
CS_HASH_RANK = {CS_HASH_SHA256: 4, CS_HASH_SHA256_TRUNCATED: 4, CS_HASH_SHA384: 3,
                CS_HASH_SHA1: 2}
CPU_TYPE_X86_64 = 0x01000007
CPU_TYPE_ARM64 = 0x0100000C
CPU_TYPE_ARM64_32 = 0x0200000C
MH_EXECUTE = 0x2

PMD3_CANDIDATES = (
    os.environ.get('USB_PMD3'),
    '/Users/lihaisong/Desktop/work/unixnu/tools/pmd3-venv/bin/pymobiledevice3',
    str(Path.home() / 'tools/pmd3-venv/bin/pymobiledevice3'),
)
IPROXY_CANDIDATES = (
    os.environ.get('IPROXY'),
    '/usr/local/bin/iproxy',
    '/opt/homebrew/bin/iproxy',
    '/usr/bin/iproxy',
)

# --------------------------------------------------------------------------------------------------
# AFC worker. Runs inside the pymobiledevice3 venv's interpreter (the CLI does not expose the AFC
# operations this tool needs). The pairing-record capture is copied verbatim in spirit from
# _work/tools/monitor/dagu-diagctl: a MuxException from save_pair_record must not abort pairing, so
# the record is persisted to PAIR_CACHE by hand.
# --------------------------------------------------------------------------------------------------
AFC_WORKER = r'''
import asyncio
import json
import os
import posixpath
import sys
from pathlib import Path

import plistlib

from pymobiledevice3.exceptions import MuxException
from pymobiledevice3.lockdown import PlistUsbmuxLockdownClient, create_using_usbmux
from pymobiledevice3.services.afc import AfcService

PAIR_CACHE = Path("/tmp/dagu-pair-cache")
FLAG = "diag/enable"

_original_save_pair_record = PlistUsbmuxLockdownClient.save_pair_record


async def _safe_save_pair_record(self):
    try:
        await _original_save_pair_record(self)
    except MuxException:
        PAIR_CACHE.mkdir(parents=True, exist_ok=True)
        record_path = PAIR_CACHE / (str(self.identifier) + ".plist")
        record_path.write_bytes(plistlib.dumps(self.pair_record))


PlistUsbmuxLockdownClient.save_pair_record = _safe_save_pair_record


async def ensure_dir(afc, path):
    if not await afc.exists(path):
        await afc.makedirs(path)


async def op_enable(afc, job):
    await ensure_dir(afc, "diag")
    existed = await afc.exists(FLAG)
    await afc.set_file_contents(FLAG, b"")
    return {"ok": True, "flag": "/var/mobile/Media/" + FLAG, "recreated": existed}


async def op_stage(afc, job):
    remote_root = job["remote"]
    local_root = Path(job["local"])
    wiped = False
    if job.get("wipe") and await afc.exists(remote_root):
        await afc.rm(remote_root, force=True)
        wiped = True
    await ensure_dir(afc, remote_root)
    files = 0
    total = 0
    for dirpath, _dirnames, filenames in os.walk(str(local_root)):
        relative = os.path.relpath(dirpath, str(local_root))
        remote_dir = remote_root if relative == "." else posixpath.join(
            remote_root, relative.replace(os.sep, "/"))
        await ensure_dir(afc, remote_dir)
        for name in sorted(filenames):
            local_file = Path(dirpath) / name
            remote_file = posixpath.join(remote_dir, name)
            size = local_file.stat().st_size
            h = await afc.fopen(remote_file, "w")
            try:
                with local_file.open("rb") as fh:
                    while True:
                        chunk = fh.read(65536)
                        if not chunk:
                            break
                        await afc.fwrite(h, chunk, chunk_size=65536)
            finally:
                await afc.fclose(h)
            files += 1
            total += size
            if size >= 1048576:
                print(f"  staged {name} ({size / 1048576:.1f} MiB)", file=sys.stderr, flush=True)
    extras = 0
    for entry in job.get("extra_files") or []:
        data = Path(entry["local"]).read_bytes()
        h = await afc.fopen(entry["remote"], "w")
        try:
            for off in range(0, len(data), 65536):
                await afc.fwrite(h, data[off:off + 65536], chunk_size=65536)
        finally:
            await afc.fclose(h)
        extras += 1
        total += len(data)
    return {"ok": True, "remote": remote_root, "files": files, "extra": extras,
            "bytes": total, "wiped": wiped}


async def op_push(afc, job):
    remote = job["remote"]
    parent = posixpath.dirname(remote)
    if parent:
        await ensure_dir(afc, parent)
    data = Path(job["local"]).read_bytes()
    await afc.set_file_contents(remote, data)
    info = await afc.stat(remote)
    return {"ok": True, "remote": "/var/mobile/Media/" + remote, "bytes": len(data),
            "device_bytes": int(info.get("st_size", -1))}


async def op_status(afc, job):
    return {"ok": True, "flag": await afc.exists(FLAG),
            "stage": await afc.exists(job.get("remote") or "diag/_stage")}


async def run(job):
    PAIR_CACHE.mkdir(parents=True, exist_ok=True)
    lockdown = await create_using_usbmux(serial=job.get("udid") or None,
                                         pairing_records_cache_folder=PAIR_CACHE)
    async with AfcService(lockdown=lockdown) as afc:
        op = job["op"]
        if op == "enable":
            return await op_enable(afc, job)
        if op == "stage":
            return await op_stage(afc, job)
        if op == "push":
            return await op_push(afc, job)
        if op == "status":
            return await op_status(afc, job)
        raise SystemExit("dagu-install: unknown AFC op " + repr(op))


def main():
    job = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    try:
        answer = asyncio.run(run(job))
    except BaseException as error:
        print(json.dumps({"ok": False,
                          "error": type(error).__name__ + ": " + str(error)}))
        return 1
    print(json.dumps(answer))
    return 0


sys.exit(main())
'''


# --------------------------------------------------------------------------------------------------
# Errors and small utilities
# --------------------------------------------------------------------------------------------------
class DaguError(SystemExit):
    """die() raises this; --self-test catches it to prove a gate really refuses."""


def die(message):
    raise DaguError('dagu-install: ' + message)


def say(label, message):
    print('%-9s%s' % (label + ':', message))


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def human_size(count):
    value = float(count)
    for unit in ('B', 'KiB', 'MiB', 'GiB'):
        if value < 1024.0 or unit == 'GiB':
            return ('%d %s' % (int(count), unit)) if unit == 'B' else ('%.1f %s' % (value, unit))
        value /= 1024.0
    return '%d B' % count  # pragma: no cover -- unreachable, kept for clarity


def run_tool(command):
    """Run a host tool; returns the CompletedProcess (never raises on a non-zero status)."""
    try:
        return subprocess.run([str(part) for part in command], capture_output=True, text=True)
    except FileNotFoundError as error:
        die('missing host tool: %s' % error)


def must_run(command):
    result = run_tool(command)
    if result.returncode:
        detail = ((result.stdout or '') + (result.stderr or '')).strip()
        die('command failed (%d): %s\n%s' % (result.returncode,
                                             ' '.join(str(part) for part in command),
                                             detail or '(no output)'))
    return result


def require_host_tool(name):
    found = shutil.which(name)
    if found is None:
        die('%s not found on this host (needed to sign/validate bundles)' % name)
    return found


def write_json(path, payload):
    Path(path).write_text(json.dumps(payload, indent=2, ensure_ascii=False) + '\n', encoding='utf-8')


def check_port(port):
    if not 1 <= int(port) <= 65535:
        die('--port must be 1..65535')


def parse_tc_type(value):
    try:
        number = int(str(value), 0)         # "0x10" and "16" both work
    except ValueError:
        die('--tc-type must be a number such as 0x10 or 16')
    if not 0 <= number <= 0xFFFFFFFF:
        die('--tc-type must fit in 32 bits')
    return number


# --------------------------------------------------------------------------------------------------
# Mach-O / CodeDirectory readers over bytes (the CDHash comes out of the file, not out of a tool)
# --------------------------------------------------------------------------------------------------
def macho_kind(head):
    """'thin64' | 'fat' | 'thin64-be' | 'thin32' | None for the first bytes of a file."""
    if len(head) < 8:
        return None
    little = struct.unpack_from('<I', head, 0)[0]
    if little == MH_MAGIC_64:
        return 'thin64'
    big = struct.unpack_from('>I', head, 0)[0]
    if big in (FAT_MAGIC, FAT_MAGIC_64):
        return 'fat'
    if big == MH_MAGIC_64:
        return 'thin64-be'
    if little in (MH_MAGIC, MH_CIGAM):
        return 'thin32'
    return None


def arch_name(cputype, cpusubtype):
    subtype = cpusubtype & 0x00FFFFFF
    if cputype == CPU_TYPE_ARM64:
        return 'arm64e' if subtype == 2 else 'arm64'
    if cputype == CPU_TYPE_X86_64:
        return 'x86_64'
    if cputype == CPU_TYPE_ARM64_32:
        return 'arm64_32'
    return 'cpu-0x%x' % cputype


def fat_slices(data):
    """[(cputype, cpusubtype, offset, payload)] of a fat/universal Mach-O."""
    magic = struct.unpack_from('>I', data, 0)[0]
    count = struct.unpack_from('>I', data, 4)[0]
    wide = magic == FAT_MAGIC_64
    entry = 32 if wide else 20
    if count < 1 or count > 64:
        raise DaguError('malformed fat header (%d architectures)' % count)
    if 8 + entry * count > len(data):
        raise DaguError('fat header runs past the file')
    slices = []
    for index in range(count):
        at = 8 + index * entry
        if wide:
            cputype, cpusubtype, offset, size = struct.unpack_from('>IIQQ', data, at)
        else:
            cputype, cpusubtype, offset, size = struct.unpack_from('>IIII', data, at)
        if size < 32 or offset + size > len(data):
            raise DaguError('fat slice %d runs past the file' % index)
        payload = data[offset:offset + size]
        if macho_kind(payload[:8]) != 'thin64':
            raise DaguError('fat slice %d is not a thin 64-bit Mach-O' % index)
        slices.append((cputype, cpusubtype, offset, payload))
    return slices


def signature_blobs(data):
    """(superblob, {kind: blob}) of a thin 64-bit little-endian Mach-O image."""
    if len(data) < 32 or struct.unpack_from('<I', data, 0)[0] != MH_MAGIC_64:
        raise DaguError('not a thin 64-bit Mach-O image')
    ncmds = struct.unpack_from('<I', data, 16)[0]
    if ncmds < 1 or ncmds > 4096:
        raise DaguError('implausible load command count (%d)' % ncmds)
    at, link = 32, None
    for _ in range(ncmds):
        if at + 8 > len(data):
            raise DaguError('load commands run past the image')
        cmd, size = struct.unpack_from('<II', data, at)
        if size < 8:
            raise DaguError('load command with size %d' % size)
        if cmd == LC_CODE_SIGNATURE:
            if at + 16 > len(data):
                raise DaguError('LC_CODE_SIGNATURE runs past the image')
            link = struct.unpack_from('<II', data, at + 8)
        at += size
    if link is None:
        raise DaguError('no LC_CODE_SIGNATURE (the image is not signed)')
    dataoff, datasize = link
    if datasize < 12 or dataoff + datasize > len(data):
        raise DaguError('LC_CODE_SIGNATURE runs past the file')
    magic, length, count = struct.unpack_from('>III', data, dataoff)
    if magic != CSMAGIC_EMBEDDED_SIGNATURE:
        raise DaguError('malformed code signature superblob')
    if not 12 <= length <= datasize:
        raise DaguError('code signature length is inconsistent')
    superblob = data[dataoff:dataoff + length]
    if 12 + 8 * count > len(superblob):
        raise DaguError('code signature index runs past the superblob')
    blobs = {}
    for index in range(count):
        kind, offset = struct.unpack_from('>II', superblob, 12 + 8 * index)
        if offset + 8 > len(superblob):
            raise DaguError('code signature blob %d runs past the superblob' % index)
        size = struct.unpack_from('>I', superblob, offset + 4)[0]
        if size < 8 or offset + size > len(superblob):
            raise DaguError('code signature blob %d is inconsistent' % index)
        blobs[kind] = superblob[offset:offset + size]
    return superblob, blobs


def code_directory_entry(cd):
    """One CodeDirectory blob: identifier, page size, hash type and its 20-byte CDHash."""
    if len(cd) < 40 or struct.unpack_from('>I', cd, 0)[0] != CSMAGIC_CODEDIRECTORY:
        raise DaguError('unexpected CodeDirectory magic')
    ident_offset = struct.unpack_from('>I', cd, 20)[0]
    if not 8 <= ident_offset < len(cd):
        raise DaguError('CodeDirectory identifier offset is out of range')
    limit = struct.unpack_from('>I', cd, 32)[0]
    hash_size, hash_type, page_shift = cd[36], cd[37], cd[39]
    # The CDHash is the hash of the CodeDirectory blob itself, computed with the algorithm the
    # CodeDirectory declares, then truncated to 20 bytes.
    if hash_type == CS_HASH_SHA1:
        digest = hashlib.sha1(cd).digest()
    elif hash_type in (CS_HASH_SHA256, CS_HASH_SHA256_TRUNCATED):
        digest = hashlib.sha256(cd).digest()[:20]
    elif hash_type == CS_HASH_SHA384:
        digest = hashlib.sha384(cd).digest()[:20]
    else:
        raise DaguError('CodeDirectory hash type %d is not supported' % hash_type)
    if page_shift > 63:
        raise DaguError('CodeDirectory page size shift %d is implausible' % page_shift)
    terminator = cd.find(b'\0', ident_offset)
    identifier = cd[ident_offset:terminator if terminator >= 0 else len(cd)].decode('utf-8', 'replace')
    return {'version': struct.unpack_from('>I', cd, 8)[0], 'identifier': identifier,
            'page_size': 1 << page_shift, 'hash_size': hash_size, 'hash_type': hash_type,
            'executable_limit': limit, 'cdhash': digest.hex(),
            'cdhash_full': hashlib.sha256(cd).hexdigest()}


def code_directory_info(data):
    """Best CodeDirectory of a signed thin Mach-O image (what `codesign --display` reports).

    A modern ad-hoc signature can carry a SHA-1 primary slot plus SHA-256 alternate slots; slot 0
    is what the trust cache keys on for a single-hash signature, so pick the strongest one and
    make every slot agree about the 4 KiB page size.
    """
    _superblob, blobs = signature_blobs(data)
    entries = []
    slots = [CS_SLOT_CODE_DIRECTORY] + list(range(CSSLOT_ALTERNATE_CODEDIRECTORIES,
                                                  CSSLOT_ALTERNATE_CODEDIRECTORIES
                                                  + CS_ALTERNATE_SLOTS))
    for kind in slots:
        blob = blobs.get(kind)
        if blob is None or len(blob) < 8:
            continue
        if struct.unpack_from('>I', blob, 0)[0] != CSMAGIC_CODEDIRECTORY:
            continue
        entries.append(code_directory_entry(blob))
    if not entries:
        raise DaguError('no CodeDirectory in the signature')
    page_sizes = {entry['page_size'] for entry in entries}
    if len(page_sizes) != 1:
        raise DaguError('CodeDirectory slots disagree about the page size: %s'
                        % sorted(page_sizes))
    best = max(entries, key=lambda entry: (CS_HASH_RANK.get(entry['hash_type'], 0),
                                           entry['hash_size']))
    best = dict(best)
    best['alternate_hash_types'] = [entry['hash_type'] for entry in entries]
    return best


def code_signature_records(data, relative):
    """One record per architecture slice of a Mach-O: CDHash, page size, identifier."""
    kind = macho_kind(data[:8])
    if kind not in ('thin64', 'fat'):
        raise DaguError('%s: not a 64-bit little-endian Mach-O image' % relative)
    if kind == 'fat':
        slices = fat_slices(data)
    else:
        cputype = struct.unpack_from('<I', data, 4)[0]
        cpusubtype = struct.unpack_from('<I', data, 8)[0]
        slices = [(cputype, cpusubtype, 0, data)]
    records = []
    for cputype, cpusubtype, offset, payload in slices:
        try:
            info = code_directory_info(payload)
        except DaguError as error:
            raise DaguError('%s (%s): %s'
                            % (relative, arch_name(cputype, cpusubtype), error)) from None
        records.append({'path': relative, 'arch': arch_name(cputype, cpusubtype),
                        'slice_offset': offset, 'cdhash': info['cdhash'],
                        'cdhash_full': info['cdhash_full'], 'page_size': info['page_size'],
                        'hash_type': info['hash_type'],
                        'alternate_hash_types': info['alternate_hash_types'],
                        'identifier': info['identifier'],
                        'executable_limit': info['executable_limit']})
    return records


def require_page_size(relative, record, expected=PAGE_SIZE):
    if record['page_size'] != expected:
        die('%s (%s): CodeDirectory page size %d != %d -- the dagu trust cache only carries '
            '4 KiB pages; re-sign with `codesign --force --sign - --pagesize %d`'
            % (relative, record['arch'], record['page_size'], expected, expected))


def primary_records(records):
    """{path: record} preferring the arm64 slice of a fat binary."""
    best = {}
    for record in records:
        current = best.get(record['path'])
        if current is None or (record['arch'].startswith('arm64')
                               and not current['arch'].startswith('arm64')):
            best[record['path']] = record
    return best


def scan_bundle(app_root):
    """(records, skipped) over every Mach-O in the bundle, asserting 4 KiB CodeDirectory pages."""
    if not Path(app_root).is_dir():
        die('%s: not a directory' % app_root)
    records, skipped = [], []
    for path in sorted(app_root.rglob('*')):
        if path.is_dir() or path.is_symlink():
            continue
        relative = path.relative_to(app_root).as_posix()
        try:
            with path.open('rb') as handle:
                head = handle.read(8)
        except OSError as error:
            die('cannot read %s: %s' % (relative, error))
        kind = macho_kind(head)
        if kind is None:
            continue
        if kind in ('thin32', 'thin64-be'):
            skipped.append('%s (%s, not 64-bit little-endian)' % (relative, kind))
            continue
        data = path.read_bytes()
        try:
            bundle_records = code_signature_records(data, relative)
        except DaguError as error:
            if kind == 'fat':
                # 0xcafebabe is also the Java class-file magic: a fat-header parse failure here
                # means "not code this installer can carry", not "the bundle is broken".
                skipped.append('%s (fat magic but not a fat Mach-O: %s)' % (relative, error))
                continue
            raise
        for record in bundle_records:
            require_page_size(relative, record)
        records.extend(bundle_records)
    return records, skipped


# --------------------------------------------------------------------------------------------------
# Bundle preparation (input never modified in place)
# --------------------------------------------------------------------------------------------------
def extract_ipa(ipa_path, destination):
    """Unpack an .ipa into `destination`, refusing anything that escapes the directory."""
    destination.mkdir(parents=True, exist_ok=True)
    root = destination.resolve()
    files = 0
    with zipfile.ZipFile(ipa_path) as archive:
        for member in archive.infolist():
            name = member.filename
            if name.startswith('/') or '\\' in name:
                die('%s: archive member %r is not a relative POSIX path' % (ipa_path, name))
            target = (destination / name).resolve()
            if target != root and root not in target.parents:
                die('%s: archive member %r escapes the extraction directory'
                    % (ipa_path, name))
            if name.endswith('/'):
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(member) as source, target.open('wb') as sink:
                shutil.copyfileobj(source, sink)
            files += 1
    return files


def prepare_bundle(source, workdir):
    """Copy/unpack the user's bundle into `workdir` and return the .app root inside it."""
    if source.is_dir():
        if not source.name.endswith('.app'):
            die('%s is a directory but not an .app bundle' % source)
        target = workdir / source.name
        shutil.copytree(source, target)          # dereferences symlinks: one file per path
        return target
    if source.suffix.lower() == '.ipa':
        unpacked = workdir / 'ipa'
        extract_ipa(source, unpacked)
        apps = sorted(unpacked.glob('Payload/*.app'))
        if not apps:
            die('%s: no Payload/*.app inside the archive' % source)
        if len(apps) > 1:
            die('%s: the archive holds %d Payload/*.app bundles (%s); pass the .app directly'
                % (source, len(apps), ', '.join(bundle.name for bundle in apps)))
        return apps[0]
    die('install needs a .app bundle or an .ipa archive, got %s' % source)


def validate_bundle(app_root):
    """Info.plist present and CFBundleIdentifier / CFBundleExecutable usable."""
    info_path = app_root / 'Info.plist'
    if not info_path.is_file():
        die('%s: no Info.plist (not an app bundle)' % app_root)
    try:
        info = plistlib.loads(info_path.read_bytes())
    except (OSError, plistlib.InvalidFileException) as error:
        die('%s: cannot read Info.plist: %s' % (app_root, error))
    if not isinstance(info, dict):
        die('%s: Info.plist is not a dictionary' % app_root)
    bundle_id = info.get('CFBundleIdentifier')
    if not isinstance(bundle_id, str) or not BUNDLE_ID_RE.match(bundle_id) or '..' in bundle_id:
        die('%s: CFBundleIdentifier %r is not a valid reverse-DNS identifier'
            % (app_root, bundle_id))
    executable = info.get('CFBundleExecutable')
    if (not isinstance(executable, str) or not executable or '/' in executable
            or executable in ('.', '..')):
        die('%s: CFBundleExecutable %r is not a plain file name' % (app_root, executable))
    if not (app_root / executable).is_file():
        die('%s: CFBundleExecutable %r does not exist in the bundle'
            % (app_root, executable))
    return info, bundle_id, executable


def normalize_info_plist(app_root):
    """`plutil -convert binary1` plus 0644, as dagu's Info.plist loader expects."""
    info_path = app_root / 'Info.plist'
    result = run_tool(['plutil', '-convert', 'binary1', str(info_path)])
    if result.returncode:
        die('%s: plutil -convert binary1 failed: %s'
            % (info_path, (result.stderr or result.stdout or '').strip()))
    info_path.chmod(0o644)
    data = info_path.read_bytes()
    if not data.startswith(b'bplist00'):
        die('%s: plutil did not produce a binary plist' % info_path)
    try:
        if not isinstance(plistlib.loads(data), dict):
            die('%s: Info.plist is not a dictionary after conversion' % info_path)
    except plistlib.InvalidFileException as error:
        die('%s: Info.plist is unreadable after conversion: %s' % (info_path, error))


def prepare_entitlements(requested, workdir):
    """(path, dict) of the entitlements to sign with; a default no-container plist otherwise."""
    if requested is not None:
        path = Path(requested).expanduser()
        if not path.is_file():
            die('--entitlements %s: no such file' % path)
        try:
            entitlements = plistlib.loads(path.read_bytes())
        except (OSError, plistlib.InvalidFileException) as error:
            die('--entitlements %s: cannot read: %s' % (path, error))
        if not isinstance(entitlements, dict) or not entitlements:
            die('--entitlements %s: not a non-empty dictionary' % path)
        return path, entitlements
    path = workdir / 'dagu-entitlements.plist'
    path.write_bytes(plistlib.dumps(DEFAULT_ENTITLEMENTS))
    return path, dict(DEFAULT_ENTITLEMENTS)


# --------------------------------------------------------------------------------------------------
# Signing: embedded code first (deepest first), then the bundle itself
# --------------------------------------------------------------------------------------------------
def signing_plan(app_root, macho_paths, executable):
    """[(kind, relative)] of embedded code to sign before the bundle: deep paths first."""
    artifacts, seen = [], set()
    for relative in macho_paths:
        if relative == executable or relative in seen:
            continue
        parts = PurePosixPath(relative).parts
        framework = None
        for index, part in enumerate(parts[:-1]):
            if part.endswith('.framework'):
                framework = '/'.join(parts[:index + 1])
                break
        if framework:
            if framework in seen:
                continue
            seen.add(framework)
            artifacts.append(('bundle', framework))
        else:
            seen.add(relative)
            artifacts.append(('file', relative))
    artifacts.sort(key=lambda item: (item[1].count('/'), item[1]), reverse=True)
    return artifacts


def framework_binary(app_root, framework_relative):
    """The CFBundleExecutable inside a framework bundle, when its Info.plist names one."""
    framework_root = app_root / framework_relative
    info_path = framework_root / 'Info.plist'
    if not info_path.is_file():
        return None
    try:
        info = plistlib.loads(info_path.read_bytes())
    except (OSError, plistlib.InvalidFileException):
        return None
    executable = info.get('CFBundleExecutable') if isinstance(info, dict) else None
    if isinstance(executable, str) and executable and (framework_root / executable).is_file():
        return framework_root / executable
    return None


def sign_embedded(app_root, macho_paths, executable):
    """Ad-hoc sign every embedded dylib/framework with 4 KiB pages before the bundle."""
    plan = signing_plan(app_root, macho_paths, executable)
    signed = []
    for kind, relative in plan:
        path = app_root / relative
        command = ['codesign', '--force', '--sign', '-', '--pagesize', str(PAGE_SIZE)]
        result = run_tool(command + [str(path)])
        if result.returncode and kind == 'bundle':
            fallback = framework_binary(app_root, relative)
            if fallback is not None:
                result = run_tool(command + [str(fallback)])
            if result.returncode:
                die('cannot 4K ad-hoc sign %s: %s'
                    % (relative, (result.stderr or result.stdout or '').strip()))
        elif result.returncode:
            die('cannot 4K ad-hoc sign %s: %s'
                % (relative, (result.stderr or result.stdout or '').strip()))
        signed.append(relative)
    return signed


def sign_app_bundle(app_root, bundle_id, entitlements_path):
    must_run(['codesign', '--force', '--sign', '-', '--pagesize', str(PAGE_SIZE),
              '--identifier', bundle_id, '--entitlements', str(entitlements_path),
              str(app_root)])


def codesign_display(path):
    result = run_tool(['codesign', '--display', '--verbose=4', str(path)])
    if result.returncode:
        die('codesign --display failed for %s: %s'
            % (path, (result.stderr or result.stdout or '').strip()))
    return ((result.stdout or '') + (result.stderr or ''))


def signed_entitlements(path):
    result = run_tool(['codesign', '--display', '--entitlements', ':-', str(path)])
    if result.returncode:
        die('codesign --display --entitlements failed for %s: %s'
            % (path, (result.stderr or result.stdout or '').strip()))
    if not result.stdout.strip():
        return {}
    try:
        parsed = plistlib.loads(result.stdout.encode('utf-8', 'replace'))
    except (plistlib.InvalidFileException, ValueError) as error:
        die('%s: cannot parse the signed entitlements: %s' % (path, error))
    return parsed if isinstance(parsed, dict) else {}


def cross_check(app_root, records, executable, bundle_id, entitlements):
    """Verify the app seal and agree with `codesign --display` about CDHash and page size."""
    must_run(['codesign', '--verify', '--strict', str(app_root)])
    display = codesign_display(app_root)
    match = CDHASH_RE.search(display)
    if match is None:
        die('%s: codesign printed no CDHash\n%s' % (app_root, display))
    page = PAGE_RE.search(display)
    if page is None or int(page.group(1)) != PAGE_SIZE:
        die('%s: codesign page size is %r, not %d'
            % (app_root, page.group(1) if page else None, PAGE_SIZE))
    identifier = IDENT_RE.search(display)
    if identifier is None or identifier.group(1).strip() != bundle_id:
        die('%s: codesign identifier is %r, expected %r'
            % (app_root, identifier.group(1) if identifier else None, bundle_id))
    content_format = FORMAT_RE.search(display)
    if content_format is None or 'bundle' not in content_format.group(1):
        die('%s: codesign format is %r, expected a signed app bundle'
            % (app_root, content_format.group(1) if content_format else None))
    main = primary_records(records).get(executable)
    if main is None:
        die('%s: the main executable has no CodeDirectory (not signed?)' % executable)
    if main['cdhash'] != match.group(1):
        die('%s: codesign CDHash %s != the CodeDirectory hash %s read from the file'
            % (executable, match.group(1), main['cdhash']))
    signed = signed_entitlements(app_root)
    for key, value in entitlements.items():
        if signed.get(key) != value:
            die('%s: the signed entitlements do not carry %s=%r (got %r)'
                % (app_root, key, value, signed.get(key)))
    return display


def list_macho(app_root):
    """(relative paths, skipped notes) of every file that looks like 64-bit Mach-O code.

    Detection deliberately does not parse the code signature: this runs *before* signing,
    when embedded dylibs and frameworks are still unsigned.
    """
    if not Path(app_root).is_dir():
        die('%s: not a directory' % app_root)
    paths, skipped = [], []
    for path in sorted(app_root.rglob('*')):
        if path.is_dir() or path.is_symlink():
            continue
        relative = path.relative_to(app_root).as_posix()
        try:
            with path.open('rb') as handle:
                head = handle.read(8)
        except OSError as error:
            die('cannot read %s: %s' % (relative, error))
        kind = macho_kind(head)
        if kind is None:
            continue
        if kind in ('thin32', 'thin64-be'):
            skipped.append('%s (%s, not 64-bit little-endian)' % (relative, kind))
            continue
        if kind == 'fat':
            try:
                fat_slices(path.read_bytes())
            except DaguError as error:
                # 0xcafebabe is also the Java class-file magic: not code this installer carries.
                skipped.append('%s (fat magic but not a fat Mach-O: %s)' % (relative, error))
                continue
        paths.append(relative)
    return paths, skipped


# --------------------------------------------------------------------------------------------------
# Manifest (dagu-diagd contract)
# --------------------------------------------------------------------------------------------------
def build_manifest(app_root, bundle_id, executable, records):
    """{bundle_id, app_name, files:[{path,mode,sha256}], cdhashes:[{path,cdhash,category:0}]}."""
    macho_paths = {record['path'] for record in records}
    if executable not in macho_paths:
        die('%s: the main executable is not a signed Mach-O image' % executable)
    files = []
    for path in sorted(app_root.rglob('*')):
        if path.is_dir() or path.is_symlink():
            continue
        relative = path.relative_to(app_root).as_posix()
        mode = 0o755 if relative in macho_paths else 0o644
        os.chmod(path, mode)
        actual = path.stat().st_mode & 0o777
        if actual != mode:
            die('%s: mode is %04o after chmod, expected %04o' % (relative, actual, mode))
        files.append({'path': relative, 'mode': mode, 'sha256': sha256(path.read_bytes())})
    best = primary_records(records)
    cdhashes = [{'path': relative, 'cdhash': best[relative]['cdhash'], 'category': 0}
                for relative in sorted(best)]
    app_name = app_root.name[:-4] if app_root.name.endswith('.app') else app_root.name
    return {'bundle_id': bundle_id, 'app_name': app_name,
            'files': files, 'cdhashes': cdhashes}


def validate_manifest(manifest, app_root):
    """Self-test/diagnostic gate: manifest keys, modes and sha256 values match the tree on disk."""
    if set(manifest) != {'bundle_id', 'app_name', 'files', 'cdhashes'}:
        die('manifest keys are %s' % sorted(manifest))
    if not manifest['files']:
        die('manifest lists no files')
    for entry in manifest['files']:
        if set(entry) != {'path', 'mode', 'sha256'}:
            die('manifest file entry keys are %s' % sorted(entry))
        if entry['mode'] not in (0o755, 0o644):
            die('%s: mode %r is not 0755/0644' % (entry['path'], entry['mode']))
        if not re.fullmatch(r'[0-9a-f]{64}', entry['sha256']):
            die('%s: sha256 %r is not 64 hex chars' % (entry['path'], entry['sha256']))
        path = app_root / entry['path']
        if not path.is_file():
            die('%s: listed but missing from the bundle' % entry['path'])
        if sha256(path.read_bytes()) != entry['sha256']:
            die('%s: sha256 disagrees with the file on disk' % entry['path'])
        if path.stat().st_mode & 0o777 != entry['mode']:
            die('%s: on-disk mode is %04o, manifest says %04o'
                % (entry['path'], path.stat().st_mode & 0o777, entry['mode']))
    for entry in manifest['cdhashes']:
        if set(entry) != {'path', 'cdhash', 'category'}:
            die('manifest cdhash entry keys are %s' % sorted(entry))
        if entry['category'] != 0:
            die('%s: category %r is not 0' % (entry['path'], entry['category']))
        if not re.fullmatch(r'[0-9a-f]{40}', entry['cdhash']):
            die('%s: cdhash %r is not 40 hex chars' % (entry['path'], entry['cdhash']))
        if entry['path'] not in {item['path'] for item in manifest['files']}:
            die('%s: cdhash for a file the manifest does not list' % entry['path'])
    return manifest


# --------------------------------------------------------------------------------------------------
# AFC bridge: run one job through the pymobiledevice3 venv interpreter
# --------------------------------------------------------------------------------------------------
def find_pmd3():
    for candidate in PMD3_CANDIDATES:
        if candidate and Path(candidate).is_file() and os.access(candidate, os.X_OK):
            return Path(candidate)
    found = shutil.which('pymobiledevice3')
    return Path(found) if found else None


def find_iproxy():
    for candidate in IPROXY_CANDIDATES:
        if candidate and Path(candidate).is_file() and os.access(candidate, os.X_OK):
            return candidate
    return shutil.which('iproxy')


def venv_python(pmd3):
    """The interpreter that owns the pymobiledevice3 CLI (AfcService must be importable there)."""
    for name in ('python3', 'python'):
        candidate = Path(pmd3).parent / name
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
    return sys.executable


def afc_job(job, udid=None):
    """Run one AFC operation through pymobiledevice3 and return its JSON result."""
    pmd3 = find_pmd3()
    if pmd3 is None:
        die('pymobiledevice3 not found; set USB_PMD3=/path/to/pmd3-venv/bin/pymobiledevice3 '
            '(tried %s)' % ', '.join(str(part) for part in PMD3_CANDIDATES if part))
    workdir = Path(tempfile.mkdtemp(prefix='dagu-install-job-'))
    job_path = workdir / 'job.json'
    job_path.write_text(json.dumps({**job, 'udid': udid or ''}), encoding='utf-8')
    try:
        result = subprocess.run([venv_python(pmd3), '-c', AFC_WORKER, str(job_path)],
                                capture_output=True, text=True)
    finally:
        shutil.rmtree(workdir, ignore_errors=True)
    lines = [line for line in (result.stdout or '').splitlines() if line.strip()]
    payload = None
    if lines:
        try:
            payload = json.loads(lines[-1])
        except ValueError:
            payload = None
    if not isinstance(payload, dict):
        detail = ((result.stdout or '') + (result.stderr or '')).strip()
        die('AFC %s returned no JSON answer:\n%s' % (job['op'], detail or '(no output)'))
    if not payload.get('ok'):
        detail = str(payload.get('error') or 'unknown error')
        if 'No device' in detail or 'no device' in detail or 'usbmux' in detail.lower():
            die('no usable device over usbmux (plug the iPad in, unlock it and trust this Mac)\n'
                + detail)
        die('AFC %s failed: %s' % (job['op'], detail))
    return payload


# --------------------------------------------------------------------------------------------------
# HTTP + iproxy tunnel to dagu-diagd
# --------------------------------------------------------------------------------------------------
def probe_health(port, timeout=2.0):
    """GET /api/health through an existing tunnel; None when nothing answers."""
    url = 'http://127.0.0.1:%d/api/health' % port
    try:
        with urllib.request.urlopen(url, timeout=timeout) as response:
            return json.loads(response.read().decode('utf-8', 'replace'))
    except (urllib.error.URLError, OSError, ValueError):
        return None


def http_request(port, method, path, payload=None, timeout=30.0):
    """(status, parsed_json_or_None, raw_bytes) for one HTTP round trip to the daemon."""
    url = 'http://127.0.0.1:%d%s' % (port, path)
    data = None
    if payload is not None:
        data = json.dumps(payload).encode('utf-8')
    request = urllib.request.Request(url, data=data, method=method)
    if data is not None:
        request.add_header('Content-Type', 'application/json')
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            raw = response.read()
            status = response.status
    except urllib.error.HTTPError as error:
        raw = error.read() or b''
        status = error.code
    except (urllib.error.URLError, OSError) as error:
        die('cannot reach dagu-diagd on 127.0.0.1:%d: %s\n'
            'hint: run `dagu-install.py list` first (it brings the tunnel up), or start '
            '`_work/tools/monitor/dagu-diagctl proxy`' % (port, error))
    parsed = None
    if raw:
        try:
            parsed = json.loads(raw.decode('utf-8', 'replace'))
        except ValueError:
            parsed = None
    return status, parsed, raw


def stop_process(process):
    if process is None:
        return
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                pass


def ensure_device_channel(port, udid=None, timeout=15.0):
    """Return (iproxy process we spawned or None, health). Only our own iproxy is ever stopped."""
    health = probe_health(port)
    if isinstance(health, dict) and health.get('ok'):
        return None, health
    # launchd only runs dagu-diagd while diag/enable exists: (re)create it over AFC first.
    afc_job({'op': 'enable'}, udid)
    iproxy = find_iproxy()
    if iproxy is None:
        die('iproxy not found; install libimobiledevice (`brew install libimobiledevice`) or set '
            'IPROXY=/path/to/iproxy')
    process = subprocess.Popen([iproxy, str(port), str(DEVICE_PORT)],
                               stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    deadline = time.monotonic() + timeout
    spawn_error = None
    while time.monotonic() < deadline:
        health = probe_health(port)
        if isinstance(health, dict) and health.get('ok'):
            if process is not None and process.poll() is not None:
                stop_process(process)       # another forwarder already owned the port
                process = None
            return process, health
        if process is not None and process.poll() is not None:
            spawn_error = (process.stderr.read() if process.stderr else '').strip()
            stop_process(process)
            process = None
            # The port may already be forwarded by another process (dagu-diagctl, a previous
            # run); keep probing for the daemon before giving up.
        time.sleep(0.25)
    stop_process(process)
    if spawn_error is not None:
        die('could not open a tunnel to the device: iproxy %d -> %d failed\n%s\n'
            'hint: another forwarder may already own port %d; pick a free --port'
            % (port, DEVICE_PORT, spawn_error or '(no output)', port))
    die('dagu-diagd did not answer on 127.0.0.1:%d/api/health within %.0f s\n'
        'hint: the daemon only runs while diag/enable exists (the flag was just created); '
        'check the device-side launchd log' % (port, timeout))


# --------------------------------------------------------------------------------------------------
# HTTP payload helpers
# --------------------------------------------------------------------------------------------------
def install_body(bundle_id, stage, overwrite, tc_type):
    body = {'bundle_id': bundle_id, 'stage': stage, 'overwrite': bool(overwrite),
            'tc_type': int(tc_type)}
    encoded = json.dumps(body).encode('utf-8')
    if len(encoded) >= MAX_INSTALL_BODY:
        die('install request body is %d B, the daemon only reads < %d B'
            % (len(encoded), MAX_INSTALL_BODY))
    return body, len(encoded)


def pick(mapping, *keys, default=None):
    if not isinstance(mapping, dict):
        return default
    for key in keys:
        if key in mapping:
            return mapping[key]
    return default


def response_error(response):
    return pick(response, 'error', 'message', 'detail', default=None)


def normalize_remote(remote):
    """AFC-relative POSIX path under /var/mobile/Media."""
    cleaned = str(remote).strip().replace('\\', '/').lstrip('/')
    parts = [part for part in cleaned.split('/') if part not in ('', '.')]
    if not parts:
        die('--remote must name a file under /var/mobile/Media')
    if any(part == '..' for part in parts):
        die('--remote must not contain ".."')
    if len(cleaned) > 400:
        die('--remote is longer than 400 characters')
    return '/'.join(parts)


def cell(value):
    if value is None:
        return '-'
    if isinstance(value, bool):
        return 'yes' if value else 'no'
    if isinstance(value, (list, dict)):
        text = json.dumps(value, ensure_ascii=False, separators=(',', ':'))
    else:
        text = str(value)
    text = text.replace('\n', ' ')
    return text if len(text) <= 64 else text[:61] + '...'


def render_apps(apps):
    """Plain table of /api/app/list entries, columns chosen from the keys actually present."""
    if not apps:
        return '(no apps installed)'
    preferred = ('bundle_id', 'app_name', 'name', 'version', 'path', 'registered', 'tc_state',
                 'cdhashes')
    columns = [key for key in preferred if any(key in app for app in apps)]
    if not columns:
        columns = sorted({key for app in apps for key in app})
    rows = [[cell(app.get(column)) for column in columns] for app in apps]
    widths = [len(column) for column in columns]
    for row in rows:
        widths = [max(width, len(value)) for width, value in zip(widths, row)]
    lines = ['  '.join(column.ljust(width) for column, width in zip(columns, widths)).rstrip()]
    lines.append('  '.join('-' * width for width in widths))
    for row in rows:
        lines.append('  '.join(value.ljust(width)
                               for value, width in zip(row, widths)).rstrip())
    return '\n'.join(lines)


# --------------------------------------------------------------------------------------------------
# Subcommands
# --------------------------------------------------------------------------------------------------
def cmd_install(args):
    check_port(args.port)
    tc_type = parse_tc_type(args.tc_type)
    source = Path(args.path).expanduser()
    if not source.exists():
        die('%s: no such file or directory' % source)
    workdir = Path(tempfile.mkdtemp(prefix='dagu-install-'))
    keep_work = bool(args.keep_work)
    process = None
    done = False
    try:
        app_root = prepare_bundle(source, workdir)
        info, bundle_id, executable = validate_bundle(app_root)
        normalize_info_plist(app_root)
        entitlements_path, entitlements = prepare_entitlements(args.entitlements, workdir)

        say('bundle', '%s (%s, executable %s)' % (app_root.name, bundle_id, executable))
        macho_paths, skipped = list_macho(app_root)       # before signing: which files are code
        signed = sign_embedded(app_root, macho_paths, executable)
        sign_app_bundle(app_root, bundle_id, entitlements_path)
        records, skipped = scan_bundle(app_root)          # after signing: CDHashes are readable
        cross_check(app_root, records, executable, bundle_id, entitlements)
        manifest = build_manifest(app_root, bundle_id, executable, records)
        validate_manifest(manifest, app_root)
        manifest_path = workdir / 'manifest.json'
        write_json(manifest_path, manifest)

        total_bytes = sum((app_root / entry['path']).stat().st_size for entry in manifest['files'])

        say('sign', '%d embedded (%s) + bundle, codesign --verify --strict OK'
            % (len(signed), ', '.join(os.path.basename(part.rstrip('/')) for part in signed) or '-'))
        say('cdhash', '%d code directories, every CodeDirectory page size %d'
            % (len(manifest['cdhashes']), PAGE_SIZE))
        say('manifest', '%d files, %s, modes 0755 x %d / 0644 x %d'
            % (len(manifest['files']), human_size(total_bytes),
               sum(1 for item in manifest['files'] if item['mode'] == 0o755),
               sum(1 for item in manifest['files'] if item['mode'] == 0o644)))
        for warning in skipped:
            say('warn', 'skipping non-code Mach-O lookalike: %s' % warning)

        process, health = ensure_device_channel(args.port, args.udid)
        stage = '%s/%s' % (AFC_STAGE_ROOT, bundle_id)
        pushed = afc_job({'op': 'stage', 'local': str(app_root), 'remote': stage,
                          'wipe': True,
                          'extra_files': [{'local': str(manifest_path),
                                           'remote': stage + '/manifest.json'}]},
                         args.udid)
        body, body_bytes = install_body(bundle_id, stage, not args.no_overwrite, tc_type)
        status, response, _raw = http_request(args.port, 'POST', '/api/app/install', body,
                                              timeout=300.0)
        if status != 200 or not isinstance(response, dict) or response.get('ok') is False:
            detail = response_error(response) or 'HTTP %s without a JSON body' % status
            say('error', 'device refused the install: %s' % detail)
            if isinstance(response, dict) and set(response) - {'ok', 'error', 'message', 'detail'}:
                say('device', json.dumps(response, ensure_ascii=False, sort_keys=True))
            say('stage', '%s kept on the device (%d files) for debugging'
                % (stage, pushed['files'] + pushed['extra']))
            say('hint', 'the staging tree is not deleted on failure; re-run after fixing the bundle')
            done = False
            return 1

        installed = pick(response, 'path', 'install_path', 'installed_path', 'app_path')
        registered = pick(response, 'registered', 'tc_registered', 'register_ok')
        injected = pick(response, 'cdhashes', 'injected_cdhashes', 'cdhash_count',
                        'registered_cdhashes')
        injected_count = len(injected) if isinstance(injected, list) else injected
        print()
        say('install', 'the device registered the bundle (POST /api/app/install ok)')
        say('bundle', bundle_id)
        say('path', installed if installed else '(daemon reported no install path)')
        say('cdhash', '%s injected (%d from the manifest)'
            % (injected_count if injected_count is not None else len(manifest['cdhashes']),
               len(manifest['cdhashes'])))
        say('status', 'registered' if registered else ('registered=no' if registered is False
                                                       else 'registered (not reported)'))
        say('stage', '%s (%d files, %s)' % (stage, pushed['files'] + pushed['extra'],
                                            human_size(pushed['bytes'])))
        say('tc_type', '0x%02x' % tc_type)
        say('device', 'dagu-diagd pid %s, version %s, uptime %ss'
            % (health.get('pid'), health.get('version'), health.get('uptime_s')))
        say('request', 'POST /api/app/install %d B' % body_bytes)
        done = True
        return 0
    finally:
        stop_process(process)
        if done and not keep_work:
            shutil.rmtree(workdir, ignore_errors=True)
        else:
            say('work', 'local bundle kept at %s' % workdir)


def cmd_uninstall(args):
    check_port(args.port)
    bundle_id = args.bundle_id
    if not BUNDLE_ID_RE.match(bundle_id):
        die('%s: not a plausible bundle identifier' % bundle_id)
    process, health = ensure_device_channel(args.port, args.udid)
    try:
        status, response, _raw = http_request(args.port, 'POST', '/api/app/uninstall',
                                              {'bundle_id': bundle_id}, timeout=120.0)
    finally:
        stop_process(process)
    if status != 200 or not isinstance(response, dict) or response.get('ok') is False:
        detail = response_error(response) or 'HTTP %s without a JSON body' % status
        say('error', 'device refused the uninstall: %s' % detail)
        return 1
    say('uninstall', bundle_id)
    removed = pick(response, 'removed', 'deleted', 'unregistered')
    say('status', 'removed' if removed in (None, True) else str(removed))
    path = pick(response, 'path', 'install_path')
    if path:
        say('path', str(path))
    say('device', 'dagu-diagd pid %s, version %s' % (health.get('pid'), health.get('version')))
    return 0


def cmd_list(args):
    check_port(args.port)
    process, health = ensure_device_channel(args.port, args.udid)
    try:
        status, response, raw = http_request(args.port, 'GET', '/api/app/list', timeout=60.0)
    finally:
        stop_process(process)
    if status != 200 or not isinstance(response, dict) or response.get('ok') is False:
        if response is None and raw:
            print(raw.decode('utf-8', 'replace'))
            return 1
        detail = response_error(response) or 'HTTP %s without a JSON body' % status
        say('error', 'GET /api/app/list failed: %s' % detail)
        return 1
    apps = pick(response, 'apps', 'items', 'list', 'applications', default=None)
    if apps is None:
        apps = []
    if not isinstance(apps, list):
        say('error', '/api/app/list returned %r, expected a list' % type(apps).__name__)
        return 1
    say('device', 'dagu-diagd pid %s, version %s, %d app(s)'
        % (health.get('pid'), health.get('version'), len(apps)))
    print(render_apps(apps))
    return 0


def validate_config(path):
    """Strict JSON syntax gate for push-config; returns (source, raw bytes). Never touches USB."""
    source = Path(path).expanduser()
    if not source.is_file():
        die('%s: no such file' % source)
    raw = source.read_bytes()
    try:
        json.loads(raw.decode('utf-8'))
    except UnicodeDecodeError as error:
        die('%s: not valid UTF-8: %s' % (source, error))
    except ValueError as error:
        die('%s: not valid JSON: %s' % (source, error))
    return source, raw


def cmd_push_config(args):
    remote = normalize_remote(args.remote)
    source, raw = validate_config(args.config)
    payload = afc_job({'op': 'push', 'local': str(source), 'remote': remote}, args.udid)
    device_bytes = payload.get('device_bytes')
    if isinstance(device_bytes, int) and device_bytes != len(raw):
        die('%s: device holds %d bytes, expected %d' % (remote, device_bytes, len(raw)))
    say('config', '%s (%s)' % (remote, human_size(len(raw))))
    say('pushed', 'ok -> %s' % payload.get('remote', DEVICE_MEDIA + '/' + remote))
    say('next', 'the app re-reads it within 0.5 s; no restart, no reinstall')
    return 0


# --------------------------------------------------------------------------------------------------
# Offline self-test: real codesign / plutil / Mach-O / manifest, a fake device, no USB at all
# --------------------------------------------------------------------------------------------------
def synthetic_signed_image(page_shift, identifier='com.dagu.synthetic'):
    """A structurally valid signed thin Mach-O -- used to prove the page-size gate refuses."""
    encoded_identifier = identifier.encode() + b'\0'
    hash_offset = 44 + len(encoded_identifier)          # header, identifier, then the hash slots
    cd_length = hash_offset + 32
    cd = struct.pack('>IIIIIIIIIBBBB',
                     CSMAGIC_CODEDIRECTORY, cd_length, 0x20400, 2,
                     hash_offset, 44, 0, 1, 0x1000,
                     32, CS_HASH_SHA256, 0, page_shift)
    cd += struct.pack('>I', 0)                          # spare2 completes the 44-byte header
    cd += encoded_identifier
    cd += bytes(32)
    superblob_length = 12 + 8 + len(cd)
    superblob = struct.pack('>III', CSMAGIC_EMBEDDED_SIGNATURE, superblob_length, 1)
    superblob += struct.pack('>II', CS_SLOT_CODE_DIRECTORY, 20)
    superblob += cd
    dataoff = 32 + 16
    image = struct.pack('<IIIIIIII', MH_MAGIC_64, CPU_TYPE_ARM64, 0, MH_EXECUTE, 1, 16, 0, 0)
    image += struct.pack('<IIII', LC_CODE_SIGNATURE, 16, dataoff, len(superblob))
    return image + superblob


def self_test():
    """Host test: signing, CodeDirectory readback, manifest, ipa handling, push-config gate."""
    checks = 0

    def check(condition, message):
        nonlocal checks
        checks += 1
        if not condition:
            die('self-test FAILED (%d checks): %s' % (checks, message))

    def refuses(action, message):
        nonlocal checks
        checks += 1
        try:
            action()
        except SystemExit:
            return
        die('self-test FAILED (%d checks): %s' % (checks, message))

    print('self-test: dagu-install offline (no device, no USB, no network)')

    # 1. Host toolchain.
    clang = require_host_tool('clang')
    require_host_tool('codesign')
    require_host_tool('plutil')
    check(bool(clang), 'clang is missing')

    workdir = Path(tempfile.mkdtemp(prefix='dagu-install-selftest-'))
    try:
        app_root = workdir / 'MyApp.app'
        frameworks = app_root / 'Frameworks'
        frameworks.mkdir(parents=True)

        (workdir / 'main.c').write_text('int main(void){return 0;}\n')
        (workdir / 'lib.c').write_text('int dagu_probe(void){return 42;}\n')

        # 2. A minimal bundle: arm64 static executable, a dylib and a framework (both native-arch
        #    so this runs on Intel and Apple Silicon hosts alike).
        executable_rel = 'MyApp'
        # -platform_version matters: without it codesign sees no platform and signs SHA-1 only
        # (a hash type the trust-cache path does not use), so the readback would be unrepresentative.
        arm64 = run_tool([clang, '-target', 'arm64-apple-ios17.0', '-nostdlib', '-static',
                          '-Wl,-e,_main', '-Wl,-platform_version,ios,17.0,17.0',
                          '-O2', '-g0', '-o', str(app_root / executable_rel),
                          str(workdir / 'main.c')])
        used_arm64 = arm64.returncode == 0
        if not used_arm64:
            must_run([clang, '-O2', '-g0', '-o', str(app_root / executable_rel),
                      str(workdir / 'main.c')])
        must_run([clang, '-O2', '-g0', '-dynamiclib', '-o', str(frameworks / 'libdagu.dylib'),
                  str(workdir / 'lib.c')])
        kit = frameworks / 'DaguKit.framework'
        kit.mkdir()
        must_run([clang, '-O2', '-g0', '-dynamiclib', '-o', str(kit / 'DaguKit'),
                  str(workdir / 'lib.c')])
        (kit / 'Info.plist').write_bytes(plistlib.dumps(
            {'CFBundleIdentifier': 'com.dagu.selftest.kit', 'CFBundleExecutable': 'DaguKit',
             'CFBundlePackageType': 'FMWK'}))
        (app_root / 'Resources').mkdir()
        (app_root / 'Resources' / 'data.json').write_text('{"probe":true}\n')
        (app_root / 'Info.plist').write_bytes(plistlib.dumps(
            {'CFBundleIdentifier': 'com.dagu.selftest', 'CFBundleExecutable': executable_rel,
             'CFBundleName': 'MyApp', 'CFBundlePackageType': 'APPL',
             'MinimumOSVersion': '17.0', 'CFBundleSupportedPlatforms': ['iPhoneOS'],
             'UIDeviceFamily': [2]}))
        check((app_root / executable_rel).is_file(), 'the test executable was not built')
        print('self-test: bundle MyApp.app (%s executable, 4 payload files)'
              % ('arm64' if used_arm64 else 'host'))

        # 3. Info.plist conversion + validation.
        info, bundle_id, executable = validate_bundle(app_root)
        check(bundle_id == 'com.dagu.selftest', 'CFBundleIdentifier not read back')
        check(executable == executable_rel, 'CFBundleExecutable not read back')
        normalize_info_plist(app_root)
        plist_bytes = (app_root / 'Info.plist').read_bytes()
        check(plist_bytes.startswith(b'bplist00'), 'Info.plist is not a binary plist')
        check((app_root / 'Info.plist').stat().st_mode & 0o777 == 0o644,
              'Info.plist is not 0644 after conversion')
        check(isinstance(plistlib.loads(plist_bytes), dict), 'Info.plist does not round-trip')

        # 4. Entitlements (the default no-container plist) and the signing chain.
        entitlements_path, entitlements = prepare_entitlements(None, workdir)
        check(entitlements == DEFAULT_ENTITLEMENTS, 'default entitlements are not the pinned key')
        pre_paths, pre_skipped = list_macho(app_root)
        check(not pre_skipped, 'a payload file was misread as Mach-O: %s' % pre_skipped)
        signed = sign_embedded(app_root, pre_paths, executable)
        check(len(signed) == 2, 'expected 2 embedded artifacts, signed %d: %s'
              % (len(signed), signed))
        sign_app_bundle(app_root, bundle_id, entitlements_path)
        must_run(['codesign', '--verify', '--strict', str(app_root)])
        records, skipped = scan_bundle(app_root)
        check(not skipped, 'a Mach-O was skipped after signing: %s' % skipped)
        check(len(records) == 3, 'expected 3 signed images, found %d' % len(records))
        for record in records:
            check(record['page_size'] == PAGE_SIZE,
                  '%s (%s): page size %d' % (record['path'], record['arch'], record['page_size']))
            check(re.fullmatch(r'[0-9a-f]{40}', record['cdhash']) is not None,
                  '%s: CDHash is not 40 hex chars' % record['path'])
            check(record['identifier'] != '', '%s: empty CodeDirectory identifier' % record['path'])
        display = cross_check(app_root, records, executable, bundle_id, entitlements)
        main_record = primary_records(records)[executable]
        check(main_record['cdhash'] in display, 'codesign --display disagrees with the file')
        check('Page size=4096' in display, 'codesign reports a page size other than 4096')
        signed_keys = signed_entitlements(app_root)
        check(signed_keys.get('com.apple.private.security.no-container') is True,
              'the signed entitlements lost the no-container key')
        check(len(main_record['cdhash']) == 40, 'the main CDHash is not 20 bytes')

        # 5. Manifest: contract keys, modes, sha256 and cdhashes.
        manifest = build_manifest(app_root, bundle_id, executable, records)
        validate_manifest(manifest, app_root)
        check(set(manifest) == {'bundle_id', 'app_name', 'files', 'cdhashes'},
              'manifest top-level keys drift')
        check(manifest['bundle_id'] == bundle_id, 'manifest bundle_id drift')
        check(manifest['app_name'] == 'MyApp', 'manifest app_name is not the .app stem')
        modes = {entry['path']: entry['mode'] for entry in manifest['files']}
        payload = ['Info.plist', executable_rel, 'Frameworks/libdagu.dylib',
                   'Frameworks/DaguKit.framework/DaguKit',
                   'Frameworks/DaguKit.framework/Info.plist', 'Resources/data.json']
        on_disk = [path for path in app_root.rglob('*') if path.is_file()]
        check(len(modes) == len(on_disk),
              'manifest lists %d files, the bundle holds %d' % (len(modes), len(on_disk)))
        check(all(item in modes for item in payload),
              'the manifest lost a payload file: %s'
              % [item for item in payload if item not in modes])
        check(any(item.startswith('_CodeSignature/') for item in modes),
              'the manifest does not list the app seal (_CodeSignature)')
        for relative in (executable_rel, 'Frameworks/libdagu.dylib',
                         'Frameworks/DaguKit.framework/DaguKit'):
            check(modes.get(relative) == 0o755, '%s is not 0755 in the manifest' % relative)
        for relative in ('Info.plist', 'Resources/data.json',
                         'Frameworks/DaguKit.framework/Info.plist'):
            check(modes.get(relative) == 0o644, '%s is not 0644 in the manifest' % relative)
        check({item['path'] for item in manifest['cdhashes']} == set(
            [executable_rel, 'Frameworks/libdagu.dylib', 'Frameworks/DaguKit.framework/DaguKit']),
            'manifest cdhashes do not cover exactly the signed images')
        check(all(item['category'] == 0 for item in manifest['cdhashes']),
              'manifest cdhash category is not 0')
        write_json(workdir / 'manifest.json', manifest)
        reloaded = json.loads((workdir / 'manifest.json').read_text())
        check(reloaded == manifest, 'manifest.json does not round-trip through JSON')
        check(len(manifest['files']) == len(modes), 'manifest file count drift')
        print('self-test: manifest %d files, %d cdhashes, sha256 verified'
              % (len(manifest['files']), len(manifest['cdhashes'])))

        # 6. Refusals: the gates must say no.
        refuses(lambda: validate_bundle(workdir / 'Nope.app'),
                'an app bundle without Info.plist is accepted')

        broken = workdir / 'Broken.app'
        broken.mkdir()
        (broken / 'Info.plist').write_bytes(plistlib.dumps(
            {'CFBundleIdentifier': '', 'CFBundleExecutable': 'Broken'}))
        refuses(lambda: validate_bundle(broken), 'an empty CFBundleIdentifier is accepted')

        (broken / 'Info.plist').write_bytes(plistlib.dumps(
            {'CFBundleIdentifier': 'com.dagu.broken', 'CFBundleExecutable': 'Missing'}))
        refuses(lambda: validate_bundle(broken),
                'a CFBundleExecutable that does not exist is accepted')

        refuses(lambda: code_signature_records(b'not a mach-o at all, just bytes', 'x'),
                'a non-Mach-O buffer is accepted as code')
        refuses(lambda: scan_bundle(workdir / 'Nope.app'),
                'scanning a missing bundle is accepted')

        synthetic = synthetic_signed_image(12)
        synthetic_records = code_signature_records(synthetic, 'synthetic')
        check(synthetic_records[0]['page_size'] == 4096, 'a 4 KiB synthetic image is misread')
        sixteen = synthetic_signed_image(14)
        sixteen_records = code_signature_records(sixteen, 'synthetic')
        check(sixteen_records[0]['page_size'] == 16384, 'a 16 KiB synthetic image is misread')
        refuses(lambda: require_page_size('synthetic', sixteen_records[0]),
                'a 16 KiB CodeDirectory page size is accepted')
        naive = workdir / 'Unsigned.app'
        naive.mkdir()
        (naive / 'Info.plist').write_bytes(plistlib.dumps(
            {'CFBundleIdentifier': 'com.dagu.unsigned', 'CFBundleExecutable': 'Main'}))
        (naive / 'Main').write_bytes(synthetic[:32] + struct.pack('>I', 0) * 8)
        refuses(lambda: scan_bundle(naive), 'an unsigned Mach-O image is accepted')

        # 7. .ipa round trip, including the zip-slip gate.
        layout = workdir / 'ipa-root'
        (layout / 'Payload').mkdir(parents=True)
        shutil.copytree(app_root, layout / 'Payload' / 'MyApp.app')
        ipa_path = workdir / 'MyApp.ipa'
        with zipfile.ZipFile(ipa_path, 'w', zipfile.ZIP_DEFLATED) as archive:
            for path in sorted(layout.rglob('*')):
                if path.is_file():
                    archive.write(path, path.relative_to(layout).as_posix())
        unpacked = workdir / 'ipa-out'
        expected_files = len([path for path in app_root.rglob('*') if path.is_file()])
        count = extract_ipa(ipa_path, unpacked)
        extracted_app = unpacked / 'Payload' / 'MyApp.app'
        check(count == expected_files, 'ipa extraction copied %d files, expected %d'
              % (count, expected_files))
        info2, bundle_id2, executable2 = validate_bundle(extracted_app)
        check(bundle_id2 == bundle_id, 'ipa round-trip changed the bundle identifier')
        check((extracted_app / executable2).read_bytes() == (app_root / executable).read_bytes(),
              'ipa round-trip changed the executable bytes')
        check(sha256((extracted_app / 'Info.plist').read_bytes())
              == sha256((app_root / 'Info.plist').read_bytes()),
              'ipa round-trip changed Info.plist')

        hostile = workdir / 'hostile.ipa'
        with zipfile.ZipFile(hostile, 'w') as archive:
            archive.writestr('../escaped.txt', 'nope')
        refuses(lambda: extract_ipa(hostile, workdir / 'hostile-out'),
                'a zip-slip archive member is extracted')

        # 8. push-config: strict JSON syntax gate and remote path normalization.
        good = workdir / 'config.json'
        good.write_text('{"schema":"dagu.app-config/1","poll_ms":500,"x":[1,2,3]}\n')
        check(isinstance(json.loads(validate_config(good)[1]), dict), 'valid JSON was rejected')
        bad = workdir / 'broken.json'
        bad.write_text('{"schema": "dagu.app-config/1",\n')
        refuses(lambda: validate_config(bad), 'invalid JSON was accepted')
        refuses(lambda: validate_config(workdir / 'missing.json'),
                'a missing config file is accepted')
        check(normalize_remote('diag/app-config.json') == 'diag/app-config.json',
              'a plain remote path was rewritten')
        check(normalize_remote('/diag//app-config.json') == 'diag/app-config.json',
              'a leading slash / double slash was not normalized')
        check(normalize_remote('./diag/./app-config.json') == 'diag/app-config.json',
              'dot components were not normalized')
        refuses(lambda: normalize_remote('../etc/passwd'), 'a ".." remote path is accepted')
        refuses(lambda: normalize_remote('/'), 'an empty remote path is accepted')

        # 9. Install request body stays under the daemon's 2048 B read window.
        body, body_bytes = install_body('com.dagu.selftest', 'diag/_stage/com.dagu.selftest',
                                        True, DEFAULT_TC_TYPE)
        check(body_bytes < MAX_INSTALL_BODY, 'the install body is %d B' % body_bytes)
        check(set(body) == {'bundle_id', 'stage', 'overwrite', 'tc_type'},
              'install body keys drift')
        check(body['tc_type'] == 16 and body['overwrite'] is True,
              'install body values drift')
        check(json.loads(json.dumps(body)) == body, 'install body does not round-trip')

        # 10. /api/app/list table rendering.
        table = render_apps([{'bundle_id': 'com.dagu.selftest', 'app_name': 'MyApp',
                              'path': '/Applications/MyApp.app', 'registered': True,
                              'cdhashes': 3, 'version': '1'}])
        for fragment in ('bundle_id', 'com.dagu.selftest', 'MyApp', 'yes'):
            check(fragment in table, 'the app table lost %r' % fragment)
        check(render_apps([]) == '(no apps installed)', 'the empty app table is not clean')
        print('self-test: push-config, install body and app table gates verified')

        # 11. Tunnel reuse: an answering /api/health is adopted as-is -- no AFC, no iproxy, no
        #     device touched (the fake daemon is a loopback HTTP server inside this test).
        class HealthHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = b'{"ok":true,"pid":7,"version":"selftest","uptime_s":1}'
                self.send_response(200)
                self.send_header('Content-Type', 'application/json')
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args):
                return

        server = http.server.HTTPServer(('127.0.0.1', 0), HealthHandler)
        fake_port = server.server_address[1]
        serving = threading.Thread(target=server.serve_forever, daemon=True)
        serving.start()
        try:
            adopted_process, adopted_health = ensure_device_channel(fake_port)
            check(adopted_process is None, 'a live tunnel was replaced instead of reused')
            check(adopted_health.get('ok') is True, 'the health payload was not parsed')
            check(adopted_health.get('version') == 'selftest', 'the health payload lost fields')
        finally:
            server.shutdown()
            server.server_close()
            serving.join(timeout=3)
        check(probe_health(fake_port, timeout=0.5) is None,
              'a closed port still answers /api/health')
        print('self-test: tunnel reuse and health probe verified')

        print('self-test: ALL PASS (%d checks: signing, CodeDirectory, manifest, ipa, config)'
              % checks)
        return 0
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


# --------------------------------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------------------------------
def build_parser():
    parser = argparse.ArgumentParser(
        prog='dagu-install.py',
        description='Sign, stage and install dagu diag apps over USB (pymobiledevice3 + iproxy).',
        epilog='Device side: diag/_stage/<bundle_id> -> POST 127.0.0.1:<port>/api/app/install. '
               'The bundle you pass is never modified: it is copied into a temp directory first.')
    parser.add_argument('--self-test', '--test', dest='self_test', action='store_true',
                        help='offline host test: real codesign/plutil/Mach-O/manifest checks')
    subparsers = parser.add_subparsers(dest='command', metavar='{install,uninstall,list,push-config}')

    install = subparsers.add_parser('install', help='sign, stage and install a .app or .ipa')
    install.add_argument('path', help='MyApp.app bundle or MyApp.ipa archive')
    install.add_argument('--no-overwrite', action='store_true',
                         help='refuse to replace an app that is already registered')
    install.add_argument('--tc-type', default='0x%02x' % DEFAULT_TC_TYPE,
                         help='trust-cache type sent to the daemon (default 0x10)')
    install.add_argument('--port', type=int, default=DEFAULT_PORT,
                         help='local tunnel port (default %d -> device %d)'
                              % (DEFAULT_PORT, DEVICE_PORT))
    install.add_argument('--entitlements', default=None,
                         help='entitlements plist to sign with (default: no-container only)')
    install.add_argument('--udid', default=None, help='device UDID (default: the only device)')
    install.add_argument('--keep-work', action='store_true',
                         help='keep the temporary signed bundle after a successful install')

    uninstall = subparsers.add_parser('uninstall', help='unregister an installed app')
    uninstall.add_argument('bundle_id', help='CFBundleIdentifier to remove')
    uninstall.add_argument('--port', type=int, default=DEFAULT_PORT,
                           help='local tunnel port (default %d)' % DEFAULT_PORT)
    uninstall.add_argument('--udid', default=None, help='device UDID')

    listing = subparsers.add_parser('list', help='list installed apps')
    listing.add_argument('--port', type=int, default=DEFAULT_PORT,
                         help='local tunnel port (default %d)' % DEFAULT_PORT)
    listing.add_argument('--udid', default=None, help='device UDID')

    config = subparsers.add_parser('push-config',
                                   help='validate a JSON config and push it over AFC')
    config.add_argument('config', help='local JSON file')
    config.add_argument('--remote', default=DEFAULT_CONFIG_REMOTE,
                        help='path under /var/mobile/Media (default %s)' % DEFAULT_CONFIG_REMOTE)
    config.add_argument('--udid', default=None, help='device UDID')
    return parser


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.self_test:
        if args.command:
            parser.error('--self-test does not take a subcommand')
        return self_test()
    if not args.command:
        parser.print_help()
        return 2
    handler = {'install': cmd_install, 'uninstall': cmd_uninstall,
               'list': cmd_list, 'push-config': cmd_push_config}[args.command]
    return handler(args)


if __name__ == '__main__':
    sys.exit(main())
