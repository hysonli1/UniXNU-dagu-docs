# DeviceInfo 五字段权威值核定（GAP-17 / FL-16）

> 只读核定 + 补丁草案。未修改仓库任何被跟踪文件，未 `git add`/`commit`，未跑构建，未碰 `out/`。
> 逐字段：三条独立证据 + file:line + 结论（确定 / 未确认）。`code_fact` 与 `inference` 分开标注。

## 0. 快照与范围

| 项 | 值 |
|---|---|
| 赋值现场 | `package/Gpu/service/A650Publish.cpp:523-545`（`gInfo.info.*`，函数 `Publish` 内） |
| 快照 | `A650Publish.cpp` 576 行，sha256 `b5b540ce2b000cad5c667ceba8f996f194e9131ea8a4fff068db4595a9ccc2a7`（2026-12-04 02:47:23 读取） |
| 结构定义 | `package/Gpu/service/A650Abi.h:221-234`（12 字段，64 B） |
| 消费方 | `UniXNU/.cache/mesa-work/src/freedreno/vulkan/tu_knl_darwin.cc:2587-2637` |

**并发提示（code_fact）**：本文件在本次分析期间被其他 agent 修改过（`git status` 显示 `D package/Gpu/service/A650Accelerator.cpp`、`?? package/Gpu/service/A650Publish.cpp`；该文件行数在 02:40→02:42 之间从 580 变成 576，`gInfo.info` 赋值整体前移 4 行）。`devinfo.patch` 的行号与上下文**只对上面那个 sha256 快照成立**；应用前请重取行号（见 §7 复现命令）。

## 1. 证据源与优先级

| 代号 | 来源 | 路径 |
|---|---|---|
| E1 | 上游 Mesa 设备表（**第一优先级**） | `<设备仓>/UniXNU/.cache/mesa-work/src/freedreno/common/freedreno_devices.py`、`freedreno_dev_info.py` |
| E2 | vendor kernel（**第二优先级**） | `/Users/lihaisong/Desktop/work/unixnu/refs/dagu/Xiaomi_Kernel_OpenSource/drivers/gpu/msm/` |
| E3 | 同型机参考实现 SM8250/A650（**第三优先级**，注释级） | `/Users/lihaisong/Desktop/work/unixnu/refs/other/SM8250_UniXNU-tb371fc/` |
| E4 | Mesa *kgsl 后端* 的 UBWC 版本→参数映射（同属上游 Mesa，用于交叉验证 E1） | `tu_knl_kgsl.cc:1886-1915` |
| E5 | Turnip Darwin 后端消费点（只定"影响面"，不定值） | `tu_knl_darwin.cc:2587-2637` |

冲突裁定顺序：**E1（+E4）> E2 > E3**。理由（inference）：Mesa 的构造值是**唯一被消费方 Turnip 直接使用**的值；E2 是"Linux 上如何把硬件事实告诉用户态"的语义权威（尤其 gmem_size/chip_id 这类从硬件/DT 取得、Mesa 表里根本不存的量）。

## 2. 结论总表

