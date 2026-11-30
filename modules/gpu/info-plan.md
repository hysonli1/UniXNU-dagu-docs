# GPU 信息收集与验证计划（以开源 kernel 为主要依据）

更新：2026-12-01
目标：把 GMU cold start / GX / CP / AGX 需要的每个寄存器、时序、位域，落实成
`事实 → 出处（文件:函数:行）→ 验证方式` 的可复核表格；不用“看起来合理”的值。

工具约束：codegraph 索引 1.2 GB 内核会阻塞主进程，**暂不调用**；先用 grep/find + 手工引用，
index 放到独立进程/空闲时再做。

## 0. 已收集（2026-12-01，Android / root）

| 事实 | 值/结果 | 出处/方式 |
|---|---|---|
| 设备固件与仓库固件一致性 | **7 个文件 sha256 全部一致** | `/vendor/firmware/a650_*` vs `package/A650/firmware` |
| GPU 节点 reg | `kgsl@3d00000`：`0x3d00000 0x40000`, `0x3d61000 0x800`(cx_dbgc), `0x3de0000 0x10000`(rscc), `0x3d8b000 0x2000`(isense), `0x6900000 0x80000`(qdss) | 设备 `/sys/firmware/fdt` → `dtc`，`fdt.dts:37858` |
| GMU 节点 reg | `0x3d6a000 0x30000`(gmu), `0xb290000 0x10000`(pdc_cfg), **`0xb490000 0x10000`(pdc_seq)** | `fdt.dts` gmu 节点（旧 kit 未含 pdc_seq） |
| GMU 中断 | HFI `SPI 0x130`，GMU `SPI 0x131` | gmu 节点 `interrupts` |
| GMU 电源/时钟 | `vddcx`/`vdd` 两路 regulator；clocks: `gmu_clk,cxo_clk,axi_clk,memnoc_clk,gpu_cc_ahb,apb_pclk`；AOP mbox | gmu 节点 |
| GPU 电源/时钟 | `vddcx`/`vdd`；clocks: `rbbmtimer_clk,mem_clk,mem_iface_clk,gmu_clk,gpu_cc_ahb,l3_vote` | kgsl 节点 |
| chipid | `0x6050002` | kgsl 节点 `qcom,chipid` |
| OPP 表 | `gpu-opp-table_v2`：670/587/525/490/441.6/400… MHz + microvolt | `fdt.dts` opp table |
| GPU bus 表 | DDR7/DDR8 两套 `vectors-KBps`（grp3d） | kgsl 子节点 |
| SMMU 相关 | `gmu_user` `iommus=<phandle 0x182 0x04 0x400>`；`gmu_kernel` 节点；kgsl 各 context iommus | gmu/kgsl 节点 |
| cmd-db | **已读取**（内核探针 `dagu-cmddb-dump=1`，2026-12-01）：magic `0x0c0330db`，version 3；`gfx/mx/cx` 各 32B（16×u16）；`gmxc` 缺省；`SH0=0x50004 MC0=0x50000 ACV=0x5007c CN0=0x50074` | `/sys/firmware/fdt`、IOMemoryDescriptor 物理映射 |
| 固件 | gmu 41548B、sqe 31632B、zap 13964B 等，已导出到 `.cache/device-dump-20261201/` | adb root |
| 设备 kernel | `boot_a.img` 192MB / `vendor_boot_a.img` 96MB / `dtbo_a.img` 32MB 已导出；boot header v3，kernel 54,849,552B，raw ARM64 Image | `adb dd` + Python 解析 |
| kernel 符号化 | `vmlinux-to-elf` 生成 `vmlinux.elf`（59MB，base `0xffffff8008080000`），含 165,502 条 kallsyms，其中 kgsl/adreno 相关 1,885 条 | `vmlinux-to-elf` |
| kgsl 形态 | **built-in**（`/proc/modules` 无 msm_kgsl，`/vendor/lib/modules` 只有 46 个非 GPU 模块）；符号在 vmlinux 内 | `/proc/modules`、`/proc/kallsyms` |
| cmd-db（完整） | version 3；BCM：`SH0=0x50004 MC0=0x50000 ACV=0x5007c CN0=0x50074`；`gfx.lvl` 16×u16=`0,48,64,128,144,192,224,256,320,384,416`；`mx.lvl`=`0,16,128,192,224,256,320,384,416`；`cx.lvl`=`0,16,64,128,192,256,320,384,416`；`gmxc` 缺省 | 内核探针 `dagu-cmddb-dump=1`（2026-12-01 03:31 日志） |
| cmd-db 其余键 | `xo.lvl`（32B）、`vrm.soc`（4B）、`ebi/lcx/lmx/ddr/mmcx/qphy.lvl` 也在库中 | 同一次探针；**`A650GmuBuildStartup` 只需要 gfx/mx/cx + BCM**，xo/vrm 属内核 RPMh/HFI 路径，暂不作为 P3 阻塞 |

