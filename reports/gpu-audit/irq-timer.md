# GPU 架构审计 —— irq-timer 模块（A650Irq + A650Cp 的 fence/timer/等待路径）

> 审计对象：`package/Gpu/irq/A650Irq.{h,cpp}`（127 行）、`package/Gpu/cp/A650Cp.cpp`（666 行，fence/timer/等待部分）、`package/Gpu/include/GpuIrq.h`、`package/Gpu/include/A650Regs.h`、调用方 `core/GpuDevice.cpp` 与 `service/A650Accelerator.cpp`。
> 对照：参考实现 `refs/other/SM8250_UniXNU-tb371fc/drivers/Adreno650/NativeAdrenoIrq.cpp`（138 行）、`NativeAdrenoTimer.cpp`（55 行）、`package/Tb371fcGpu/GpuProbe.cpp`；msm 开源流程 `refs/dagu/Xiaomi_Kernel_OpenSource/drivers/gpu/msm/`（a6xx_reg.h、adreno_a6xx.c、adreno.c、adreno-gpulist.h）。
> 所有行号均为本 agent 亲自读到的内容。每条结论标注 code_fact / inference。

---

## 0. 结论摘要

1. **中断投递是纯轮询、且"轮询"本身只发生一次**：`A650Irq::Poll()` 唯一的调用点是启动自检后的单次检查（GpuDevice.cpp:235），运行期没有任何周期性故障观察。
2. **"本端口没有 GIC"的代码注释已经与内核事实冲突**：本内核的 ArmCpu 驱动已实现 `armcpu_spi_attach`（tree/drivers/ArmCpu/ArmCpu.cpp:1319-1347），NativeUfs 已实际用它接线 SPI 265（package/NativeUfs-dagu/NativeUfs.cpp:1149-1156）。GPU 的 SPI 300（INTID 332）只是没有接。
3. **清中断位的寄存器用错**：三处都写 `RBBM_INT_0_STATUS(0x201)` 清位（A650Irq.cpp:74/115/122），而 vendor 内核与参考实现一律通过 `RBBM_INT_CLEAR_CMD(0x37)` 清（adreno.c:710-711、GpuProbe.cpp:1011、NativeAdrenoIrq.cpp:112）。接上 GIC 后 level-high 线不会掉，必然中断风暴。
4. **掩码值与位解码正确**：`kA6xxIntMask` 逐位等价于 vendor `A6XX_INT_MASK`（0x13D0E3C2，adreno_a6xx.c:1425-1438），CP 错误位 7 位与 a6xx_reg.h:37-43 一致。
5. **挂死检测从未配置**：`RBBM_INTERFACE_HANG_INT_CNTL(0x1f)` 在 vendor 内核 hw_init 写 `(1<<30)|0x3ffff`（adreno_a6xx.c:565-566、adreno-gpulist.h:1273），我方两处 hw_init/FaultDetectInit 都没有写，注释明言"等 GIC 就位再配"。
6. **fence 完成路径只有 CPU 忙等 memptrs+4**，参考实现的 probe 路径有中断唤醒（GpuProbe.cpp:1017 `thread_wakeup`），UFS 驱动已给出本内核可用的"assert_wait + thread_block + ISR 唤醒"模式（NativeUfs.cpp:1085-1090）。
7. **Timer 无撕裂保护、无 GMU 源**：参考 NativeAdrenoTimer 有 8 次 high-low-high 重试与 GMU 计数器源，我们单次读 low/high。
8. **`WaitFenceTimeout` 的时间基准硬编码 `mach_absolute_time()/1000`**，与同包内 `absolutetime_to_nanoseconds` 的用法（A650Accelerator.cpp:22,368）及参考实现（GpuProbe.cpp:267）不一致。

---

## 1. 中断位定义与掩码 —— 逐位对照（正确，但有差异点）

### 1.1 RBBM_INT_0 位定义对照

| 位 | 我们（A650Irq.cpp） | vendor a6xx_reg.h | 参考 NativeAdrenoIrq.cpp |
|---|---|---|---|
| 0 RBBM_GPU_IDLE | 无 | :11 | IrqBitIdle :16 |
| 1 CP_AHB_ERROR | kIntCpAhbError=1 (:18) | :12 | IrqBitAhb :17 |
| 6 ATB_ASYNCFIFO_OVERFLOW | :19 | :13 | :18 |
| 7 RBBM_GPC_ERROR | :20 | :14 | :19 |
| 8 CP_SW | :21 | :15 | :20 |
| 9 CP_HW_ERROR | :22 | :16 | :21 |
| 13 CP_IB2 / 14 CP_IB1 / 15 CP_RB | :23-25 | :20-22 | :25-26 + CpPm4 |
| 20 CP_CACHE_FLUSH_TS | :26 | :25 | CpFence :32 |
| 22 ATB_BUS_OVERFLOW | :27 | :26 | :33 |
| 23 HANG_DETECT | :28 | :27 | :34 |
| 24/25 UCHE_OOB/TRAP | :29-30 | :28-29 | :35-36 |
| 28 TSB_WRITE_ERROR | :31 | :32 | :37 |

