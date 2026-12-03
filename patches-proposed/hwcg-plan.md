# GAP-04（P1）setHwcg / 硬件时钟门控移植 —— 方案与清单

- 补丁：`_work/patches-proposed/hwcg.patch`（新建 2 文件 + 改 3 文件）
- 对应行动项：**FL-14**（`_work/reports/gpu-audit-master.md:200`）；缺口定义 `_work/reports/gpu-audit-master.md:128`（GAP-04）
- 证据来源：`_work/reports/gpu-audit/power-clock.md:63-69`（§2.3）、`_work/reports/gpu-audit/core-bringup.md:54`（§2 setHwcg 行）、`_work/reports/gpu-audit/core-bringup.md:133`（§6.8）
- 应用面：**当前工作区**（`git apply --check` 通过，2026-12-04）；对 HEAD 有 1 个 hunk 不适用，见 §7.3
- **结论先说**：真正决定“渲染能不能出东西”的只有 **1 条**（SP 时钟位 = 1）；49 项门控表与 `RBBM_CLOCK_CNTL=0x8AA8AA82` 是**功耗配置**（参考实现在同 SoC 上实测“表全 0 + CNTL 全 0”仍能渲染）；另有 4 个 GMU 侧寄存器**只有 msm 一个来源、没在任何真机上验证过**，默认编译关闭。
- 标注约定：**[code_fact]** = 亲自读到的源码事实；**[inference]** = 推断。禁止“可能/应该”。

---

## 1. msm 的 setHwcg 序列（逐条，含条件分支）

### 1.1 前置门与调用点

| # | 动作 | 条件 | msm file:line | 性质 |
|---|---|---|---|---|
| 0a | 若 `pwrctrl_flag` 未置 `ADRENO_HWCG_CTRL`，强制 `on = false` | 位测试 | `adreno_a6xx.c:292-293`；标志定义 `adreno.h:242` | code_fact |
| 0b | 该标志在 device 结构里**默认置位**（`BIT(ADRENO_THROTTLING_CTRL) \| BIT(ADRENO_HWCG_CTRL)`） | 静态初始化 | `adreno.c:63` | code_fact |
| 0c | 运行期可经 sysfs 改该标志（只影响**下一次** start，因为唯一调用点在 start 里） | sysfs store/show | `adreno_sysfs.c:247-256` | code_fact |
| 0d | 唯一调用点：`a6xx_start()` 的**第一条寄存器动作**，早于 VBIF（`:431`）、UCHE（`:444-467`）、`a6xx_rb_start`（`:857-895`，`CP_SQE_CNTL=1` 在 `:895`） | — | `adreno_a6xx.c:428`（定义 `:285`） | code_fact |
| 0e | `a6xx_start` 由 `gpudev->start()` 调用（`adreno.c:2285`），即 GMU 起来之后的 device start 阶段 | — | `adreno.c:2285` | code_fact |

> 全树 `grep -n "a6xx_hwcg_set"` 只有 `:285`（定义）与 `:428`（调用）两处命中 → **msm 从不在运行中关闭/重编程门控**，关路径只能由 0a 在 start 时触发。[code_fact]

### 1.2 序列（on = true）

| 步 | 寄存器 | 值 | 条件分支 | msm file:line |
|---|---|---|---|---|
| 1 | `A6XX_GPU_GMU_AO_GMU_CGC_MODE_CNTL`（0x23B09） | `0x00020202`（a650 走 else 分支；a612=0x22、a615 家族=0x222） | `gmu_core_isenabled(device)` | `adreno_a6xx.c:295-297`；值 `:243-252`；寄存器 `a6xx_reg.h:1090` |
| 2 | `A6XX_GPU_GMU_AO_GMU_CGC_DELAY_CNTL`（0x23B0A） | `0x00010111`（a612=0x11、a615=0x111） | 同上 | `:298-299`；值 `:254-263`；`a6xx_reg.h:1091` |
| 3 | `A6XX_GPU_GMU_AO_GMU_CGC_HYST_CNTL`（0x23B0B） | `0x00005555`（a612=0x55、a615=0x555） | 同上 | `:300-301`；值 `:265-274`；`a6xx_reg.h:1092` |
| 4 | `A6XX_GMU_CX_GMU_WFI_CONFIG`（0x1F802） | `0x00000002`（a620/a640/a650 分支；其余芯片 0） | 同上 | `:302-303`；值 `:276-283`；`a6xx_reg.h:1008` |
| 5 | 读 `A6XX_RBBM_CLOCK_CNTL`（0x000AE） | — | 无条件 | `:306`；`a6xx_reg.h:455` |
| 6 | 早退：读回值 == `__get_rbbm_clock_cntl_on()` 且 `on` → `return` | 读回 | `:308-309`；值函数 `:231-241`（a650 走 else = `0x8AA8AA82`） | code_fact |
| 7 | 早退：读回值 == 0 且 `!on` → `return` | 读回 | `:311-312` | code_fact |
| 8 | `A6XX_GPU_GMU_GX_SPTPRAC_CLOCK_CONTROL` 清 bit0（关 SP 时钟）：`kgsl_regrmw(reg, mask=1, bits=0)` | bit0 = 0 | `gmu_core_isenabled && !a612 && !a610 && !a702`（a650 满足全部） | `:320-323`；寄存器 `a6xx_reg.h:991`（0x1A880）；regrmw 语义 `kgsl_device.h:641-650` |
| 9 | 逐条写 49 项门控表：`hwcg[i].offset = on ? hwcg[i].value : 0` | 49 条 | 无条件（表为空也走循环） | `:325-327`；表 `adreno-gpulist.h:1169-1219` |
| 10 | `SPTPRAC_CLOCK_CONTROL` 置 bit0（开回 SP 时钟）：`kgsl_regrmw(reg, mask=0, bits=1)` | bit0 = 1，**其余位原样保留** | 同第 8 步的条件 | `:334-337` |
| 11 | `A6XX_RBBM_CLOCK_CNTL = on ? 0x8AA8AA82 : 0` | 顶层使能 | 无条件 | `:339-341` |

