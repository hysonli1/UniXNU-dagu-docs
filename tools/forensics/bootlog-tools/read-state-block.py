#!/usr/bin/env python3
"""Read the v6 durable state block (window block 273) and the A/B header slots.

The writer keeps three independent records in the same window:

    block 0    primary header (what decode-window.py reads)
    block 1..256  message ring stream (msg_mode=1)
    block 273  state block  "SHLOGST1" - written and synced every second, independent of the
               message area, so it still exists when the message write kept failing
    block 274  backup header - the primary header that the current commit superseded

Usage:
    python3 read-state-block.py --window log.bin          # whole 32 MiB window pulled by dd
    python3 read-state-block.py --window log.bin --json   # machine readable
"""
import argparse, json, struct, sys

BLOCK = 4096
HEADER_SLOT = 0
STATE_SLOT = 273
BACKUP_SLOT = 274
COMT = 0x434F4D54

STATES = {0: 'blank', 1: 'boot-started', 2: 'round-committed', 3: 'write-error',
          4: 'panic-entering', 5: 'panic-flushed', 6: 'panic-text-flushed'}


def crc32(data):
    c = 0xffffffff
    for byte in data:
        c ^= byte
        for _ in range(8):
            c = (c >> 1) ^ (0xedb88320 if c & 1 else 0)
    return (~c) & 0xffffffff


def read_header(blob, slot):
    base = slot * BLOCK
    if len(blob) < base + 256:
        return None
    head = blob[base:base + 256]
    if head[0:8] != b'SHLOG001':
        return None
    version, header_bytes = struct.unpack_from('<II', head, 8)
    if version < 6:
        return {'version': version, 'committed': False, 'reason': 'v5 header (no commit fields)'}
    (magic,) = struct.unpack_from('<8s', head, 0)
    names = ['gpu_first', 'gpu_blocks', 'gpu_head_lo', 'gpu_head_hi', 'gpu_bytes', 'gpu_lines',
             'gpu_resyncs', 'gpu_generation', 'msg_written_lo', 'msg_written_hi', 'boot_index',
             'prev_boot_lo', 'prev_boot_hi', 'prev_state', 'prev_uptime_s', 'panic_attempts',
             'sys_msg_bytes']
    v6 = dict(zip(names, struct.unpack_from('<17I', head, 164)))
    seq_lo, seq_hi, crc, prev_crc, commit, slot_id = struct.unpack_from('<6I', head, 232)
    stored = crc
    # The writer CRCs the whole 256-byte header with hdr_crc (240) and hdr_commit (248) zeroed.
    buf = bytearray(head)
    struct.pack_into('<I', buf, 240, 0)
    struct.pack_into('<I', buf, 248, 0)
    calc = crc32(bytes(buf))
    return {
        'version': version,
        'header_bytes': header_bytes,
        'slot': slot_id,
        'seq': (seq_hi << 32) | seq_lo,
        'committed': commit == COMT,
        'crc_ok': stored == calc,
        'crc': stored,
        'prev_crc': prev_crc,
        'boot_index': v6['boot_index'],
        'prev_state': v6['prev_state'],
        'prev_state_name': STATES.get(v6['prev_state'], '?'),
        'prev_uptime_s': v6['prev_uptime_s'],
        'panic_attempts': v6['panic_attempts'],
        'state': struct.unpack_from('<I', head, 84)[0],
        'msg_mode': struct.unpack_from('<I', head, 148)[0],
        'msg_resyncs': struct.unpack_from('<I', head, 152)[0],
        'msg_head': (struct.unpack_from('<I', head, 160)[0] << 32) | struct.unpack_from('<I', head, 156)[0],
        'uptime_s': struct.unpack_from('<I', head, 64)[0],
        'rounds': struct.unpack_from('<I', head, 68)[0],
        'write_errors': struct.unpack_from('<I', head, 72)[0],
        'tag': head[88:120].split(b'\0')[0].decode('latin1'),
    }


def read_state(blob):
    base = STATE_SLOT * BLOCK
    if len(blob) < base + 64:
        return None
    blk = blob[base:base + BLOCK]
    if blk[0:8] != b'SHLOGST1':
        return None
    version, boot_index, state, rounds, errors, attempts = struct.unpack_from('<6I', blk, 8)
    uptime_ms, msg_head, msg_bufx = struct.unpack_from('<3Q', blk, 32)
    msg_size, reserved, stored = struct.unpack_from('<3I', blk, 56)
    calc = 0
    for off in range(0, 64 - 4, 4):
        calc = (calc + struct.unpack_from('<I', blk, off)[0]) & 0xffffffff
    return {
        'version': version, 'boot_index': boot_index,
        'state': state, 'state_name': STATES.get(state, '?'),
        'rounds': rounds, 'write_errors': errors, 'panic_attempts': attempts,
        'uptime_ms': uptime_ms, 'msg_head': msg_head, 'msg_bufx': msg_bufx,
        'msg_size': msg_size, 'sum_ok': stored == calc, 'recovered_from_backup': bool(reserved & 1),
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--window', required=True, help='whole window pulled with dd (>= 275 blocks)')
    ap.add_argument('--json', action='store_true')
    args = ap.parse_args()
    blob = open(args.window, 'rb').read()
    out = {
        'primary': read_header(blob, HEADER_SLOT),
        'backup': read_header(blob, BACKUP_SLOT),
        'state_block': read_state(blob),
    }
    if args.json:
        print(json.dumps(out, indent=2))
        return 0
    p, b, s = out['primary'], out['backup'], out['state_block']
    def line(label, h):
        if not h:
            print(f'{label:8s} 不存在')
            return
        if 'reason' in h:
            print(f'{label:8s} {h["reason"]}')
            return
        print(f'{label:8s} seq={h["seq"]} committed={h["committed"]} crc_ok={h["crc_ok"]} '
              f'boot_index={h["boot_index"]} state={h["state"]} prev_state={h["prev_state"]}({h["prev_state_name"]}) '
              f'prev_uptime={h["prev_uptime_s"]}s panic_attempts={h["panic_attempts"]} '
              f'msg_mode={h["msg_mode"]} msg_head={h["msg_head"]} resyncs={h["msg_resyncs"]} '
              f'rounds={h["rounds"]} errors={h["write_errors"]} uptime={h["uptime_s"]}s')
    line('primary', p)
    line('backup', b)
    if s:
        print(f'state    boot_index={s["boot_index"]} state={s["state"]}({s["state_name"]}) '
              f'uptime={s["uptime_ms"]}ms rounds={s["rounds"]} errors={s["write_errors"]} '
              f'panic_attempts={s["panic_attempts"]} msg_head={s["msg_head"]} '
              f'bufx={s["msg_bufx"]}/{s["msg_size"]} sum_ok={s["sum_ok"]} '
              f'recovered_from_backup={s["recovered_from_backup"]}')
    else:
        print('state    不存在（v5 窗口，或状态块没写成功）')
    return 0


if __name__ == '__main__':
    sys.exit(main())
