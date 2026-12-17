# GPU 真中断接线 + 中断状态处理：方案设计

> 目标：把 GPU 从「轮询（且只在启动时 Poll 一次）」接到真 GIC SPI 中断，并把清位 / 挂死门限
> 这几处**错**改对。对应主报告 GAP-13（前半后半）、GAP-25、GAP-36。
>
> 结论分三档：**[立即]** 不依赖 GIC、可以今天就落地；**[接线]** 依赖本内核既有 API，
> 已写成补丁草案但未编译验证；**[缺信息]** 缺什么、去哪取，见 §8.3。
>
> 所有行号都是本 agent 亲自 `read`/`grep` 到的。`code_fact` = 读到的源码事实；
> `inference` = 由事实推出的判断。读不到的写「未确认」。

---

## 0. 复核基线：审计报告的行号已经过期

**必须先说这件事**，否则下面每个 `文件:行` 都对不上。

- **code_fact**：已归档的 `irq-timer` 与 `cp-ring` 模块审计报告引用的是
  **重构前**的 `package/drivers/Adreno650/cp/A650Cp.cpp`（666 行）。当前 HEAD（`0271417 GPU driver bringup`）
  已经把它拆成三层：`cp/A650Cp.cpp` 357 行（init/hw_init，无 fence 逻辑）、
  `cp/A650Ring.cpp` 89 行（`RingSubmit`）、`cp/A650Submit.cpp` 213 行（fence/等待/时间戳/Status）。
- 因此审计里的 `A650Cp.cpp:533 WaitFence`、`A650Cp.cpp:554 /1000`、`A650Cp.cpp:456 写 0x823`
  **现在分别位于** `cp/A650Submit.cpp:87`（`WaitFence`）、`cp/A650Submit.cpp:113`（`/1000`）、
  `cp/A650Ring.cpp:71`（写 0x823）。本文件一律给**当前 HEAD** 的行号，并在括号里注明审计出处。
- **code_fact**：`package/drivers/Adreno650/irq/A650Irq.{h,cpp}` 未变（127 行），审计行号仍然有效。
- **inference**：两个补丁是打在**当前 HEAD** 上的；若重构继续推进（`cp/`（含 ring/submit）
  刚在 12-04 02:22 落地，见文件 mtime），`cp/A650Submit.cpp` 那个 hunk 需要重定位。

当前 HEAD 的相关文件与关键行（全部亲读）：

| 文件 | 关键行 | 内容 |
|---|---|---|
| `irq/A650Irq.cpp` | 63、74、89、96、102-103、115、116、122 | Configure 写 mask；**74 / 115 / 122 写 0x201 当 W1C**；**116 写 0x823**；Poll 读 0x201/0x823/0x821 |
| `cp/A650Cp.cpp` | 168-185（HwInit）、180 | hw_init 写 int mask；**无 HANG_INT_CNTL** |
| `cp/A650Ring.cpp` | 49-52、71 | 超时诊断读 4 个寄存器；**71 写 0x823 0xffffffff** |
| `cp/A650Submit.cpp` | 68-85、87-104、105-127、113/116、80/187 | SubmitFence / WaitFence 忙等 / WaitFenceTimeout `mach_absolute_time()/1000` / 提交前清 fence |
| `core/GpuDevice.cpp` | 48、62、96、208-215、217、224、235、256、268-280 | MakeIrq、Configure(true)、FaultDetectInit、Enable、cp Init、SelfTest、Poll、Publish、Stop |
| `include/A650Regs.h` | 29/30/39/41，无 0x37/0x824/0x1f | 寄存器偏移唯一来源（该文件 :6 自述） |
| `irq/A650Irq.h` | 4-8 | 过时注释：「本端口还没有 GIC 驱动…UFS 也是纯轮询」 |
| `board/A650Board.cpp` | 48 | 过时注释：「本端口没有 GIC」 |

---

## 1. `armcpu_spi_attach`：签名、参数、返回码、调用时机

### 1.1 签名（code_fact）

`out/dagu/ipados-17.7.11-21H461/dagu/tree/drivers/ArmCpu/ArmCpu.cpp:1319-1320`

```c
extern "C" IOReturn armcpu_spi_attach (uint32_t intid, bool edge,
                                       void (*handler) (void *), void *context,
                                       uint32_t *readback, uint64_t *router)
```

| 参数 | 含义 | 证据 |
|---|---|---|
| `intid` | GIC INTID，必须是 `32..1019`（SPI）；越界返回 `kIOReturnBadArgument` | ArmCpu.cpp:1291、:1289 |
| `edge` | 触发类型：`false` = level（我们自己传 false） | ArmCpu.cpp:1299-1301（写 ICFGR 的 2 bit） |
| `handler` | `void(*)(void*)`；**在 primary interrupt context、EOI 之前**调用，必须自己清 level 源 | ArmCpu.cpp:329-330 注释、:874（`spiDispatch`）、:884（`msr icc_eoir1_el1`） |
| `context` | 原样透传给 handler（我们传 `nullptr`，见 §7.2 为什么不能传 `this`） | ArmCpu.cpp:1305（`gSpi[used] = {intid, handler, context, 0}`） |
| `readback` | 出参：`bit0`=已进 group1、`bit1`=已使能、`bit2`=edge、`bits8..15`=优先级 | ArmCpu.cpp:1285 注释、:1310-1313 |
| `router` | 出参：`GICD_IROUTER` 64 位值（路由到哪颗核） | ArmCpu.cpp:1315 |

内部做的事（code_fact，ArmCpu.cpp:1290-1317）：ICENABLER → `waitClear(GICD_CTLR.RWP)` →
IGROUPR=group1 → 优先级 `0xa0` → ICFGR 触发类型 → `GICD_IROUTER = gBootAffinity` →
登记 handler 槽 → `dsb sy` → **ISENABLER**（:1309，注意：**attach 自己就把线放开了**）。

### 1.2 返回码（code_fact，全部有分支）

| 返回 | 触发条件 | 行 |
|---|---|---|
| `kIOReturnNotReady` | `gDist==0` / `armcpu_gic_ready==0` / `handler==nullptr` | :1289 |
| `kIOReturnBadArgument` | `intid<32`、`>=1020`、或 `>= interrupts`（GICD_TYPER 算出的总数） | :1291 |
| `kIOReturnExclusiveAccess` | 这个 INTID 已被别的 handler 注册过 | :1294 |
| `kIOReturnNoResources` | 24 个 SPI 槽用完（`ARMCPU_SPI_SLOTS`，:331）；或注册锁分配失败（:1322-1323） | :1296 |
| `kIOReturnTimeout` | `waitClear(GICD_CTLR.RWP)` 超时 | :1293 |
| `kIOReturnSuccess` | 成功 | :1317 |

配套 API（都会用到）：

- **code_fact** `armcpu_spi_mask(uint32_t intid, bool masked)` — ArmCpu.cpp:1356-1363。
  注释明示 **"Usable from primary IRQ context; no lock, allocation or serial-engine access"**（:1355）
  → 可以在 ISR 里调。返回 `kIOReturnNotReady`（GIC 没好，:1358）、`kIOReturnNotFound`
  （该 INTID 没注册过，:1359）、`kIOReturnSuccess`。
