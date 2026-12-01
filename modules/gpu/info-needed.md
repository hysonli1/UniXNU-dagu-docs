# GPU 需要收集/确认的信息（2026-12-01）

状态：`✅ 已确认` / `⚠️ 部分确认` / `❌ 未收集`。每条都写“用途、来源、验证方式”，不写推测。

## 一、硬件信息

| # | 信息 | 用途 | 来源/采集方法 | 状态 |
|---|---|---|---|---|
| H1 | 8 个寄存器窗口：GCC/GPUCC/SMMU/GPU/GMU/RSCC/PDC 的基址与大小 | 所有寄存器访问的根 | DTS `fdt.dts`；真机 M1 映射 | ✅ |
| H2 | SMMU 额外窗口：TCU `0x3dc2000`、TBU0 `0x3dc5000`、TBU1 `0x3dc9000` | SMMU halt/TBU/ACTLR | DTS；旧日志读过 TBU status | ⚠️ 地址确认，未接入新框架 |
| H3 | SMMU ID 寄存器（ID0/ID1/ID2/ID3/ID7） | 判断 SMR/CB 数量、页大小、版本 | 我方真机读回；Android dmesg | ✅ ID0/1/2 已读；ID7 未记录 |
| H4 | SMMU 全局寄存器布局：sCR0、sACR、SMR(m)、S2CR(m)、GFSR/GFSYNR | M3 编程 | vendor `arm-smmu-regs.h` + `arm-smmu.c` | ✅ 布局与 Linux 一致 |
| H5 | SMMU context bank 布局：CB base `0x8000`、CBn stride `0x1000`、SCTLR/TTBR0/TTBCR/MAIR/FSR 偏移 | M3 编程 | vendor `arm-smmu.c`：`cb_base=base+size/2`、`ARM_SMMU_CB()` | ✅ |
| H6 | SMMU 流表：SID 0/2/4/5（mask 0x401/0x400），`qcom,actlr` 含 SID7 | M3 的 SMR/S2CR 与 ACTLR | DTS `qcom,actlr` + 子节点 `iommus` | ✅ |
| H7 | SMMU ACTLR 值 0x32b 的位定义、写到哪个 TBU/流 | M3/M4 行为 | vendor `qsmmuv500_init_cb`/`qsmmuv500_tbu_*` 源码 | ⚠️ 值已知，位定义未整理 |
| H8 | SMMU halt/secure 状态：TCU/TBU halt 位、secure CB 分配 | 解释“写 SMR 无效” | vendor halt 序列 + 真机读 TCU/TBU 寄存器 | ❌ 未采集 |
| H9 | 电源域：GPU CX/GX GDSC、MX、SMMU 的供电域与寄存器 | M2/M4 上电顺序 | DTS gdsc 节点 + kit `A650GmuPower.c` | ⚠️ CX/GX 已用；SMMU 域未单独确认 |
| H10 | 电压：`vddcx`/`vdd` 的 RPMh 电压等级、投票方式 | M2 稳定性 | DTS regulator 节点；RPMh 命令 | ⚠️ 节点确认，投票值未采集 |
| H11 | 时钟：GPUCC/GCC 分支、GPLL0 频率/分频、当前频率 | M2/M4 | DTS clocks + kit `A650GmuPower.c` + 读回 | ⚠️ 分支/投票已知，父频率未单独采集 |
| H12 | GMU：寄存器块、HFI 队列、固件区域（icache/dummy/log/hfi）、CM3 启动 | M4 | kit `A650Gmu.c` + vendor kgsl `a6xx_gmu.c` | ✅ 结构与流程已整理 |
| H13 | GMU 中断：HFI IRQ 0x130、GMU IRQ 0x131、GPU IRQ 0x12c、SMMU IRQ 0x2a0-0x2ad | M4/M5 中断接入 | DTS `interrupts` | ✅ 编号已知；XNU 侧未接 |
| H14 | CP/SQE：`a650_sqe.fw` 格式、加载地址、CP init 寄存器序列 | M5 | vendor kgsl `a6xx_gpu.c`/`adreno_drawctxt.c` | ❌ 未系统整理 |
| H15 | ZAP：`a650_zap.elf`（Hexagon）认证/加载路径、PIL 流程 | M5 | vendor kgsl + `subsys-pil-tz` dmesg | ❌ 只知走 PIL，细节未整理 |
| H16 | 固件文件与 hash：`a650_gmu.bin`/`a650_sqe.fw`/`a650_zap.*` 等 7 个 | M4/M5 | 设备 `/vendor/firmware_mnt`；`package/A650/firmware` | ✅ 逐字节一致 |
| H17 | GPU 特性：chipid 0x6050002、UBWC mode 4、speed bin/isense/thermal | AGX/频率表 | DTS + nvmem + kgsl | ⚠️ DTS 值已知；fuse 实际值未读 |
| H18 | DDR/IOVA 布局：GMU 四区域、GPU VA 约定、SMMU stage-2 页表格式 | M3/M4/M6 | vendor kgsl + ArmSmmu4K kit | ⚠️ GMU 区域已知；AGX VA 未收集 |