第 10 步的 `mask=0` 容易被误读成空操作：`kgsl_regrmw` 的实现是 `val &= ~mask; write(val | bits)`（`kgsl_device.h:641-650`），mask=0 时等于“保留全部位 + 或上 bit0”。[code_fact]

条件列的 `gmu_core_isenabled()` 是 `GMU_ENABLED` 位（`kgsl_gmu_core.c:92-95`），该位在 gmu probe 时置位（`kgsl_gmu.c:1407`）；a650 有 GMU 固件（`adreno-gpulist.h:1236` `gmufw_name = "a650_gmu.bin"`），所以步骤 1-4 与 8/10 在我们这颗芯片上是**执行路径**而不是死分支。步骤 8/10 的另三个条件（非 a612/a610/a702）对 a650 也恒为真（`adreno_a6xx.c:320-321` 的芯片判定）。[code_fact]

### 1.3 49 项门控表（顺序 = 数组顺序，**非单调**，不可重排）

写入循环在 `adreno_a6xx.c:325-327`；表在 `adreno-gpulist.h:1169-1219`，第 i 项在第 `1169+i` 行。dword 偏移取值见 `a6xx_reg.h:456-564`、`:430`、`:449`、`:451`。

| # | 偏移 | 值 | 名称 | msm file:line |
|---|---|---|---|---|
| 1 | 0x0b0 | 0x02222222 | RBBM_CLOCK_CNTL_SP0 | `adreno-gpulist.h:1170` |
| 2 | 0x0b4 | 0x02222220 | RBBM_CLOCK_CNTL2_SP0 | `:1171` |
| 3 | 0x0b8 | 0x00000080 | RBBM_CLOCK_DELAY_SP0 | `:1172` |
| 4 | 0x0bc | 0x0000F3CF | RBBM_CLOCK_HYST_SP0 | `:1173` |
| 5 | 0x0c0 | 0x02222222 | RBBM_CLOCK_CNTL_TP0 | `:1174` |
| 6 | 0x0c4 | 0x22222222 | RBBM_CLOCK_CNTL2_TP0 | `:1175` |
| 7 | 0x0c8 | 0x22222222 | RBBM_CLOCK_CNTL3_TP0 | `:1176` |
| 8 | 0x0cc | 0x00022222 | RBBM_CLOCK_CNTL4_TP0 | `:1177` |
| 9 | 0x0d0 | 0x11111111 | RBBM_CLOCK_DELAY_TP0 | `:1178` |
| 10 | 0x0d4 | 0x11111111 | RBBM_CLOCK_DELAY2_TP0 | `:1179` |
| 11 | 0x0d8 | 0x11111111 | RBBM_CLOCK_DELAY3_TP0 | `:1180` |
| 12 | 0x0dc | 0x00011111 | RBBM_CLOCK_DELAY4_TP0 | `:1181` |
| 13 | 0x0e0 | 0x77777777 | RBBM_CLOCK_HYST_TP0 | `:1182` |
| 14 | 0x0e4 | 0x77777777 | RBBM_CLOCK_HYST2_TP0 | `:1183` |
| 15 | 0x0e8 | 0x77777777 | RBBM_CLOCK_HYST3_TP0 | `:1184` |
| 16 | 0x0ec | 0x00077777 | RBBM_CLOCK_HYST4_TP0 | `:1185` |
| 17 | 0x0f0 | 0x22222222 | RBBM_CLOCK_CNTL_RB0 | `:1186` |
| 18 | 0x0f4 | 0x01002222 | RBBM_CLOCK_CNTL2_RB0 | `:1187` |
| 19 | 0x0f8 | 0x00002220 | RBBM_CLOCK_CNTL_CCU0 | `:1188` |
| 20 | 0x100 | 0x00040F00 | RBBM_CLOCK_HYST_RB_CCU0 | `:1189` |
| 21 | 0x104 | 0x25222022 | RBBM_CLOCK_CNTL_RAC | `:1190` |
| 22 | 0x105 | 0x00005555 | RBBM_CLOCK_CNTL2_RAC | `:1191` |
| 23 | 0x106 | 0x00000011 | RBBM_CLOCK_DELAY_RAC | `:1192` |
| 24 | 0x107 | 0x00445044 | RBBM_CLOCK_HYST_RAC | `:1193` |
| 25 | 0x108 | 0x04222222 | RBBM_CLOCK_CNTL_TSE_RAS_RBBM | `:1194` |
| 26 | 0x111 | 0x00002222 | RBBM_CLOCK_MODE_VFD | `:1195` |
| 27 | 0x114 | 0x00222222 | RBBM_CLOCK_MODE_GPC | `:1196` |
| 28 | 0x117 | 0x00000002 | RBBM_CLOCK_DELAY_HLSQ_2 | `:1197` |
| 29 | 0x11b | 0x00002222 | RBBM_CLOCK_MODE_HLSQ | `:1198` |
| 30 | 0x109 | 0x00004000 | RBBM_CLOCK_DELAY_TSE_RAS_RBBM | `:1199` |
| 31 | 0x112 | 0x00002222 | RBBM_CLOCK_DELAY_VFD | `:1200` |
| 32 | 0x115 | 0x00000200 | RBBM_CLOCK_DELAY_GPC | `:1201` |
| 33 | 0x11c | 0x00000000 | RBBM_CLOCK_DELAY_HLSQ | `:1202` |
| 34 | 0x10a | 0x00000000 | RBBM_CLOCK_HYST_TSE_RAS_RBBM | `:1203` |
| 35 | 0x113 | 0x00000000 | RBBM_CLOCK_HYST_VFD | `:1204` |
| 36 | 0x116 | 0x04104004 | RBBM_CLOCK_HYST_GPC | `:1205` |
| 37 | 0x11d | 0x00000000 | RBBM_CLOCK_HYST_HLSQ | `:1206` |
| 38 | 0x120 | 0x00000222 | RBBM_CLOCK_CNTL_TEX_FCHE | `:1207` |
| 39 | 0x121 | 0x00000111 | RBBM_CLOCK_DELAY_TEX_FCHE | `:1208` |
| 40 | 0x122 | 0x00000777 | RBBM_CLOCK_HYST_TEX_FCHE | `:1209` |
| 41 | 0x10b | 0x22222222 | RBBM_CLOCK_CNTL_UCHE | `:1210` |
| 42 | 0x110 | 0x00000004 | RBBM_CLOCK_HYST_UCHE | `:1211` |
| 43 | 0x10f | 0x00000002 | RBBM_CLOCK_DELAY_UCHE | `:1212` |
| 44 | 0x533 | 0x00000182 | RBBM_ISDB_CNT | `:1213` |
| 45 | 0x044 | 0x00000000 | RBBM_RAC_THRESHOLD_CNT | `:1214` |
| 46 | 0x042 | 0x00000000 | RBBM_SP_HYST_CNT | `:1215` |
| 47 | 0x118 | 0x00000222 | RBBM_CLOCK_CNTL_GMU_GX | `:1216` |
| 48 | 0x119 | 0x00000111 | RBBM_CLOCK_DELAY_GMU_GX | `:1217` |
| 49 | 0x11a | 0x00000555 | RBBM_CLOCK_HYST_GMU_GX | `:1218` |