- **code_fact**：我方 14 个位定义与 vendor a6xx_reg.h:11-32 完全一致；CP 错误位 7 位（A650Irq.cpp:48-54）与 a6xx_reg.h:37-43 完全一致。
- **code_fact**：`kA6xxIntMask`（A650Irq.cpp:34-39）逐位 = vendor `A6XX_INT_MASK`（adreno_a6xx.c:1425-1438），算术验证均 = **0x13D0E3C2**；与 `A650Cp.cpp:71` 的 `kRbbmIntMaskA650 = 0x13D0E3C2` 一致。
- **code_fact（差异点）**：参考实现 `kEnableA6xx`（NativeAdrenoIrq.cpp:54-55）少 bit7(GPC)、bit8(CP_SW)、bit28(TSBWRITE)，算术 = 0x03D0E242。**我方与 vendor Linux 一致，参考实现与 Linux 不一致**——三分类属"我们做了但方式不同"，且我方有 Linux 原文作基准，不算错。

### 1.2 寄存器偏移对照

| 寄存器 | 我们（A650Regs.h） | vendor a6xx_reg.h | 参考 |
|---|---|---|---|
| RBBM_INT_0_STATUS | kRbbmInt0Status=0x201 (:41) | :123 | IrqRbbmStatus 0x0201 (:11) |
| RBBM_INT_0_MASK | kRbbmInt0Mask=0x038 (:39) | :447 | IrqRbbmMask 0x0038 (:13) |
| **RBBM_INT_CLEAR_CMD** | **缺失** | :446 (=0x00037) | IrqRbbmClear 0x0037 (:12) |
| CP_INTERRUPT_STATUS | kCpIntStatus=0x823 (:30) | :56 | IrqCpStatus 0x0823 (:14) |
| CP_HW_FAULT | kCpHwFault=0x821 (:29) | :55 | —（参考不读 HW_FAULT） |
| CP_PROTECT_STATUS | **缺失** | :57 (=0x824) | IrqCpProtect 0x0824 (:15) |
| RBBM_INTERFACE_HANG_INT_CNTL | **缺失** | :445 (=0x0001f) | — |

- **code_fact**：`A650Regs.h` 没有 0x37、0x824、0x1f 三个偏移；`package/Gpu/` 全树 grep 无 `0x37`/`INT_CLEAR` 任何使用点。

---

## 2. 清除路径错误（本模块最重要的"我们做错了"）

### 2.1 写 0x201 清位，而硬件清位口是 0x37

- **code_fact**：`A650Irq::FaultDetectInit` 写 `kRbbmInt0Status * 4, 0xffffffffu` 注释 "W1C"（A650Irq.cpp:74）；`Poll()` 错误路径写 `kRbbmInt0Status * 4, status`（A650Irq.cpp:115）；正常完成路径同样写 0x201（A650Irq.cpp:122）。
- **code_fact**：vendor 内核的 ack 唯一路径是 `RBBM_INT_CLEAR_CMD(0x37)`：`adreno_readreg(...RBBM_INT_0_STATUS, &status)`（adreno.c:701）→ `adreno_writereg(...RBBM_INT_CLEAR_CMD, status & ~int_bit)`（adreno.c:710-711）→ AHB 位最后单独清（adreno.c:734-737）。vendor 内核全树 grep 无任何写 0x201 的代码。
- **code_fact**：参考实现 ISR：`if (status) gw(0x37, status);`（GpuProbe.cpp:1011），`handle()` 里 `write32(io_.cookie, IrqRbbmClear, status)`（NativeAdrenoIrq.cpp:112），并注释 "Linux acknowledges the whole read status before decoding it"（NativeAdrenoIrq.cpp:111）。
- **code_fact**：参考 bring-up 注释明说原因："read RBBM_INT_0_STATUS and clear it through RBBM_INT_CLEAR_CMD before anything else, so the level line drops before the EOI; the same status 100000 times in a row masks the GPU interrupts"（GpuProbe.cpp:1006-1008）。
- **inference**：GPU 中断是 level-high（DTS `<0 300 4 0>`，A650Irq.h:5 自述；GpuProbe.cpp:1006 "level high = INTID 332"）。写 0x201 不产生硬件清位 → status 位保持 → 电平不掉 → GIC 反复进入 ISR。今天没有接 GIC 所以未暴露；一旦按 A650Irq.h:8 的计划"在中断服务里调用 Poll()"，第一天就会中断风暴。

### 2.2 写 CP_INTERRUPT_STATUS(0x823) 清位 —— 两个参照物都没有的先例

- **code_fact**：`Poll()` 错误路径写 `kCpIntStatus * 4, 0xffffffffu`（A650Irq.cpp:116）；`RingSubmit` 超时诊断同样写 0xffffffff（A650Cp.cpp:456）。
- **code_fact**：vendor 内核对 0x823 **只读不写**（a6xx_cp_hw_err_callback 仅 `kgsl_regread`，adreno_a6xx.c:1177；全树 grep 无写点）；参考 NativeAdrenoIrq::handle 也只读 `IrqCpStatus`（NativeAdrenoIrq.cpp:124），从不写。
- **inference**：0x823 的清除语义无本地证据（两个参照物都不清它，说明该寄存器在 a6xx 上可能是只读/自清）。写它可能无害（被忽略），但注释 "W1C" 是未经证实的硬件断言。

### 2.3 CP_HW_FAULT(0x821) 读了但从不处理