- **code_fact** `armcpu_spi_count(uint32_t intid)` — ArmCpu.cpp:1365-1372，返回该槽的派发计数
  （与我们的 `gIrqCount` 互相校验用）。
- **code_fact（硬约束）没有 detach**：`grep` 全树只有 `attach / share / mask / count` 四个入口，
  且 :1329-1330 的注释是 **"Keep all handlers until platform shutdown, so IRQ dispatch needs no
  locks or allocation"**。→ **handler 一旦注册就永远在，没有注销路径**。这一条直接决定了 §5.1 的
  ISR 目标必须是内核生命周期的静态对象，也决定了 `Release()` 只能"关线 + 置 inactive"，不能"摘 handler"。

### 1.3 调用时机：为什么不是 Publish，也不是 `A650Accelerator` 发布时

**参考实现的实际顺序（code_fact）** `refs/other/SM8250_UniXNU-tb371fc/package/Tb371fcGpu/GpuProbe.cpp:1424-1426`：

```
const bool cp  = gMode >= 9  && ... && gpuContext() && cpStart();      // :1424  ring/CP 先跑起来
const bool irq = gMode >= 10 && cp && leaveSecure() && gpuInterrupt(); // :1425  **之后**才接线
if (gMode >= 11 && irq && publish()) { ... }                          // :1426  publish 在接线之后
```

其中 `gpuInterrupt()` 在 :1021-1023（`native_gpu_step = 140`），`publish()` 在 :1064-1066（step 150）。
即：**CP/ring 先活 → 再接线 → 最后才 publish**。理由写在 :1019-1020 的注释里：
「secure-mode fence 留下的 `CP_CACHE_FLUSH_TS` 会让线一使能就立刻触发一次」。

**我们的现状（code_fact）** `core/GpuDevice.cpp`，`StartEngine()` 的顺序是：

| 行 | 动作 |
|---|---|
| 208-215 | `MakeIrq()` → `irq_->Enable()`（**当前 Enable 只置标志**，:79-83） |
| 217 | `cp_->Init()`（内部含 `HwInit` 写 int mask，A650Cp.cpp:180） |
| 220 | `cp_->RingStart()` |
| 224 | `cp_->SelfTest()`（内部发 `CACHE_FLUSH_TS|IRQ` 的 fence，见 §3.1） |
| 232-240 | `irq_->Poll()` —— **全树唯一一次 Poll** |
| 256 | `PublishAccelerator(this)` |

**结论（设计决定）**：分两步，全部落在 `StartEngine` 内，**都不在** `PublishAccelerator` 里：

1. `Enable()`（:210，位置不变）→ 调 `armcpu_spi_attach(332, false, isr, nullptr, &readback, &router)`，
   **紧接着 `armcpu_spi_mask(332, true)` 把线收回**。这样即使 `0x201` 里还留着上电前的旧位，
   也不会在 CP 还没起来时反复进来。
2. 新增 `GpuIrq::Start()`，在 `cp_->SelfTest()` 之后（:230 之后、:232 之前）调用 → 先读 `0x201`
   用 `0x37` 清干净（drain），再 `armcpu_spi_mask(332, false)`。这一步对应参考实现的 step 140。

**为什么不放在 `A650Accelerator` 发布时（inference）**：发布点（:256）在 `SelfTest` 之后，位置本身没问题；
但它会让"中断后端"这个硬件事实藏进 service 层——`PublishAccelerator` 允许失败（:254-257 注释：
"发布失败只影响 userland 能否找到我们"），而中断是引擎自身属性，不该跟着发布成不成。
另外 `GpuDevice::Stop()`（:268-280）拆对象时若中断是在发布时接的，service 层还要反向通知 device，
耦合更差。

**GIC 就绪时序（code_fact + inference）**：`armcpu_gic_ready = 1` 在 `ArmCpu::start()` 的 GIC 初始化
末尾（ArmCpu.cpp:547）。`DaguGpuBringUpService` 是挂在 `IOResources` 上的 IOService
（`kernel/DaguGpuBringUpService.cpp:80/83/90`，`IOProviderClass = "IOResources"`，:39-55 是 `start()`），
和 ArmCpu 谁先 start 没有代码级顺序保证。→ **必须处理 `kIOReturnNotReady`**：返回 `Ok` 并降级为轮询
（UFS 就是这个策略：`NativeUfs.cpp:1153` attach 失败直接 `return`，注释 :1022-1027
"without the interrupt (attach refused) the host polls as before"）。

> **注意（code_fact）**：`GpuDevice::StartEngine` 把 `Enable()` 的非 Ok 返回值当致命错误
> （:211-212 `if (r != Result::Ok) return r;`）。所以 **`Enable()` 在接线失败时必须返回 `Ok`**，
> 否则一次 GIC 未就绪就会让整个 GPU 启动失败。补丁草案里 `Enable()` 三条失败路径都 `return Result::Ok`。

---

## 2. GPU 的中断号从哪来：DTB 拿不到，只能硬编码

**结论**：`INTID = 32 + 300 = 332`，`edge = false`（level-high），**硬编码**，与 UFS 的
`kUfsIrq = 265 + 32`（`package/NativeUfs-dagu/NativeUfs.cpp:1035`）同一做法。

证据链（全部 code_fact）：

1. **DTS 里确实写了**：`out/feeds/UniXNU-sm8250-common-a7c5a8ff/dts/sm8250.dtsi:71-77`
   ```
   gpu: gpu@3d00000 {
       compatible = "qcom,adreno-650.2", "qcom,adreno";
       reg = <...>;
       interrupts = <0 300 4 0>;          // :75  0=SPI, 300, 4=level-high, 0=level
       iommus = <&gpu_smmu 0 0x401>;
       status = "disabled";
   };
   ```
   （GMU 是 304/305，:85；`gpu_smmu` 在 :91。）
2. **但这棵树里 gpu/gmu/gpu_smmu 是关着的**：`dts/dagu.dts:102-115`，只有三行注释掉的启用语句
   （`// &gpu { status = "okay"; };` 等）。关着意味着内核不会为它 match 任何驱动。
3. **我们的 GPU 也不是按 DT 节点匹配的 IOService**：入口是
   `DaguGpuBringUpService`（`IOProviderClass = IOResources`，`kernel/DaguGpuBringUpService.cpp:80/83/90`）
   → `dagu_gpu_bring_up()`（`kernel/DaguPlatformLateInit.cpp:37-45`）→ `dagu_gpu_start_run()`
   （`kernel/DaguGpuEntry.cpp:89-114`）。整条链**没有任何地方读 IORegistry / DT 的 `interrupts`**。
4. **平台数据也是硬编码的**：`board/A650PlatformData.cpp:22-45` 逐行写死 `base`/`bytes`
   （注释 :22 "SM8250 DTS ranges, the same constants the kit uses"）。
