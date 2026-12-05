# SK-01/02/04 真机回归验证（骨架拆分，2026-12-04）

> 合并自 `reports/gpu-audit/sk0{1,2,4}-verify.md`（原始报告已随清理任务删除；完整内容在本文件）。
> 判据统一是 **symbols 守恒 + 真机 bring-up 日志逐行 diff**：skeleton 阶段只允许"代码位置变化"。

## 判据模板

每轮都对比四行关键标记 + bring-up 段（至 publish 为止）逐行语义 diff（屏蔽 `file:line` / PA / elapsed / 硬件读数抖动）：

```
Kext registered class DaguGpuBringUpService
dagu_platform_late_init() registered=1
DaguGpuBringUpService::start(provider=IOResources)
matching IOAcceleratorES -> 1   →   published: NativeAdrenoGpu
```

CP 消费序列（`LoadSqe → HwInit → RingProgram → SubmitMeInit → CP ready`）必须逐行一致；
差异只允许是行号重排（拆分必然）、元类/符号地址变化（TU 顺序变）、线程交错、硬件复位态读数抖动。

## SK-01（cp → cp + ring + submit）

- 镜像 `boot-sk01-20261204-0235.img`（`3cced5450a37…`），日志跑到 77.5 s；基线 `boot-p1b-20261203-2130`（266 s）。
- bring-up 段两侧各 308 行，差异 10 行：`sCR0 bit16`（硬件复位态波动，不在我方掩码内）、`fsynr 0x436 vs 0x20436`、HFI 5/4 µs、publish 附近 5 行线程交错、行号变化。
- **CP 行为完全一致**（`me_init 9 dwords`、`rptr_reg=9 rptr_mem=9 wptr=9 polls=1`）⇒ PASS。

## SK-02（`A650Accelerator.cpp` 1196 行 → Publish + UserClient + Diag）

- 镜像 `boot-sk02-20261204-0255.img`（`0d8bb784…`），跑到 166.7 s；对照 SK-01。
- bring-up 段 308/309 行，差异 11 行：`Kext registered` 交错、`sCR0 bit16`（同 SK-01，证实是启动间硬件态）、`IOBusyInterest` 位置、**元类地址 `…5330 → …3a8`**（TU 顺序变化，预期）、兜底行位置。
- CP 消费序列、SMMU 路由、GMU 冷启动（`fw_init=0x100`）逐行一致 ⇒ PASS。

## SK-04（删空壳死代码）

- 镜像 `boot-sk04-20261204-0325.img`（`5bde66bd…`），跑到 112.1 s；对照 SK-03。
- 差异 3 行，其中 `accelerator instance registered manually (no driver would)` **消失**：查清是兜底路径正常跳过（`A650Publish.cpp` 先 `serviceMatching`，`tracked==true` 才不 `addInstance`；SK-03 是 `tracked=false` 的兜底），**不是回归**。
- 最终判据一致：`accelerator personality registered` → `matching IOAcceleratorES -> 1` → `published: NativeAdrenoGpu` ⇒ PASS。

## 结论

三次拆分均 **符号集合守恒、构建/host 测试通过、真机寄存器写序列与 CP 行为不变**。
