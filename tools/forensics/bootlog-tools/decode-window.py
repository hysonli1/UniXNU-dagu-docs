#!/usr/bin/env python3
"""BootLog 窗口解码器 + 代际抢救器（dagu）。

用法（两种都支持）：
    decode-window.py --decode log.bin --out bootlog/        # 与 pull-bootlog.py --decoder 兼容
    decode-window.py log.bin --out bootlog/

设计依据：package/common/bootlog/BootLog.cpp 的 `boot_log_header` v1..v6，
以及 1 MiB 消息区「每轮从偏移 0 开始、只写 ceil(msg_bytes/4096) 个块」的写入方式
（BootLog.cpp 的 msgBlocks 循环）。因此磁盘上每个 4 KiB 块都可能来自**不同的一次启动**：
块 0..k 属本次启动，k+1.. 以后是上几次启动残留的流。本工具按块切代际，
把所有代际都导出，而不是只看 header 声明的本次启动。

输出：
    header.txt            解析后的头部（含 v6 的 gpu_* / prev_* 字段）
    msgbuf.txt            本次启动的 kmsg（有界，受 header 约束）
    latest.txt, slots.txt 同上游解码器
    gpu.txt               v6：GPU 专用持久通道（没有则为空文件）
    segments.txt          代际清单（每段的时间范围、块区间、字节数）
    segments/seg-NNN.txt  每代际的完整文本（可直接 grep）
"""
import argparse
import re
import struct
import sys
from pathlib import Path

BLOCK = 4096

# v1 头部 + 后续版本各自追加在固定偏移上的块（与 read-sheng-log.py 完全一致，不要改动顺序）
HEADER = struct.Struct('<8sIIQQ8I6I32s')
FIELDS = ('magic', 'version', 'header_bytes', 'boot_id', 'first_lba', 'window_blocks',
          'msg_first', 'msg_blocks', 'msg_bytes', 'slot_first', 'slot_blocks', 'slot_count',
          'slots_written', 'uptime_s', 'rounds', 'write_errors', 'gpt_open', 'gpt_last',
          'state', 'tag')
EXPORT_AT = HEADER.size                  # 120: export_first/blocks/bytes/generation
EXPORT3_AT = EXPORT_AT + 16              # 136: export_below
DIAG_AT = EXPORT3_AT + 4                 # 140: diag_first, diag_bytes
MSG5_AT = DIAG_AT + 8                    # 148: msg_mode, msg_resyncs, msg_head_lo/hi
MSG5_END = MSG5_AT + 16                  # 164
# v6(本仓提案) 追加，全部放在 164 之后 —— 旧解码器读到 164 就停，不会读到它们。
V6 = struct.Struct('<17I')
V6_FIELDS = ('gpu_first', 'gpu_blocks', 'gpu_head_lo', 'gpu_head_hi',
             'gpu_bytes', 'gpu_lines', 'gpu_resyncs', 'gpu_generation',
             'msg_written_lo', 'msg_written_hi', 'boot_index', 'prev_boot_lo', 'prev_boot_hi',
             'prev_state', 'prev_uptime_s', 'panic_attempts', 'sys_msg_bytes')
V6_AT = MSG5_END

TS = re.compile(rb'\[\s*([0-9]{1,6}\.[0-9]{1,6})\]')
STATE = {0: 'blank', 1: 'boot-started', 2: 'round-committed', 3: 'write-error',
         4: 'panic-entering', 5: 'panic-flushed', 6: 'panic-text-flushed'}


def parse_header(blob):
    if len(blob) < BLOCK:
        raise SystemExit(f'window too short ({len(blob)} bytes)')
    h = dict(zip(FIELDS, HEADER.unpack_from(blob)))
    if h['version'] >= 2:
        (h['export_first'], h['export_blocks'], h['export_bytes'],
         h['export_generation']) = struct.unpack_from('<4I', blob, EXPORT_AT)
    if h['version'] >= 3:
        (h['export_below'],) = struct.unpack_from('<I', blob, EXPORT3_AT)
    if h['version'] >= 4:
        h['diag_first'], h['diag_bytes'] = struct.unpack_from('<II', blob, DIAG_AT)
    if h['version'] >= 5:
        mode, resyncs, low, high = struct.unpack_from('<4I', blob, MSG5_AT)
        h['msg_mode'], h['msg_resyncs'] = mode, resyncs
        h['msg_head'] = low | (high << 32)
    if h['version'] >= 6:
        values = V6.unpack_from(blob, V6_AT)
        h.update(dict(zip(V6_FIELDS, values)))
        h['gpu_head'] = h.pop('gpu_head_lo') | (h.pop('gpu_head_hi') << 32)
        h['msg_written'] = h.pop('msg_written_lo') | (h.pop('msg_written_hi') << 32)
        h['prev_boot'] = h.pop('prev_boot_lo') | (h.pop('prev_boot_hi') << 32)
    return h


def area(blob, first, blocks):
    return blob[first * BLOCK:(first + blocks) * BLOCK]


def stream(area_bytes, head, cap=None):
    """流式环（msg_mode=1 / gpu）：最新 min(head, cap) 字节以 head%cap 结尾。"""
    cap = cap or len(area_bytes)
    if head <= cap:
        return area_bytes[:head]
    at = head % cap
    text = area_bytes[at:] + area_bytes[:at]
    # A partially filled last block is written zero-padded; those zeros are past the stream head,
    # so the retained window starts with them. Drop them rather than a torn first line.
    return text.lstrip(b'\x00')