| 字段 | 当前值 | E1 上游 Mesa | E2 vendor kernel | E3 参考实测 | 冲突 | 最终结论 |
|---|---|---|---|---|---|---|
| `gmem_bytes` | `512u*1024u`（512 KiB，:530） | 设备表**不含**该量，由内核查询（`freedreno_dev_info.py:45`、`tu_knl_drm_msm.cc:64-76`、`tu_knl_kgsl.cc:1846`） | `adreno-gpulist.h:1228` `.gmem_size = SZ_1M + SZ_128K, /* verified 1152kB */`（a650v2 同值 :1257；512K 是 **a620** 组 :1062） | `0x120000`（`GpuProbe.cpp:1047`） | 无（三方一致 = 1152 KiB） | **确定 = `0x120000`** |
| `ubwc_swizzle` | `0`（:540） | `0x6`（A650 条目未覆盖，继承 `A6xxGPUInfo` 默认 `ubwc_swizzle = 0x6`，`freedreno_dev_info.py:139`）；E4 同值（`tu_knl_kgsl.cc:1904`） | 无该字段（kgsl 不导出；`adreno_a6xx.c:543-556` 只由 `highest_bank_bit` 派生 lower/upper_bit） | `6`（`GpuProbe.cpp:1047-1048`，注释 :1044-1045） | E2 缺项，不构成反驳 | **确定 = `6`**（bit1\|bit2 = level2+level3） |
| `macrotile_mode` | `0`（:542） | `1`（默认，`freedreno_dev_info.py:139`；同表 a640 :462、a680 :497 显式覆盖为 0，**A650 没有覆盖**）；E4 同值（`tu_knl_kgsl.cc:1903-1907`） | `gpulist` 无该字段；`adreno_a6xx.c:519-538` 的 `mode`（RB/TPL1/SP `NC_MODE_CNTL` bit0）由 DT `qcom,ubwc-mode` 派生，UBWC 4.0 → 0 | `1`（`GpuProbe.cpp:1047-1048`；依据 :1045 注释 `RBBM_NC_MODE_CNTL` 复位读 1，读回值打印于 :688-694） | **有**，见 §3.3 | **确定 = `1`**（E2 的 `mode` 与 Mesa 的 `macrotile_mode` 不是同一个量） |
| `uche_trap_base` | `0`（:532） | 不查表；kgsl 后端读不到就用常量 `0x1fffffffff000ull` 兜底（`tu_knl_kgsl.cc:1828-1832`） | `adreno_a6xx.c:446-447`：`TRAP_BASE_LO=0xfffff000`、`HI=0x0001ffff` ⇒ `0x0001fffffffff000` | hw_init 写同一值（`GpuProbe.cpp:645`），DeviceInfo 填 `0x1fffffffff000ull`（:1047） | 无 | **确定 = `0x1fffffffff000`** |
| `chip_id` | `0x060500ff`（:528） | `GPUId(650)` 构造 = `(6<<24)\|(5<<16)\|(0<<8)\|0xff` = `0x060500ff`（`freedreno_dev_info.py:65-77`，重点是 :75）；`0xff` 是**通配 patch 位**（`freedreno_dev_info.c:40-44`） | `chipid` 取自 DT `qcom,chipid`（`adreno.c:838-840`）并原样上报为 `chip_id`（`adreno.c:2597`）；a650 组 `patchid=0`（`adreno-gpulist.h:1223`）、a650v2 `patchid=ANY_ID`（:1251）；**本机 DTS 的 `qcom,chipid` 原文不在可达树内** | `0x06050002`（`GpuProbe.cpp:1047`；出处标注"`DTS qcom,chipid`"，见 `drivers/A650Gmu/A650Gmu.h:21`、`package/Tb371fcGpu/A650Gmu.h:21`，GMU 侧也用它：`A650Gmu.c:93`、`GpuProbe.cpp:327`） | **表象冲突**：Mesa 表编码 ≠ 硬件值；两者对 Turnip 等价，见 §3.5 | **确定 = `0x06050002`**（协议面：ADRENO_CHIPID）；`0x…ff` 是 Mesa 表编码，不是硬件值 |

## 3. 逐字段详述

### 3.1 `gmem_bytes` → `0x120000`（确定）

`code_fact`