- **code_fact**：`Poll()` 读 `kCpHwFault` 只为打日志（A650Irq.cpp:103-114），没有清位、没有按 vendor 的 `status2` 语义（adreno_a6xx.c:1189-1194）上报；`RingSubmit` 超时诊断同样只读（A650Cp.cpp:435）。

---

## 3. 中断投递：轮询 vs 真中断（重点问题逐条回答）

### 3.1 我们目前是轮询还是注册了中断源

- **code_fact**：纯轮询。`A650Board::MakeIrq(io)` 直接 `new A650Irq(io)`（A650Board.cpp:48-51）；`A650Irq::Enable()` 只置标志 `enabled_ = true`（A650Irq.cpp:79-83），没有任何 GIC 接线；`Poll()` 是主动读（A650Irq.cpp:94-125）。
- **code_fact**：`Poll()` 的调用点全树只有一处：StartEngine 自检后单次检查（GpuDevice.cpp:235）；之后运行期再无人调。`A650Cp::Status()` 恒返回 0（A650Cp.cpp:583-589，注释自认"没有独立的 fault 中断记账"）。

### 3.2 本内核是否有可用的中断接线 API（grep 结论 + 证据）

- **code_fact（本内核有，且已在别的设备上用）**：
  - 内核侧实现：`out/dagu/ipados-17.7.11-21H461/dagu/tree/drivers/ArmCpu/ArmCpu.cpp:1319` `extern "C" IOReturn armcpu_spi_attach(uint32_t intid, bool edge, void (*handler)(void*), void*, uint32_t *readback, uint64_t *router)`，完整实现 GICD 编程：ICENABLER/IGROUPR/优先级 0xa0/ICFGR/IROUTER/ISENABLER + readback（ArmCpu.cpp:1286-1338）；`armcpu_spi_mask` 在 ArmCpu.cpp:1356；GIC 就绪标志 `armcpu_gic_ready = 1`（ArmCpu.cpp:547）。
  - 消费者先例：`package/NativeUfs-dagu/NativeUfs.cpp:1033-1035` weak_import 声明 + `kUfsIrq = 265 + 32`；`hostEnableInterrupt()` 实际调用 `armcpu_spi_attach(kUfsIrq, false, hostInterrupt, ...)` 并 `armcpu_spi_mask(kUfsIrq, false)`（NativeUfs.cpp:1149-1156），运行期启用（NativeUfs.cpp:1472）。
  - 内核二进制证据：mach 符号表含 `_armcpu_spi_attach`（build/xnu/.../Relocations/...yml:74095）。
- **code_fact（IOKit 标准路径也存在）**：`IOService::registerInterrupt` 声明在 EXPORT_HDRS（IOService.h:1378）；但本内核没有任何 IOInterruptController 子类实例（无 GIC nub），所以唯一可行路径是 `armcpu_spi_attach`。
- **code_fact（与代码注释的冲突点，必须指出）**：A650Irq.h:4-8 注释"本端口还没有 GIC 驱动（`A650Board::MakeIrq()` 之前直接返回 nullptr，UFS 也是纯轮询）"、A650Board.cpp:48 注释"本端口没有 GIC"、A650Irq.cpp:61-62 "这里没有中断控制器可申请"——三者都与上述事实冲突。UFS 已从纯轮询改为可接中断（NativeUfs.cpp:1022-1027 注释明说 "without the interrupt (attach refused) the host polls as before"）。**结论：GIC 接线 API 存在且被 UFS 验证过，GPU 侧只是没接。**
- **code_fact（参考用法）**：参考实现 `armcpu_spi_attach(32 + 300, false, gpuIrq, nullptr, &readback, &router)`（GpuProbe.cpp:1025），即 INTID 332、edge=false（level 触发）。

### 3.3 fence 完成路径：现在谁在读 memptrs+4

- **code_fact**：memptrs 布局 +0=rptr shadow、+4=fence（A650Cp.cpp:248-250；kFenceOffset=4，A650Cp.cpp:88），与 msm rbmemptrs 及参考一致（NativeAdrenoRing.cpp:227-228 "The timestamp goes to +4 (msm_rbmemptrs.fence), where wait() reads it"）。
- **code_fact**：读 memptrs+4 的只有 `A650Cp` 自己：
  - `WaitFence`（A650Cp.cpp:533-540，比较 `>= seq`，kPollCount=1000 × DelayUs(100µs)）
  - `WaitFenceTimeout`（A650Cp.cpp:546-569）
  - 提交前清 0：`SubmitFence`（A650Cp.cpp:520-521）、`SubmitIbs`（A650Cp.cpp:627-628）