def messages(blob, h):
    a = area(blob, h['msg_first'], h['msg_blocks'])
    if h.get('msg_mode') != 1:
        return a[:h['msg_bytes']]
    return stream(a, h['msg_head'])


def blocks_of(area_bytes, size=BLOCK):
    return [area_bytes[i * size:(i + 1) * size] for i in range(len(area_bytes) // size)]


def block_span(blk):
    hits = [float(m.group(1)) for m in TS.finditer(blk)]
    if not hits:
        return None
    return hits[0], hits[-1]


def generations(area_bytes):
    """把消息区按「时间戳倒退」切代际。每次启动都从偏移 0 写自己的前缀，
    所以块边界就是代际边界；一个代际内部块的时间戳必须单调不减。"""
    runs, cur = [], None
    for i, blk in enumerate(blocks_of(area_bytes)):
        span = block_span(blk)
        if span is None:
            if cur is not None and not blk.strip(b'\x00'):
                runs.append(cur)
                cur = None
            continue
        first, last = span
        if cur is None:
            cur = [i, i, first, last, 0]
        elif first + 0.5 < cur[3]:
            runs.append(cur)
            cur = [i, i, first, last, 0]
        else:
            cur[1] = i
            cur[3] = max(cur[3], last)
        cur[4] = cur[4] + 1 if False else 1
    if cur is not None:
        runs.append(cur)
    return runs


def decode(blob, out):
    h = parse_header(blob)
    magic = h['magic']
    if magic not in (b'SHLOG001', b'SHLOG002'):
        raise SystemExit(f'no log header (magic {magic!r}): nothing was written, or the window is not the log')
    tag = h['tag'].split(b'\0')[0].decode(errors='replace') or 'untagged'
    run = out / f'{tag}-{h["boot_id"]:x}'
    run.mkdir(parents=True, exist_ok=True)
    (run / 'log.bin').write_bytes(blob)

    lines = []
    for key, value in h.items():
        if isinstance(value, bytes):
            value = value.split(b'\0')[0].decode(errors='replace')
        lines.append(f'{key}={value}')
    (run / 'header.txt').write_text('\n'.join(lines) + '\n')

    msg = messages(blob, h)
    (run / 'msgbuf.txt').write_bytes(msg)

    # v6：GPU 专用持久通道
    gpu = b''
    if h.get('version', 0) >= 6 and h.get('gpu_blocks'):
        g = area(blob, h['gpu_first'], h['gpu_blocks'])
        gpu = stream(g, h['gpu_head'])
    (run / 'gpu.txt').write_bytes(gpu)

    count, written = h['slot_count'], h['slots_written']
    slots = []
    if count:
        first = max(0, written - count)
        for n in range(first, written):
            at = (h['slot_first'] + (n % count) * h['slot_blocks']) * BLOCK
            slots.append(blob[at:at + h['slot_blocks'] * BLOCK].split(b'\0')[0].decode(errors='replace'))
    (run / 'slots.txt').write_text('\n'.join(slots))
    (run / 'latest.txt').write_text(slots[-1] if slots else '')

    # 代际抢救：只对 v5 的「每轮从偏移 0 重写整个线性副本」有意义 —— 每次启动覆盖块的
    # 0..k，之后的块是上几次启动的残留。v6 的 msg_mode=1 是真正的环形流，块序不代表时间序，
    # 强行切代际只会切出假段，所以直接跳过（环形流本身已经是连续的）。
    seg_dir = run / 'segments'
    seg_dir.mkdir(exist_ok=True)
    index, segno = [], 0
    if h.get('msg_mode') == 1:
        (run / 'segments.txt').write_text('stream ring (msg_mode=1): the window is one continuous stream, no salvage needed\n')
    else:
      for (a, b, t0, t1, _) in generations(area(blob, h['msg_first'], h['msg_blocks'])):
        text = b''.join(blocks_of(area(blob, h['msg_first'], h['msg_blocks']))[a:b + 1])
        name = f'seg-{segno:03d}.txt'
        (seg_dir / name).write_bytes(text)
        index.append(f'{name}  blocks {a}..{b}  ts {t0:.3f}..{t1:.3f}  ({t1 - t0:.1f}s, {len(text)} bytes)')
        segno += 1
      (run / 'segments.txt').write_text('\n'.join(index) + '\n')

    st = h['state']
    print(f'{run}: tag={tag} uptime={h["uptime_s"]}s rounds={h["rounds"]} errors={h["write_errors"]} '
          f'state={st}({STATE.get(st, "?")}) msgbuf={len(msg)} gpu={len(gpu)} salvage={len(index)} segments')
    for line in index:
        print('  ' + line)
    if h.get('version', 0) >= 6:
        print(f'  prev boot {h["prev_boot"]:x} state={h["prev_state"]}({STATE.get(h["prev_state"], "?")}) '
              f'uptime={h["prev_uptime_s"]}s  panic_attempts={h["panic_attempts"]} resyncs={h["msg_resyncs"]}')
    return run


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('window', nargs='?', help='32 MiB 窗口文件（log.bin）')
    ap.add_argument('--decode', type=Path, help='同 window，兼容 read-sheng-log.py 的命令行')
    ap.add_argument('--out', type=Path, default=Path('bootlog-out'))
    a = ap.parse_args()
    src = a.decode or (Path(a.window) if a.window else None)
    if not src:
        ap.error('需要窗口文件：decode-window.py log.bin --out DIR')
    decode(src.read_bytes(), a.out)


if __name__ == '__main__':
    main()