两个 GPU 核变体**共用同一张表**：`adreno_gpu_core_a650`（`adreno-gpulist.h:1238-1239`）与 `adreno_gpu_core_a650v2`（`:1267-1268`）。[code_fact] → 本机是 a650 还是 a650v2 都不影响表值。

**表值可信度**：我把三处做了机器比对（脚本解析 + 逐项 diff）——msm `a650_hwcg_regs`（49 项）、参考实现 `kHwcg`（`GpuProbe.cpp:591-605`，注释自述“Linux v6.6 a650_hwcg”）**49/49 偏移与值全等**，且参考实现在同 SoC（SM8250/A650）真机上跑过。所以**表值不需要再做真机验证**。

---

## 2. 参考实现 `setHwcg()` 与 msm 的差异（逐条）

参考实现：`refs/other/SM8250_UniXNU-tb371fc/package/Tb371fcGpu/GpuProbe.cpp:612-626`。

| # | 项 | msm | 参考实现 | 差异性质 |
|---|---|---|---|---|
| D1 | GMU AO CGC MODE/DELAY/HYST + WFI_CONFIG（§1.2 步 1-4） | 写（`adreno_a6xx.c:295-304`） | **完全不写**（`:612-626` 里没有任何 GMU 侧 CGC 写） | 参考**少** 4 条；且它同 SoC 真机能渲染 → 这 4 条非必需 |
| D2 | `RBBM_CLOCK_CNTL` 已是目标值时早退 | 早退（`:308-309`） | **不早退**。只在 `:616` 把 “as found” 打进 `native_gpu_cp[9]` | 参考**故意不做**；本移植跟参考（理由见 §5.3） |
| D3 | SP 时钟关 / 开 | `regrmw(mask=1,bits=0)` → … → `regrmw(mask=0,bits=1)`（`:322-337`） | 读→`&~1` 写回（`:617-618`）→ 表 → 重读→`\|1` 写回（`:620-622`） | 语义等价（我核对了 `kgsl_regrmw` 的实现 `kgsl_device.h:641-650`）。参考多了一次“写前读”，末尾的 `\|1` 与 msm 的 `mask=0,bits=1` 等价 |
| D4 | 表内容 | 49 项（`adreno-gpulist.h:1169-1219`） | 49 项（`:591-605`），**机器比对全等** | 无差异 |
| D5 | 顶层使能值 | `0x8AA8AA82`（a650 else 分支，`adreno_a6xx.c:240`） | `0x8aa8aa82`（`:623`） | 无差异 |
| D6 | 关路径 / 开关来源 | `pwrctrl_flag` 的 `ADRENO_HWCG_CTRL` 位（`:292-293`） | boot-arg `tb371fc-gpu-hwcg`（`:615`）；=0 时写**全 0 表**且 `RBBM_CLOCK_CNTL=0`（`:619,:623`） | 方式不同，语义同为“门控开/关”；参考的 0 值分支是同 SoC 上的**实测对照实验** |
| D7 | 诊断 | 无读回 | 读回 4 个值存 `native_gpu_cp[9..12]`（`:616-625`），并在 CP 行打印 `hwcg %x>%x sptp %x>%x`（`:778-779`） | 参考**多**诊断；本移植改为打日志（等价信息量） |
| D8 | 位置 | `a6xx_start` 首句（`:428`），**在 VBIF/UCHE 之前** | `hwInit()` 内部（`:637`，函数 `:630`），在 GBIF halt（`:631-632`）/TSB（`:633-634`）/12 个 ADDR_MODE（`:635-636`）**之后**，QSB（`:641`）/CP（`:653-656`）之前；`hwInit` 由 `cpStart` 在 `:810` 调，`CP_SQE_CNTL=1` 在 `:821` | 位置不同但相对约束一致：**都在 GX 上电后、CP 启动前**（`gxOn()` 在 `:1423`，`cpStart()` 在 `:1424`） |
| D9 | 寄存器访问路径 | `gmu_core_regrmw`（GMU 路由器，offsetwords − `gmu2gpu_offset`，`kgsl_gmu_core.c:208`；offset 由 `kgsl_gmu.c:1345-1346` 算出） | `gmuWrite(core, 0x80*4)`（GMU 窗口，`GpuProbe.cpp:617-622`；窗口挂载 `:321`） | 同一个寄存器（0x1A880）三条路径；换算见 §4.3 |