5. **参考实现同样硬编码**：`GpuProbe.cpp:1025` `armcpu_spi_attach(32 + 300, false, gpuIrq, nullptr, &readback, &router)`；
   注释 :1005-1006 写明 "DT kgsl_3d0_irq: SPI 300, level high = INTID 332"。

**inference**：若将来把 `&gpu` 打开并让驱动真去 match 节点，应当改成从 `IORegistryEntry::getProperty("interrupts")`
取；**现在不行**，因为 (2)(3) 两个条件都不成立，读不到属性。补丁草案里用
`constexpr UINT32 kGpuSpi = 300; constexpr UINT32 kGpuIntId = 32 + kGpuSpi;`，注释同时挂
`sm8250.dtsi:75` 和 `GpuProbe.cpp:1025` 两条证据。

---

## 3. ISR 里的位分类处理

### 3.1 先修正事实：写 `0x201` 不清位，唯一清位口是 `0x37`

- **code_fact**：我们三处写 `RBBM_INT_0_STATUS(0x201)` 当 W1C —— `irq/A650Irq.cpp:74`（FaultDetectInit）、
  `:115`（错误路径）、`:122`（正常路径）。
- **code_fact**：kgsl 全树对 `0x201` **只有读**，没有任何写点：
  `a6xx_reg.h:123` 定义；`adreno.c:701 / :2965 / :3162` 三处全是 `adreno_readreg`。
- **code_fact**：kgsl 的 ack 唯一路径是写 `0x37`：读 `0x201`（adreno.c:701）→
  `adreno_writereg(RBBM_INT_CLEAR_CMD, status & ~AHB_bit)`（:710-711）→ AHB 位在对应从设备错误源清掉后
  再单独清一次（:734-737）。注释 :704-709 明确说明为什么不一次清干净。
- **code_fact**：参考实现同样只写 `0x37`：`GpuProbe.cpp:1010-1011`（`if (status) gw(0x37, status);`）、
  `NativeAdrenoIrq.cpp:111-113`（注释 "Linux acknowledges the whole read status before decoding it"）。
- **inference**：因此写 `0x201` 不产生清位效果。今天没接线所以没暴露；**一接线就是中断风暴**
  （level-high 线不掉）。这是本任务里唯一"必须改对才能接线"的前置项。

**ack 顺序（设计）**：`读 0x201` → `写 0x37 = status` → `Barrier` → 再解码/唤醒。
必须排在唤醒之前，否则等待者被唤醒后重新提交又被立刻打断，而线还没掉。

**AHB 位怎么办（设计决定，含取舍）**：Linux 故意把 `bit1(RBBM_AHB_ERROR)` 延后清，
因为它要等对应 AHB 从设备的错误源被清。**我们没有那套逐位 handler** → 照 Linux 只清一部分，
剩下的位会让电平一直高着。所以：**整字清**（与参考实现 `GpuProbe.cpp:1011` 一致）。
代价写清楚：`bit1` 若真的置位，我们在没有"清 AHB 错误源"实现的情况下会清掉它、
失去"还在坏"的信号。可接受的理由：现在连故障上报都还没有（`A650Cp::Status` 恒 0，
`cp/A650Submit.cpp:143-149`），先保证线能掉。

### 3.2 位分类

`RBBM_INT_0_STATUS` 相关位（`irq/A650Irq.cpp:18-31`，与 `a6xx_reg.h:11-32` 逐位一致）：

| 位 | 名字 | ISR 动作 | 依据 |
|---|---|---|---|
| 20 | `CP_CACHE_FLUSH_TS` | `gIrqFenceWakes++`，`thread_wakeup(&gFenceEvent)` 唤醒 fence 等待者 | `A650Irq.cpp:26`；fence 包就是 `CP_EVENT_WRITE(CACHE_FLUSH_TS\|IRQ)`（`A650Pm4.h:25-26`），由 `cp/A650Submit.cpp:74`（SubmitFence）与 `:181`（SubmitIbs）发出 |
| 9 | `CP_HW_ERROR` | 读 `0x823`(CP_INTERRUPT_STATUS) / `0x821`(CP_HW_FAULT) / `0x824`(CP_PROTECT_STATUS) 存快照，计数 | `A650Irq.cpp:22`；kgsl `a6xx_cp_hw_err_callback` 正是读这三个（`adreno_a6xx.c:1177`、`:1190`、`:1195`），且**只读不写** |
| 23 | `RBBM_HANG_DETECT` | 计数 + **关 mask**（写 `0x38=0` + `armcpu_spi_mask(332,true)`） | `A650Irq.cpp:28`；kgsl hang 回调先 `adreno_irqctrl(dev, 0)` 再报硬故障（`adreno.c:608-617`） |
| 1,6,7,8,13,14,15,22,24,25,28 | AHB/ATB/GPC/CP_SW/IB/RB/UCHE/TSB 等 | 只累计到 `gIrqSeen` 位图；**不做逐位处理** | 逐位回调表 `a6xx_irq_funcs[32]`（`adreno_a6xx.c:1441-1475`）需要上下文恢复/hangcheck 支撑，属 GAP-36/后续 FL，见 §8.3 |

**mask 值**：`kA6xxIntMask = 0x13D0E3C2`（`A650Irq.cpp:35-39`、`cp/A650Cp.cpp:68`），逐位等价于
`A6XX_INT_MASK`（`adreno_a6xx.c:1425-1438`）。算术复核（本 agent 手算）：
`bit1+6+7+8+9+13+14+15+20+22+23+24+25+28 = 0x13D0E3C2` ✓。
参考实现 `kEnableA6xx = 0x03D0E242` 少 `bit7/bit8/bit28`（`NativeAdrenoIrq.cpp:54-55`）——
那是参考实现自己的选择，我们跟 Linux，保持 0x13D0E3C2 不动。

### 3.3 **ISR 里不打日志**（这条是新结论，参考实现和 UFS 都这么干）

- **code_fact**：`LOG_S_*` 最终落到 `kprintf`（`package/core/Common/debug/DebugUtil.h:79-88` 的
  `LOG_AT_` 宏 → `kprintf`）。`kprintf` 在 `pexpert/arm/pe_kprintf.c:111-127` 里
  **关中断 + 自旋抢 `kprintf_lock`**：
  ```
  state = ml_set_interrupts_enabled(FALSE);
  while (!simple_lock_try(&kprintf_lock, LCK_GRP_NULL)) { ... }
  ```
- **inference**：如果被中断打断的那段代码正好持有 `kprintf_lock`（正在打印），
  ISR 里再 `kprintf` 就在**同一颗核上自旋等一把永远不会被释放的锁** → 死机。
  这不是理论风险：那条路径上关中断的时间窗口正好覆盖所有日志调用。
- **code_fact**：UFS 的 SPI handler（`NativeUfs.cpp:1114-1139`）里**一句日志都没有**，只计数 + `thread_wakeup`。
  参考实现的 `gpuIrq`（`GpuProbe.cpp:1009-1018`）同样只写寄存器变量 + 唤醒，日志留在 probe 线程里打。