1. 上游 Mesa **设备表里没有 gmem_size 这个字段**：`freedreno_dev_info.py:45` 注释明说"the only differences are parameters queried from the kernel (like GMEM size)"；`GPUInfo.__init__` 的参数表（`freedreno_dev_info.py:94-125`）无 gmem_size。真实来源是内核查询：`tu_knl_drm_msm.cc:64-76`（`MSM_PARAM_GMEM_SIZE`）、`tu_knl_kgsl.cc:1846`（`KGSL_PROP_DEVICE_INFO` 的 `gmem_sizebytes`）。
2. vendor kernel 侧的两个 a650 core 条目都是 1152 KiB：`adreno-gpulist.h:1228`（`adreno_gpu_core_a650`，`.gmem_size = SZ_1M + SZ_128K, /* verified 1152kB */`）与 `adreno-gpulist.h:1257`（`adreno_gpu_core_a650v2`，同值同行注释）。kgsl 把该值原样上报（`adreno.c:2599-2600`：`.gmem_gpubaseaddr = 0`、`.gmem_sizebytes = adreno_dev->gpucore->gmem_size`）。
3. 我们现在注释里引用的 512K 属于 **a620** 组：`adreno-gpulist.h:1062`（`adreno_gpu_core_a620`，`.gmem_size = SZ_512K`，无 verified 注释）。原注释"a620/a650 组 .gmem_size = SZ_512K"是错的（code_fact：a650 组在 :1221-1245，gmem 在 :1228）。
4. 参考实测 `0x120000`（`GpuProbe.cpp:1047`）。

结论：**`0x120000`（1152 KiB）确定**。`512 KiB` 与 E2 直接矛盾，且无任何证据支持。

影响面（E5，见 §4）：`tu_knl_darwin.cc:2603` → `device->gmem_size` → `tu_device.cc:1720-1721` → `tu_pass.cc:766-767` 的 `pass->gmem_pixels`。

### 3.2 `ubwc_swizzle` → `6`（确定）

`code_fact`

1. A650 条目（`freedreno_devices.py:517-553`，`GPUId(650)` 在 :518，模板 `[a6xx_base, a6xx_gen3]` 在 :521，`highest_bank_bit = 16` 在 :531）**没有** `ubwc_swizzle=` 参数，因此取构造函数默认 `ubwc_swizzle = 0x6`（`freedreno_dev_info.py:138-139`，`class A6xxGPUInfo` 在 :130）。
2. 对照：同一文件里显式覆盖 `ubwc_swizzle = 0x7` 的只有一例（`freedreno_devices.py:285`，a5xx 段），A650 不在其中。
3. E4 交叉验证：Mesa 的 kgsl 后端对 `KGSL_UBWC_4_0` 映射 `bank_swizzle_levels = 0x6`（`tu_knl_kgsl.cc:1903-1907`）。
4. vendor kernel 没有 swizzle 字段可引：`adreno_a6xx.c:543-556` 只把 `highest_bank_bit` 折成 `NC_MODE_CNTL` 的 `lower_bit`/`upper_bit`（`bit = hbb - 13`），这条路径不导出 `ubwc_swizzle`。
5. 参考实测 `6`（`GpuProbe.cpp:1047-1048`，注释 :1044-1045 "swizzle levels 2 and 3, as Linux's default for every A6XX but the A610"）。

结论：**`6` 确定**。`0` 无任何来源（原注释"未确认（无实证来源）"现在有实证了）。

### 3.3 `macrotile_mode` → `1`（确定；此处有真实冲突，已裁定）

`code_fact`

1. A650 条目未覆盖 `macrotile_mode`，取默认 `1`（`freedreno_dev_info.py:139`）。Mesa 会按设备覆盖这个默认值——a630 `:427`、a640 `:462`、a680 `:497` 都显式写 `macrotile_mode = 0`，**A650 与 A660 保持 1**。所以我们原来注释"`bus_width = 32` ⇒ 4 通道 ⇒ macrotile 0"的推理与上游不符：同为 `bus_width = 32` 的 a640 Mesa 给 0、a650 给 1（`adreno-gpulist.h:887/912/937/1230` 的 `bus_width` 全是 32）。
2. E4 交叉验证：kgsl 后端 `KGSL_UBWC_4_0/5_0/6_0` → `macrotile_mode = FDL_MACROTILE_8_CHANNEL`（`tu_knl_kgsl.cc:1903-1907`）。
3. 参考实测 `1`（`GpuProbe.cpp:1047-1048`）。

