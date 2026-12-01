# GPU 信息矩阵（2026-12-01，红队修订版）

状态口径（严格）：
- ✅ 两个**独立静态**来源 + 一致；
- ⚠️ 单静态来源 / 细节未展开 / 需要第二来源；
- ❌ 缺文件或本地无静态来源；
- 运行时读回（M1/M2 真机日志、早期探针）**单列为“运行时观察”，不计入静态 ✅**。

## 一、运行时观察（非静态事实，仅作后续验证基线）

| 项 | 观察值 | 来源 |
|---|---|---|
| 8 窗口不可映射性 | M1 真机 8 窗口映射成功 | `gen/bootlog/...-1525` |
| SMMU 预驱动状态 | `SCR0=0x260406`、`ID0=0x4c017e06` 等 | 早期探针日志（读数不稳定，已标不可信） |
| M2 电源/时钟 | `gdscr=0xf8222000`、`clk step=5` | `...-1550` |
| M2 SMMU 写测试 | `SMR[5]` 读回 0 | `...-1715/1730/1815` |

## 二、硬件信息（红队修订）

| ID | 信息 | 状态 | 依据/缺口 |
|---|---|---|---|
| H1 | 8 个寄存器窗口基址/大小 | ⚠️ | DTS 声明 + 运行时映射；DTS 窗口与 TCU/TBU/GCC 实际引用不完全一致 |
| H2 | SMMU TCU `0x3dc2000`、TBU0 `0x3dc5000`、TBU1 `0x3dc9000` | ⚠️ | 地址仅 DTS 一个静态来源；反汇编只证明存在 `tcu-base`/`status-reg` 资源 |
| H3 | SMMU ID0/ID1/ID2（6 SMR、5 CB） | ⚠️ | 数值来自运行时读回；位域解码与“6 SMR/5 CB”未用静态来源确认 |
| H4 | SMMU 全局寄存器布局（sCR0/sACR/SMR/S2CR/GFSR） | ⚠️ | 仅 sACR 有反汇编证据；其余偏移未逐项落 `文件:行` |
| H5 | CB 布局（GR1 `+0x1000`、CB `+0x8000+n*0x1000`） | ⚠️ | 开源源码 + 二进制调用链；逐偏移二进制标注未完成 |
| H6 | 流表 SID 0/2/4/5、mask、ACTLR 0x32b | ✅ | DTS + 开源源码：SMR mask 15 位（0x7FFF），0x401 合法；SID7 仍无设备引用（仅 actlr 表项） |
| H7 | ACTLR `0x32b` 位域 | ❌ | 本地无 TRM/厂商头 |
| H8 | SMMU halt/secure 条件 | ⚠️ | sACR/TBU halt 已确认；“secure/NS 可见性”未确定 |
| H9 | GPU CX/GX GDSC、CX hw_ctrl、GX domain/sw_reset 地址 | ✅ | kit 常量 + DTS gdsc 地址逐一相等 |
| H10 | RPMh `cx.lvl`/`gfx.lvl` 等级 | ⚠️ | DTS 节点确认；投票等级未静态展开 |
| H11 | GPUCC/GCC 分支、GPLL0 bit15、gmu_clk_src 频点 | ✅ | DTS + 开源时钟驱动 + kit 三方一致 |
| H12 | GMU 窗口/寄存器/启动序列 | ⚠️ | 上游源码 + kit；kit 窗口与 `gmu->mmio` 偏移换算未做 |
| H13 | GMU/HFI/GPU/SMMU 中断号 | ⚠️ | 仅 DTS 一列；反汇编只证明 IRQ 注册循环 |
| H14 | SQE 固件格式/版本/加载大小 | ✅ | 文件头 + vendor `adreno_a6xx.c` 公式可复算 |
| H15 | ZAP ELF/段/入口/PIL 加载 | ⚠️ | ELF 元数据单来源；dmesg 为运行时 |
| H16 | 固件 7 个文件/hash | ⚠️ | 有“逐字节一致”结论，但矩阵未记录 hash 值 |
| H17 | chipid/UBWC/speed bin/fuse | ⚠️ | DTS 值；fuse 实际值未静态取 |
| H18 | IOVA/DRAM 布局、AGX VA 约定 | ⚠️ | GMU 区域已知；AGX VA 未完成 |

## 三、软件信息（红队修订）

| ID | 信息 | 状态 | 依据/缺口 |
|---|---|---|---|
| S1 | XNU MMIO `IODeviceMemory` + uncached | ✅ | XNU 头 + 现有代码 |
| S2 | 32 位 volatile 访问规则 | ✅ | 规范 + 现有代码 |
| S3 | `PE_parse_boot_argn` | ✅ | XNU API + 现有入口 |
| S4 | XNU 中断（IOInterruptEventSource/GIC） | ❌ | 未实现 |
| S5 | XNU 定时器（IOTimerEventSource/IODelay） | ⚠️ | 仅 `IODelay` |
| S6 | workloop/command gate | ❌ | 未实现 |
| S7 | IOService 匹配/probe/start/stop | ❌ | 未实现 |
| S8 | 固件读取路径 | ⚠️ | 测试内嵌；产品路径未定 |
| S9 | TZ/hyp SCM 接口 | ❌ | 未整理 |
| S10 | AGX/IOGPU kext ABI | ⚠️ | 单一 iPad7 kernelcache strings；selector/结构未取 |
| S11 | AGX personality（family 相关） | ⚠️ | 仅 A10/G9G；用户态设备待确认 |
| S12 | kit API | ✅ | kit 源码 |
| S13 | 旧 framework 代码 | ⛔ | 禁用（日志/行为也不作为静态事实） |

## 四、里程碑阻断（红队结论）

| 里程碑 | 阻断项 | 非阻断 |
|---|---|---|
| M3 | SMR/S2CR/GFSR 偏移与写序列；SMMU 可写性未解释；stage-2 页表/`use-3-lvl-tables`；SMR/CB 数量静态确认 | ACTLR 位域、CB reset 逐偏移、context IRQ |
| M4 | S4 中断、S6 workloop、S5 定时；kit 偏移换算；HFI 版本/结构；H10 RPMh | PDC TCS 全表、GMU OOB |
| M5 | S9 SCM/TZ/PIL；unsecure PM4；CP 寄存器缩放；CP_INIT ordinal | ZAP Hexagon 反汇编 |
| M6 | S7 probe/start；userclient selector；IOGPU 结构；AGX VA；A650/MetalPluginName | fence/共享内存行为 |

## 五、已记录的文档矛盾（待修）

1. GMU core `0x3d6a000+0x30000` 与 GPUCC `0x3d90000+0x9000` 声明重叠，实际分块未确认；
2. TCU `reg` 长度 `0x20` 与 TBU status `0x3dc2200/208` 超出声明范围；
3. ZAP `elf=13964` 与 `mdt+b00+b01+b02=15396` 不一致；dmesg 加载跨度与段和不等；
4. `CP_INIT_MASK=0x16F`（7 位）与“11 个 ordinal”对应关系未确认；
5. `ID0=0x4c017e06` 的 NUMSMRG 解码与“6 SMR”未静态确认；
6. `agx-abi.md` §6 仍写“需 A12X/A12Z”，与 BuildManifest（iPad7/A10）不一致，待清理。