- **设计**：ISR 只做 ① 读/清 ② 计数与状态位快照（`irq::gIrq*`）③ 关 mask（风暴/挂死）④ `thread_wakeup`。
  **解码与打日志留给线程上下文**：`A650Irq::Poll()` 保留原语义（现在只被 `GpuDevice.cpp:235` 调一次），
  共享计数器（`gIrqCpInt/gIrqCpHwFault/gIrqCpProtect/gIrqHangs`）供后续 GetStatus 上报
  （GAP-25：`Status()` 恒 0 要变成真计数）。

---

## 4. fence 等待者的睡眠/唤醒通道

### 4.1 现在是什么

- **code_fact**：`WaitFence`（`cp/A650Submit.cpp:87-104`）与 `WaitFenceTimeout`（:105-127）
  都是 `io_.DelayUs(kPollDelayUs)` 忙等；`kPollCount=1000`、`kPollDelayUs=100`（`cp/A650Pm4.h:29-30`）
  → 固定 100 ms 上限。`DelayUs` 实现是 `IODelay(microseconds)`（`board/A650KernelIo.cpp:49-52`）。
- **code_fact**：fence 完成判据是 CP 写 `memptrs+4`、CPU 读它（`A650Pm4.h:27` `kFenceOffset=4`；
  读点在 `cp/A650Submit.cpp:94/109/115`）。
- **code_fact**：`WaitFenceTimeout` 的截止时间用 `mach_absolute_time() / 1000u` 当纳秒（:113、:116）——
  单位错误 + `UINT64_MAX` 时 deadline 回绕（审计 cp-ring §4-2，P0）。**补丁草案顺手修掉**
  （改 `nanoseconds_to_absolutetime` / `absolutetime_to_nanoseconds`；声明在
  `osfmk/kern/clock.h:241-247`，UFS 同样用法 `NativeUfs.cpp:1066`）。

### 4.2 本内核可用的睡眠/唤醒原语（code_fact）

| 原语 | 声明 | 说明 |
|---|---|---|
| `assert_wait_timeout(event, interruptible, interval, scale_factor)` | `osfmk/kern/sched_prim.h:772-776` | `interval` 是 `scale_factor` 的倍数；`NSEC_PER_USEC`（`osfmk/mach/clock_types.h:84`）→ 单位微秒 |
| `thread_block(continuation)` | `kern/sched_prim.h:759-760` | `THREAD_CONTINUE_NULL` = `(thread_continue_t)NULL`，`kern/kern_types.h:95` |
| `thread_wakeup(event)` | 宏，`kern/sched_prim.h:807-808` | `= thread_wakeup_prim(event, FALSE, THREAD_AWAKENED)`；`FALSE` 分支走 `waitq_wakeup64_all` → **广播唤醒**（`kern/sched_prim.c:1763-1768`，:1767 是 all） |
| `clear_wait(thr, THREAD_AWAKENED)` | `kern/sched_prim.h:599` | 条件已满足时撤销挂起，避免丢失唤醒 |
| `preemption_enabled()` | `kern/sched_prim.h:814` | 判断能不能安全 block；UFS 靠它决定睡还是自旋（`NativeUfs.cpp:1068`） |
| `event_t` | `kern/kern_types.h:65`（`typedef void *event_t`） | 事件令牌是**指针值**，通常取某个变量地址 |

### 4.3 写法（照 UFS 的先例，`package/NativeUfs-dagu/NativeUfs.cpp`）

UFS 的完成等待是这套模式（行号全部 code_fact）：

| 行 | 内容 |
|---|---|
| 1087 | `assert_wait_timeout((event_t)(uintptr_t)&gSlotGen[slot], THREAD_UNINT, 1000, NSEC_PER_USEC);` |
| 1089-1091 | 挂上事件后**先复查**条件；已满足就 `clear_wait(current_thread(), THREAD_AWAKENED)` 并返回 |
| 1093 | `thread_block(THREAD_CONTINUE_NULL);` |
| 1114→1132 | handler 里 `thread_wakeup((event_t)(uintptr_t)&gSlotGen[slot]);` |
| 1068 | `const bool canBlock = preemption_enabled();` —— 不能 block 时自旋 |
| 1149-1156 | `armcpu_spi_attach(kUfsIrq, false, hostInterrupt, nullptr, nullptr, nullptr)` 失败即退化为轮询 |

**GPU 侧对应实现（补丁草案 `irq-attach.patch`）**：

```cpp
/* cp/A650Submit.cpp，kernel 构建 */
constexpr UINT32 kFenceSleepUs     = 1000;                                    /* 1 ms 一片 */
constexpr UINT32 kFenceSleepSlices = (kPollCount * kPollDelayUs) / kFenceSleepUs; /* 预算守恒：100 片 = 100 ms */

bool FenceSleepOnce(const volatile UINT32 *fence, UINT32 seq, UINT32 slice_us)
{
    assert_wait_timeout((event_t)(uintptr_t)&irq::gFenceEvent, THREAD_UNINT, slice_us, NSEC_PER_USEC);
    if (*fence >= seq) { clear_wait(current_thread(), THREAD_AWAKENED); return true; }  /* 关丢唤醒窗口 */
    thread_block(THREAD_CONTINUE_NULL);
    return *fence >= seq;
}
```

- **唤醒令牌**：`dagu_gpu::irq::gFenceEvent`（`extern volatile UINT32`，定义在 `irq/A650Irq.cpp`，
  声明在新增的 `irq/A650IrqShared.h`）。ISR 里 `thread_wakeup((event_t)(uintptr_t)&irq::gFenceEvent)`。
  为什么单独一个变量：换别的地址当令牌会和别人的唤醒源撞车；`event_t` 只比指针值。
- **为什么仍是 1 ms 一片**：`thread_wakeup` 是广播、会**立即**打断这一片（`sched_prim.c:1767`），
  所以 1 ms 只是"没人唤醒时的兜底节拍"，不是轮询周期；正常路径的延迟由中断决定。
  100 ms 总预算与旧忙等**完全一致**（100 片 × 1 ms），不改变超时语义。
- **不能 block 时**（bring-up 早期 `preemption_enabled()==false`，例如 `SelfTestFence` 在
  `StartEngine` 里跑）：退回 `DelayUs(kPollDelayUs)` 忙等一片，行为与今天一致。
- **锁的代价（必须写清楚）**：`WaitFenceTimeout` 是从 `externalMethod` 里调的
  （`service/A650UserClient.cpp:377/414`），而 `IOUserClient::callExternalMethod` 整段包在
  `ipcEnter(defaultLocking ? ...)` 里（`iokit/Kernel/IOUserClient.cpp:6463-6478`），
  `ipcEnter(kIPCLockWrite)` 是 `IORWLockWrite(&lock)`（:608-613）。**今天忙等也已经握着这把锁**
  （等 100 ms 就握 100 ms），改睡眠**不增加**持锁时长，只是不再空烧 CPU。
  **inference**：持 `lck_rw` 写锁 block 在 XNU 里不 panic，但属于反模式；彻底解法是把等待移出
  `externalMethod`（异步 Submit，GAP 里的 FL-05 之后），本补丁不碰那层。