**冲突点（code_fact）**：vendor kernel 在 `adreno_a6xx.c:519-538` 里把 DT `qcom,ubwc-mode` 折成 `mode`，只有 `KGSL_UBWC_1_0` 给 1，`UBWC_4_0` 给 0；同时这个 `mode` 被写进 `RB_NC_MODE_CNTL/TPL1_NC_MODE_CNTL/SP_NC_MODE_CNTL` 的 bit0（`adreno_a6xx.c:550-565`）。参考实现的 hw_init 照抄了这套（`GpuProbe.cpp:661`：`gw(0x8E08, 0x816)`，bit0=0），却在 DeviceInfo 里填 `macrotile_mode = 1`（:1047）。

`inference`（裁定依据，非源码事实）：这两者不是同一个量。Mesa 的 `macrotile_mode` 只喂 fdl 的 UBWC 布局/`fd6_tiled_memcpy`（`fd6_tiled_memcpy.cc:259`、`:981-1004`），而同一份 Mesa 的 kgsl 后端在 UBWC 4.0 上同时给出"内核 bit0=0"和"macrotile 8 通道"（`tu_knl_kgsl.cc:1903-1907` ↔ `adreno_a6xx.c:519-538`），说明内核那个 bit 不是 Mesa 的 macrotile 语义。故 E2 不能反驳 E1；E1+E4+E3 一致取 **1**。

残留风险（列为真机验证项）：`RBBM_NC_MODE_CNTL`（0x534）的复位值 1 我们只是转述参考实现的实测（`GpuProbe.cpp:1045` 注释、:688-694 的 `ucheRow()` 打印点），本次没有自己读该寄存器。

### 3.4 `uche_trap_base` → `0x1fffffffff000`（确定）

`code_fact`

1. vendor kernel hw_init 写 `A6XX_UCHE_TRAP_BASE_LO = 0xfffff000`、`_HI = 0x0001ffff`（`adreno_a6xx.c:446-447`；`WRITE_THRU_BASE` 同值 :448-449，`WRITE_RANGE_MAX = 0x0001ffffffffffc0` :444-445）⇒ 合成 `0x0001fffffffff000`。
2. Mesa 侧同一常量硬编码在 kgsl 后端兜底分支：`tu_knl_kgsl.cc:1828-1832`（注释 "It is known to be hardcoded to"）。
3. 参考实现 hw_init 写同一值（`GpuProbe.cpp:645` `gw64(0xE09, 0x0001fffffffff000ull)`），DeviceInfo 填 `0x1fffffffff000ull`（:1047）。
4. Turnip 直接消费该字段（`tu_knl_darwin.cc:2605`），并把它喂进内置 shader 缓存（`tu_device.cc:105`、`:2987`、`tu_builtin_cache.cc:45`）。

结论：**`0x1fffffffff000` 确定**。填 0 与硬件 hw_init 实际写入值不符。

### 3.5 `chip_id` → `0x06050002`（值确定；DTS 原文未确认）

`code_fact`