- **code_fact**：调用链：`kMethodSubmit` → `SubmitIbs` → 同步 `WaitFence(seq)`（A650Cp.cpp:641）；`kMethodWaitFence` → `WaitFenceTimeout`（A650Accelerator.cpp:532-537）；`Submit` 的前置等待 `in->wait_fence` 也走 `WaitFenceTimeout`（A650Accelerator.cpp:498-501）；启动自检 `SelfTestFence` → `SubmitFence`（A650Cp.cpp:498-507）。除此之外全树无人读 memptrs+4。
- **code_fact（并发安全性）**：`gFenceSeq` 是非原子全局（A650Accelerator.cpp:58，`++` 于 :524/:897）；fence 槽在每次提交前被清零（A650Cp.cpp:521/628）。今天之所以没有竞态，靠的是 `IOUserClient::callExternalMethod` 默认的每客户端写锁（refer/xnu/iokit/Kernel/IOUserClient.cpp:6426-6430 `ipcEnter(defaultLocking ? kIPCLockWrite ...)`，默认值见 IOUserClient.h:254-256 bitfield 均为 1）+"单客户端准入"（A650Accelerator.cpp:60-68）。**inference**：若未来放开多客户端或改异步提交，`mp[1]=0` 的清零会击穿另一等待者（`>=` 语义被清 0 破坏），必须删掉清零、改为纯单调 seq（参考实现从不清，NativeAdrenoRing.cpp:364-380 只读）。
- **code_fact（改中断后需要的改动，逐条）**：
  1. 接 GIC：`armcpu_spi_attach(32 + 300, false, isr, ...)`（API 见 ArmCpu.cpp:1319；ID 见 GpuProbe.cpp:1025）；
  2. ISR 第一行必须 `write(0x37, status)` 先 ack（否则 level 不掉，证据见 §2.1）；
  3. ISR 内按位分类：bit20(CACHE_FLUSH_TS) → `thread_wakeup` 唤醒 fence 等待者（参考 GpuProbe.cpp:1017）；bit9 → 读 0x823/0x821 记账上报；bit23(HANG) → 关 mask（参考 GpuProbe.cpp:1016；vendor 在 hang 回调里 `adreno_irqctrl(adreno_dev, 0)`，adreno.c:608-612）；
  4. 等待侧从 `IODelay(100)` 忙等改 `assert_wait_timeout + thread_block`（本内核已有同型先例：NativeUfs.cpp:1085-1090）；
  5. `A650Irq::Poll()` 不能直接当 ISR 用：里面有 `LOG_S_ERROR`（A650Irq.cpp:104-114，中断上下文不可用）；
  6. 删除 `mp[1]=0` 清零（A650Cp.cpp:521/628）；
  7. `GpuDevice::Stop()` 直接 `delete irq_` 不调 `Release()`（GpuDevice.cpp:272）——接 GIC 后必须先 `armcpu_spi_mask(332, true)` 再销毁 handler（ArmCpu.cpp:1332-1333 注释"Keep all handlers until platform shutdown"）。

---

## 4. 超时/等待：WaitFenceTimeout 与参考 NativeAdrenoTimer/等待路径的差异

### 4.1 WaitFenceTimeout 时间基准

- **code_fact**：kernel 分支 `deadline = (mach_absolute_time() / 1000u) + timeout_ns`、比较 `(mach_absolute_time() / 1000u) >= deadline`（A650Cp.cpp:554/557），即硬编码"1 tick = 1 ns"。同包的注释在 A650GmuAdapter.cpp:50-52 写明这个假设（"on XNU/arm64 mach_absolute_time ticks are nanoseconds (timebase 1:1)"），A650GmuColdStart.cpp:623 同样硬编码。
- **code_fact**：同包另一处却用标准换算 `absolutetime_to_nanoseconds`（A650Accelerator.cpp:22 include、:368 使用）；参考实现用 `absolutetime_to_nanoseconds(mach_absolute_time(), &ns)` 做时钟源（GpuProbe.cpp:267）。
- **inference**：本 BSP 的 mach timebase 未在可读源码中核实（Apple Silicon 官方 timebase 是 125/3，41.67ns/tick）；若本端口沿用，`/1000` 会把超时按 41.7 倍拉长/缩短。正确写法是 `absolutetime_to_nanoseconds`，与同包和参考一致。
- **code_fact**：kernel 分支每次只 `io_.DelayUs(kPollDelayUs)`=IODelay(100µs)（A650KernelIo.cpp 的 DelayUs 实现）忙等，不睡眠（A650Cp.cpp:555-559）；`timeout_ns==0` 分支单次检查（A650Cp.cpp:549-551），与参考 `NativeAdrenoRingFenceArgument`/官方 WaitFence 语义（GpuCp.h:25 注释）一致。

### 4.2 与参考等待实现的结构差异

| 项目 | 参考 NativeAdrenoRing::wait | 我们 WaitFence |
|---|---|---|
| 完成判据 | `fence_[1] >= fence`（:372 前两行） | `mp[1] >= seq`（A650Cp.cpp:535）——一致 |
| fence==0 拒绝 | `if(!fence || fence>seqno_) return FenceArgument`（:372） | 无（seq 回绕到 0 时 `0>=0` 立即假成功，A650Cp.cpp:535） |
| 越界检测 | `value>seqno_ → poison`（:374） | 无 |
| 超时源 | 注入的 `NativeAdrenoRingClock`（GpuProbe.cpp:514 `gClock{nullptr, naNow, naIdle}`，naNow 用 absolutetime_to_nanoseconds，GpuProbe.cpp:267） | 硬编码 mach_absolute_time/1000（A650Cp.cpp:554） |
| 挂死探测 | 每次等待带 `clock->idle` 回调（:377，naIdle 读 RBBM 状态） | 无（RingSubmit 超时后读一次寄存器，A650Cp.cpp:432-460） |
| 缓存维护 | `cache_.acquire` 显式 acquire（:371） | memptrs 用 `kIOMapInhibitCache` 非缓存映射（A650Cp.cpp:146）+ 分配后 `flush_dcache64`（A650Cp.cpp:154）——两种方式等价 |
| 超时上界 | 时间驱动 | `kPollCount=1000 × 100µs`（A650Cp.cpp:90-91，约 100ms 封顶） |

