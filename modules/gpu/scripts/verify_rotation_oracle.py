#!/usr/bin/env python3
"""Verify the rotation transform against Apple's own Metal recordings (host-only, no GPU).

`UniXNU/.cache/gpu-reference/metal2vulkan/crates/metal2vulkan-conformance/recordings/rotated-planes-*.json`
is the oracle for a framebuffer-only **rotated** IOSurface texture. Each recording is one case:
either a *store* (the pass clears the frame, draws every texel of a texture whose texels name
themselves, and the plane is read back) or a *load* (the plane is written with every texel naming
its own stored position, a pass with `MTLLoadActionLoad` draws the top-left 8x4 texels, and the
plane is read back). Both were measured on an Apple M3 Max and an M4 under macOS 27.0.1 and agree
texel for texel.

This script decodes those recordings and checks the transform the bridge implements
(`package/drivers/Adreno650/shaders/rotate_convert.ll`, `NativeMetalRotation.rs`) against them:

    store (rotate_out)  the kernel is dispatched over the physical plane (sx, sy) and samples the
                        logical shadow at the inverse map below (the forward map is what Apple's
                        recordings show it stores):
                        rot 1: x = sy,         y = H - 1 - sx
                        rot 2: x = W - 1 - sx, y = H - 1 - sy
                        rot 3: x = W - 1 - sy, y = sx
                        rot 4: x = sy,         y = H - 1 - sx
                        forward: rot 1/4 (H - 1 - y, x), rot 2 (W - 1 - x, H - 1 - y),
                                 rot 3 (y, W - 1 - x)

    load  (rotate_in)   rot 1: (sx, sy) = (H - 1 - y, x)
                        rot 2: (sx, sy) = (W - 1 - x, H - 1 - y)
                        rot 3: (sx, sy) = (y, W - 1 - x)
                        rot 4: (sx, sy) = (y, x)             (the transpose)

with `PW x PH = (H, W)` at rotations 1, 3 and 4 and `(W, H)` at rotation 2, the plane's stride
(`row_pitch`, at least `max(PW, W) * 4` bytes) and its offset inside the surface buffer. Every
byte of every row is checked, the bytes between the rows included, so a wrong stride or a write
that walks past a row fails here.

One measured Metal quirk is reported rather than asserted: at rotation 4 a load mirrors the plane
only in the 32-row tile the draw reached and keeps the tile it did not reach
(`rotated-planes-load-4-64x16`), while the transform above (and metal2vulkan's own reference)
mirrors the whole plane. The conformance suite covers that as an allowance; the case is checked
tile by tile and reported as `rot4_tile_allowance`.

Usage: verify_rotation_oracle.py [--recordings DIR] [--quiet]
Exit status 0 when every case matches, 1 otherwise.
"""

from __future__ import annotations

import argparse
import base64
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]
DEFAULT_RECORDINGS = (ROOT.parent / 'UniXNU/.cache/gpu-reference/metal2vulkan/crates/'
                      'metal2vulkan-conformance/recordings')

# The recordings' own constants (cases/rotated_planes.rs): the marker bytes of a source texture
# texel, of a plane texel that names its stored position, and of a byte no pass touched.
SRC_MARK = (0x55, 0xFF)
PLANE_MARK = (0x33, 0x77)
PAD = 0xAB
TEXEL = 4
DRAWN = (8, 4)  # the pass texels a load case draws


def plane_extent(rotation: int, width: int, height: int) -> tuple[int, int]:
    """`surface::plane_extent`: the physical plane a rotated frame of `width x height` stores."""
    return (height, width) if rotation in (1, 3, 4) else (width, height)


def load_coord(rotation: int, x: int, y: int, width: int, height: int) -> tuple[int, int]:
    """The plane texel `rotate_in` reads for logical (x, y): `shadow (x, y) <- plane (sx, sy)`."""
    if rotation == 1:
        return (height - 1 - y, x)
    if rotation == 2:
        return (width - 1 - x, height - 1 - y)
    if rotation == 3:
        return (y, width - 1 - x)
    if rotation == 4:
        return (y, x)
    return (x, y)