1. 协议面：ABI 注释写明该字段是 `ADRENO_CHIPID`（`package/Gpu/service/A650Abi.h:222`、参考 `drivers/Adreno650/NativeAdrenoABI.h:134` "e.g. 0x43050a01"）。kgsl 就是把它当"硬件/DT 的 chipid"上报的：`.chip_id = adreno_dev->chipid`（`adreno.c:2597`），而 `chipid` 来自 DT `qcom,chipid`（`adreno.c:838-840`）。
2. `0x060500ff` 是 **Mesa 设备表的编码**，不是硬件值：`GPUId.__init__` 在没给 chip_id 时按 `(core<<24)|(major<<16)|(minor<<8)|0xff` 合成（`freedreno_dev_info.py:65-77`），低字节 `0xff` 专门用作 patch 通配（`freedreno_dev_info.c:40-44` 的规则 (b)）。所以现值的 `ff` 是"通配符"，不是芯片 patch id。
3. Turnip 不靠精确 chip_id 匹配 A650：它在 `tu_knl_darwin.cc:2596-2598` 用高 3 字节自己算 `gpu_id`（`0x06050002` 与 `0x060500ff` 都算成 650），而 `dev_id_compare` 在两侧都有 gpu_id 时**只比 gpu_id**（`freedreno_dev_info.c:26-31`）。⇒ 换成硬件值不会掉出设备表（这也证伪了现注释里"错误值会让 gpu_id 算成 656"的说法——656 对应 `0x060800xx`，不是 `0x…ff`）。
4. vendor kernel 的 A650 两个 core 条目按 patch id 区分：`adreno_gpu_core_a650` patchid=0（`adreno-gpulist.h:1223`）、`adreno_gpu_core_a650v2` patchid=`ANY_ID`（:1251）；`ADRENO_CHIPID_PATCH(_id) = _id & 0xFF`（`adreno.h:39`）。`0x06050002` ⇒ core 6 / major 5 / minor 0 / **patch 2** ⇒ 命中 `a650v2`（`adreno-gpulist.h:1249-1272`，带 `ADRENO_PREEMPTION|ADRENO_ACD|ADRENO_LM`）。这与"本机是 a650v2 硅"自洽。
5. 参考实现两处独立注明 `A650_GMU_CHIP_ID 0x06050002u /* DTS qcom,chipid */`（`drivers/A650Gmu/A650Gmu.h:21`、`package/Tb371fcGpu/A650Gmu.h:21`），GMU 启动配置也用它（`GpuProbe.cpp:327`，`drivers/A650Gmu/A650Gmu.c:93` 把它当合法性校验），DeviceInfo 填同一值（`GpuProbe.cpp:1047`，注释 :1041）。

`inference`：Mesa 表编码与硬件值在 Turnip 里**等价可达**（都归约成 gpu_id 650）。因此本字段的取舍不是"能否工作"，而是"ABI 语义是否诚实"：ABI 字段名与参考实现的取值都指向硬件 chip id，且参考实现的 GMU 侧本来就要求 `0x06050002`。取 `0x06050002`。

**未确认项（明确列出）**：`0x06050002` 的最终出处是 DTS `qcom,chipid`，但
- 本仓 `dts/dagu.dts` 没有 GPU 节点/`qcom,chipid`（`dts/dagu.dts:101-116` 注释说明 `&gpu`/`&gmu`/`&gpu_smmu` 仍 disabled；全文件 grep 无 `chipid`）；
- vendor 内核树里唯一的 `qcom,chipid` 是别款 SoC（`arch/arm/boot/dts/qcom-apq8064.dtsi:1200`）；
- 参考仓 `upstream/` 只有 lock 文件，无 DTS 源。

⇒ 值 `0x06050002` 由"参考实现转述 + kgsl 上报语义 + patch 语义自洽"三方支撑，但**我没有读到 DTS 原文或硬件寄存器直读**。若要求"一手证据"，此项应视为"未确认（来源为参考实现转述）"。

## 4. Turnip 到底消费哪些字段（E5，`tu_knl_darwin.cc`）

取回点：`dw.info`（结构在 `:58`）由 `:289` `NativeAdrenoMethodGetDeviceInfo` 填充；`:2587` 起逐字段消费。