## 二、软件信息（XNU / 生态）

| # | 信息 | 用途 | 来源/采集方法 | 状态 |
|---|---|---|---|---|
| S1 | XNU MMIO API：`IODeviceMemory::withRange` + `IOMemoryMap` 的 cache 选项 | 映射设备寄存器 | XNU IOKit 头文件 + 已用代码 | ✅ |
| S2 | 物理寄存器访问宽度/对齐规则（32 位 volatile） | 避免字节访问 | A650Io 实现 + 规则 | ✅ |
| S3 | 启动参数 API：`PE_parse_boot_argn` | 入口开关 | XNU pexpert | ✅ |
| S4 | 中断：`IOInterruptEventSource`/`IOFilterInterruptEventSource`、GIC SPI 配置、provider 匹配 | M4/M5 中断 | XNU IOKit + 板级 DTS | ❌ 未做 |
| S5 | 定时器/轮询：`IOTimerEventSource`、`IODelay` | HFI 超时/延时 | XNU IOKit | ⚠️ 只用 `IODelay` |
| S6 | Workloop/线程：`IOWorkLoop`、`IOCommandGate` | GMU/HFI 异步处理 | XNU IOKit | ❌ 未做 |
| S7 | IOService 匹配：`IOService::probe/start/stop`、`IOPlatformDevice`、IORegistry 属性 | M6 GPU 服务发布 | XNU IOKit + 现有班板驱动 | ❌ 未做 |
| S8 | 固件读取：从 UFS 分区/NativeUfs 读取 `a650_*` 文件 | M4/M5 | XNU NativeUfs + boot arg | ⚠️ 固件已嵌入测试用，产品路径未定 |
| S9 | TZ/hyp 接口：QCOM SCM 调用约定、SMMU secure/halt 控制、PIL 认证 | M3/M5 | vendor `scm_*`/`subsys-pil` + TZ/hyp 逆向 | ❌ 未整理 |
| S10 | AGX/IOGPU kext ABI：服务名/匹配属性、userclient、共享内存、fence、命令队列 | M6 Metal | iPadOS kernelcache 逆向 | ❌ 未开始 |
| S11 | Metal 用户态期望：AGX device 属性、命令流、内存类型 | M6 | AGX kext + Metal 日志 | ❌ 未开始 |
| S12 | 现有 kit API：`A650GpuBringup`/`A650GmuClocksEnable`/`A650GmuColdStart`/`A650GmuLoadAndStartHfi`/`ArmSmmu4K*` | 复用已验证实现 | `package/A650`、`kits/ArmSmmu4K` | ✅ 接口已知 |
| S13 | 旧 framework 代码（DaguA650Platform/Adreno650） | **不作为参考**（用户明确） | 仅保留文件 | ⛔ 禁用 |

## 三、优先级（按架构流程）

1. **架构流程先跑通**：不依赖新硬件信息（S1/S2/S3/S12 已够）；
2. M3 前必须补：H2、H6、H7、H8（TCU/TBU + halt/secure 状态）；
3. M4 前补：H9/H10/H11（电源/时钟完整值）、S4/S5/S6（中断/timer/workloop）；
4. M5 前补：H14/H15/S9（CP/SQE/ZAP）；
5. M6 前补：S10/S11（AGX/IOGPU）。
