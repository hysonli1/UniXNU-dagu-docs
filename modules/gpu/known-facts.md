# GPU/SMMU 已知事实清单（2026-12-01 校对版）

> 原则：每条只写“有什么证据”；推断单独标注。写测试失败后暂停实现，先固定事实。

## A. 已确认（多来源一致）

| # | 事实 | 证据 |
|---|---|---|
| A1 | GPU SMMU 是 `kgsl-smmu@3da0000`，compatible `qcom,qsmmu-v500`，reg `<0x3da0000 0x10000 0x3dc2000 0x20>` | 设备 DTS `fdt.dts:11810`；vendor dmesg `arm-smmu 3da0000.kgsl-smmu` |
| A2 | TBU0 `0x3dc5000`（SID 0x0-0x3ff）、TBU1 `0x3dc9000`（0x400-0x7ff），TBU status 在 `0x3dc2200/0x3dc2208` | DTS；旧 framework 日志实读 `TBU status ... =1` |
| A3 | SMMU 由固件预初始化：`qcom,skip-init`；dmesg `IDR0.CTTW overridden by FW configuration` | DTS；Android dmesg |
| A4 | GPU SMMU 只有 **6 个 SMR group**（`ID0=0x4c017e06`，NUMSMRG=6），`ID1=0x20000005` | 我方读回 + Android dmesg “6 register groups” |
| A5 | DTS 流：gfx3d_user SID0/mask0x401、gfx3d_secure SID2/0x400、gmu_user SID4/0x400、gmu_kernel SID5/0x400；`qcom,actlr` 另有 SID7/0x400，ACTLR=0x32b | DTS |
| A6 | Linux arm-smmu 在 `skip-init` 下**不重置 SMR/S2CR/CB**；handoff 只读 SMR/S2CR；CB 由驱动**写**，不读基线 | vendor `arm-smmu.c` 反汇编 + 源码 |
| A7 | **旧 framework 在同板真机上成功写过 SMMU 并读回合理值**：`ctx cb=0x8000 sctlr=0x67 tcr=0x80802020 ttbr0=0x10000d4ad2000 mair0=0xff44`，SMR slot 读回与写入一致 | `gen/bootlog/boot-gpum1-...-1525/.../msgbuf.txt` 的 `dagu-a650: smmu ...` 日志 |
| A8 | 旧 framework 写 SMMU 之前执行过：mode3 上电、mode6 时钟、TBU halt/status 读、GMU 若干寄存器写（sysreset 等）、GPUCC `gmu_clk_src`、GCC gpl0/memnoc/snoc | 同上日志时间线 |
| A9 | 旧 framework 的 MMIO 映射：`IODeviceMemory::withRange` + `map(kIOMapAnywhere|kIOMapInhibitCache)`；访问为 `volatile uint32_t` | `DaguA650Platform.cpp:1127-1168` |
| A10 | 我方新框架 M2：CX/GPUCC 时钟成功（`gdscr=0xf8222000`, `step=5`, `vote=0x121ed7f`），memnoc/snoc 已开 | M2 真机日志 |
| A11 | 我方新框架对 `SMR[5]` 写入 `0x840007ff` 后读回 **0**；两种映射（IOMemoryDescriptor / IODeviceMemory）+ 32 位访问均如此 | 1715/1730/1815 三次真机日志 |

## B. 已否定/撤回

| # | 曾经的结论 | 现状 |
|---|---|---|
| B1 | “SID3→CB5 是 TZ secure 流” | **撤回**：CB5/SMR7 是越界读（只有 6 SMR、5 CB） |
| B2 | “32 位访问是写失败根因” | **否定**：改 32 位后仍失败 |
| B3 | “映射方式（IODeviceMemory）是写失败根因” | **否定**：换成 IODeviceMemory 后仍失败 |
| B4 | “CB 读回可用作 M3 基线” | **否定**：CB 读回值不合理；Linux 也不读 CB |

## C. 待确认（关键矛盾）