---

## 5. 中断风暴 / 挂死防护

### 5.1 设计

1. **前置**：ack 走 `0x37`（§3.1）。这是"从根上不风暴"的唯一办法。
2. **计数兜底**（照参考实现 `GpuProbe.cpp:1012-1016`）：
   ```
   repeat = (status == last && !(status & (1<<20))) ? repeat+1 : 0;
   last = status;
   if (repeat > 100000) { 写 0x38=0; armcpu_spi_mask(332, true); gIrqMasked = 1; }
   ```
   `bit20` 被排除的理由：正常 fence 每次都会让 status 等于同一值，不算风暴。
3. **bit23 挂死**：立刻 `0x38=0` + `armcpu_spi_mask(true)` + `gIrqHangs++`（kgsl 同动作，`adreno.c:608-617`）。
4. **降级后果要说明**：mask 关掉以后 fence 等待者只靠自己的超时收尾（100 ms / 调用方给的 timeout）。
   真正的恢复（`a6xx_reset`、上下文丢失上报、hangcheck）不在本任务范围（§8.3 第 5 条）。

### 5.2 挂死门限从来没配（code_fact → 补丁修）

- **code_fact**：`RBBM_INTERFACE_HANG_INT_CNTL(0x1f)` 在 kgsl 的 `a6xx_hw_init` 写
  `(1 << 30) | hang_detect_cycles`（`adreno_a6xx.c:565-566`）；本机芯片 `0x06050002` 对应
  `adreno_gpu_core_a650v2`（`adreno-gpulist.h:1249`），其 `.hang_detect_cycles = 0x3ffff`（:1273）。
- **code_fact**：我方 `cp/A650Cp.cpp:168-185`（HwInit）与 `irq/A650Irq.cpp:70-77`（FaultDetectInit）
  **都不写 0x1f**；`A650Irq.cpp:72-73` 的原注释是"等 GIC 就位再按 kernel 的 HANG_INT_CNTL 配置门限"。
  mask 里 `bit23` 是开着的（`A650Irq.cpp:38`）→ 该位形同虚设。
- **code_fact**：`FaultDetectInit` 被 `GpuDevice::Init`（`core/GpuDevice.cpp:95-96`）调用，
  而 `Init` 在 **`StartGmu` 上电之前**（`kernel/DaguGpuEntry.cpp:99-106`：ProbeDevices→Init→StartGmu）。
  它却在那里写 `0x201`——与自家注释"时钟未开时读寄存器会挂总线"（`GpuDevice.cpp:26-27`）矛盾。
- **设计**：门限写到 **`A650Cp::HwInit`**（:180 附近），那里 GX 已开（`:170-171` 注释自证
  "GX is on by now (OobSet ran)"），与 Linux 在 `a6xx_hw_init` 写的位置**同阶**；
  `FaultDetectInit` 改为**不碰任何寄存器**（只打一行日志）。

---

## 6. 需要新增的寄存器偏移，加到哪里

**答案：`package/drivers/Adreno650/include/A650Regs.h`**。理由（code_fact）：该文件 :6 自述
"现在所有 GPU 侧寄存器偏移只在本文件定义，且每个值都标注来源"，且
`cp/A650Cp.cpp:21`、`irq/A650Irq.cpp:12-15`、`cp/A650Ring.cpp:13-18` 都 `using regs::...`。

| 偏移 | 名字 | 用在哪 | 来源 |
|---|---|---|---|
| `0x037` | `kRbbmIntClearCmd` = `A6XX_RBBM_INT_CLEAR_CMD` | **所有 ack**：ISR、`Poll()`、`RingSubmit` 超时路径 | `a6xx_reg.h:446`；用法 `adreno.c:710-711`、`GpuProbe.cpp:1011` |
| `0x01f` | `kRbbmInterfaceHangIntCntl` = `A6XX_RBBM_INTERFACE_HANG_INT_CNTL` | `A650Cp::HwInit` 写 `(1<<30)\|0x3ffff` | `a6xx_reg.h:445`；`adreno_a6xx.c:565-566` |
| `0x824` | `kCpProtectStatus` = `A6XX_CP_PROTECT_STATUS` | ISR 在 `bit9` 时抓快照 | `a6xx_reg.h:57`；`adreno_a6xx.c:1195` |

已存在、无需新增（`A650Regs.h:29/30/39/41`）：`0x821 CP_HW_FAULT`、`0x823 CP_INTERRUPT_STATUS`、
`0x038 RBBM_INT_0_MASK`、`0x201 RBBM_INT_0_STATUS`。

后续 GAP-36 还要的（**本任务不加**，列出来备查）：`0x908/0x909 CP_SQE_STAT_ADDR/DATA`
（`a6xx_reg.h:99-100`）、`0x928..0x92d CP_IB1/IB2_BASE/REM_SIZE`、`0x211-0x213 RBBM_STATUS1-3`
（`a6xx_reg.h:125` 起）。

---

## 7. 交付的两个补丁

都在本文件同目录（`modules/gpu/irq-attach.patch` 等），都是 `diff -u` + `a/`、`b/` 相对路径，**已用 `git apply --check` 验证过
可以按顺序干净落地**（验证方式：把 HEAD 的对应文件拷到 `/tmp/verify`，`git init` 后
`git apply --check p1 && git apply p1 && git apply --check p2 && git apply p2`，结果与编辑树逐文件 `diff -r` 一致）。

### 7.1 `irq-clear-and-hang.patch` —— **[立即]** 不依赖 GIC

改 4 个文件，全部是"清位路径错 / 门限没配"这两件事，**不引任何中断 API**：

| 文件 | 改动 |
|---|---|
| `include/A650Regs.h` | 新增 `kRbbmInterfaceHangIntCntl(0x1f)`、`kRbbmIntClearCmd(0x37)`；把 `0x201` 的注释改成"只读，写它不清位" |
| `irq/A650Irq.cpp` | ① `FaultDetectInit` 不再写 `0x201`（整个函数不碰寄存器，见 §5.2）；② `Poll()` 错误路径与正常路径的 ack 由 `0x201` 改 `0x37`；③ **删掉** `0x823 = 0xffffffff`（kgsl/参考都只读不写） |
| `cp/A650Cp.cpp` | `HwInit` 补写 `0x1f = (1<<30) \| 0x3ffff`；新增 `kHangDetectCycles = 0x3ffff` 常量 + 写后回读日志（FL-04 的验收项就是"寄存器 dump 确认 0x1f 写入"） |
| `cp/A650Ring.cpp` | 超时诊断里删掉 `0x823=0xffffffff`，改为**用 `0x37` 清掉读到的 `0x201`**（顺带解掉 GAP-36 的"状态位永久累积"） |

