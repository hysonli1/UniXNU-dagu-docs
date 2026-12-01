# GPU 信息收集清单（GMU cold start / AGX 前置）

更新：2026-12-01
原则：能从未启动的硬件/分区/设备树读到的，先收集；不要等到写代码时再猜。

| # | 信息 | 用途 | 获取方式（TWRP/宿主） | 状态 |
|---|---|---|---|---|
| 1 | 设备原生固件 sha256 | 确认参考固件与设备一致 | 已从设备导出 7 个固件 | ✅ 已完成，与 `package/A650/firmware` 逐字节一致 |
| 2 | 设备 DTB GPU 节点 | 窗口/SID/时钟/电源域/中断 | `gen/bootlog/.../fdt.dts` | ✅ 已完成（8 窗口、SID 0/2/4/5、irq 0x12c/0x130/0x131、vddcx/vdd、7+off OPP） |
| 3 | AOP command DB（0x80860000，0x20000）内容 | `gfx/mx/cx` OPP 表 + SH0/MC0/ACV/CN0 BCM 地址，`A650GmuColdStart` 必需 | TWRP 读保留内存（`/dev/mem` 或 AOP 分区）后按 `A650GpuCommandDbParse` 验证 | 待做 |
| 4 | GPU SMMU SID/SMR 基线 | M3 | GR0 读回（驱动前）：默认 fault + SID3→CB5 | ⚠️ 部分：GR1/CB 需上电后补 |
| 5 | GPUCC/GCC 时钟/GDSC 状态 | M2 | kit `A650GmuPower.c` + 旧 M3/M5/D1 日志；缺 vendor 基线 | ⚠️ 部分：M2 读回补 |
| 6 | GPU_ID / RBBM / 芯片 speed bin / features | 判断 A650 变体、CP 特性、Metal 能力 | GPU 上电后读寄存器（新框架 M1/M2 只读） | 待做 |
| 7 | CP/SQE/ZAP 加载与认证 | M5 | 固件已全量导出；ZAP 是 Hexagon ELF（未反） | ⚠️ 部分：加载/认证路径未确认 |
| 8 | Apple AGX/IOGPU 驱动期望的服务名与属性 | M6 Metal 能创建 device | 逆向 `IOAccelerator`/`AGXAccelerator` kext 的匹配属性与 userclient 表 | 待做 |
| 9 | Linux msm a650 参考 | 寄存器/时序对照 | codegraph 索引 kernel 源码 | ✅ 可用（kgsl a6xx_gmu/hfi/rpmh 已引用） |
| 10 | Android 原厂开机 GPU 日志 | 对照 vendor 初始化顺序/投票值 | Android dmesg/logcat | ❌ 未采集 |

## 优先顺序

1. **#2 DTB** + **#3 cmd-db**：直接决定 P2/P3 能否跑通；
2. **#1 固件 hash**：#6 芯片信息：决定用哪套固件与特性；
3. **#8 AGX 期望**：M6 的设计输入，可以晚做，但越早越能避免 publish 出“对不上”的服务。


## 结论（2026-12-01）：按里程碑看信息是否充分

| 阶段 | 信息状态 | 说明 |
|---|---|---|
| M1 映射 | ✅ 充分 | DTB 8 窗口 + 真机映射通过 |
| M2 电源/时钟 | ✅ 基本充分 | kit + DTS 时钟/regulator + 旧 M3/M5/D1 日志；缺 vendor 开机基线，可在 M2 读回时补 |
| M3 SMMU | ⚠️ 够用但有关键未知 | SID/DTB/arm-smmu 源码齐全；TZ secure 流（SID3→CB5）只能上电后读回确认 |
| M4 GMU 冷启动 | ✅ 基本充分 | 设备固件同 hash、cmd-db 实测、HFI/RPMh 反编译 + kgsl 源码 + kit 实现；缺 GIC 中断接入与固件失败诊断反汇编 |
| M5 CP/SQE/ZAP | ❌ 不够 | SQE 加载地址/格式、CP init 序列、ZAP 认证路径未系统收集 |
| M6 AGX/Metal | ❌ 远远不够 | IOService 匹配名、userclient ABI、fence/共享内存、GPU VA 约定都未开始 |

### 最值得补的 4 件（按性价比）

1. Android 正常启动基线：`dmesg | grep -i kgsl`、`clk_summary`、`regulator_summary`，校准 M2/M4；
2. M2 运行时读回：上电前后 GDSC/GPUCC/GCC 关键寄存器；
3. kgsl CP/SQE 源码抽取（codegraph，成本低）：`a6xx_gpu.c`/`adreno_drawctxt.c` 的 CP init、SQE 加载、ring 寄存器；
4. AGX kext 逆向启动（成本高但必须早开始）：先从 iPadOS kernelcache 抽 `AGXAccelerator`/`IOGPU`，拿匹配属性与 userclient 表。
