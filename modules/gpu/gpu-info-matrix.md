# GPU 信息矩阵（2026-12-01）

状态口径：
- ✅ 双静态来源 + 一致性检查通过；
- ⚠️ 部分确认（来源不足/细节未展开）；
- ❌ 缺文件或本地无静态来源。
运行时验证不列入本矩阵（按用户要求只做静态收集）。

## 一、硬件信息

| ID | 信息 | 状态 | 来源 | 用途/备注 |
|---|---|---|---|---|
| H1 | 8 个寄存器窗口基址/大小 | ✅ | DTS + 真机 M1 映射记录 | 所有 MMIO 的根 |
| H2 | SMMU TCU `0x3dc2000`、TBU0 `0x3dc5000`、TBU1 `0x3dc9000` | ✅ | DTS + 反汇编 `qsmmuv500_tbu_probe` | M3 需要新窗口 |
| H3 | SMMU ID0/ID1/ID2（6 SMR、5 CB、4K 页） | ✅ | 真机读回 + dmesg | 决定 SMR/CB 数量 |
| H4 | SMMU 全局寄存器布局（sCR0/sACR/SMR/S2CR/GFSR） | ✅ | 开源 `arm-smmu-regs.h` + 反汇编 | M3 |
| H5 | CB 布局（GR1 `+0x1000`、CB `+0x8000+n*0x1000`、SCTLR/TTBR/TCR/MAIR/FSR） | ✅ | 开源 `arm-smmu.c` + 反汇编 reset 调用链 | M3 |
| H6 | 流表 SID 0/2/4/5（mask 0x401/0x400），SID7/ACTLR 0x32b | ✅ | DTS `iommus`/`qcom,actlr` + 反汇编 | M3 |
| H7 | ACTLR `0x32b` 位域 | ❌ | 无本地静态来源 | 缺 SMMU-500 TRM/厂商头 |
| H8 | SMMU halt/secure 条件（skip-init、sACR、TBU halt） | ✅ | 反汇编 + 开源源码 | M3 |
| H9 | GPU CX/GX GDSC、CX hw_ctrl、GX domain/sw_reset 地址 | ✅ | DTS gdsc 节点 + kit | M2/M4 |
| H10 | 父电源 RPMh `cx.lvl`/`gfx.lvl` 等级 | ⚠️ | DTS regulator 节点 | 投票值未静态展开 |
| H11 | GPUCC/GCC 分支偏移、GPLL0 投票 bit15、gmu_clk_src 频点 | ✅ | 开源 `gpucc-kona.c`/`gcc-kona.c` + kit + DTS | M2 |
| H12 | GMU 窗口/寄存器/启动序列 | ✅ | 开源 `a6xx_gmu.*` + kit | M4 |
| H13 | GMU/GMU HFI/GPU/SMMU 中断号 | ✅ | DTS | M4/M5 |
| H14 | SQE 固件格式/版本/加载大小 | ✅ | `a650_sqe.fw` + vendor `adreno_a6xx.c` | M5 |
| H15 | ZAP ELF/段/入口/PIL 加载 | ✅ | `a650_zap.elf` + dmesg | M5 |
| H16 | 固件 7 个文件/hash | ✅ | 设备导出 + `package/A650/firmware` | M4/M5 |
| H17 | chipid/UBWC/speed bin/fuse | ⚠️ | DTS | fuse 实际值未静态取 |
| H18 | IOVA/DRAM 布局、AGX VA 约定 | ⚠️ | kit/GMU 区域 + AGX 文档 | AGX 约定未完成 |

## 二、软件信息

| ID | 信息 | 状态 | 来源 | 用途/备注 |
|---|---|---|---|---|
| S1 | XNU MMIO：`IODeviceMemory` + `IOMemoryMap` uncached | ✅ | XNU 头 + 现有代码 | 内核适配 |
| S2 | 32 位 volatile 寄存器访问规则 | ✅ | 规范 + 现有代码 | 内核适配 |
| S3 | `PE_parse_boot_argn` 启动参数 | ✅ | XNU pexpert + 现有入口 | 入口开关 |
| S4 | XNU 中断：`IOInterruptEventSource`、GIC SPI | ❌ | 未实现 | M4/M5 |
| S5 | XNU 定时器：`IOTimerEventSource`/`IODelay` | ⚠️ | 仅用 `IODelay` | HFI 超时 |
| S6 | workloop/command gate | ❌ | 未实现 | GMU/HFI 异步 |
| S7 | IOService 匹配/probe/start/stop | ❌ | 未实现 | M6 |
| S8 | 固件读取路径（UFS/内嵌） | ⚠️ | 测试用内嵌，产品路径未定 | M4/M5 |
| S9 | TZ/hyp SCM 接口 | ❌ | 未整理 | SMMU secure/CP |
| S10 | AGX/IOGPU kext ABI（类/方法/命令） | ✅ | iPad7 kernelcache 静态提取 | M6 |
| S11 | AGX personality（family 相关） | ⚠️ | 只有 A10/G9G | 需确认用户态设备 |
| S12 | kit API（A650Gmu*/ArmSmmu4K*） | ✅ | kit 源码 | 复用 |
| S13 | 旧 framework 代码 | ⛔ | 禁用 | 不作为参考 |

## 三、按里程碑汇总

| 里程碑 | 依赖信息 | 状态 |
|---|---|---|
| M1 映射 | H1、S1、S2 | ✅ 已真机通过 |
| M2 电源/时钟 | H9、H10、H11、S3 | ✅ 真机通过；H10 ⚠️ |
| M3 SMMU | H2/H3/H4/H5/H6/H8 | ✅ 静态齐；H7 ❌；仍缺 context IRQ ⚠️ |
| M4 GMU | H12/H13/H16、S4/S5/S6、H10 | GMU 静态齐；XNU 中断/workloop ❌ |
| M5 CP/SQE/ZAP | H14/H15、S9、S4 | 固件静态齐；SCM/PIL ❌ |
| M6 AGX/Metal | S7、S10/S11、H18 | IOGPU ABI 通用部分齐；userclient/结构 ⚠️ |