**为什么这批能立刻落地**：改的全是"读状态 / 写命令寄存器"，与有没有 GIC 无关；
在轮询路径上同样正确（今天唯一一次 `Poll()` 也会因此从"清不掉"变成"清得掉"）。
**风险**：`FaultDetectInit` 变成零寄存器访问后，probe 阶段少了一次 GPU 访问——这是**修正**而不是退化
（GAP-13 明确要求 `request_only` 在 probe 期不碰寄存器，归 FL-04）。

### 7.2 `irq-attach.patch` —— **[接线]** 初稿，**未编译**

**必须打在 7.1 之后**（两补丁都碰 `A650Irq.cpp` / `A650Regs.h`；第二个的上下文是第一个之后的状态）。

| 文件 | 改动 |
|---|---|
| `include/GpuIrq.h` | 新增 `virtual Result Start() { return Result::Ok; }`（默认空实现，host 的 `MockIrq` 不受影响）；注释说明它是 Linux `irqctrl(1)` 的位置 |
| `irq/A650IrqShared.h`（**新文件**） | ISR ↔ 提交路径的共享：`gFenceEvent` 令牌 + `gIrqCount/gIrqSeen/gIrqFenceWakes/gIrqCpHwErrors/gIrqHangs/gIrqMasked/gIrqCpInt/gIrqCpHwFault/gIrqCpProtect`。不引 IOKit/kern 头（host 也编译这两个 TU） |
| `irq/A650Irq.h` | 头注释重写（真中断三层：ISR / Start / Poll）；新增 `Start()`、`Attached()`、`Masked()`、`IrqCount()`，成员 `attached_`/`masked_` |
| `irq/A650Irq.cpp` | ① weak_import `armcpu_spi_attach`/`armcpu_spi_mask`（照 `NativeUfs.cpp:1033-1034`）；② `kGpuSpi=300`/`kGpuIntId=332`/`kIrqStormRepeat=100000`；③ 静态 `A650IsrState` + `A650IrqIsr`（§3、§5）；④ `Enable()` 接线并立刻 mask、失败返回 Ok 降级；⑤ `Start()` drain + unmask；⑥ `Release()` 先关线再置 inactive 再关 GPU mask |
| `board/A650Board.cpp` | 修掉"本端口没有 GIC"的过时注释 |
| `core/GpuDevice.cpp` | ① `SelfTest` 之后调 `irq_->Start()`；② `Stop()` 开头补 `if (irq_) irq_->Release();`（**现在 `Release()` 从来没人调用**，`io_` 在 :279 被删而 handler 还挂着） |
| `cp/A650Submit.cpp` | `WaitFence` / `WaitFenceTimeout` 改睡眠（§4.3）；顺带修 `/1000` 单位错误与 `UINT64_MAX` 回绕（`infinite` 分支） |

**为什么 ISR 目标不是 `this`（重要）**：`armcpu` 没有 detach（§1.2），
`GpuDevice::Stop()` 会 `delete irq_`（`core/GpuDevice.cpp:272`）、随后 `delete io_`（:279）。
handler 若是成员函数、`context=&irq_`，删完后再来一次派发就是 use-after-free。
所以 handler 是自由函数、`context=nullptr`，目标是文件级静态 `gIsr`（含 `GpuIo *io` 与 `active` 标志）。
`Release()` 先 `armcpu_spi_mask(true)` 关线，再 `gIsr.active=0`。
**inference（残留窗口）**：boot CPU 上正在执行的 ISR 与另一颗核上的 `Release()` 之间仍有一次交叠；
`gIsr.active=0` 之后 ISR 立即返回，但"返回前刚读过 `io`"的那一次无法撤销。
**设计约束（写进纪律）**：任何 Unmap GPU 窗口的路径都必须先 `Release()`；本端口 device 被故意
永久保留（`kernel/DaguGpuEntry.cpp:82-95` 的注释解释了为什么），所以这个窗口实际不触发。

### 7.3 与同目录其它并行补丁的重叠（**合并前必读**）

同一时段还产出过其它补丁（已随 fl55 后的文档清理删除，原文见 `_work` git 历史）。我用「干净副本 + `git apply`」实测了组合：

| 组合（先后） | 结果 |
|---|---|
| `gap02-waitfence-time.patch` → `irq-clear-and-hang.patch` | **OK** |
| `gap02-waitfence-time.patch` → `irq-clear-and-hang.patch` → `irq-attach.patch` | **冲突**：`error: patch failed: package/drivers/Adreno650/cp/A650Submit.cpp:8` |
| `hwcg.patch` → `irq-clear-and-hang.patch` → `irq-attach.patch` | **OK**（`hwcg` 只动 `cp/A650Cp.cpp` 的 include 与 `HwInit` 前半段，与本文件的两处 hunk 上下文不相交） |

**冲突范围只有 `cp/A650Submit.cpp`，两个 hunk**：

1. `#include` 区（两个补丁都 `+#include <kern/clock.h>`）；
2. `WaitFenceTimeout()` 整个函数体（`cp/A650Submit.cpp:105-127`）——`gap02` 改的是
   「deadline 用 ns + `UINT64_MAX` 钳到 10 s」，我这份改的是「deadline 用 tick + `UINT64_MAX` 走
   `infinite` 分支 + 期间睡眠」。**两版互斥，只能取一。**

**建议（按优先级）**：

- **首选：取 `gap02` 的语义、丢我这版的时间计算**。做法：先 `git apply gap02-waitfence-time.patch`，
  再 `git apply --reject irq-attach.patch`，然后手工接受除 `A650Submit.cpp` 之外的全部 hunk，
  最后把 `WaitFenceTimeout` 的循环体从"每次 `io_.DelayUs(kPollDelayUs)`"换成
  `FenceSleepOnce(mp + kFenceOffset / 4, seq, slice)`（`FenceSleepOnce` 与 `kFenceSleepUs` 照 §4.3 加，
  不需要 `infinite` 分支——`gap02` 已经用 10 s 钳制解决了回绕）。
- **次选：就用我这版**，不应用 `gap02`（它修的东西本补丁已经包含：`absolutetime_to_nanoseconds` /
  `nanoseconds_to_absolutetime` + `UINT64_MAX` 不参与算术）。差别只有一处语义：
  我这版 `UINT64_MAX` = 真正的无限等待，`gap02` 版 = 10 s 上限。
  **代价必须知道（inference）**：我们没有 hangcheck（§8.3 第 5 条），一旦 ISR 因风暴/挂死把 mask 关掉，
  `UINT64_MAX` 的调用方线程就**永远不会返回**；`gap02` 的 10 s 钳制在这种情形下更安全。
  想切回来只需改一行：把 `const bool infinite = (timeout_ns == ~0ull);` 换成
  「`timeout_ns > 10s ? 10s : timeout_ns`」并删掉 `infinite` 分支。
- **`hwcg.patch` 与本文件两个补丁无冲突**，任意先后都可以；它新增的 `A650Hwcg.cpp` 要记得已经在
  `scripts/dagu/dagu-gpu-kernel.py` 的源文件清单里登记过（它自己那个 hunk 做了这件事）。

---

## 8. 现在就能落地 vs 还缺什么

### 8.1 可以立即落地（不依赖任何未确认信息）