| DeviceInfo 字段 | 读取行 | 去向 | 实际用途 |
|---|---|---|---|
| `chip_id` | `:2595`、`:2596-2598`、`:2601` | `dev_id.chip_id`；`dev_id.gpu_id`（由高 3 字节算）；A740 特例比较 | 设备表匹配（`freedreno_dev_info.c:26-31`）、`VkPhysicalDeviceProperties.deviceID`（`tu_device.cc:1299`）、shader 缓存 UUID（`tu_device.cc:95-103`） |
| `gmem_bytes` | `:2603` | `device->gmem_size`（可被 `TU_GMEM` 覆盖） | `tu_device.cc:1720-1721` → `tu_pass.cc:766`、`:848` 的 `pass->gmem_pixels` / tile 预算；**不**用于编程 `UCHE_GMEM_RANGE`（Turnip 全树无该寄存器写入） |
| `gmem_base` | `:2604` | `device->gmem_base` | GMEM 地址基址：`tu_clear_blit.cc:1770`、`:6068`、`tu_cmd_buffer.cc:3037` |
| `uche_trap_base` | `:2605` | `device->uche_trap_base` | `tu_device.cc:105`（缓存 UUID）、`tu_device.cc:2987`、`tu_builtin_cache.cc:45`（内置 shader blob 键值） |
| `flags` | `:2607`（`:2673` 仅日志） | `device->has_set_iova`，**只取** `NativeAdrenoDeviceClientIova` 一位 | 客户端自选 BO 地址 |
| `va_start` | `:2608` | `device->va_start` | 客户端映射窗口起点 |
| `va_size` | `:2609` | `device->va_size` | 客户端映射窗口大小 |
| `highest_bank_bit` | `:2626` | `ubwc_config.highest_bank_bit` | `fdl6_get_bank_mask/shift`（`fd6_tiled_memcpy.cc:203-228`）、`tu_image.cc:1714-1717`、缓存 UUID（`tu_device.cc:1579-1584`） |
| `ubwc_swizzle` | `:2627` | `ubwc_config.bank_swizzle_levels` | 同上（`fd6_tiled_memcpy.cc:216-223` 决定 bank mask 位） |
| `macrotile_mode` | `:2628-2629` | `0→FDL_MACROTILE_4_CHANNEL`、非 0→`8_CHANNEL`（`freedreno_layout.h:438-443`） | `fd6_tiled_memcpy.cc:259`、`:981-1004`（tiled↔linear 复制的块偏移） |
| `ubwc_version` | **无读取** | — | Darwin 后端全树无 `info->ubwc_version`（仅 kgsl 后端 `tu_knl_kgsl.cc:1823` 有同名局部变量）。填 0 不影响任何路径 |
| `reserved` | **无读取** | — | 参考实现的发布侧只校验它为 0（`drivers/Adreno650/NativeAdrenoUserClient.cpp:370`）；Turnip 不读 |

补充事实：参考实现同样只校验不消费该结构的其余字段（`NativeAdrenoUserClient.cpp:370`：`info->reserved || !info->chip_id || !info->va_size` 一律 `kIOReturnBadArgument`）——所以 `chip_id` 不能填 0（我们现值/新值都非 0，OK）。

**结论**：12 个字段里 Turnip 实际读取 **10 个**；`ubwc_version`、`reserved` 无人读。故本次只改 5 个字段即可，不必为 `ubwc_version` 花精力（真要填，语义值是 4 = UBWC 4.0，`GpuProbe.cpp:1047`，但零消费方）。

## 5. 与既有报告的出入（只列事实差异）

1. `_work/reports/gpu-audit/metal-contract.md:116-127` 把我方值定位在 `A650Accelerator.cpp:1148-1164`。**该文件已不存在**（`git status`：`D package/Gpu/service/A650Accelerator.cpp`），赋值实际在 `A650Publish.cpp:528-545`（快照行号）。同报告里其他 `A650Accelerator.cpp:*` 引用（如 §4 的 :210-224）同样失效。
2. gmem 的影响面被两处报告放大：
   - `_work/reports/ref-compare.md:40` 写“给太小会下溢（`gmem->vpc_attr_buf_offset = gmemsize - size*num_ccu`）……过了这关也必炸”。**code_fact 不支持**：那句减法在 `fd6_gmem_cache.h:98-108`（`has_gmem_vpc_attr_buf` 分支，该 prop 仅在 a7xx_gen3 置位，`freedreno_devices.py:840`），另一处 `__calc_gmem_cache_offsets`（`fd6_gmem_cache.h:52-70`）只在 `chip == 8` 分支被调用（`:92-97`）。A650 走 `fd6_gmem_cache.h:109-113` 的末分支：`color_ccu_offset = gmemsize_bytes - color_cache_size_gmem; return gmemsize_bytes;`，不做 `- size*num_ccu`；按 a6xx_base 的 per-ccu 64 KiB × 3 CCU × QUARTER（`freedreno_devices.py:140-142`）= 48 KiB，`512 KiB - 48 KiB` 不下溢。
   - `metal-contract.md:119` 的“tile 预算错 → GMEM 渲染路径错误”方向正确，但 `gmem_size` 的唯一消费点是 `tu_pass.cc:766`、`:848` 的 `pass->gmem_pixels`（tile 尺寸）。正确表述：**值与硬件不一致（512 KiB vs 1152 KiB），修正后 tile 预算才与硬件一致**；报小了是保守（少用 GMEM、偏慢），报大了才会越界——不是“必炸”。
