# SK-01 真机回归验证（2026-12-04）

- 新镜像：`gen/img/boot-sk01-20261204-0235.img` sha256 `3cced5450a37…`
- 新日志：`gen/bootlog/boot-sk01-20261204-0235/untagged-023009/msgbuf.txt`（boot_id=1128747675，跑到 77.5s）
- 基线：`gen/bootlog/boot-p1b-20261203-2130/untagged-212741/msgbuf.txt`（boot_id=658492652，跑到 266s）

## 判据一：四行关键标记全部仍在

| 标记 | 基线 | SK-01 |
|---|---|---|
| `Kext registered class DaguGpuBringUpService` | 29.099s | 53.696s |
| `dagu_platform_late_init() registered=1` | 33.287s | 57.797s |
| `DaguGpuBringUpService::start(provider=IOResources)` | 33.549s | 58.044s |
| `matching IOAcceleratorES -> 1` | 48.206s | 72.409s |
| `published: NativeAdrenoGpu` | 48.297s | 72.498s |

（绝对时刻整体后移是本次启动更慢；相对间隔一致。）

## 判据二：bring-up 段（至 publish 为止）逐行对比

两侧各 308 行，语义（屏蔽 file:line / pa / elapsed / 硬件读数后）差异 **10 行**，全部可解释：

1. **`sCR0 wrote=0xe61c36` → `0xe71c36`（bit16）**：该值来自 `io_.Read(kSCr0)` 的硬件返回值再做位运算（`A650Smmu.cpp:105-113`）。bit16 **不在我们任一掩码集合内**（只动 bit0/1/2/4/5/11/12/13/14/15/22/23），属**两次启动的硬件复位态差异**，非代码改动引起。
2. **`DumpSmmuFault` 的 `fsynr` 0x436 vs 0x20436**：同类硬件读数波动（已在掩码内）。
3. **`HfiProtocolStart` elapsed 5us vs 4us**：时间测量抖动。
4. **publish 附近 5 行顺序交错**：`AGXAccelerator` 发布行 / `NotePropertyRead` 行由不同线程打印，属日志交错；`NotePropertyRead` 在两份日志的 bring-up 段均为 3 次（基线全程 13 次是因为它跑得更久、后续还有属性读取）。
5. **`A650Cp.cpp:380` → `A650Cp.cpp:330` 等行号变化**：拆分把代码搬到了 ring/submit，**行号必然变化**，属预期。

## 判据三：CP 消费序列一致（关键行为）

```
Init() buffers: sqe pa=…(0x13000) ring pa=…(0x8000) memptrs … scratch …
LoadSqe() sqe loaded: 7907 words (31628 bytes)
HwInit() hw_init done: gbif=0 int_mask=0x13d0e3c2 apriv=0x6e
RingProgram() ring programmed: base=0x62000000 cntl=0x20c rptr_addr=0x63000000
SubmitMeInit() me_init submitted: 9 dwords, wptr=9
SubmitMeInit() cp consumed the ring: rptr_reg=9 rptr_mem=9 wptr=9 (polls=1)
=== CP ready: sqe=77824B ring=32768B rptr=9 wptr=9 consumed=1 ===
RingStart() ring start: wptr=9 rptr=9
```
两侧完全一致 ⇒ **拆分没有改变任何寄存器写序列或 CP 行为**。

## 结论

**SK-01 PASS**：符号守恒、构建/测试通过、真机 bring-up 行为一致，差异均为行号重排与硬件读数抖动。