1. **`irq-clear-and-hang.patch` 全量**：`0x37` ack、删 `0x823` 写、`0x1f` 门限、`FaultDetectInit` 去寄存器化。
   全部有 kgsl + 参考实现双份证据，且不改变任何上电/时序。
2. **设计文档里"ISR 不打日志"这条纪律**：即使先不接线，`A650Irq.h:4-8` / `A650Board.cpp:48` 的过时注释
   （"没有 GIC / UFS 也是纯轮询"）也该改——它已经在误导下一个读者。
3. **`A650Irq.h` 顶部的错误注释**（这一条在 7.2 里，但可以拆出来单独先提）。

### 8.2 需要真机验证才能确认（补丁已写，但结论待验）

| 项 | 怎么验 | 预期 |
|---|---|---|
| `0x1f` 真的落盘 | boot 日志 `hw_init readback: int_mask=0x13d0e3c2 hang_int_cntl=0x4003ffff` | 读回等于写入（FL-04 验收项） |
| attach 成功 | 日志 `spi 332 attached: readback=0x... router=0x...`；`readback` 的 bit1 应为 1、bit2 应为 0（level） | `readback` 非 0 |
| 中断真的来 | 一次 Submit 之后 `irq::gIrqCount` 递增；对照 `armcpu_spi_count(332)`（ArmCpu.cpp:1365） | 两者同量级 |
| 不再风暴 | 连续 100 次 Submit，`gIrqMasked` 仍为 0，dmesg 无刷屏 | 不触发 100000 门限 |
| 睡眠生效 | fence 等待期间 CPU 不再 100% 占一颗核；`Ubuntu/UFS` 那种 `wakeup` 统计看不到（GPU 没有统计钩子，只能看 `thread_block` 前后时间差） | 等待时长不变、CPU 占用下降 |
| `0x201` 写是否真不清位 | 真机上在轮询路径下读 `0x201`：`Poll()` 后应回到 0（旧代码会残留 bit20） | 为 0 |

### 8.3 缺信息（**没有**硬编 API，明确写出来）

1. **【未确认】GICv3 同 INTID 不可自嵌套**（ISR 重入）：架构上 running priority 保证同优先级不抢占，
   但**本内核代码里没有显式断言这一点**（逐行读 `ArmCpu.cpp:860-890` 的派发循环，只有
   `armcpu_irq_phase` 标记，没有重入计数）。→ 需要真机灌一次"每次都置 bit20"的压力测试，
   在 ISR 里加一次性 `if (inIsr) gReentry++;` 观察。**取信息的地方**：`ArmCpu.cpp` 派发循环 +
   GICv3 手册 "running priority" 一节。
2. **【未确认】`UINT64_MAX` 是否真是 Turnip 的"无限等待"哨兵**：cp-ring 审计引
   `UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_knl_darwin.cc:1379`，但**该路径在本机不存在**
   （`ls` 无输出），LINE 未复核。补丁里按"infinite"处理是**防御性**写法，但有一个已知代价：没有 hangcheck 时，
   无限等待的线程在 ISR 被 mask 之后永远不会返回（见 §7.3 次选）。**取信息**：重新拉 mesa work tree，
   或从 `service/A650Abi.h` 的 `WaitFence.timeout_ns` 契约确认；确认前按 §7.3 首选走 `gap02` 的钳制语义更稳。
3. **【未确认】`0x201` 是否严格只读**：结论建立在"kgsl 全树无写点 + 参考实现只读"上，
   **没有寄存器手册**。→ 真机验证见 8.2 最后一行。
4. **【未确认】`0x1f` 的位域定义**（bit30=enable、低 18 位=cycles）：取值来自 vendor 写法
   `(1 << 30) | hang_detect_cycles`（`adreno_a6xx.c:565-566`）+ `.hang_detect_cycles = 0x3ffff`
   （`adreno-gpulist.h:1273`），**不是**手册原文。
5. **【缺实现，非缺信息】逐位错误处理 / hang 恢复**：`bit9` 之后要读 `CP_SQE_STAT_ADDR/DATA`
   取故障 opcode（kgsl 先写 `0x908=1` 再读 `0x909`，`adreno_a6xx.c:1178-1183`）、
   `RBBM_STATUS1-3`、`a6xx_reset`、`Status()` 真计数（GAP-25/36）。这些都要 hangcheck/恢复框架，
   属后续 FL-31/FL-22，本任务不做。
6. **【缺实现】`request_only` 语义**：`A650Irq::Configure(data, true)`（`GpuDevice.cpp:62`）
   在 **StartGmu 上电前**写 `0x38` 并读回（`A650Irq.cpp:63-66`），`request_only` 参数被忽略，
   与 `GpuDevice.cpp:26-27` 自述矛盾。FL-04 要求恢复语义；本补丁**只改注释不改行为**
   （不确定 CX 域此刻可访问与否，改了可能连带把已工作的真机流程弄坏）。

---

## 9. 验证计划（落地时按序做）

1. **静态**：`git apply --check` 两个补丁（已在 `/tmp` 验证过一遍，见 §7 前言）。
2. **host**：`package/drivers/Adreno650/tests/run-host-tests.sh`——它编译 `irq/A650Irq.cpp`、`cp/A650Submit.cpp`
   且开 `-Wall -Wextra -Werror`（脚本 :60-75）。新增代码全部在 `#ifdef DAGU_GPU_KERNEL` 内，
   host 路径行为不变；`GpuIrq::Start()` 默认实现保证 `MockIrq` 不用改。
3. **内核编译**：`scripts/dagu/dagu-gpu-kernel.py`（**不要**跑 `build-all.sh`）。
   新增头文件不需要登记；**没有新增 .cpp**（`A650IrqShared.h` 只是声明，定义在已有的 `A650Irq.cpp`）。
4. **真机**：见 §8.2 的六行验收。
5. **回归重点**：`GpuDevice::Stop()` 现在会调 `Release()`——host 测试 `StartEngineOrder` 里
   `device.Stop()` 之后没有对 `irq` 的断言，安全；但**要确认没人依赖"Release 从未被调用"**。

---

## 10. 证据表（本文件引用的关键行，全部亲读）

