# GPU 信息收集方案（2026-12-01）

目标：把 `info-needed.md` 里 ⚠️/❌ 的项变成 ✅，每条都有“双来源 + 验证方式”，
在 M3 功能代码之前完成。旧 framework 代码不作为来源。

## 0. “准确无误”的判定标准（硬性）

一条信息只有同时满足以下 3 条才记为 ✅：

1. **来源 A（静态）**：设备 DTS / vendor `vmlinux.elf` 反汇编 / 开源 kernel 源码（codegraph）/ 固件头，至少一个；
2. **来源 B（独立）**：与 A 不同类的证据（DTS vs 二进制、源码 vs 运行时读回、Android dmesg vs XNU 读回）；
3. **验证**：
   - 只读项：同一寄存器连续读 2 次（中间 barrier）值一致，且位域解释与来源 A 一致；
   - 可写项：只在确认安全后写测试，读回值等于写入值（或按规范为 W1C/RAZ）；
   - 任何一项做不到 → 状态保持 ⚠️/❌，不写成事实。

记录格式：`事实 | 来源A | 来源B | 验证日志/文件:行 | 状态`。写进 `known-facts.md`。

## 1. 收集渠道

| 渠道 | 用途 | 工具 |
|---|---|---|
| 设备 DTS（`fdt.dts`） | 地址/中断/时钟/regulator/流表/actlr | 文本检索 |
| vendor `vmlinux.elf`（kallsyms） | 驱动实际寄存器序列/位域/SCM 调用 | rizin/REA |
| 开源 kernel（codegraph CLI） | 完整源码语义、注释、版本对照 | `codegraph query/node` |
| Android 正常启动 dmesg | SMMU 状态、PIL、驱动行为基线 | `adb shell su -c dmesg` |
| XNU 只读探针（arch 镜像） | 真机寄存器实际值、窗口可访问性 | `dagu-gpu-arch=1` + LOG |
| 固件文件/hash | GMU/SQE/ZAP 身份 | sha256 对比 |
| 日志插件 | 真机日志统计/对比 | `lhs_log` |

## 2. 分组收集方案

### A. SMMU（M3 前置：H2/H6/H7/H8）

**A1 窗口与地址（H2）**
- 收集：DTS `kgsl-smmu@3da0000` reg（base+tcu-base）、TBU 子节点 reg；
- 验证：arch 探针新增只读映射：TCU `0x3dc2000`、TBU0 `0x3dc5000`、TBU1 `0x3dc9000`；
  读 `TCU_HW_VERSION`/TBU status，连续两次一致。
- 产出：`smmu-state.md` 窗口表 + 首次读回值。

**A2 流表（H6）**
- 收集：DTS 子节点 `iommus`、`qcom,actlr`；
- 验证：vendor `arm-smmu.c arm_smmu_of_xlate` 反汇编，确认 `(sid, mask)` 编码；
  与 DTS 的 5 个流逐项对齐。
- 产出：SID/mask/ACTLR 表。

**A3 ACTLR 位域（H7）**
- 收集：反汇编 `qsmmuv500_init_cb` / `qsmmuv500_read_actlr_tbl` / TBU 写 ACTLR 的代码；
- 验证：静态得到 0x32b 的位含义 + 写入目标（TBU 哪个偏移）；后续 M3 用读回校验。

**A4 halt/secure 状态（H8）**
- 收集：反汇编 `qsmmuv500_tbu_probe`、halt 序列、`arm_smmu_device_reset`（skip-init 分支）；
- 验证：arch 探针只读 TCU/TBU halt/status 寄存器；
  结果与反汇编的位定义一致；
- 结论只允许两种：`NS 可访问且可写` / `NS 不可访问（有寄存器证据）`，不做猜测。

### B. 电源/时钟（M2/M4）

- 收集：DTS gdsc/regulator/clocks；kit `A650GmuPower.c` 的寄存器序列；
- 验证：arch 探针加“上电前/后”读回（GDSC、CBCR、PLL vote），每个值读两次；
- 产出：`power-clock-state.md`（寄存器、期望值、实测值、来源）。

### C. GMU/HFI/中断（M4）

- 收集：DTS gmu reg/中断、cmd-db 实测值、kgsl `a6xx_gmu.c`/`a6xx_hfi.c`；
- 验证：静态序列 + 后续 M4 的 GMU ID/AO 读回；
- 中断：DTS `interrupts` + XNU GIC 映射表，逐项核对 SPI 号。

### D. CP/SQE/ZAP（M5）

- 收集：kgsl `a6xx_gpu.c`/`adreno_drawctxt.c` 的 CP init/SQE 加载；PIL/TZ 认证路径；
- 验证：静态代码路径 + Android dmesg 的 `subsys-pil-tz a650_zap` 记录 + 固件 hash；
- 产出：`cp-sqe-zap.md`（加载地址、格式、认证步骤、失败点）。

### E. AGX/IOGPU（M6，独立线）

- 收集：iPadOS kernelcache 里的 AGX/IOGPU kext（服务名、匹配属性、userclient 表、fence/共享内存）；
- 验证：REA/rizin 反汇编 + IORegistry 实例 + Metal 日志；
- 产出：`agx-abi.md`。

## 3. 执行顺序与交付物

| 步骤 | 内容 | 交付物 |
|---|---|---|
| 1 | arch 探针扩展：TCU/TBU + SMMU ID/SCR0/GFSR 只读、双读校验 | `smmu-state.md` |
| 2 | 反汇编 vendor SMMU：halt/ACTLR/CB 序列/位域 | `smmu-programming.md` |
| 3 | 交叉核对表：DTS / 反汇编 / 运行时三方一致 | `known-facts.md` 更新 |
| 4 | 并行：M2 电源/时钟读回基线 | `power-clock-state.md` |
| 5 | M4 前：GMU/HFI/中断表 | `gmu-hfi.md` |
| 6 | M5/M6：CP/SQE/ZAP、AGX（独立推进） | `cp-sqe-zap.md` / `agx-abi.md` |

## 4. 工具与命令

- 日志：`lhs_log op=query`（按 GPU/SMMU 过滤，dedup）；
- 反汇编：`rizin -q -c 's <addr>; af; pdf' vmlinux.elf`；
- 源码：`codegraph node -p <kernel> -f <file> <symbol>`；
- 真机：`fastboot boot gen/img/boot-archdry*.img`（只读）+ `dagu-gpu-diag=1`。

## 5. 约束

- 不启用/不参考旧 `DaguA650Platform`、`package/Adreno650`；
- 不在信息未确认前写 M3 功能代码；
- 不写“可能/应该”：无法验证的项保持 ❌，并记录“缺什么证据”。