**关键旁证（D6 的实验）**：参考实现注释 `GpuProbe.cpp:608-611` 原文——"Without it (2026-10-24, before this) nothing that runs a shader wrote anything: the plugin's Turnip check filled a buffer correctly (no shader) but its compute shader wrote no word and its triangle no pixel (\"T s0 r0 v512 c0 g0/4096\"), and the UI's frames were all zero. **tb371fc-gpu-hwcg=0 writes zeros (no gating, the clocks run) instead of the table.**" [code_fact]

→ 该实验说明：**表全 0 + `RBBM_CLOCK_CNTL=0` 也能渲染**。所以“缺 setHwcg 就零产出”的根因落在 **SP 时钟位**（`SPTPRAC_CLOCK_CONTROL` bit0）上；表与顶层使能是**功耗配置**。这条推论直接决定 §3 的分类。

---

## 3. 移植集合：最小 vs 可选

| ID | 条目 | 分类（对渲染的必要性） | 依据 | 本补丁 |
|---|---|---|---|---|
| **M1** | `GPU_GMU_GX_SPTPRAC_CLOCK_CONTROL` bit0：写表前清、写表后置 1 | **正确性必需**（缺了 shader 零产出） | 参考 `GpuProbe.cpp:608-611`（不做=零产出；做但表全 0=正常）；msm `adreno_a6xx.c:322-337` | ✅ 默认生效 |
| **M2** | 49 项门控表（§1.3） | 功耗（缺了不报错，但门控配置缺失） | 参考 `hwcg=0` 实验（表全 0 仍渲染）→ 非正确性；msm `:325-327` | ✅ 默认生效 |
| **M3** | `RBBM_CLOCK_CNTL = 0x8AA8AA82` | 功耗（顶层门控使能） | 同上（参考关路径写 0 仍渲染）；msm `:339-341` | ✅ 默认生效 |
| **O1** | GMU AO CGC MODE/DELAY/HYST 三写 | 功耗（**未真机验证**） | 只有 msm `adreno_a6xx.c:295-301`；参考实现不写 | ⚠️ 代码内置，`kEnableGmuSide=false` 默认**不执行** |
| **O2** | GMU CX `WFI_CONFIG = 2` | 功耗（**未真机验证**） | 只有 msm `adreno_a6xx.c:302-303` | ⚠️ 同上 |