### 4.3 Timestamp 的差异

- **code_fact**：`A650Cp::Timestamp` 读 CP_ALWAYS_ON_COUNTER 0x980/0x981 **一次** low、high（A650Cp.cpp:577-579），注释自述"只做一次读，不进轮询循环"。
- **code_fact**：参考 `NativeAdrenoTimer::read` 做 high-low-high 三读 + `first==second` 校验、最多 8 次重试（NativeAdrenoTimer.cpp:44-54），并有 GMU 计数器源 `TimerGmuLow=0x14220/0x14224`（:14-15、:42-43）。
- **inference**：64 位计数器在 low 字回绕瞬间（约每 4.3 亿 ticks，若 19.2MHz 约 22 秒一次）单次 low/high 读可能拼出撕裂值；参考实现专门防这一点。分类：他们有（重试 + GMU 源）我们没有。

---

## 5. 中断风暴 / 挂死检测缺失的风险

### 5.1 中断风暴

- **code_fact**：参考 bring-up 的防风暴机制是"同一 status 连续 100000 次 → 写 0x38 关 mask"（GpuProbe.cpp:1012-1016）；vendor 侧靠"先 0x37 ack 再 EOI"从根上防重入（adreno.c:710-711）。
- **code_fact**：我方两者都没有：无 ack 正确路径（§2.1）、无重复计数、无自动关 mask。`Release()` 能写 0（A650Irq.cpp:89）但从未被调用（GpuDevice.cpp:272 直接 delete）。
- **inference**：接 GIC 后，bit20 在每次 fence 提交都会置位（CP_EVENT_WRITE 带 IRQ 位，A650Cp.cpp:515/622），若清不掉，level 线恒高 → 风暴。这是"改成中断后第一天"就会命中的问题。

### 5.2 挂死检测缺失

- **code_fact**：vendor 内核在 `a6xx_hw_init` 写 `A6XX_RBBM_INTERFACE_HANG_INT_CNTL(0x1f) = (1<<30) | hang_detect_cycles`（adreno_a6xx.c:565-566）；本 SoC 芯片 0x06050002 对应 `adreno_gpu_core_a650v2`（adreno-gpulist.h:1249-1274），其 `.hang_detect_cycles = 0x3ffff`（adreno-gpulist.h:1273）。hang 触发后 vendor 关 mask 并置 hard fault（adreno.c:608-616）。
- **code_fact**：我方 `A650Cp::HwInit`（A650Cp.cpp:218-231）与 `A650Irq::FaultDetectInit`（A650Irq.cpp:70-77）都不写 0x1f；FaultDetectInit 的注释承认"等 GIC 就位再按 kernel 的 HANG_INT_CNTL 配置门限"（A650Irq.cpp:72-73）。
- **code_fact**：mask 里 bit23(HANG_DETECT) 是开的（A650Irq.cpp:38），但门限寄存器没配 → 该位形同虚设；运行期唯一兜底是 `RingSubmit` 超时后的寄存器诊断读（A650Cp.cpp:432-460），且 `kPollCount=1000×100µs` 封顶后直接返回 Timeout，不触发任何恢复（无 reset、无 mask off）。
- **code_fact**：`A650Cp::Status()` 恒 0（A650Cp.cpp:583-589）——用户态 GetStatus 拿到的 faults/suspends 永远是 0，插件侧"上下文丢失"检测等于没有。参考实现有 poison 机制（NativeAdrenoIrq.cpp:58-60）和 flags 上报（NativeAdrenoIrq.cpp:115-137）。

---

## 6. 与 msm 开源流程的偏差（逐条给 file:line）