| 文件 | 行 | 内容 |
|---|---|---|
| `tree/drivers/ArmCpu/ArmCpu.cpp` | 327-330 | SPI 语义：handler 在 primary IRQ、EOI 之前、必须清 level 源 |
| 同上 | 331 / 1296 | `ARMCPU_SPI_SLOTS = 24`，槽满返回 `kIOReturnNoResources` |
| 同上 | 547 | `armcpu_gic_ready = 1`（`ArmCpu::start` 末尾） |
| 同上 | 874 / 884 | `if (spiDispatch(intid))` → 之后才 `msr icc_eoir1_el1` |
| 同上 | 1286-1317 | `spiAttachUnlocked` 全文：ICENABLER/IGROUPR/prio 0xa0/ICFGR/IROUTER/ISENABLER(:1309)/readback(:1310-1313)/router(:1315) |
| 同上 | 1289/1291/1293/1294/1296 | 六种返回码分支 |
| 同上 | 1319-1327 | `armcpu_spi_attach` 定义（签名 + IOLock + 转调） |
| 同上 | 1329-1330 | **"Keep all handlers until platform shutdown"**（无 detach） |
| 同上 | 1355-1363 | `armcpu_spi_mask`：可在 primary IRQ 上下文调用 |
| 同上 | 1365-1372 | `armcpu_spi_count` |
| `package/NativeUfs-dagu/NativeUfs.cpp` | 1033-1035 | weak_import 声明 + `kUfsIrq = 265 + 32` |
| 同上 | 1068 / 1087 / 1090 / 1093 | `preemption_enabled` / `assert_wait_timeout` / `clear_wait` / `thread_block` |
| 同上 | 1114-1139 | `hostInterrupt`：只计数 + `thread_wakeup`，**无日志** |
| 同上 | 1149-1156 | attach→（失败即 return）→ mask |
| 同上 | 1022-1027 | 注释：attach 被拒就退回轮询 |
| `osfmk/kern/sched_prim.h` | 759-760 / 772-776 / 802-812 / 814 | `thread_block` / `assert_wait_timeout` / `thread_wakeup` 宏 / `preemption_enabled` |
| `osfmk/kern/sched_prim.c` | 1753-1769 | `thread_wakeup_prim`；`one_thread=FALSE` → `waitq_wakeup64_all`（:1767） |
| `osfmk/kern/kern_types.h` | 65 / 95 / 179 | `event_t` / `THREAD_CONTINUE_NULL` / `THREAD_UNINT` |
| `osfmk/kern/clock.h` | 241-247 | `absolutetime_to_nanoseconds` / `nanoseconds_to_absolutetime` |
| `osfmk/mach/clock_types.h` | 84 | `NSEC_PER_USEC` |
| `pexpert/arm/pe_kprintf.c` | 111-127 | `kprintf` 关中断 + 自旋抢锁（ISR 里不能打日志的依据） |
| `iokit/Kernel/IOUserClient.cpp` | 608-613 / 6463-6478 | `ipcEnter(kIPCLockWrite)` = `IORWLockWrite`；`callExternalMethod` 全程持锁 |
| `out/feeds/UniXNU-sm8250-common-a7c5a8ff/dts/sm8250.dtsi` | 71-77（:75）/ 80-89 / 91 | gpu 节点 `interrupts = <0 300 4 0>`；gmu 304/305；gpu_smmu |
| `dts/dagu.dts` | 102-115 | gpu/gmu/gpu_smmu 仍 disabled（启用行被注释） |
| `package/drivers/Adreno650/kernel/DaguGpuBringUpService.cpp` | 39-55 / 80 / 83 / 90 | IOService + `IOProviderClass=IOResources` + addDrivers |
| `package/drivers/Adreno650/kernel/DaguPlatformLateInit.cpp` | 37-45 | `dagu_gpu_bring_up()` 分发 |
| `package/drivers/Adreno650/kernel/DaguGpuEntry.cpp` | 82-95 / 97-113 | device 故意永久保留；ProbeDevices→Init→StartGmu→StartEngine |
| `package/drivers/Adreno650/board/A650PlatformData.cpp` | 22-45 | 窗口地址/大小全部硬编码（不读 DT） |
| `package/drivers/Adreno650/include/A650Regs.h` | 6 / 29 / 30 / 39 / 41 | "所有偏移只在本文件"；0x821/0x823/0x038/0x201 |
| `package/drivers/Adreno650/irq/A650Irq.cpp` | 18-31 / 35-39 / 63-66 / 70-77 / 79-92 / 94-125 | 位定义 / 掩码 / Configure / FaultDetectInit / Enable+Release / Poll |
| `package/drivers/Adreno650/irq/A650Irq.h` | 4-8 | 过时注释（"没有 GIC / UFS 纯轮询"） |
| `package/drivers/Adreno650/board/A650Board.cpp` | 48 | 过时注释（"本端口没有 GIC"） |
| `package/drivers/Adreno650/cp/A650Cp.cpp` | 68 / 168-185 / 180 | 掩码常量 / HwInit（GX 已开）/ 写 int mask，**无 0x1f** |
| `package/drivers/Adreno650/cp/A650Pm4.h` | 25-27 / 29-30 | CACHE_FLUSH_TS+IRQ 事件值 / `kFenceOffset=4` / `kPollCount=1000`、`kPollDelayUs=100` |
| `package/drivers/Adreno650/cp/A650Ring.cpp` | 22-73 / 71 | `RingSubmit`；**71 写 0x823 0xffffffff** |
| `package/drivers/Adreno650/cp/A650Submit.cpp` | 68-85 / 87-104 / 105-127 / 113/116 / 80/187 | SubmitFence / WaitFence 忙等 / WaitFenceTimeout `/1000` / 提交前清 fence |
| `package/drivers/Adreno650/core/GpuDevice.cpp` | 26-27 / 48 / 62 / 95-96 / 208-215 / 217-230 / 232-240 / 256 / 268-280 | 见 §1.3 表 |
| `package/drivers/Adreno650/service/A650UserClient.cpp` | 377 / 414 | `WaitFenceTimeout` 的 externalMethod 调用点 |
| `package/drivers/Adreno650/tests/run-host-tests.sh` | 60-75 | host 编译 `-Wall -Wextra -Werror`，含 `A650Irq.cpp`/`A650Submit.cpp` |
| `scripts/dagu/dagu-gpu-kernel.py` | 24 / 84-108 / 126-136 | 编译 flags、源文件清单（新增 .cpp 必须登记） |
| `refs/.../drivers/Adreno650/NativeAdrenoIrq.cpp` | 11-15 / 50-55 / 111-113 / 124 / 126 | 0x37/0x824 偏移；kEnableA6xx；先 ack 后解码；只读 0x823 |
| `refs/.../package/Tb371fcGpu/GpuProbe.cpp` | 498 / 1005-1018 / 1021-1025 / 1064-1066 / 1424-1426 | ISR 全文 / attach(32+300) / publish / 顺序：cp→irq→publish |
| `refs/dagu/.../msm/a6xx_reg.h` | 55-57 / 99-100 / 123 / 445-447 | 0x821/0x823/0x824；SQE_STAT；0x201；0x1f/0x37/0x38 |
| `refs/dagu/.../msm/adreno_a6xx.c` | 565-566 / 1172-1211 / 1425-1438 | HANG_INT_CNTL / CP 错误回调（只读 3 个寄存器）/ A6XX_INT_MASK |
| `refs/dagu/.../msm/adreno.c` | 595-601 / 608-617 / 701 / 710-711 / 734-737 / 2298 | irqctrl / hang 回调先关 mask / 读 0x201 / 写 0x37 / AHB 延后清 / start 时开 mask |
| `refs/dagu/.../msm/adreno-gpulist.h` | 1249 / 1273 | `adreno_gpu_core_a650v2`；`.hang_detect_cycles = 0x3ffff` |