- **最小集合 = 1 条**（M1）。这是唯一有“缺了就渲染出错”实证的条目。
- **可选集合 = 2 条**（O1、O2）。纯省电、单来源、无真机证据，默认编译期关闭。
- **完整 setHwcg = 3 条**（M1+M2+M3）；本补丁默认全上（M2/M3 虽然只影响功耗，但那是 msm 的目标态，且参考真机在同 SoC 上验证过这套配置可用）。
- **不在本补丁范围**（同属 hw_init、但与本 GAP 无依赖，留给 GAP-20/36）：TSB 信任区、12 个 `*_ADDR_MODE_CNTL`、GBIF QSB/QOS、UCHE 三个基址/`UCHE_FILTER`/`CACHE_WAYS`、UBWC `*_NC_MODE_CNTL`、`PC_DBG_ECO_CNTL`、HANG_INT、TPL1 双三次权重、CP_PROTECT、GMU 忙计数器。清单见 `core-bringup.md:60-70` 的 hwInit 行。

---

## 4. 插入点建议

### 4.1 结论

**在 `A650Cp::HwInit()` 里，`package/Gpu/cp/A650Cp.cpp:173`（`io_.Write(Window::Gpu, kRbbmGbifHalt * 4, 0);`）之后、`:174`（`CP_MEM_POOL_SIZE`）之前**，加一行调用（补丁里是“注释 1 行 + 调用 1 行”）。补丁实际落点：新文件 `package/Gpu/board/a650/A650Hwcg.{h,cpp}` + `A650Cp.cpp` 两处改动（`#include` + 调用）。

### 4.2 为什么是这里（每条给 msm 对应）

1. **函数对应关系**：`A650Cp::HwInit()` 就是本驱动的 `a6xx_hw_init`/`a6xx_start` 等价物——它第一件事是清 GBIF halt（`A650Cp.cpp:170-173`，注释自述“GX is on by now (OobSet ran), so these GX-gated registers are legal”），与 msm `a6xx_start` 里 GBIF/VBIF/UCHE/CP 那一段（`adreno_a6xx.c:413-449`、`:611`）同层。msm 的 hwcg 是 `a6xx_start` 的第一条寄存器动作（`:428`）。
2. **CP 未启动的硬保证**：`A650Cp::Init()` 的顺序是 `LoadSqe()`（`:333`）→ `HwInit()`（`:335`）→ `RingProgram()`（`:337`）→ `CP_SQE_INSTR_BASE`（`:341-342`）→ `CP_SQE_CNTL=1`（`:344`）→ `SubmitMeInit()`。插入点严格落在 SQE 启动之前。msm 对应：`a6xx_hwcg_set` 在 `a6xx_start:428`，而 `CP_SQE_CNTL=1` 在之后的 `a6xx_rb_start:895`（`a6xx_start` 结束后才走 rb_start）。
3. **GX 已上电的硬保证**：`A650Cp::Init()` 只在 `GpuDevice::StartEngine()`（`core/GpuDevice.cpp:217`）里被调用；而 `StartEngine` 只在 `StartGmu` 返回 `Ok` 后才执行（`kernel/DaguGpuEntry.cpp:103-111`），`StartGmu` 的最后一步正是 `OobSet(true)` 且要求 ack + SPTPRAC `0xc0` 已清（`core/GpuDevice.cpp:185-188`；`gmu/A650GmuColdStart.cpp:753-757`）。→ 不可能在 GX 关着时写 GX 门控寄存器。
4. **与参考实现的相对位置一致**：参考的 `setHwcg()` 在 `hwInit()` 的 GBIF halt（`:631-632`）之后、CP 寄存器（`:653-656`）与 `CP_SQE_CNTL=1`（`:821`）之前。我们的插入点同样在 GBIF halt 之后、CP 寄存器之前。
5. **不选 `GpuDevice::StartGmu()`（`OobSet` 之后，`:185` 与 `:186` 之间）的理由**：那里虽然是“GMU 层”的收尾，但 hwcg 是 **RBBM/引擎侧**编程，和 GMU 冷启动不是一个职责域；且若之后 `StartEngine` 在 CP 之前失败（如 `smmu_->Start()` `:204` 失败），会留下“门控已编程但没有引擎”的半状态。放在 `HwInit` 里等于“离 CP 启动最近的一刻”。