| # | 事项 | msm 流程 | 我们 | 判定 |
|---|---|---|---|---|
| 1 | 掩码值 | `A6XX_INT_MASK`（adreno_a6xx.c:1425-1438） | 逐位等价 0x13D0E3C2（A650Irq.cpp:34-39、A650Cp.cpp:71） | 一致 ✓ |
| 2 | 使能/关闭掩码 | `adreno_irqctrl`：start 写 mask（adreno.c:2298）、stop 写 0（adreno.c:2414）、hang 回调写 0（adreno.c:608-612） | Configure/HwInit 写 mask（A650Irq.cpp:63、A650Cp.cpp:230）；Release 写 0（A650Irq.cpp:89）但无人调（GpuDevice.cpp:272） | 部分一致；缺 stop 路径 |
| 3 | 状态清除 | 读 0x201（adreno.c:701）→ 写 0x37（adreno.c:710-711、734-737） | 写 0x201（A650Irq.cpp:74/115/122），无 0x37 | **错** |
| 4 | 中断位回调表 | `a6xx_irq_funcs[32]`（adreno_a6xx.c:1441-1475）逐位分派；hang 位 23 → `adreno_hang_int_callback` | 错误位全并成一个 `kErrorMask`（A650Irq.cpp:42-45），只打一条日志；无逐位语义 | 简化版，缺 hang/保护语义 |
| 5 | CP 硬件错误处理 | `a6xx_cp_hw_err_callback` 读 0x823 后按位读 SQE_STAT/PROTECT_STATUS（adreno_a6xx.c:1172-1211），OPCODE 错误会读 `CP_SQE_STAT_ADDR/DATA` | 只读 0x823/0x821 打日志（A650Irq.cpp:102-114），不读 0x824、不读 SQE_STAT | 缺诊断深度 |
| 6 | 挂死门限 | hw_init 写 0x1f=(1<<30)\|0x3ffff（adreno_a6xx.c:565-566、adreno-gpulist.h:1273） | 未写 | **缺** |
| 7 | fault-detect 初始化 | `adreno_fault_detect_init` 在 device init（上电后，adreno.c:1917），且只分配 perf 计数器表（adreno.c:1720-1756，无寄存器写） | `GpuDevice::Init` → `FaultDetectInit`（GpuDevice.cpp:95-96）在 `StartGmu` 上电**之前**（DaguGpuEntry.cpp:41 vs 45），且写寄存器 0x201（A650Irq.cpp:74） | 时序倒置 + 寄存器写早于上电 |
| 8 | irq 请求语义 | probe 阶段 request 但掩码关闭，start 才 `irqctrl(1)` 打开 | `Configure(request_only=true)` 却直接写全掩码并读回（A650Irq.cpp:63-66），`request_only` 参数被忽略；且发生在 `StartGmu` 上电前（DaguGpuEntry.cpp:38-45） | **request_only 语义丢失** |
| 9 | 中断 ID | DTS `<0 300 4 0>`（A650Irq.h:5），GIC INTID=32+300（GpuProbe.cpp:1025） | 无接线 | 缺 |
| 10 | 上电前寄存器读的禁忌 | 我方自注"时钟未开时读寄存器会挂总线"（GpuDevice.cpp:29-30） | Configure 在上电前**读回** 0x38（A650Irq.cpp:66） | 自相矛盾（真机日志显示该步返回 Ok，未挂；推断 CX 域寄存器此时可访问或读回无效） |

---

## 7. 三分类总表

### 7.1 他们有我们没有
1. 真 GIC SPI 接线 + ISR（GpuProbe.cpp:1025、ArmCpu.cpp:1319-1347——本内核已有该 API，属接线缺失而非内核缺失）
2. ISR 内 0x37 先 ack（GpuProbe.cpp:1011、NativeAdrenoIrq.cpp:112）
3. 中断风暴检测：同 status 重复计数 >100000 → 关 mask（GpuProbe.cpp:1012-1016）
4. 挂死门限 RBBM_INTERFACE_HANG_INT_CNTL 配置（adreno_a6xx.c:565-566）
5. CP_PROTECT_STATUS(0x824) 读取与上报（NativeAdrenoIrq.cpp:126、a6xx_reg.h:57）
6. 未知中断位检测 `unknown = status & ~kKnown`（NativeAdrenoIrq.cpp:130-131）
7. poison 机制：IO 失败后拒绝一切后续操作（NativeAdrenoIrq.cpp:58-60）
8. Timer 撕裂重试（8 次 high-low-high）+ GMU 计数器源（NativeAdrenoTimer.cpp:14-15、44-54）
9. fence==0 与 fence>seqno 拒绝（NativeAdrenoRing.cpp:372-374）
10. 掩码写后读回校验失败即 poison（NativeAdrenoIrq.cpp:92-103；我们只打日志 A650Irq.cpp:65-66）
11. 故障/挂起计数器上报（我们 Status 恒 0，A650Cp.cpp:583-589）

### 7.2 我们做了但方式不同
1. 轮询版 Poll 代替 ISR（A650Board.cpp:48-51、A650Irq.cpp:94-125）——但 Poll 只被调用一次（GpuDevice.cpp:235），不是真正的轮询
2. 掩码 = vendor Linux 精确值 0x13D0E3C2，参考 kEnableA6xx = 0x03D0E242 少 7/8/28（NativeAdrenoIrq.cpp:54-55）——我们更贴近本 SoC 内核
3. fence 等待：双方都是 memptrs+4 自旋（NativeAdrenoRing.cpp:364-380 vs A650Cp.cpp:528-569）；但参考 probe 路径有中断唤醒（GpuProbe.cpp:1017），且等待可注入时钟源（GpuProbe.cpp:514）
4. Timestamp 用 CP 0x980/0x981，偏移一致（A650Cp.cpp:577-578 vs NativeAdrenoTimer.cpp:16-17），但无重试
5. 单地址空间 + IOUserClient 默认写锁串行化（IOUserClient.cpp:6426-6430）代替参考的显式同步