## 1. 信息分类、作用、收集与验证

### A. 地址映射与窗口

| 信息 | 作用 | 来源（开源 kernel） | 验证 |
|---|---|---|---|
| GPU/GMU/RSCC/PDC/GPUCC/GCC 基址与长度 | `GpuIo::Map`、`GpuPlatformData` | 设备 DTS（已取得）；`arch/arm64/boot/dts/vendor/qcom/kona.dtsi` 等 | 与已取得 DTB 对比；运行时读回 |
| PDC seq（0xb490000） | RSC/PDC 启动序列 | gmu 节点 `reg-names` | 与 vendor 驱动 `kgsl` 的 `gmu_pdc_seq` 对齐 |
| SMMU 全局/上下文基址 | `GpuSmmu` | kgsl 节点、`arm-smmu` 驱动 | 读 SCR0/ID0 与旧日志一致 |

### B. 电源、时钟、复位

| 信息 | 作用 | 来源 | 验证 |
|---|---|---|---|
| CX/GX GDSC 寄存器与位域（SW_COLLAPSE/PWR_ON/retention） | 上电/下电 | `drivers/clk/qcom/gdsc.c`、`gpucc-kona.c` | 读回 `cx_gdscr`；旧 M4 日志 |
| GPUCC/GCC 时钟分支与父时钟 | 200MHz GMU 时钟、AHB、SMMU vote | `gpucc-kona.c`、`gcc-kona.c`、`clk-rcg2.c` | 读回 CBCR/RCGR；旧 M6/D1 日志 |
| regulator `vddcx`/`vdd` 与 RPMh 投票 | CX/GX 供电 | DTS + `rpmh-regulator` | AOP/RPMh 状态、电压读回（若可） |
| 复位线（GPU CX/GX reset） | 异常恢复 | DTS `resets`、`gpucc` reset | 复位后寄存器默认值 |
| 上/下电时序（gmucx→gx） | 避免挂死 | `kgsl` `a6xx_gmu.c`、`a6xx_gpu.c` | 日志顺序 + 寄存器轮询 |

### C. GMU / HFI

| 信息 | 作用 | 来源 | 验证 |
|---|---|---|---|
| GMU 寄存器偏移与位域（CM3、AO、FAL、RSC、HFI） | cold start | `adreno/a6xx_gmu.c`、`a6xx_gmu.xml.h`（开源 kernel 内） | 与 kit 注释逐项对照；固件反汇编交叉验证 |
| firmware 块布局/加载地址 | ITCM/DTCM/icache | `a6xx_gmu.c` `a6xx_gmu_fw_start` | 读回内存；`A650GmuRegions` |
| HFI 消息表（OPP/BW） | `A650GmuColdStart` | `a6xx_hfi.c`、`a6xx_hfi.h`、cmd-db | HFI ack 日志 |
| 启动时序（reset release→FW_INIT→HFI ready） | 冷启动 | `a6xx_gmu.c` | 阶段日志 + `FW_INIT_RESULT=0x100` |
| 中断（HFI/GMU SPI） | 等待/清中断 | gmu 节点 + GIC | 中断计数日志 |

### D. SMMU / 内存

| 信息 | 作用 | 来源 | 验证 |
|---|---|---|---|
| GPU SMMU stream IDs、SMR/S2CR | GMU 取指/数据 | DTS iommus、`arm-smmu.c` | `dagu-a650-dump` 基线；fault 注入 |
| context bank 属性（SCTLR/TCR/MAIR/TTBR0/CBAR） | 地址翻译 | `arm-smmu.c` | 读回 CB 寄存器 |
| icache/dummy/log/hfi 区域大小与 IOVA | 固件运行 | `a6xx_gmu.c`、`AdrenoFirmware` | 自检写读 + 固件跑通 |
| GPU VA 布局（AGX/Metal 期望） | M6 | 官方 AGX 驱动（逆向） | Metal 创建 device |

### E. CP / ring / 中断（M5）

| 信息 | 作用 | 来源 | 验证 |
|---|---|---|---|
| SQE 微码加载地址/格式 | CP init | `a6xx_gpu.c`、`a650_sqe.fw` | CP 状态寄存器 |
| CP_THREAD_CONTROL/ME_INIT 位域 | CP 启动 | `a6xx.xml.h` | CP 读回 |
| ring/fence 寄存器 | 提交 | `a6xx_gpu.c`、`adreno_drawctxt.c` | fence 测试 |

### F. AGX / Metal（M6）