### 4.3 寄存器偏移换算（补丁里每个常量的推导链）

| 窗口 | 换算 | 证据 |
|---|---|---|
| `Window::Gpu`（GPU 寄存器块，`0x03d00000`，size `0x40000`） | 直接用 `a6xx_reg.h` 的 dword 序号；`io.Write(Gpu, reg*4, v)` | 基址/尺寸 `board/a650/A650PlatformData.cpp:27,38`（常量源 `refs/dagu/UniXNU-sm8250-common/kits/Sm8250Platform/A650GmuPower.h:30`）；本驱动偏移约定 `include/A650Regs.h:2-6,18-52` |
| `Window::Gmu`（GMU 寄存器块，`0x03d6a000`，size `0x30000`） | `dword 序号 = a6xx_reg.h 的序号 − 0x1A800`。本机 `0x3d6a000 − 0x3d00000 = 0x6A000`，`>>2 = 0x1A800` | 基址/尺寸 `A650PlatformData.cpp:28,39`（`A650GmuPower.h:31`）；msm 等价式 `kgsl_gmu.c:1345-1346`（`gmu2gpu_offset`）与 `kgsl_gmu_core.c:208`（`offsetwords -= gmu2gpu_offset`）；本驱动已按此换算并真机验证的例子：`kGmuGmu2hostIntrInfo = 0x5192`（`gmu/A650GmuColdStart.cpp:41`）↔ `A6XX_GMU_GMU2HOST_INTR_INFO = 0x1F992`（`a6xx_reg.h:1057`），差 0x1A800 |

→ `GPU_GMU_GX_SPTPRAC_CLOCK_CONTROL`（`a6xx_reg.h:991` = 0x1A880）→ `Window::Gmu` dword **0x80**，与参考实现 `0x80*4`（`GpuProbe.cpp:617-622`）完全一致。
→ 越界自检：表最大偏移 `0x533*4 = 0x14CC < 0x40000`；GMU 侧最大 `0x930b*4 = 0x24C2C < 0x30000`。`A650Io::InBounds` 对 4 字节对齐 + 窗口上界做检查（`board/a650/A650Io.cpp:8-16`），本补丁全部写都过检查 [code_fact]。

---

## 5. 风险

### 5.1 在“GX 已上电、CP 未启动”写这些寄存器是安全的（依据）

| 寄存器组 | 依据 |
|---|---|
| `RBBM_CLOCK_CNTL`（0x0ae）+ 49 项表（0x042–0x533） | msm 在 `a6xx_start` **首句**写（`adreno_a6xx.c:428`），此时 GX 已上电、CP 未启动（`CP_SQE_CNTL=1` 在更晚的 `a6xx_rb_start:895`）；参考实现同样在 `hwInit()`（`GpuProbe.cpp:637`）写，`CP_SQE_CNTL=1` 在 `:821`。两条独立实现 + 参考真机结果构成正证。[code_fact] |
| `GPU_GMU_GX_SPTPRAC_CLOCK_CONTROL`（GMU 0x80） | msm 同一处写（`:320-337`）；参考真机同一处写（`:617-622`）。[code_fact] |
| （前提）GBIF_HALT 必须先清 | 参考 `:631-632` 先清 GBIF halt 再 `setHwcg()`（`:637`）；我们的插入点就在 `A650Cp.cpp:172-173` 清完 halt 之后，一致。[code_fact] |

### 5.2 写错会挂死的形态

