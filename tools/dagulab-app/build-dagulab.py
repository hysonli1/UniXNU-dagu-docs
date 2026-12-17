#!/usr/bin/env python3
"""Build and sign `DaguLab.app` (App-0), the one-shot native iPadOS 17 UIKit probe.

This is a **bundle builder**: one product, build/dagulab/DaguLab.app, compiled from
_work/tools/dagulab-app/ObjC/{main.m,DLProbeApp.h,DLProbeApp.m} for arm64-apple-ios17.0 and
ad-hoc signed as a bundle with 4 KiB code pages, identifier org.unixnu.dagulab and exactly
one entitlement (com.apple.private.security.no-container).

  build/dagulab/DaguLab.app/DaguLab                      arm64 MH_EXECUTE, -O2 -g0
  build/dagulab/DaguLab.app/Info.plist                   _work/tools/dagulab-app/Resources
  build/dagulab/DaguLab.app/AppIcon76x76@2x.png          generated here (152x152, zlib+struct)
  build/dagulab/DaguLab.app/_CodeSignature/CodeResources produced by codesign
  build/dagulab/dagulab-build-meta.json                  CDHash / sha256 / pins of the product

Why each pin is load-bearing: the iOS kernel's AMFI check rejects an app image whose signature
is not ad-hoc-with-4 KiB-pages, and the owner trust cache matches on the **CDHash of the signed
main executable** -- signing the bundle re-hashes Info.plist into the CodeDirectory, so the
CDHash of a bare binary is *not* the CDHash the bundle ships. This script therefore signs
first, reads the CDHash back out of the signed bytes, cross-checks it against
`codesign --display --verbose=4`, and only then writes the metadata that dagulab.toml consumes.

The icon is generated, not shipped: a 152x152 PNG written with the standard library only
(zlib + struct + array). No asset catalog, no .car file, no third-party image library, and no
binary asset in the repository -- re-running the script reproduces the exact same bytes, so
the icon can never silently differ from the sources.

Usage (host, macOS: needs Xcode's iphoneos SDK and codesign, nothing else):

    # compile, generate the icon, sign the bundle, verify, write the metadata
    scripts/dagu/userland/dagulab-app-userland.py

    # re-verify what a previous run left behind (no compiler, no writes)
    scripts/dagu/userland/dagulab-app-userland.py --check

    # host test: sources, plist/entitlement pins, PNG writer, Mach-O/CDHash readers
    scripts/dagu/userland/dagulab-app-userland.py --self-test

Nothing here writes outside build/dagulab. The on-device install path, the launchd/trust-cache
entry and the app bundle's destination belong to the dagu board composition (dagulab.toml), not
to this script.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import plistlib
import re
import shutil
import struct
import subprocess
import zlib
from array import array
from pathlib import Path

APP_SRC = Path(__file__).resolve().parent       # _work/tools/dagulab-app (standalone, parked)
REPO = APP_SRC.parents[2]                       # UniXNU-dagu (reference only)
OBJC = APP_SRC / 'ObjC'
RES = APP_SRC / 'Resources'
BUILD = APP_SRC / 'build'
APP = BUILD / 'DaguLab.app'
EXECUTABLE = APP / 'DaguLab'
ICON = APP / 'AppIcon76x76@2x.png'
META = BUILD / 'dagulab-build-meta.json'

MAIN_M = OBJC / 'main.m'
APP_H = OBJC / 'DLProbeApp.h'
APP_M = OBJC / 'DLProbeApp.m'
INFO_PLIST = RES / 'Info.plist'
ENTITLEMENTS = RES / 'DaguLab.entitlements'

BUNDLE_NAME = 'DaguLab'
BUNDLE_ID = 'org.unixnu.dagulab'
TARGET_TRIPLE = 'arm64-apple-ios17.0'
PAGE_SIZE = 4096
ICON_NAME = 'AppIcon76x76@2x.png'
ICON_BASE = 'AppIcon76x76'          # CFBundleIcons~ipad names the base; the system appends @2x
ICON_SIZE = 152
ICON_SAMPLES = 3                     # supersampling factor for the generated icon

# Exactly the entitlement dagu-diagd ships (package/core/Common/hwmonitor/diagd/
# dagu-diagd-entitlements.plist): no container, so the sandbox -- not a data container --
# is the variable the sysctl experiment measures.
ENTITLEMENT_KEYS = ('com.apple.private.security.no-container',)

# Every Info.plist key this product depends on. A rename in the plist fails the build here
# instead of producing a bundle iPadOS refuses to launch (or shows as a blank tile).
INFO_PINS = {
    'CFBundleExecutable': BUNDLE_NAME,
    'CFBundleIdentifier': BUNDLE_ID,
    'CFBundleName': BUNDLE_NAME,
    'CFBundleDisplayName': BUNDLE_NAME,
    'CFBundlePackageType': 'APPL',
    'CFBundleVersion': '1',
    'CFBundleShortVersionString': '0.1',
    'MinimumOSVersion': '17.0',
    'CFBundleSupportedPlatforms': ['iPhoneOS'],
    'UIDeviceFamily': [2],
    'CFBundleIconFiles': [ICON_NAME],
}
INFO_USAGE_KEYS = ('NSMicrophoneUsageDescription', 'NSMotionUsageDescription',
                   'NSLocalNetworkUsageDescription')
INFO_ATS = {'NSAllowsLocalNetworking': True, 'NSAllowsArbitraryLoads': True}
INFO_ORIENTATIONS = ['UIInterfaceOrientationPortrait', 'UIInterfaceOrientationPortraitUpsideDown',
                     'UIInterfaceOrientationLandscapeLeft', 'UIInterfaceOrientationLandscapeRight']

MH_MAGIC_64 = 0xFEEDFACF
MH_EXECUTE = 0x2
CPU_TYPE_ARM64 = 0x0100000C
LC_CODE_SIGNATURE = 0x1D
CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
CSMAGIC_CODEDIRECTORY = 0xFADE0C02
CS_SLOT_CODE_DIRECTORY = 0
CS_HASH_SHA256 = 2

PNG_SIGNATURE = b'\x89PNG\r\n\x1a\n'


class AppError(SystemExit):
    """die() raises this; --self-test catches it to prove a gate really refuses."""


def die(message):
    raise AppError('dagulab-app-userland: ' + message)


def rel(path):
    try:
        return str(Path(path).resolve().relative_to(REPO))
    except ValueError:
        return str(path)


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def run(command, **kwargs):
    result = subprocess.run([str(part) for part in command], capture_output=True, text=True, **kwargs)
    if result.returncode:
        die('command failed (%d): %s\n%s%s' % (result.returncode,
                                               ' '.join(str(part) for part in command),
                                               result.stdout or '', result.stderr or ''))
    return result


def write_json(path, payload):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + '\n', encoding='utf-8')


# --------------------------------------------------------------------------------------------------
# Mach-O / CodeDirectory readers over bytes (the CDHash comes out of the file, not out of a tool).
# --------------------------------------------------------------------------------------------------
def macho_image(data):
    """Magic, CPU type and file type of a thin 64-bit Mach-O image."""
    if len(data) < 32 or struct.unpack_from('<I', data, 0)[0] != MH_MAGIC_64:
        die('not a thin 64-bit Mach-O')
    cputype, _subtype, filetype = struct.unpack_from('<III', data, 4)
    return {'magic': MH_MAGIC_64, 'cputype': cputype, 'filetype': filetype,
            'ncmds': struct.unpack_from('<I', data, 16)[0]}


def signature_superblob(data):
    image = macho_image(data)
    at, link = 32, None
    for _ in range(image['ncmds']):
        cmd, size = struct.unpack_from('<II', data, at)
        if cmd == LC_CODE_SIGNATURE:
            link = struct.unpack_from('<II', data, at + 8)
        at += size
    if link is None:
        die('no LC_CODE_SIGNATURE')
    dataoff, datasize = link
    if dataoff + datasize > len(data) or datasize < 12:
        die('LC_CODE_SIGNATURE runs past the file')
    magic, length, count = struct.unpack_from('>III', data, dataoff)
    if magic != CSMAGIC_EMBEDDED_SIGNATURE or not 12 <= length <= datasize:
        die('malformed code signature superblob')
    superblob = data[dataoff:dataoff + length]
    blobs = {}
    for index in range(count):
        kind, offset = struct.unpack_from('>II', superblob, 12 + 8 * index)
        size = struct.unpack_from('>I', superblob, offset + 4)[0]
        blobs[kind] = superblob[offset:offset + size]
    return superblob, blobs


def code_directory_info(data):
    """Identifier, page size, hash type and CDHash of a signed Mach-O image."""
    _superblob, blobs = signature_superblob(data)
    if CS_SLOT_CODE_DIRECTORY not in blobs:
        die('no CodeDirectory in the signature')
    cd = blobs[CS_SLOT_CODE_DIRECTORY]
    if struct.unpack_from('>I', cd, 0)[0] != CSMAGIC_CODEDIRECTORY:
        die('unexpected CodeDirectory magic')
    ident_offset = struct.unpack_from('>I', cd, 20)[0]
    limit = struct.unpack_from('>I', cd, 32)[0]
    hash_size, hash_type, page_shift = cd[36], cd[37], cd[39]
    identifier = cd[ident_offset:cd.index(b'\0', ident_offset)].decode()
    if hash_type != CS_HASH_SHA256:
        die('CodeDirectory hash type %d is not SHA-256' % hash_type)
    return {'version': struct.unpack_from('>I', cd, 8)[0], 'identifier': identifier,
            'page_size': 1 << page_shift, 'hash_size': hash_size, 'executable_limit': limit,
            'cdhash': hashlib.sha256(cd).digest()[:20].hex(),
            'cdhash_full': hashlib.sha256(cd).hexdigest(), 'code_directory': cd}


# --------------------------------------------------------------------------------------------------
# PNG writer + reader (standard library only; the icon is generated, never committed).
# --------------------------------------------------------------------------------------------------
def png_chunk(kind, payload):
    return (struct.pack('>I', len(payload)) + kind + payload
            + struct.pack('>I', zlib.crc32(kind + payload) & 0xFFFFFFFF))


def png_bytes(width, height, rgba):
    """Encode straight-alpha RGBA bytes as a filter-0 8-bit/colour-type-6 PNG."""
    stride = width * 4
    if len(rgba) != stride * height:
        die('icon buffer is %d bytes, expected %d' % (len(rgba), stride * height))
    raw = bytearray()
    for y in range(height):
        raw.append(0)                                   # filter type 0 (None)
        raw += rgba[y * stride:(y + 1) * stride]
    return (PNG_SIGNATURE
            + png_chunk(b'IHDR', struct.pack('>IIBBBBB', width, height, 8, 6, 0, 0, 0))
            + png_chunk(b'IDAT', zlib.compress(bytes(raw), 9))
            + png_chunk(b'IEND', b''))


def png_chunks(data):
    """[(kind, payload, crc_ok)] of a PNG, refusing anything that is not structurally a PNG."""
    if not data.startswith(PNG_SIGNATURE):
        die('not a PNG: bad signature')
    chunks, at = [], len(PNG_SIGNATURE)
    while at < len(data):
        if at + 12 > len(data):
            die('PNG chunk header runs past the file')
        (length,) = struct.unpack_from('>I', data, at)
        kind = data[at + 4:at + 8]
        if at + 12 + length > len(data):
            die('PNG chunk %r runs past the file' % kind)
        payload = data[at + 8:at + 8 + length]
        (crc,) = struct.unpack_from('>I', data, at + 8 + length)
        chunks.append((kind, payload, (zlib.crc32(kind + payload) & 0xFFFFFFFF) == crc))
        at += 12 + length
    if not chunks or chunks[0][0] != b'IHDR' or chunks[-1][0] != b'IEND':
        die('PNG must start with IHDR and end with IEND')
    return chunks


def png_inspect(data):
    """Dimensions, colour type and decoded RGBA pixels of an 8-bit truecolour PNG."""
    chunks = png_chunks(data)
    for kind, _payload, crc_ok in chunks:
        if not crc_ok:
            die('PNG chunk %r has a bad CRC' % kind)
    width, height, depth, colour = struct.unpack_from('>IIBB', chunks[0][1], 0)
    if depth != 8 or colour != 6:
        die('PNG is depth %d / colour type %d, expected 8 / 6 (RGBA)' % (depth, colour))
    compressed = b''.join(payload for kind, payload, _ok in chunks if kind == b'IDAT')
    raw = zlib.decompress(compressed)
    stride = width * 4
    if len(raw) != (stride + 1) * height:
        die('PNG IDAT holds %d bytes, expected %d' % (len(raw), (stride + 1) * height))
    pixels = bytearray()
    for y in range(height):
        offset = y * (stride + 1)
        if raw[offset] != 0:
            die('PNG row %d uses filter %d; only 0 is written here' % (y, raw[offset]))
        pixels += raw[offset + 1:offset + 1 + stride]
    return {'width': width, 'height': height, 'pixels': bytes(pixels)}


# --------------------------------------------------------------------------------------------------
# Icon: a dark tile, one faint orbit, one probe trace, three status dots. All in 152x152 units.
# --------------------------------------------------------------------------------------------------
ICON_TILE_RADIUS = 34.0
ICON_BG_TOP = (0x10, 0x19, 0x2A)
ICON_BG_BOTTOM = (0x07, 0x0B, 0x12)
ICON_RING = (0x1F, 0x4A, 0x66)
ICON_RING_CENTER = (76.0, 62.0)
ICON_RING_RADIUS = 25.0
ICON_RING_STROKE = 2.2
ICON_TRACE = [(34.0, 76.0), (56.0, 76.0), (63.0, 57.0), (70.0, 93.0),
              (78.0, 66.0), (86.0, 76.0), (118.0, 76.0)]
ICON_TRACE_COLOR = (0x4C, 0xC2, 0xFF)
ICON_TRACE_STROKE = 3.2
ICON_GLOW_COLOR = (0x2E, 0x86, 0xBF)
ICON_GLOW_STROKE = 7.0
ICON_DOTS = [(58.0, 112.0, 2.6, (0x2F, 0xA8, 0xDA)), (76.0, 112.0, 2.6, (0x2D, 0x4B, 0x64)),
             (94.0, 112.0, 2.6, (0x2D, 0x4B, 0x64))]


def _blend(canvas, width, x, y, rgb, alpha):
    """Premultiplied source-over into a float canvas (channels 0..255, alpha 0..255)."""
    if alpha <= 0.0:
        return
    if alpha > 1.0:
        alpha = 1.0
    at = (y * width + x) * 4
    keep = 1.0 - alpha
    canvas[at] = rgb[0] * alpha + canvas[at] * keep
    canvas[at + 1] = rgb[1] * alpha + canvas[at + 1] * keep
    canvas[at + 2] = rgb[2] * alpha + canvas[at + 2] * keep
    canvas[at + 3] = 255.0 * alpha + canvas[at + 3] * keep


def _segment_distance(x, y, ax, ay, bx, by):
    dx, dy = bx - ax, by - ay
    span = dx * dx + dy * dy
    if span <= 0.0:
        return ((x - ax) ** 2 + (y - ay) ** 2) ** 0.5
    t = ((x - ax) * dx + (y - ay) * dy) / span
    t = 0.0 if t < 0.0 else (1.0 if t > 1.0 else t)
    return ((x - (ax + t * dx)) ** 2 + (y - (ay + t * dy)) ** 2) ** 0.5


def render_icon(size=ICON_SIZE, samples=ICON_SAMPLES):
    """Straight-alpha RGBA bytes of the DaguLab icon, deterministic for a given size."""
    big = size * samples
    scale = big / 152.0
    radius = ICON_TILE_RADIUS * scale
    canvas = array('f', bytes(16 * big * big))      # big*big pixels, 4 float channels each

    # 1. vertical gradient over the whole canvas (one slice assignment per row).
    for y in range(big):
        t = y / (big - 1)
        pixel = [
            ICON_BG_TOP[0] + (ICON_BG_BOTTOM[0] - ICON_BG_TOP[0]) * t,
            ICON_BG_TOP[1] + (ICON_BG_BOTTOM[1] - ICON_BG_TOP[1]) * t,
            ICON_BG_TOP[2] + (ICON_BG_BOTTOM[2] - ICON_BG_TOP[2]) * t,
            255.0,
        ]
        start = y * big * 4
        canvas[start:start + big * 4] = array('f', pixel * big)

    # 2. clear the four corner boxes outside the rounded tile (everything else is inside).
    span = int(radius) + 2
    for corner in range(4):
        cx = radius if corner in (0, 2) else big - radius
        cy = radius if corner in (0, 1) else big - radius
        x0 = 0 if corner in (0, 2) else big - span
        y0 = 0 if corner in (0, 1) else big - span
        for y in range(y0, min(big, y0 + span)):
            for x in range(x0, min(big, x0 + span)):
                if (x + 0.5 - cx) ** 2 + (y + 0.5 - cy) ** 2 > radius * radius:
                    at = (y * big + x) * 4
                    canvas[at] = canvas[at + 1] = canvas[at + 2] = canvas[at + 3] = 0.0

    # 3. the faint orbit.
    cx, cy = ICON_RING_CENTER[0] * scale, ICON_RING_CENTER[1] * scale
    ring_radius = ICON_RING_RADIUS * scale
    half = ICON_RING_STROKE * scale * 0.5
    reach = int(ring_radius + half + 2)
    for y in range(int(cy) - reach, int(cy) + reach + 1):
        if not 0 <= y < big:
            continue
        for x in range(int(cx) - reach, int(cx) + reach + 1):
            if not 0 <= x < big:
                continue
            dist = abs(((x + 0.5 - cx) ** 2 + (y + 0.5 - cy) ** 2) ** 0.5 - ring_radius)
            cover = half + 0.5 - dist
            if cover > 0.0:
                _blend(canvas, big, x, y, ICON_RING, min(cover, 1.0))

    # 4. the probe trace: a soft glow, then the bright stroke on top of it.
    points = [(px * scale, py * scale) for px, py in ICON_TRACE]
    segments = list(zip(points, points[1:]))
    for colour, stroke in ((ICON_GLOW_COLOR, ICON_GLOW_STROKE), (ICON_TRACE_COLOR, ICON_TRACE_STROKE)):
        half = stroke * scale * 0.5
        xs = [p[0] for p in points]
        ys = [p[1] for p in points]
        x0, x1 = int(min(xs) - half - 2), int(max(xs) + half + 2)
        y0, y1 = int(min(ys) - half - 2), int(max(ys) + half + 2)
        for y in range(max(0, y0), min(big, y1)):
            for x in range(max(0, x0), min(big, x1)):
                dist = min(_segment_distance(x + 0.5, y + 0.5, ax, ay, bx, by)
                           for (ax, ay), (bx, by) in segments)
                cover = half + 0.5 - dist
                if cover > 0.0:
                    alpha = min(cover, 1.0) * (0.16 if stroke == ICON_GLOW_STROKE else 1.0)
                    _blend(canvas, big, x, y, colour, alpha)

    # 5. three status dots.
    for dx, dy, r, colour in ICON_DOTS:
        ccx, ccy, rr = dx * scale, dy * scale, r * scale
        reach = int(rr + 2)
        for y in range(int(ccy) - reach, int(ccy) + reach + 1):
            for x in range(int(ccx) - reach, int(ccx) + reach + 1):
                if not (0 <= x < big and 0 <= y < big):
                    continue
                cover = rr + 0.5 - ((x + 0.5 - ccx) ** 2 + (y + 0.5 - ccy) ** 2) ** 0.5
                if cover > 0.0:
                    _blend(canvas, big, x, y, colour, min(cover, 1.0))

    # 6. box-filter down to the icon size (alpha-weighted, so edges stay clean).
    out = bytearray(size * size * 4)
    taken = samples * samples
    for y in range(size):
        for x in range(size):
            r = g = b = a = 0.0
            for sy in range(samples):
                at = ((y * samples + sy) * big + x * samples) * 4
                for _sx in range(samples):
                    r += canvas[at]
                    g += canvas[at + 1]
                    b += canvas[at + 2]
                    a += canvas[at + 3]
                    at += 4
            alpha = a / taken                      # premultiplied, 0..255
            index = (y * size + x) * 4
            if alpha > 0.0:
                out[index] = min(255, int(round(r / taken * 255.0 / alpha)))
                out[index + 1] = min(255, int(round(g / taken * 255.0 / alpha)))
                out[index + 2] = min(255, int(round(b / taken * 255.0 / alpha)))
            out[index + 3] = min(255, int(round(alpha)))
    return bytes(out)


def icon_png(size=ICON_SIZE):
    return png_bytes(size, size, render_icon(size))


# --------------------------------------------------------------------------------------------------
# Toolchain
# --------------------------------------------------------------------------------------------------
def sdk():
    result = subprocess.run(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'],
                            capture_output=True, text=True)
    path = Path(result.stdout.strip())
    if result.returncode or not path.is_dir():
        die('no iphoneos SDK: xcrun --sdk iphoneos --show-sdk-path failed (this script needs Xcode)')
    return path


def sources():
    return (MAIN_M, APP_H, APP_M, INFO_PLIST, ENTITLEMENTS)


def read_entitlements(path=ENTITLEMENTS):
    try:
        return plistlib.loads(Path(path).read_bytes())
    except (OSError, plistlib.InvalidFileException) as error:
        die('cannot read %s: %s' % (rel(path), error))


def declared_icon_names(info):
    """Every icon file name the plist declares (legacy iPad key + modern primary-icon key)."""
    names = [str(name) for name in (info.get('CFBundleIconFiles') or [])]
    icons = info.get('CFBundleIcons~ipad')
    if isinstance(icons, dict):
        primary = icons.get('CFBundlePrimaryIcon')
        if isinstance(primary, dict):
            names += [str(name) for name in (primary.get('CFBundleIconFiles') or [])]
    return names


def check_info_plist(path):
    """Every pin this product needs, read from the copy that is actually inside the bundle."""
    try:
        info = plistlib.loads(Path(path).read_bytes())
    except (OSError, plistlib.InvalidFileException) as error:
        die('cannot read %s: %s' % (rel(path), error))
    for key, expected in INFO_PINS.items():
        if info.get(key) != expected:
            die('%s: %s is %r, expected %r' % (rel(path), key, info.get(key), expected))
    for key in INFO_USAGE_KEYS:
        value = info.get(key)
        if not isinstance(value, str) or not value.strip():
            die('%s: %s must be a non-empty usage string' % (rel(path), key))
    if info.get('NSAppTransportSecurity') != INFO_ATS:
        die('%s: NSAppTransportSecurity must be %r' % (rel(path), INFO_ATS))
    if info.get('UISupportedInterfaceOrientations~ipad') != INFO_ORIENTATIONS:
        die('%s: UISupportedInterfaceOrientations~ipad must list all four orientations'
            % rel(path))
    icons = info.get('CFBundleIcons~ipad')
    primary = icons.get('CFBundlePrimaryIcon') if isinstance(icons, dict) else None
    if not isinstance(primary, dict) or primary.get('CFBundleIconFiles') != [ICON_BASE]:
        die('%s: CFBundleIcons~ipad -> CFBundlePrimaryIcon -> CFBundleIconFiles must be [%r]'
            % (rel(path), ICON_BASE))
    return info


def compile_executable(sdk_path):
    clang = run(['xcrun', '-f', 'clang']).stdout.strip()
    # -g0, not -g: DWARF embeds a per-TU timestamp, which would make every build a different
    # image (and so a different CDHash) although the code was identical.
    # No -bundle: this is an MH_EXECUTE app image, not a loadable bundle.
    command = [clang, '-target', TARGET_TRIPLE, '-isysroot', sdk_path, '-O2', '-g0',
               '-Wno-incompatible-sysroot', '-Wall', '-Wextra', '-Werror', '-fobjc-arc',
               '-o', str(EXECUTABLE), str(MAIN_M), str(APP_M),
               '-framework', 'UIKit', '-framework', 'Foundation', '-framework', 'CoreMotion']
    run(command)
    return clang


def sign_bundle():
    run(['codesign', '--force', '--sign', '-', '--pagesize', str(PAGE_SIZE),
         '--identifier', BUNDLE_ID, '--entitlements', str(ENTITLEMENTS), str(APP)])
    return inspect_bundle()


def signed_entitlements(path):
    """The entitlements the signature actually carries (not the plist we asked for)."""
    result = subprocess.run(['codesign', '--display', '--entitlements', ':-', str(path)],
                            capture_output=True)
    if result.returncode:
        die('codesign --display --entitlements failed for %s' % rel(path))
    try:
        return plistlib.loads(result.stdout)
    except plistlib.InvalidFileException as error:
        die('%s: cannot parse the signed entitlements: %s' % (rel(path), error))


def inspect_bundle():
    """Verify the signed bundle and return every number the trust cache and dagulab.toml need."""
    for required in (EXECUTABLE, APP / 'Info.plist', ICON):
        if not required.is_file():
            die('missing %s; run the script without --check first' % rel(required))
    run(['codesign', '--verify', '--strict', str(APP)])

    data = EXECUTABLE.read_bytes()
    image = macho_image(data)
    if image['cputype'] != CPU_TYPE_ARM64:
        die('%s: CPU type 0x%x is not arm64' % (rel(EXECUTABLE), image['cputype']))
    if image['filetype'] != MH_EXECUTE:
        die('%s: file type 0x%x is not MH_EXECUTE (0x%x)' % (rel(EXECUTABLE), image['filetype'],
                                                             MH_EXECUTE))
    info = code_directory_info(data)
    if info['identifier'] != BUNDLE_ID:
        die('%s: identifier %r != %r' % (rel(EXECUTABLE), info['identifier'], BUNDLE_ID))
    if info['page_size'] != PAGE_SIZE:
        die('%s: CodeDirectory page size %d != %d' % (rel(EXECUTABLE), info['page_size'], PAGE_SIZE))

    display = run(['codesign', '--display', '--verbose=4', str(APP)]).stderr
    match = re.search(r'^CDHash=([0-9a-f]{40})$', display, re.M)
    if match is None:
        die('%s: codesign printed no CDHash\n%s' % (rel(APP), display))
    if match.group(1) != info['cdhash']:
        die('%s: codesign CDHash %s != the CodeDirectory hash %s'
            % (rel(EXECUTABLE), match.group(1), info['cdhash']))
    page = re.search(r'^Page size=(\d+)$', display, re.M)
    if page is None or int(page.group(1)) != PAGE_SIZE:
        die('%s: codesign page size is %r, not %d'
            % (rel(APP), page.group(1) if page else None, PAGE_SIZE))
    for pattern, expected in ((r'^Identifier=(.+)$', BUNDLE_ID),
                              (r'^Format=(.+)$', 'app bundle with Mach-O thin (arm64)')):
        found = re.search(pattern, display, re.M)
        if found is None or found.group(1).strip() != expected:
            die('%s: codesign %s is %r, expected %r'
                % (rel(APP), pattern.split('=')[0].strip('^'), found.group(1) if found else None,
                   expected))

    entitlements = signed_entitlements(EXECUTABLE)
    if set(entitlements) != set(ENTITLEMENT_KEYS):
        die('%s: the signed entitlements are %s, expected exactly %s'
            % (rel(EXECUTABLE), sorted(entitlements), sorted(ENTITLEMENT_KEYS)))
    if any(entitlements[key] is not True for key in ENTITLEMENT_KEYS):
        die('%s: every pinned entitlement must be <true/>' % rel(EXECUTABLE))

    icon = png_inspect(ICON.read_bytes())
    if (icon['width'], icon['height']) != (ICON_SIZE, ICON_SIZE):
        die('%s: icon is %dx%d, expected %dx%d'
            % (rel(ICON), icon['width'], icon['height'], ICON_SIZE, ICON_SIZE))
    plist_info = check_info_plist(APP / 'Info.plist')
    names = declared_icon_names(plist_info)
    if ICON.name not in names:
        die('%s: the icon file is not declared by Info.plist' % rel(ICON))
    for name in names:
        # The legacy key carries the file name verbatim; the modern key carries a base name the
        # system completes with a scale suffix. Either way one of these must exist on disk --
        # the alternative is a blank home-screen tile that looks like a failed install.
        candidates = [name, name + '.png', name + '@2x.png']
        if not any((APP / candidate).is_file() for candidate in candidates):
            die('%s: declared icon %r resolves to none of %s'
                % (rel(APP), name, candidates))

    files = []
    for path in sorted(APP.rglob('*')):
        if path.is_file():
            payload = path.read_bytes()
            files.append({'path': str(path.relative_to(APP)), 'bytes': len(payload),
                          'sha256': sha256(payload)})
    return {'executable': {'path': rel(EXECUTABLE), 'bytes': len(data), 'sha256': sha256(data),
                           'cdhash': info['cdhash'], 'cdhash_full': info['cdhash_full'],
                           'identifier': info['identifier'], 'page_size': info['page_size'],
                           'executable_limit': info['executable_limit'],
                           'macho': {'magic': hex(image['magic']), 'cputype': hex(image['cputype']),
                                     'filetype': hex(image['filetype'])}},
            'entitlements': sorted(entitlements),
            'icon': {'path': rel(ICON), 'bytes': ICON.stat().st_size,
                     'sha256': sha256(ICON.read_bytes()),
                     'width': icon['width'], 'height': icon['height']},
            'info_plist': {'sha256': sha256((APP / 'Info.plist').read_bytes())},
            'files': files, 'codesign': display.strip().splitlines()}


# --------------------------------------------------------------------------------------------------
# Modes
# --------------------------------------------------------------------------------------------------
def print_files(product):
    """The exact relative path of every file in the bundle, one line each (no guessing)."""
    prefix = 'DaguLab.app/'
    width = max(len(prefix + entry['path']) for entry in product['files'])
    for entry in product['files']:
        print('        %-*s  %8d B  %s' % (width, prefix + entry['path'], entry['bytes'],
                                           entry['sha256'][:16]))


def build():
    for source in sources():
        if not source.is_file():
            die('missing source %s' % rel(source))
    entitlements = read_entitlements()
    if not entitlements:
        die('%s: the entitlements dictionary is empty' % rel(ENTITLEMENTS))
    if set(entitlements) != set(ENTITLEMENT_KEYS):
        die('%s: the entitlements are %s, expected exactly %s'
            % (rel(ENTITLEMENTS), sorted(entitlements), sorted(ENTITLEMENT_KEYS)))
    check_info_plist(INFO_PLIST)

    sdk_path = sdk()
    BUILD.mkdir(parents=True, exist_ok=True)
    shutil.rmtree(APP, ignore_errors=True)
    APP.mkdir(parents=True)

    clang = compile_executable(sdk_path)
    shutil.copy(INFO_PLIST, APP / 'Info.plist')
    check_info_plist(APP / 'Info.plist')
    ICON.write_bytes(icon_png())

    product = sign_bundle()

    meta = {
        'schema': 1,
        'product': rel(APP),
        'stage': 'bundle only; the install path, the trust-cache entry and the launchd wiring '
                 'belong to the dagu board composition (dagulab.toml)',
        'target': {'triple': TARGET_TRIPLE, 'page_size': PAGE_SIZE, 'sdk': str(sdk_path),
                   'clang': clang},
        'bundle': {'identifier': BUNDLE_ID, 'name': BUNDLE_NAME,
                   'icon': product['icon'], 'info_plist': product['info_plist']},
        'cdhash': product['executable']['cdhash'],
        'executable': product['executable'],
        'entitlements': product['entitlements'],
        'files': product['files'],
        'codesign': product['codesign'],
        'next': 'compose the board with dagulab.toml ([[files]] DaguLab.app, [[trust_entries]] '
                'cdhash=%s)' % product['executable']['cdhash'],
    }
    write_json(META, meta)

    print('app:    %s (%d files)' % (rel(APP), len(product['files'])))
    print_files(product)
    print('icon:   %dx%d PNG, %d B, sha256 %s'
          % (product['icon']['width'], product['icon']['height'], product['icon']['bytes'],
             product['icon']['sha256'][:16]))
    print('exec:   %s (%d B, %s, %s, pages %d)'
          % (rel(EXECUTABLE), product['executable']['bytes'], TARGET_TRIPLE,
             product['executable']['macho']['filetype'], product['executable']['page_size']))
    print('cdhash: %s' % product['executable']['cdhash'])
    print('signed: entitlements %s' % ', '.join(product['entitlements']))
    print('meta:   %s' % rel(META))
    print('sdk:    %s' % sdk_path)
    return meta


def check():
    if not APP.is_dir():
        die('missing %s; run the script without --check first' % rel(APP))
    product = inspect_bundle()
    print('check:  %s CDHash %s, %d B, %s, pages %d'
          % (rel(EXECUTABLE), product['executable']['cdhash'], product['executable']['bytes'],
             product['executable']['identifier'], product['executable']['page_size']))
    print('check:  %s (%d files)' % (rel(APP), len(product['files'])))
    print_files(product)
    print('check:  entitlements %s' % ', '.join(product['entitlements']))

    if META.is_file():
        meta = json.loads(META.read_text(encoding='utf-8'))
        expected = meta.get('executable') or {}
        for key, value in (('sha256', product['executable']['sha256']),
                           ('bytes', product['executable']['bytes']),
                           ('cdhash', product['executable']['cdhash'])):
            if expected.get(key) != value:
                die('%s: %s is %r, %s says %r (was the bundle rebuilt without re-signing?)'
                    % (rel(EXECUTABLE), key, value, rel(META), expected.get(key)))
        if meta.get('cdhash') != product['executable']['cdhash']:
            die('%s: top-level cdhash disagrees with the executable' % rel(META))
        print('check:  %s matches %s' % (rel(EXECUTABLE), rel(META)))
    else:
        print('check:  no %s yet (a build run writes it)' % rel(META))
    print('check:  PASS')
    return product


def self_test():
    """Host test: sources, pins, the PNG writer, the readers' refusals and the built product."""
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

    # 1. The five inputs the build needs.
    for source in sources():
        check(source.is_file(), 'missing source %s' % rel(source))

    # 2. The entitlement pin, both in the file and in the spec constant.
    entitlements = read_entitlements()
    check(set(entitlements) == set(ENTITLEMENT_KEYS),
          'the entitlements file is not the single pinned key')
    check(all(entitlements[key] is True for key in ENTITLEMENT_KEYS),
          'the pinned entitlement is not <true/>')

    # 3. Every Info.plist pin, before any build happens.
    check_info_plist(INFO_PLIST)

    # 4. The generated icon: structurally a PNG, 152x152 RGBA, deterministic, not a white tile.
    png = icon_png()
    again = icon_png()
    check(png == again, 'the icon generator is not deterministic')
    image = png_inspect(png)
    check((image['width'], image['height']) == (ICON_SIZE, ICON_SIZE), 'the icon is not 152x152')
    pixels = image['pixels']
    check(pixels[3] == 0, 'the icon corner is not transparent (the tile is not rounded)')
    middle = ((ICON_SIZE // 2) * ICON_SIZE + ICON_SIZE // 2) * 4
    check(pixels[middle + 3] == 255, 'the icon centre is transparent')
    colors = {pixels[at:at + 3] for at in range(0, len(pixels), 4 * 7)}
    check(len(colors) >= 6, 'the icon is a flat block (%d sampled colours)' % len(colors))
    brightest = max(colors, key=lambda rgb: sum(rgb))
    check(sum(brightest) < 720, 'the icon contains a near-white fill (a white tile is the bug)')
    check(any(rgb[2] > 0x60 and rgb[0] < 0x80 for rgb in colors),
          'the icon carries no accent trace')
    print('self-test: icon %dx%d, %d B, sha256 %s'
          % (image['width'], image['height'], len(png), sha256(png)[:16]))

    # 5. The PNG reader refuses corruption instead of trusting the producer.
    def broken_crc():
        corrupted = bytearray(png)
        corrupted[40] ^= 0xFF                  # inside the IDAT payload
        png_inspect(bytes(corrupted))

    refuses(broken_crc, 'a PNG with a corrupted chunk is accepted')
    refuses(lambda: png_inspect(b'not a png at all'), 'a non-PNG buffer is accepted')

    # 6. The Mach-O readers refuse anything that is not a signed arm64 image.
    refuses(lambda: code_directory_info(bytes(64)), 'a file that is not a Mach-O is accepted')
    refuses(lambda: code_directory_info(struct.pack('<IIII', MH_MAGIC_64, 0, 0, 0) + bytes(64)),
            'a Mach-O without LC_CODE_SIGNATURE is accepted')
    bundle_header = struct.pack('<IIII', MH_MAGIC_64, CPU_TYPE_ARM64, 0, 0x6) + bytes(64)
    refuses(lambda: _assert_execute(bundle_header), 'a non-MH_EXECUTE (MH_BUNDLE) image is accepted')

    # 7. The signed product, when it has been built.
    if APP.is_dir():
        product = inspect_bundle()
        check(product['executable']['page_size'] == PAGE_SIZE, 'the built app does not use 4 KiB pages')
        check(product['executable']['identifier'] == BUNDLE_ID, 'the built app identifier')
        check(len(product['executable']['cdhash']) == 40, 'the CDHash is not 40 hex chars')
        check(bytes.fromhex(product['executable']['cdhash']) != b'',
              'the CDHash does not decode')
        check(product['executable']['macho']['filetype'] == hex(MH_EXECUTE),
              'the built image is not MH_EXECUTE')
        check(set(product['entitlements']) == set(ENTITLEMENT_KEYS),
              'the signed entitlements are not the pinned key')
        print('self-test: %s CDHash %s' % (rel(EXECUTABLE), product['executable']['cdhash']))
    else:
        print('self-test: note -- %s not built yet; run the script to include it' % rel(APP))

    print('self-test: %d checks passed (sources, pins, PNG writer/reader, Mach-O readers, product)'
          % checks)
    return checks


def _assert_execute(header):
    """Raise via die() unless the header is MH_EXECUTE/arm64 -- used only by the self-test."""
    magic, cputype, _subtype, filetype = struct.unpack_from('<IIII', header, 0)
    if (magic, cputype, filetype) != (MH_MAGIC_64, CPU_TYPE_ARM64, MH_EXECUTE):
        die('image is not an arm64 MH_EXECUTE')


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--check', action='store_true',
                        help='verify the product of a previous run (no compiler, no writes)')
    parser.add_argument('--self-test', '--test', dest='self_test', action='store_true',
                        help='host test: sources, pins, icon generator, readers, product')
    args = parser.parse_args()
    if args.check and args.self_test:
        die('--check and --self-test are mutually exclusive')
    if args.check:
        check()
    elif args.self_test:
        self_test()
    else:
        build()


if __name__ == '__main__':
    main()