| 信息 | 作用 | 来源 | 验证 |
|---|---|---|---|
| IOService 匹配名/属性、userclient 表 | Metal 找设备 | 逆向 `AGXAccelerator`/`IOGPU` kext | IORegistry + Metal 日志 |
| IOAccelerator ABI（共享内存、命令队列、fence） | 用户态提交 | 逆向 kext + Metal 用户态 | 最小 Metal 程序 |

## 1.5 下一步取证（需要 TWRP）

- `cmd-db`：TWRP 下读 `0x80860000`（0x20000），或从 UEFI 阶段 dump 保留内存；
- 设备 kernel 的 **运行时寄存器快照**：TWRP 下用 `/dev/mem` 读 GPU/GMU 寄存器（如果 TWRP 内核允许）；
- Android 正常启动的 `dmesg`（可先在 Android 侧抓一份），用于对照 vendor 的 GPU 初始化顺序。

## 1.6 仍缺的信息（截至 2026-12-01）

| # | 缺口 | 影响 | 获取方式 |
|---|---|---|---|
| 1 | TZ 对 GPU SMMU 的 HSR/S2CR bypass 实际写入值 | M3 不能假设 SMMU 初始状态 | Ghidra 反编译 TZ；运行时读回 |
| 2 | XBL/ABL 是否读写 GPU_CC / GPU_GMU_CX_BLK | 早期时钟/电源状态未知 | XBL 反编译 + 对照内存映射表 |
| 3 | hyp/devcfg 的 `hyp_gpu_prr_*` 配置 | GPU PRR 访问权限/值 | devcfg 配置表 + hyp 反编译 |
| 4 | SMMU 上下文属性（SCTLR/TCR/MAIR/CBAR）与 stream ID | M3 建 context bank | 开源 kgsl `arm-smmu` 代码 + 运行时读回 |
| 5 | GPUCC/GCC 时钟父源与频率（GPLL0 分频、各 branch） | M2 时钟投票 | codegraph 查 `gpucc-kona.c`/`gcc-kona.c` + 读回 |
| 6 | regulator `vddcx`/`vdd` 的 RPMh 电压等级/投票 | M2 电源 | cmd-db/RPMh 读回 |
| 7 | reset/headswitch/retention 线序 | M2/M4 | kgsl 源码 + 反编译 |
| 8 | speed bin / isense / thermal 对 OPP 的影响 | 频率表 | nvmem 读回 + kgsl 源码 |
| 9 | CP/SQE/ZAP 的加载与认证路径 | M5 | kgsl `a6xx_gpu.c` + TZ/ZAP 反编译 |
| 10 | AGX/IOGPU 的 IOService 匹配名、userclient ABI、fence/共享内存 | M6 Metal | 逆向 Apple AGX kext |
| 11 | GMU 真固件启动的 HFI 表版本/消息 ID 结构 | P3 | 开源 `a6xx_hfi.c` + 固件反汇编 |

## 2. 反编译/逆向计划

1. **开源 kernel 为主**：在 `refs/dagu/Xiaomi_Kernel_OpenSource` 中用 grep/find 定位每个事实，记录 `文件:函数:行`；后续 codegraph 空闲时再索引加速。
2. **设备 kernel 二进制（boot.img）**：抽出 `vmlinux`，用 kallsyms 符号化，重点反汇编 `kgsl/a6xx_gmu/gpucc/cmd-db/arm-smmu` 路径，与开源 kernel 对照；不做全内核伪代码（30MB+ 无收益）。
3. **GMU 固件（a650_gmu.bin）**：Cortex-M3 镜像，Ghidra/REA 载入（ARMv7-M，基址按固件头），确认：
   - boot 握手期望（FW_INIT 值、HFI ready 条件）；
   - HFI 消息 ID/表结构；
   - 失败路径（HardFault 写 0xBADD 等）。
4. **ZAP（a650_zap.elf，ARM64）**：确认签名/入口，CP 认证流程（M5）。
5. **SQE（a650_sqe.fw）**：确认微码格式/加载目标，与开源 kernel `a6xx_gpu.c` 对照。

## 3. 核对方针

- 每个事实必须至少有 **两个独立来源**：开源 kernel + 设备 DTB/固件/寄存器读回；
- 寄存器位域：代码（宏/移位）+ 反汇编写值 + 运行时读回，三者一致才记录为“已确认”；
- 时序：代码顺序 + 日志时间戳 + 轮询超时值；
- 反编译只作交叉验证，不替代开源代码出处。

## 4. 待办（按阶段）

- P0/P1：GMU 寄存器/固件/时序事实表（C 类）；
- P2：电源/时钟位域与上电时序（B 类）；
- P3：cmd-db（TWRP）、OPP/BCM 表、HFI 表（C 类）；
- P4：GX/CP/中断（C/E 类）；
- M6：AGX/IOGPU ABI（F 类，逆向）。