| 形态 | 机制 | 依据 | 性质 |
|---|---|---|---|
| H1 把调用点放到 CP 运行中（`RingStart` 之后、或提交路径里） | M1 会先把 SP 时钟清 bit0 再置回；运行中的 SQE 在“清→置”之间取不到指令，表现为 CP 不消费 ring / `CP_HW_FAULT` | msm 全树只有 `a6xx_start:428` 一个调用点、从不在运行中调用 [code_fact] → 结论 [inference] | inference（有 code_fact 支撑） |
| H2 `RBBM_CLOCK_CNTL` 写成别的芯片变体（a630 `0x8AA8AA02`、a612/a610 `0xAAA8AA82`、a702 `0xAAAAAA82`） | 该寄存器是**逐块门控使能**（每块若干位）；错变体 = 按错误的块集合开门控。多门控一个仍在用的块 → 该块 AHB 访问不返回 → GPU 挂死，现场是 RBBM 总线错误/CP 不消费 | 四个变体的差异 `adreno_a6xx.c:231-241` [code_fact]；挂死形态 [inference]。本补丁照抄 a650 的 else 分支值 | inference |
| H3 O1/O2 的 GMU AO CGC 值用错芯片分支（a612 `0x22/0x11/0x55`、a615 `0x222/0x111/0x555`、else `0x20202/0x10111/0x5555`） | AO 块承载 GMU 自己的时钟门控；改错会让 GMU 侧 AHB/HFI 停摆（后续 HFI 消息超时） | 分支值 `adreno_a6xx.c:243-274` [code_fact]；后果 [inference]。这也是把它默认关掉的原因之一 | inference |
| H4 在 GX 未上电时写 GMU GX 门控 / RBBM 块 | GX 域不可访问时访问会挂总线 | 本仓已有同类实证的记录：GBIF halt 因“GX 未上电时该空间不可访问”被从冷启动挪到 GX 上电后（`gmu/A650GmuColdStart.cpp:497-505`，代码 `cp/A650Cp.cpp:172-173`）[code_fact]；对 SPTPRAC/RBBM 门控寄存器同理 [inference] | inference |
| H5 表值/偏移按 32 位字节偏移误用 | 本驱动偏移是 **dword**（`include/A650Regs.h:2-6`），`A650Io::InBounds` 会拒掉非 4 字节对齐访问（`A650Io.cpp:8-16`）——若把 dword 当字节传，会写进相邻寄存器而不是报错（对齐检查只挡奇数）。0x105/0x111 这类“看起来不对齐”的 dword 号 ×4 后是对齐的 | 表里 0x104–0x122 是 dword 序号 [code_fact] | code_fact（风险已由 `*4` 统一处理） |

### 5.3 两个故意与 msm 不一致的地方（都在补丁注释里写明）

1. **不做 `RBBM_CLOCK_CNTL` 早退**（msm `:308-309`）。理由：早退会连带跳过“把 SP 时钟置开”，而本机 bootloader 留下的 `RBBM_CLOCK_CNTL` 与 `SPTPRAC` bit0 不保证是同一次编程的结果；此时早退 = 保留一个“顶层已开但 SP 时钟关着”的状态，正是零产出形态。参考实现同样不早退（`:616` 只记录）。[inference，有参考代码 + 真机背书]
2. **读回不一致只记 WARN、不返回失败**。理由：读回是诊断（参考 `:624-625` 同样只记录）；不让一个不确定的回读把一条已经真机跑通的 bring-up 断掉。只有“寄存器访问本身失败”（窗口未映射/越界，`A650Io.cpp:36-54` 会把错误记进 `LastError`）才返回 `Result::Argument`，调用点转成 `Result::Fault`。

### 5.4 其它已知边界

- **没有掉电路径**，所以不需要 resume 重放：`A650Power::GxOff()` 空、`CxOff()` 只清标志（`power/A650Power.cpp:105-107`）。将来补 GAP-33 的 GX 掉电/重启时，必须在新一轮 GX 上电之后**重放本序列**——msm 的唯一调用点就在 `a6xx_start`，重启时天然重放。
- **构建清单必须同步**：本仓是显式源文件清单，`scripts/build-dagu-gpu-kernel.py:84-110` 与 `package/Gpu/tests/run-host-tests.sh:61-70` 都必须加新文件，否则内核侧不编译、host 测试链接不到符号。补丁已含这两处（这是除了“新文件 + 1 行调用”之外必须的 2 个 hunk）。
- **本补丁不碰 `A650Regs.h`**：新偏移都放在 `A650Hwcg.h` 的常量区，避免和别的补丁在同一个头文件里冲突。

---

## 6. 需要真机验证的值（集中在这里）

> 除下列 4 个值以外，补丁里其余值都有“msm + 参考实现（同 SoC 真机）”双份证据，**不需要**再验证。

| # | 寄存器 | 值 | 唯一来源 | 为什么需要验证 | 怎么验证 |
|---|---|---|---|---|---|
| V1 | `GPU_GMU_AO_GMU_CGC_MODE_CNTL`（GMU 0x9309） | `0x00020202` | `adreno_a6xx.c:243-252` else 分支 | a650 走 else 分支是**读代码推出来的**（该函数没有 `adreno_is_a650` 显式分支）；参考实现在同 SoC 上**根本没写这 4 个寄存器** | 打开 `kEnableGmuSide` 后跑渲染路径；若 HFI 超时/gmu 侧异常立刻回退 |
| V2 | `..._CGC_DELAY_CNTL`（0x930A） | `0x00010111` | `:254-263` | 同上 | 同上 |
| V3 | `..._CGC_HYST_CNTL`（0x930B） | `0x00005555` | `:265-274` | 同上 | 同上 |
| V4 | `GMU_CX_GMU_WFI_CONFIG`（0x5002） | `0x00000002` | `:276-283`（a620/a640/a650 分支） | 有显式 a650 分支，但参考实现未写、无真机证据 | 同上；另外它影响 GMU 进 WFI 的门控，建议单独一轮 |

