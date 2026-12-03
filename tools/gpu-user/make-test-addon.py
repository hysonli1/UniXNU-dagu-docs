#!/usr/bin/env python3
"""Pack the userland acceptance test into a GPU addon (NGPUADD2) for one verification boot.

Why: the kernel's GPU addon path (`tree/.cache/xnu-work/bsd/kern/kern_exec.c:7195-7215`,
enabled only with boot-arg `gpu-addon=1`) writes every file of this archive into the Data
volume below /private/var/ngpu, then mounts
    /private/var/ngpu/addons  -> /System/Library/Extensions   (read-only union view)
    /private/var/ngpu/daemons -> /System/Library/LaunchDaemons
before launchd starts. This script puts
    bin/gpu-user-test                        the acceptance binary (0755)
    daemons/org.blu-sharky.gputest.plist     a launchd job that runs it once at load
in that archive, so the same image also answers whether AMFI/trust cache lets the binary
run (the kernel comment says addon code "still has to pass AMFI through the loaded trust
cache").

Format (matches UniXNU/scripts/make-gpu-addon.py, little endian):
    "NGPUADD2", u32 count, u32 0, u64 total bytes
    per file: u32 path bytes (with NUL, <=160), u32 mode, u64 size, u64 compressed size,
              path padded to 8 bytes, zlib stream padded to 8 bytes
"""
import argparse
import plistlib
import struct
import sys
import zlib
from pathlib import Path

MAGIC = b'NGPUADD2'
LOG = '/private/var/ngpu/gputest.log'


def pad(data):
    return data + bytes(-len(data) % 8)


def build(files):
    body = b''
    for name, mode, data in files:
        encoded = name.encode() + b'\0'
        if len(encoded) > 160 or '..' in name.split('/') or name.startswith('/'):
            raise SystemExit('bad addon path: ' + name)
        packed = zlib.compress(data, 9)
        body += struct.pack('<IIQQ', len(encoded), mode, len(data), len(packed))
        body += pad(encoded) + pad(packed)
    return MAGIC + struct.pack('<IIQ', len(files), 0, 24 + len(body)) + body


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path, help='the userland test executable')
    parser.add_argument('output', type=Path, help='addon file to write')
    args = parser.parse_args()
    if not args.binary.is_file():
        raise SystemExit(f'missing binary: {args.binary}')

    # Run the test once at load and keep its output on the Data volume so the same boot
    # shows how far it got even when the process dies (AMFI kills it before main()).
    job = {
        'Label': 'org.blu-sharky.gputest',
        'ProgramArguments': ['/private/var/ngpu/bin/gpu-user-test'],
        'RunAtLoad': True,
        'KeepAlive': False,
        'StandardOutPath': LOG,
        'StandardErrorPath': LOG,
        'ProcessType': 'Interactive',
        'LimitLoadToSessionType': 'System',
    }
    files = [
        ('bin/gpu-user-test', 0o755, args.binary.read_bytes()),
        ('daemons/org.blu-sharky.gputest.plist', 0o644,
         plistlib.dumps(job, fmt=plistlib.FMT_XML)),
    ]
    blob = build(files)
    args.output.write_bytes(blob)
    for name, mode, data in files:
        print(f'{mode:o} {len(data):>10} {name}')
    print(f'{args.output}: {len(files)} files, {len(blob)} bytes')


if __name__ == '__main__':
    sys.exit(main())