| # | 问题 | 候选原因 | 决定性验证 |
|---|---|---|---|
| C1 | 为什么旧 path 能写 SMMU，新 M2 不能？ | 缺某个上电/复位/时钟步骤（GMU/RSC/TBU）；或写发生在不同的 SMMU 供电/时钟状态 | **同一镜像同时启用旧 path 和 M2**：M2 写测试（先跑）失败、旧 kit（后跑）成功，即证明是“顺序/前置步骤”问题 |
| C2 | 旧 kit 之前哪一步让 SMMU 变为可写？ | GBIF_HALT 清、GMU sysreset、GPUCC gmu_clk_src、GCC 分支、TBU 访问 | 在 M2 里逐步补旧 kit 的步骤，每步后重跑 SMR 写测试 |
| C3 | SMMU 寄存器读是否可信？ | ID 稳定但 SCR0 跨 boot 变化、SMR 恒 0、S2CR 随机 → 可能读路径也受 halt/secure 影响 | 同一 boot 内多次读 + 旧 kit 同时读，比较同一寄存器值 |
| C4 | 6 个 SMR 是否全部已被 TZ 占用？ | SMR 读 0 可能是“NS 不可见”而非“空” | 旧 kit 在同一 boot 写 SMR 并读回，成功后对比 NS 视角 |

## D. 下一步（只做验证，不写 M3）

1. 重新启用旧 path（仅构建，不删除），构建一张同时带 `dagu-a650=3` 和 `dagu-gpu-m2=1` 的镜像；
2. 同一 boot 内对比：M2 的 SMR 写测试 vs 旧 kit 的 `smmu program/readback`；
3. 若旧 kit 成功，按 A8 顺序逐步把前置步骤搬进 M2，每步验证 SMR 写测试；
4. 只有写测试稳定通过后，才开始 M3 的 SMR/S2CR bypass 编程。

## 静态收集进度（2026-12-01）

| 组 | 文档 | 状态 |
|---|---|---|
| A SMMU | `smmu-programming.md` | 大部分 ✅；CB reset 二进制逐条、ACTLR 位域、IRQ handler 映射仍 ⚠️/❌ |
| B 电源/时钟 | `power-clock.md` | ✅ 时钟/GDSC/父电源；RPMh 等级、RCG 位域 ⚠️ |
| C GMU/HFI/中断 | `gmu-hfi.md` | ✅ 地址/寄存器/启动序列/HFI 队列；kit 偏移换算、HFI 版本 ⚠️ |
| D CP/SQE/ZAP | `cp-sqe-zap.md` | ✅ 固件大小/版本/CP 初始化/ZAP 加载；PM4 包、Hexagon 段 ⚠️ |
| E AGX/IOGPU | 无 | ❌ 缺 iPadOS kernelcache/IPSW/AGX kext 文件，无法静态开始 |

## C1/C2 仍未解决：真机验证结果（2026-12-01）

**真机验证（`dagu-gpu-smr=1`，boot.img `boot-smr-smp0-20261201-2238`）**：

```
ID0=0x4c017e06 ID1=0x20000005 ID2=0x5511
sACR=0x1c（CACHE_LOCK 已清）
sCR0=0xe61c36
SMR[5] old=0x0 wrote=0x840007ff read=0x0 restored=0x0
result=SmmuFailed
```

结论：**清 CACHE_LOCK 不足以让 SMR 写入生效**；之前的“C1/C2 已解决”结论撤回。
下面静态事实仍成立，但只是必要条件，不是充分条件：
- ARM MMU-500 的 `sACR.CACHE_LOCK`（bit26）置位时，对 **SMR/S2CR/CB** 的写被忽略；
  必须先清 CACHE_LOCK。
- 依据：
  1. 开源 `drivers/iommu/arm-smmu.c:7117-7127`：读 sACR，`val &= ~CACHE_LOCK`，
     写回后再读；`WARN_ON(val & CACHE_LOCK)`，注释明确写入权限受 secure sACR 控制；
  2. vendor 反汇编 `qsmmuv500_arch_init`（0xffffff8008730400）：读 `GR0+0x10`，
     `and 0xfbffffff`（清 bit26），写回，再读；仍为 1 则 `printk` + `brk #0x800`。
- 早期新框架的 `SMR[5]` 写测试发生在 M2 入口，**没有调用会清 CACHE_LOCK 的
  `A650Smmu::Start()`**，因此写完读回 0；这是“写被忽略”，不是“NS 不可写”。
- 旧 framework 日志里 SMMU 写成功与该结论一致：它必须先清 CACHE_LOCK。