3. `metal-contract.md:118` 对 chip_id 的表述"0x…ff 不是硬件 ADRENO_CHIPID"结论正确，但理由应写成"Mesa 的 patch 通配编码"（`freedreno_dev_info.py:75`、`freedreno_dev_info.c:40-44`），而不是"Linux 实际值是 0x06050002"这种双值并列——两者不是同一坐标系。
4. 我方原注释（`A650Publish.cpp:526`）"错误值还会让 gpu_id 算成 656"：`0x060500ff` 算出的 gpu_id 是 650（`tu_knl_darwin.cc:2596-2598`），656 需要高 3 字节为 6/5/6。此说法与代码不符。

## 6. 未确认项汇总

| # | 事项 | 状态 |
|---|---|---|
| 1 | `chip_id = 0x06050002` 的 DTS 原文/寄存器直读 | **未确认**（仅参考实现转述，两处 `A650Gmu.h:21`） |
| 2 | 本机 `qcom,highest-bank-bit`（16）与 `qcom,ubwc-mode`（4）的 DTS 原文 | **未确认**（本仓 DTS 无 GPU 节点；沿用参考值；`highest_bank_bit=16` 不在本次五字段内，未改动） |
| 3 | `RBBM_NC_MODE_CNTL`(0x534) 复位值 | 未自行读取；仅参考实现 2026-10-24 实测记录（`GpuProbe.cpp:1045`） |
| 4 | 我方 GMU 侧 `A650_GMU_CHIP_ID`（`package/Gpu/gmu/A650GmuAdapter.cpp:168` 使用，`A650GmuColdStart.cpp:420-421` 折成 HFI chipid） | **未确认**：该宏在设备仓内无定义（全仓 grep 仅此一处使用点，`package/Gpu/include/`、`UniXNU/` 亦无），无法核对它与 `0x06050002` 是否同源 |

## 7. 补丁与复现

补丁：`_work/patches-proposed/devinfo.patch`（unified diff，头 `a/` `b/`，只改 5 处常量 + 附随注释）。应用：

```sh
# 行号随上游文件变动，先确认锚点仍在
grep -n "gInfo.info" package/Gpu/service/A650Publish.cpp
git apply --check _work/patches-proposed/devinfo.patch && git apply _work/patches-proposed/devinfo.patch
```

复现本次核定（只读）：

```sh
M=<设备仓>/UniXNU/.cache/mesa-work/src/freedreno
sed -n '517,553p' $M/common/freedreno_devices.py          # A650 条目
sed -n '65,77p;130,140p' $M/common/freedreno_dev_info.py   # GPUId 编码 + A6xxGPUInfo 默认
sed -n '2595,2630p' $M/vulkan/tu_knl_darwin.cc            # 消费点
sed -n '1886,1915p' $M/vulkan/tu_knl_kgsl.cc              # UBWC 版本→参数（E4）
K=/Users/lihaisong/Desktop/work/unixnu/refs/dagu/Xiaomi_Kernel_OpenSource/drivers/gpu/msm
sed -n '1221,1245p' $K/adreno-gpulist.h                   # a650 core 条目
sed -n '440,465p'    $K/adreno_a6xx.c                     # UCHE_TRAP_BASE / WRITE_RANGE
sed -n '2590,2602p'  $K/adreno.c                          # kgsl 上报 chip_id/gmem
R=/Users/lihaisong/Desktop/work/unixnu/refs/other/SM8250_UniXNU-tb371fc
sed -n '1041,1048p' $R/package/Tb371fcGpu/GpuProbe.cpp     # kDeviceInfo
sed -n '640,662p'   $R/package/Tb371fcGpu/GpuProbe.cpp     # hw_init 实测写入
```