### 7.3 我们做错了
1. 清位写 0x201 而非 0x37（A650Irq.cpp:74/115/122）——接 GIC 后风暴的根因
2. 注释与内核事实冲突："本端口没有 GIC / UFS 也是纯轮询"（A650Irq.h:4-8、A650Board.cpp:48）——GIC API 存在且 UFS 在用（ArmCpu.cpp:1319、NativeUfs.cpp:1149-1156）
3. `request_only` 参数被忽略，probe 阶段即写全掩码并读回寄存器（A650Irq.cpp:63-66），早于上电（DaguGpuEntry.cpp:38-45）
4. 写 CP_INTERRUPT_STATUS 0xffffffff"清位"无任何内核先例（A650Irq.cpp:116、A650Cp.cpp:456）
5. 挂死检测门限不配置（§5.2）——bit23 形同虚设
6. 运行期故障观察为零：Poll 单次调用 + Status 恒 0（§3.1）
7. `WaitFenceTimeout` 时间基准硬编码 `/1000`（A650Cp.cpp:554/557），与同包 `absolutetime_to_nanoseconds`（A650Accelerator.cpp:368）及参考（GpuProbe.cpp:267）不一致
8. 提交前清零 fence 槽（A650Cp.cpp:521/628）——单客户端+写锁下未爆，是异步化后的地雷（参考从不清，NativeAdrenoRing.cpp:364-380）
9. `SubmitMeInit` 注释"memptrs[1]"与实际读 `mp2[0]` 不符（A650Cp.cpp:286 vs 292）——文档错误
10. fence seq 无零值/越界拒绝（A650Cp.cpp:535），参考拒绝（NativeAdrenoRing.cpp:372）——2^32 回绕后假成功

---

## 8. 证据表（本报告引用的全部关键行）

| 文件 | 行 | 内容要点 |
|---|---|---|
| 我方 A650Irq.cpp | 18-31 / 48-54 | 中断位定义（与 a6xx_reg.h:11-32/37-43 逐位一致） |
| 我方 A650Irq.cpp | 34-39 | kA6xxIntMask = 0x13D0E3C2 |
| 我方 A650Irq.cpp | 58-68 | Configure：request_only 被忽略，写全掩码并读回 |
| 我方 A650Irq.cpp | 70-77 | FaultDetectInit：写 0x201 清"W1C"，承认 HANG_INT_CNTL 未配 |
| 我方 A650Irq.cpp | 79-92 | Enable 仅置标志；Release 写 mask 0（无人调用） |
| 我方 A650Irq.cpp | 94-125 | Poll：读 0x201、写 0x201 清、写 0x823 清、错误位并一条日志 |
| 我方 A650Irq.h | 4-8 | "本端口还没有 GIC 驱动…UFS 也是纯轮询"（与事实冲突） |
| 我方 A650Board.cpp | 48-51 | MakeIrq 直接 new A650Irq，"本端口没有 GIC" |
| 我方 A650Regs.h | 29-30/39/41 | 0x821/0x823/0x038/0x201；无 0x37、0x824、0x1f |
| 我方 A650Cp.cpp | 88/90-91 | kFenceOffset=4；kPollCount=1000、kPollDelayUs=100 |
| 我方 A650Cp.cpp | 218-231 | HwInit：无 HANG_INT_CNTL；mask=0x13D0E3C2 |
| 我方 A650Cp.cpp | 248-256 | memptrs 布局 +0 rptr/+4 fence |
| 我方 A650Cp.cpp | 414-460 | RingSubmit：忙等 mp[0]、超时后读状态、写 0x823 清 |
| 我方 A650Cp.cpp | 509-525 | SubmitFence：CACHE_FLUSH_TS\|IRQ → memptrs+4；提交前清 0 |
| 我方 A650Cp.cpp | 528-569 | WaitFence（>=、1000 次封顶）/ WaitFenceTimeout（/1000 硬编码、IODelay 忙等） |
| 我方 A650Cp.cpp | 571-589 | Timestamp 单次读；Status 恒 0 |
| 我方 A650Cp.cpp | 591-641 | SubmitIbs：128 IB + fence + 同步 WaitFence；提交前清 0 |
| 我方 GpuDevice.cpp | 61-62 / 95-96 / 208-210 / 233-241 / 272 | Configure/FaultDetectInit/Enable/Poll 调用点；Stop 直接 delete irq_ |
| 我方 GpuDevice.cpp | 29-30 | "时钟未开时读寄存器会挂总线"（与 §6-10 矛盾） |
| 我方 DaguGpuEntry.cpp | 38-52 | 顺序：ProbeDevices→Init→StartGmu（上电）→StartEngine |
| 我方 A650Accelerator.cpp | 498-501 / 532-537 | wait_fence 前置等待与 kMethodWaitFence → WaitFenceTimeout |
| 我方 A650Accelerator.cpp | 58 / 524 / 897 | gFenceSeq 非原子全局 ++ |
| 我方 A650Accelerator.cpp | 22 / 368 | 同包已用 absolutetime_to_nanoseconds |
| 我方 A650KernelIo.cpp | DelayUs | IODelay(microseconds) 实现（忙等底座） |
| 我方 A650Cp.cpp:146/154 | | memptrs 非缓存映射 + flush_dcache64（缓存一致性 OK） |
| 内核 ArmCpu.cpp | 1319-1347 / 1356 | armcpu_spi_attach / armcpu_spi_mask 完整实现 |
| 内核 ArmCpu.cpp | 547 | armcpu_gic_ready = 1 |
| 我方 NativeUfs-dagu/NativeUfs.cpp | 1033-1035 / 1149-1156 / 1472 | UFS weak_import 声明并实际接线 SPI 265 |
| 我方 NativeUfs-dagu/NativeUfs.cpp | 1085-1090 | assert_wait_timeout + thread_block 的睡眠等待模式 |
| 参考 GpuProbe.cpp | 1006-1018 | gpuIrq：读 0x201 → gw(0x37) ack → 重复计数关 mask → thread_wakeup |
| 参考 GpuProbe.cpp | 1025 | armcpu_spi_attach(32+300, false, gpuIrq, ...) |
| 参考 GpuProbe.cpp | 267 / 514 | absolutetime_to_nanoseconds 时钟源注入 |
| 参考 NativeAdrenoIrq.cpp | 11-15 / 54-55 | IrqRbbmClear=0x0037、0x824；kEnableA6xx=0x03D0E242（少 7/8/28） |
| 参考 NativeAdrenoIrq.cpp | 92-103 / 110-113 | programMask 读回校验；handle 先写 0x37 ack |
| 参考 NativeAdrenoIrq.cpp | 130-131 | 未知位检测 |
| 参考 NativeAdrenoTimer.cpp | 14-18 / 42-54 | GMU 0x14220 源；8 次 high-low-high 撕裂重试 |
| 参考 NativeAdrenoRing.cpp | 227-228 / 364-380 | fence 在 +4；wait 自旋 + 时钟截止 + idle 探测 + fence==0 拒绝 |
| vendor a6xx_reg.h | 11-32 / 36-43 / 55-57 / 123 / 445-447 | 位定义、CP 状态位、0x821/0x823/0x824、0x201、0x1f、0x37、0x38 |
| vendor adreno_a6xx.c | 565-566 | HANG_INT_CNTL = (1<<30)\|hang_detect_cycles |
| vendor adreno_a6xx.c | 1172-1211 | a6xx_cp_hw_err_callback：读 0x823/0x821/0x824/SQE_STAT，不写不"清" |
| vendor adreno_a6xx.c | 1425-1438 | A6XX_INT_MASK（我方逐位等价） |
| vendor adreno_a6xx.c | 1441-1475 | a6xx_irq_funcs[32] 逐位回调表 |
| vendor adreno.c | 595-601 / 608-616 | adreno_irqctrl 写 mask；hang 回调先关 mask |
| vendor adreno.c | 701 / 710-711 / 734-737 | 读 0x201 → 写 0x37 清（除 AHB 位延后） |
| vendor adreno.c | 1720-1756 / 1917 | fault_detect_init 只分配计数器表，且在上电后 init 阶段 |
| vendor adreno-gpulist.h | 1221-1274 | a650 / a650v2（本芯片 0x06050002）；v2 hang_detect_cycles=0x3ffff (:1273) |
| refer/xnu IOUserClient.cpp | 6426-6430 | callExternalMethod 默认写锁串行化 |
| refer/xnu IOUserClient.h | 254-256 | defaultLocking/SingleThreadExternalMethod 默认 1 |