后果（写入架构）：
1. `A650Smmu::Start()` 必须先清 CACHE_LOCK（必要条件）；
2. SMR/S2CR/CB 写入必须排在 `Start()` 之后；
3. C1/C2 仍未定性；下一步要静态确认：SMR 写入是否还需 TBU halt / TCU 时钟/电源、
   ID0 NUMSMRG 解码（`ID0=0x4c017e06` 低 8 位 = 0x06 → 6 个 SMR，index5 合法）、
   或 secure alias 限制。禁止再猜。

## regs2 真机结果（2026-12-01，boot-regs2-2305）

```
sCR0 wrote=0xe61c36 read=0xe61c06      （bit4/5 未保留，差 0x30）
SMR[0] old=0 wrote=0x840007ff read=0 restored=0
SMR[5] old=0 wrote=0x840007ff read=0 restored=0
S2CR[0] old=0x14b24bff wrote=0x300 read=0x300 restored=0x14b24bff
checks smr0=Failed smr5=Failed s2cr0=Ok
```

结论（真机事实，不是猜测）：
1. **S2CR 可写可读回**（S2CR[0] 写入 0x300 成功）；
2. **SMR 写被忽略**（index 0 和 5 都读回 0）；
3. sCR0 写入后 bit4/5 未保留（0xe61c36→0xe61c06）；
4. 因此问题不是“整个 GR0 写被忽略”，而是 **SMR 特定**；
5. CACHE_LOCK 清位仍只是必要条件；C1/C2 保持未解决。

下一步静态方向：
- `S2CR[0]` 旧值 `0x14b24bff` 表明 TZ/secure 已有流表配置；
- 查 vendor `arm_smmu_write_smr` 调用点是否在 TBU halt 之后，或 secure sACR 是否对 SMR 单独锁定；
- 查 sCR0 bit4/5（GCFGFRE/GCFGFIE）在本 SMMU 是否 RAZ/W1C。

## TBU halt 后 SMR 仍不可写（2026-12-01，boot-tbuhalt-2312）

```
TBU0 halt ctl=0x102000 ack=1
TBU1 halt ctl=0x102000 ack=1
TBU halted SMR[0] old=0 wrote=0x840007ff read=0
checks smr0=Failed smr5=Failed s2cr0=Ok tbu_halt_smr=Failed
```

结论：
- TBU halt/ack 成功（由 0x3dc5000/0x3dc9000 窗口读写证实）；
- **TBU halt 不是 SMR 写入的条件**；
- S2CR 始终可写，SMR 始终被忽略；
- C1/C2 仍未解决；下一步严格按开源 kernel 的 SMMU probe/reset/attach 流程，
  并检查 secure 侧是否单独锁 SMR（SCM/TZ，S9）。

## C1/C2 真机突破：Linux reset 后 SMR 可写（2026-12-01，boot-linuxflow-2320）

日志（节选）：

```
handoff SMR[0]=0x0 S2CR[0]=0x14b24bff ... S2CR[5]=0x36224bff
linux-flow gfsr=0x0 sCR0 wrote=0xe61c36 read=0xe61c06
attach[0] SMR wrote=0x84010000 read=0x84010000 S2CR read=0x300
attach[1] SMR wrote=0x84000002 read=0x84000002 S2CR read=0x2a12eaff
attach[2] SMR wrote=0x84000004 read=0x84000004 S2CR read=0x300
attach[3] SMR wrote=0x84000005 read=0x84000005 S2CR read=0x300
linux-flow result=Ok
```

结论（真机事实）：
1. **执行 Linux reset 序列（GFSR 清、TLBIALLH/NSNH、sCR0 写）后，SMR 写入生效**；
   之前“SMR 不可写”是因为**缺少 reset 序列**，不是硬件写保护；
2. SMR[0]/[2]/[3] 的写入/读回一致；SMR[1] 的 S2CR 读回旧值 `0x2a12eaff`
   （secure stream 仍受保护，待确认）；
3. 诊断里另外的 `VerifySmrWritable` 用 index5/覆盖 index0 仍失败：
   - index5 可能超出可写 SMR（ID0 NUMSMRG 需再解码）；
   - 已 valid 的 SMR 覆写需要 TBU halt/TLB 失效，当前未做。
4. 控制流必须按 Linux：power → cfg_probe → handoff → reset → attach(SMR/S2CR) → CB。

⇒ C1/C2 从“完全不可写”改为“**reset 后非 secure 流可写；secure/已 valid 项仍需处理**”。
