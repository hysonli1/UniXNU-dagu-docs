# GPU 静态信息收集方案（2026-12-01，修订版）

约束（用户明确）：
- **只做静态收集/反编译/源码对照**；
- **不上机、不用探针做实验**；
- 旧 `DaguA650Platform`/`Adreno650` 代码不作为参考；
- 无法静态确认的项保持 ❌，不写猜测。

## 0. 静态“准确”的判定标准

每条信息必须满足：

1. **来源 A**：设备 DTS / vendor `vmlinux.elf` 反汇编 / 开源 kernel 源码 / 固件头，至少一个；
2. **来源 B（独立）**：与 A 不同类，例如 DTS ↔ 反汇编、开源源码 ↔ vendor 二进制、固件头 ↔ 固件 ELF 元数据；
3. **一致性**：地址、偏移、位域、访问宽度、条件分支逐项对照，能写出 `文件:行` 或 `符号+地址`；
4. **记录**：`事实 | 来源A | 来源B | 证据位置 | 状态`，写入 `known-facts.md`。

运行时读回验证不列入本阶段；等静态事实全部确认、进入实现阶段后再做。

## 1. 静态来源

| 来源 | 位置 | 用途 |
|---|---|---|
| 设备 DTS | `.cache/device-dump-20261201/fdt.dts` | 地址/中断/时钟/regulator/流表/actlr |
| vendor 内核 | `vmlinux.elf`（kallsyms 完整） | 驱动真实寄存器序列/位域/SCM 调用 |
| 开源 kernel | `refs/dagu/Xiaomi_Kernel_OpenSource`（codegraph CLI） | 源码语义/版本对照 |
| Android dmesg 快照 | 已采集的 `gen/bootlog/.../msgbuf.txt` | 驱动行为/固件加载顺序（静态日志） |
| 固件 | `package/A650/firmware/*`、ZAP ELF、SQE 二进制 | 加载地址/格式/入口/段表 |
| 引导镜像 | `tz_a.img`/`xbl_a.img`/`hyp_a.img`/`devcfg_a.img` | SMMU/hyp 配置与地址 |

## 2. 分组收集（全部静态）

### A. SMMU（M3 前置）

| 项 | 静态收集方法 | 交叉验证 |
|---|---|---|
| A1 SMMU/TCU/TBU 窗口与偏移 | DTS `kgsl-smmu@3da0000`；反汇编 `qsmmuv500_arch_init`、`qsmmuv500_tbu_probe` | DTS ↔ 反汇编 ↔ 开源 `arm-smmu.c` |
| A2 ID/SCR0/SMR/S2CR/CB 寄存器布局 | 开源 `arm-smmu-regs.h` + vendor 反汇编 `arm_smmu_device_reset`/`arm_smmu_context_bank_reset` | 两套源码 + 二进制写序列 |
| A3 流表 SID/mask/ACTLR | DTS `iommus`/`qcom,actlr`；反汇编 `arm_smmu_of_xlate`、`qsmmuv500_read_actlr_tbl`、`qsmmuv500_init_cb` | DTS ↔ 反汇编 |
| A4 halt/secure 条件 | 反汇编 `qsmmuv500_arch_init`、`qsmmuv500_tbu_halt`、`arm_smmu_device_reset` 的 skip-init 分支 | 二进制 ↔ 开源源码 |
| A5 `qcom,skip-init` 的含义与限制 | DTS 属性 + 反汇编调用路径 | 二进制 ↔ 源码 |
| A6 ACTLR 0x32b 位域 | 反汇编 `qsmmuv500_init_cb`/TBU ACTLR 写 | 二进制 ↔ 头文件宏 |
| A7 SMMU 中断 0x2a0–0x2ad 用途 | DTS interrupts + 反汇编 IRQ 注册 | DTS ↔ 反汇编 |

### B. 电源/时钟

| 项 | 方法 | 交叉验证 |
|---|---|---|
| B1 CX/GX GDSC 寄存器与位 | kit `A650GmuPower.c` + vendor `gpucc-sm8250` 反汇编 | 源码 ↔ 二进制 |
| B2 GPUCC/GCC 分支寄存器与位 | kit + 开源 gcc 驱动 + DTS clocks | 三方 |
| B3 GPLL0 频率/分频/投票 | kit + 开源 `clk` 驱动 | 源码 ↔ 二进制 |
| B4 vddcx/vdd 的 RPMh 命令与等级 | DTS regulator + RPMh 驱动 + cmd-db | 源码 ↔ DTS |

### C. GMU/HFI/中断

| 项 | 方法 | 交叉验证 |
|---|---|---|
| C1 GMU 窗口/寄存器偏移 | kit `A650Gmu.c` + vendor `a6xx_gmu.c` 反汇编 | 源码 ↔ 二进制 |
| C2 HFI 队列/消息 ID/结构 | 开源 `a6xx_hfi.c` + 固件头 `AdrenoHfi*` | 源码 ↔ 头文件 |
| C3 固件区域/加载地址 | kit `A650GmuRegions.c` + kgsl 源码 | 源码 ↔ 区域表 |
| C4 中断 SPI（0x12c/0x130/0x131） | DTS + GIC 映射源码 | DTS ↔ 源码 |

### D. CP/SQE/ZAP

| 项 | 方法 | 交叉验证 |
|---|---|---|
| D1 SQE 格式/加载地址 | vendor `a6xx_gpu.c`/`adreno_drawctxt.c` 反汇编 + `a650_sqe.fw` 头部 | 源码 ↔ 固件 |
| D2 CP init 序列 | vendor kgsl 反汇编 | 源码 ↔ 二进制 |
| D3 ZAP ELF 段/入口/认证 | `a650_zap.elf` ELF 头/段表 + PIL/TZ dmesg | ELF ↔ 日志 |

### E. AGX/IOGPU（静态逆向）

| 项 | 方法 | 交叉验证 |
|---|---|---|
| E1 服务名/匹配属性 | iPadOS kernelcache 里的 AGX/IOGPU kext 二进制 | 二进制 ↔ IORegistry 导出 |
| E2 userclient ABI | 反汇编 userclient 方法表 | 二进制 ↔ 头文件/字符串 |
| E3 fence/共享内存/命令队列 | 反汇编 + 符号 | 二进制 ↔ Metal 日志 |

## 3. 执行顺序

1. **A（SMMU）**：先反汇编 vendor SMMU 的 probe/reset/halt/ACTLR/CB 路径，产出 `smmu-programming.md`；
2. **B（电源/时钟）**：与 A 并行，产出 `power-clock.md`；
3. **C（GMU/HFI）**：产出 `gmu-hfi.md`；
4. **D（CP/SQE/ZAP）**：产出 `cp-sqe-zap.md`；
5. **E（AGX）**：独立线，需要 iPadOS kernelcache，产出 `agx-abi.md`。

每完成一项更新 `known-facts.md`：双来源 + 证据位置 + 状态。

## 4. 工具

- 反汇编：`rizin -q -c 's <addr>; af; pdf' vmlinux.elf`；
- 源码：`codegraph node -p <kernel> -f <file> <symbol>`；
- 固件 ELF：`llvm-readelf`；
- 日志：`lhs_log op=query`（已采集日志的静态分析）。

## 5. 停止条件

- 静态来源不足两条：保持 ❌，不写事实；
- 旧代码不作为任何来源；
- 静态事实未齐：不进入功能实现。