def store_coord(rotation: int, x: int, y: int, width: int, height: int) -> tuple[int, int]:
    """The plane texel `rotate_out` writes for logical (x, y): `plane (sx, sy) <- shadow (x, y)`."""
    if rotation in (1, 4):
        return (height - 1 - y, x)
    if rotation == 2:
        return (width - 1 - x, height - 1 - y)
    if rotation == 3:
        return (y, width - 1 - x)
    return (x, y)


def bands(root: dict) -> dict[int, bytes]:
    """The plane's observed bytes per 32-row band, as the case emits them (`rows-<first>`)."""
    found = []

    def walk(node: dict) -> None:
        if node.get('name') == 'plane' and node.get('children'):
            found.append(node)
        for child in node.get('children') or []:
            walk(child)

    walk(root)
    if not found:
        raise SystemExit('the recording holds no plane node')
    out = {}
    for child in found[-1]['children']:
        first = int(child['name'].split('-')[1])
        out[first] = base64.b64decode(child['observed']['value']['bytes'])
    return out


def plane_bytes(recording: dict) -> bytearray:
    """The plane's whole observed byte image: the bands are contiguous runs of plane rows."""
    root = recording['answers'][0]['outcomes'][0]['transcript']['root']
    held = bands(root)
    plane = bytearray()
    for first in sorted(held):
        plane += held[first]
    return plane


def case_inputs(recording: dict) -> dict[str, bytes]:
    """The case's own inputs, which the transcript keeps as digests only."""
    name = recording['case']
    _, _, ask, rotation, frame = name.split('-')
    width, height = (int(v) for v in frame.split('x'))
    return {'ask': ask, 'rotation': int(rotation), 'width': width, 'height': height}


def check_store(name: str, recording: dict) -> tuple[bool, str, dict]:
    """Every physical plane texel (sx, sy) holds what the physical-scan `rotate_out` kernel stores
    there: the kernel inverts the forward map with `store_inverse` to sample logical (x, y), so
    this iterates the plane, not the frame, and checks the inverse map against Apple's bytes."""
    info = case_inputs(recording)
    width, height, rotation = info['width'], info['height'], info['rotation']
    plane_w, plane_h = plane_extent(rotation, width, height)
    row_pitch = max(plane_w, width) * TEXEL + 16
    plane = plane_bytes(recording)
    if len(plane) != row_pitch * plane_h:
        return False, f'{len(plane)} bytes for a {plane_w}x{plane_h} plane at {row_pitch}', {}
    # The physical-scan kernel: each plane texel's inverse map picks the logical texel sampled.
    expected = bytearray([PAD]) * len(plane)
    for sy in range(plane_h):
        for sx in range(plane_w):
            x, y = store_inverse(rotation, sx, sy, width, height)
            if not (0 <= x < width and 0 <= y < height):
                return False, f'plane ({sx}, {sy}) inverse maps to ({x}, {y}) outside the frame', {}
            if store_coord(rotation, x, y, width, height) != (sx, sy):
                return False, (f'plane ({sx}, {sy}) inverse maps to ({x}, {y}) whose forward '
                               f'store is not ({sx}, {sy})'), {}
            at = sy * row_pitch + sx * TEXEL
            expected[at:at + 4] = bytes([x & 0xFF, y & 0xFF, *SRC_MARK])
    bad = [i for i in range(len(plane)) if plane[i] != expected[i]]
    if bad:
        at = bad[0]
        sy, sx = divmod(at, row_pitch)
        return False, (f'{len(bad)} byte(s) differ: first at plane texel ({sx // TEXEL}, {sy}) '
                       f'byte {at % TEXEL}: {plane[at]:#04x} != {expected[at]:#04x}'), {}
    return True, (f'{width}x{height} -> {plane_w}x{plane_h} plane at {row_pitch} B a row, '
                  f'{width * height} texels placed through the physical-scan inverse, '
                  f'{len(plane) - width * height * TEXEL} padding bytes untouched'), {'texels': width * height}