四个常量都在 `package/Gpu/board/a650/A650Hwcg.h` 的常量区（`[★★ 待真机验证 · 可选 ★★]` 段），由 `kEnableGmuSide` 一个开关总控；打开方式：把它改成 `true` 后重编，或后续接 boot-arg。

**另外 3 件“要真机看一眼”的事（不是改值，是读数）**：

1. 插入点的 `RBBM_CLOCK_CNTL` **上电原值**——补丁已打 `hwcg: found: rbbm_clock_cntl=0x...` 日志（对照参考的 `n[9]`，`GpuProbe.cpp:616`）。
2. 插入点的 `SPTPRAC_CLOCK_CONTROL` **上电原值**（bit0 到底是不是 0）——日志 `hwcg: found: sptprac=0x...`（对照参考 `n[10]`）。
3. 写完后的两个读回——`hwcg: after: rbbm_clock_cntl=0x8aa8aa82 sptprac=0x...1`（对照参考 `n[11]/n[12]` 与 CP 行的 `hwcg %x>%x sptp %x>%x`，`GpuProbe.cpp:778-779`）。

成功判据（沿用 FL-14 的验收）：Turnip/计算 shader 能写出字、三角形出像素、UI 帧非全零；CP 自检 `CP_MEM_WRITE` 仍通过（不能因为加门控把已经跑通的 CP 弄坏）。

---

## 7. 补丁说明

### 7.1 内容（5 个文件，+252 / −0）

| 文件 | 动作 | 行数 |
|---|---|---|
| `package/Gpu/board/a650/A650Hwcg.h` | **新建** | +88（常量区 + 表声明 + `A650HwcgApply` 声明） |
| `package/Gpu/board/a650/A650Hwcg.cpp` | **新建** | +159（49 项表 + `A650HwcgApply` 实现 + `static_assert(49)`） |
| `package/Gpu/cp/A650Cp.cpp` | 改 2 处 | `+3`：`#include "A650Hwcg.h"`；`HwInit()` 里 +2 行（注释 1 + 调用 1） |
| `scripts/build-dagu-gpu-kernel.py` | 改 1 处 | `+1`：源文件清单 |
| `package/Gpu/tests/run-host-tests.sh` | 改 1 处 | `+1`：host 测试源文件清单 |

调用代码（`A650Cp.cpp`，`:173` 之后）：

```cpp
    /* GAP-04：硬件时钟门控（msm a6xx_hwcg_set）。必须在 CP/SQE 启动前、GX 已上电后。 */
    if (A650HwcgApply(io_) != Result::Ok) return Result::Fault;
```

### 7.2 已做的验证（只读/不构建）

- `git apply --check` 在**当前工作区**通过；在 `/tmp` 的 scratch 副本里实际 `git apply` 后，文件内容、插入位置、两处构建清单都核对过。
- 两个改动的 C++ 文件做了 `clang++ -std=c++17 -Wall -Wextra -Werror -fsyntax-only`（宿主分支，`-include cstdlib`）**零告警通过**：
  - `A650Hwcg.cpp` 通过；`A650Cp.cpp`（打补丁后）通过。
- **没有**跑 `build-all.sh`、没有跑 host 测试、没有碰 `out/`、没有 `git add/commit`、没有改任何被跟踪文件（`git status` 里无 hwcg 相关项）。

### 7.3 应用面的一个注意点

补丁的上下文取自**当前工作区**。`package/Gpu/tests/run-host-tests.sh` 在工作区已被别的改动改过（`service/` 那行），所以：
- 对当前工作区：`git apply _work/patches-proposed/hwcg.patch` 直接通过；
- 对纯 HEAD：只有 `run-host-tests.sh` 那 1 个 hunk 会因上下文不符失败（实测报错 `patch failed: package/Gpu/tests/run-host-tests.sh:64`），其余 4 个 hunk 通过。落到 HEAD 上时手工加一行 `board/a650/A650Hwcg.cpp \` 即可。

### 7.4 与其它 GAP 的关系

- 依赖：无。GX 上电（GAP-15 方向）与 SMMU（GAP-26/27/28）都不影响本序列。
- 被依赖：无直接依赖；但 F-14 的真机验收（shader 写字/三角形出像素）还需要 **GAP-20（UCHE trap/UBWC）** 与 **`CP_APRIV` 已到位**（参考 `GpuProbe.cpp:677-683` 记载没 APRIV 时 shader 读全部走 `UCHE_OOB_ACCESS`，我们的 `kCpAprivA650` 已在 `A650Cp.cpp:179` 写入）——即：**hwcg 是必要不充分条件**，真机验收时别把 GAP-20 的账算到 hwcg 头上。
