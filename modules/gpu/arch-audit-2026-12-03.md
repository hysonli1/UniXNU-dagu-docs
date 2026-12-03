# TAP-2 架构健康度审计（2026-12-03）

三路并行审计（接口契约 / 内存映射 / 文档与测试），结论：**架构已漂移，存在两套并行链路**。

## P0 已修（本次提交）

| # | 问题 | 修法 |
|---|---|---|
| 1 | CP 三块（SQE/ring/memptrs）仍用 `kIOMapWriteCombineCache` 且做写后读回校验，与 `A650Memory` 的"WC 读回不可靠"结论矛盾；memptrs 还是 CP 写 CPU 读 | 改 `kIOMapInhibitCache` |
| 2 | `InitContext` 之后新增的 SMMU 映射（CP 三块）从不 clean、无 TLBI，NC walk 可能读到 0 | `A650Smmu::Map` 在 `context_ready_` 时 `pt_.Flush()` + CB0 TLBIALL/TLBSYNC |
| 3 | `Clean()` 是 no-op 且有一条同 `#ifdef` 写了两次的**死分支**；注释仍讲 write-combine | 删死分支，注释改为"非缓存视图，无需 flush" |
| 4 | `A650Memory.h` 仍写 icache "2 MiB" | 改 0xFFC000 |
| 5 | 冷启动注释写"冷启动不做 RSC 唤醒"，紧接着代码做完整握手 | 删反向结论，改为引用真机工作实现 |
| 6 | `HfiNotify` 注释仍说"可缓存映射 + 显式 flush" | 改为"非缓存，barrier 仅为次序" |
| 7 | **测试橡皮图章**：icache 只断言 `bytes>=0x10000`，旧值 0x200000 也能过 —— 正是 `far=0xA4A1E0` 真机故障漏网的原因 | 断言 `iova==0x4000 && bytes==0xFFC000 && iova+bytes==0x1000000` |

## P1 待办（未改，按风险排序）

1. **两套并行架构**：`GpuDevice::Start()`（阶段机 + `GpuContext`）真机从未调用，只有 host 测试用；真机走 `ProbeDevices→Init→StartGmu→StartEngine`。而阶段机本身必然失败：`RscInit`→Unsupported、`StagePublish`→Unsupported、从不 `AttachMemory`、且 `GmuLoadHfi` + `GmuColdStart` 会冷启动两次。→ 二选一收敛（删阶段机，或把 StartGmu 搬进阶段表）。
2. `GpuDevice.h` 注释仍写 "…ZAP → OOB clear → GX"，实现里这两步已移除。
3. 断点表：文档登记了 34 个不存在的编号、15 个未登记、10 个编号双语义；`spin_mark` 精确匹配，故"从 100 往上逐个试"已失效 → 必须改编号分区。
4. kit 死重：`REQUIRED` 强制导出 `A650GmuColdStart`/`A650GmuLoadAndStartHfi`/`A650GmuPowerGx`，前两个唯一调用者是已死的阶段机；`A650GmuRegions.c` 无调用者。
5. `A650GmuAdapter` 1043 行、17 个 override，职责过载（固件过滤/块规划/8 段时序/HFI 策略/fault 解码/GX 上电）；`BuildConfig` 被调用 4 次，每次重做 1 MiB 过滤。
6. `GpuSmmu::Unmap`/`Reset` 空实现；`A650Smmu::Stop` 不在接口内。
7. host 测试不编译 `cp/`、`gmu/`、`A650Board`，CP 与冷启动零覆盖。

## 指令来源

- 全部寄存器步骤：开源 kernel `drivers/gpu/msm/`
- 与 kernel 冲突时的裁决：同 SoC/GPU 的真机工作实现（`refs/other/SM8250_UniXNU-tb371fc`）