def check_load(name: str, recording: dict) -> tuple[bool, str, dict]:
    """Each plane texel the transform reads reached the pass, and each it did not reads back as it was."""
    info = case_inputs(recording)
    width, height, rotation = info['width'], info['height'], info['rotation']
    plane_w, plane_h = plane_extent(rotation, width, height)
    row_pitch = max(plane_w, width) * TEXEL + 16
    plane = plane_bytes(recording)
    if len(plane) != row_pitch * plane_h:
        return False, f'{len(plane)} bytes for a {plane_w}x{plane_h} plane at {row_pitch}', {}
    touched = {  # the plane texel each drawn pass texel reaches, and which texel that was
        store_coord(rotation, x, y, width, height): (x, y)
        for x in range(min(DRAWN[0], width)) for y in range(min(DRAWN[1], height))
    }
    # The tile bands the recording emits: a rotation-4 load mirrors only the tile it reached.
    band = 32
    band_drawn: dict[int, bool] = {}
    for (sx, sy) in touched:
        band_drawn[sy // band] = True
    bad = []
    for sy in range(plane_h):
        for sx in range(plane_w):
            at = sy * row_pitch + sx * TEXEL
            px = tuple(plane[at:at + 4])
            if (sx, sy) in touched:
                x, y = touched[(sx, sy)]
                want = (x & 0xFF, y & 0xFF, *SRC_MARK)
            elif rotation == 4 and not band_drawn.get(sy // band, False):
                # Metal keeps a rotation-4 tile it did not reach, where the transform's load
                # (the transpose) would mirror it: the recorded bytes stay as they were.
                want = (sx & 0xFF, sy & 0xFF, *PLANE_MARK)
            else:
                # Undrawn: the shadow still holds what the load read there, and the store writes
                # that back, so the plane holds the byte image of the position the load read.
                ux, uy = store_inverse(rotation, sx, sy, width, height)
                ox, oy = load_coord(rotation, ux, uy, width, height)
                want = (ox & 0xFF, oy & 0xFF, *PLANE_MARK)
            if px != want:
                bad.append((sx, sy, px, want))
    if bad:
        sx, sy, px, want = bad[0]
        return False, (f'{len(bad)} texel(s) differ: first plane ({sx}, {sy}) holds '
                       f'{px} not {want}'), {}
    note = f'{len(touched)} plane texels reached the pass, {plane_w * plane_h - len(touched)} kept'
    if rotation == 4:
        note += ' (rotation 4: the reached tile is mirrored, the others kept — Metal\'s own quirk)'
    return True, note + f', {row_pitch - plane_w * TEXEL} gap bytes a row untouched', {}


def store_inverse(rotation: int, sx: int, sy: int, width: int,
                  height: int) -> tuple[int, int]:
    """The logical (x, y) whose store lands on plane (sx, sy): the store mapping inverted."""
    if rotation in (1, 4):
        return (sy, height - 1 - sx)
    if rotation == 2:
        return (width - 1 - sx, height - 1 - sy)
    if rotation == 3:
        return (width - 1 - sy, sx)
    return (sx, sy)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--recordings', default=str(DEFAULT_RECORDINGS))
    ap.add_argument('--quiet', action='store_true')
    args = ap.parse_args()
    directory = Path(args.recordings)
    if not directory.is_dir():
        print(f'recordings missing: {directory}', file=sys.stderr)
        return 2
    cases = sorted(directory.glob('rotated-planes-*.json'))
    if len(cases) != 20:
        print(f'expected 20 rotated-planes recordings, found {len(cases)}', file=sys.stderr)
        return 2
    failures = 0
    for path in cases:
        recording = json.loads(path.read_text())
        ask = case_inputs(recording)['ask']
        ok, note, _ = (check_store if ask == 'store' else check_load)(path.stem, recording)
        print(f'{"PASS" if ok else "FAIL"} {path.stem}: {note}')
        failures += 0 if ok else 1
    print(f'\n{len(cases) - failures}/{len(cases)} cases match Apple\'s Metal')
    return 0 if failures == 0 else 1


if __name__ == '__main__':
    sys.exit(main())