---

## 9. 与共享上下文"已确证事实"的冲突点

- **冲突 1**：上下文 §5 说"中断是**轮询**（无 GIC SPI 接线）"——表述属实，但本报告补充更精确的事实：GIC 接线 API **已存在于本内核**（ArmCpu.cpp:1319）且 UFS 已在用（NativeUfs.cpp:1149-1156），代码注释"本端口还没有 GIC 驱动"（A650Irq.h:4、A650Board.cpp:48）是过时注释，与内核现实冲突。
- **冲突 2**：上下文 §5 说"UFS 也是纯轮询"（A650Irq.h 的注释来源）——本报告证据显示 UFS 已升级为"优先中断、退化为轮询"（NativeUfs.cpp:1022-1027、1149-1156、1472）。代码注释滞后于 UFS 的演进。
- 其余上下文条目（fence 自检通过、Submit 同步、Status 恒 0、单客户端）与本模块源码读取结果一致，无冲突。

---

## 10. 修复优先级建议（供整合阶段使用）

1. **P1** 定义并改用 `RBBM_INT_CLEAR_CMD(0x37)` 清位（A650Regs.h 增加 0x37/0x824/0x1f 三个偏移；A650Irq.cpp 三处改 ack 路径）——接 GIC 的前置条件。
2. **P1** 接 `armcpu_spi_attach(332, false, isr, ...)`，ISR = 读 0x201 → 写 0x37 → 分类 → bit20 唤醒 fence 等待者、bit9/bit23 记账上报；fence 等待侧改 assert_wait/thread_block（NativeUfs.cpp:1085-1090 模式）。
3. **P1** HwInit/FaultDetectInit 补写 `0x1f = (1<<30)|0x3ffff`（本芯片 0x06050002 = a650v2，adreno-gpulist.h:1273）。
4. **P2** `WaitFenceTimeout` 改用 `absolutetime_to_nanoseconds`；删除 SubmitFence/SubmitIbs 的 `mp[1]=0`；fence==0 拒绝。
5. **P2** `Timestamp` 增加 high-low-high 重试（NativeAdrenoTimer.cpp:44-54 模式），可选加 GMU 源。
6. **P2** 增加周期性/中断驱动的故障观察，让 `Status()` 返回真实 faults/suspends；`GpuDevice::Stop` 先 `Release()`（接 GIC 后需 mask off + 断 handler）。
7. **P3** 修正过时注释（A650Irq.h:4-8、A650Board.cpp:48、A650Cp.cpp:286）；Configure 的 `request_only` 语义（probe 不写寄存器或至少不读回）。
