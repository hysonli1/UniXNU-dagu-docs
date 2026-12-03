# power-clock 模块审计报告（A650Power / A650GmuColdStart / A650GmuAdapter）

> 审计人：agent-9（对抗式、证据驱动、只读）
> 日期：2026-12-03
> 读取清单（全部亲自读过）：
> - 我方：`package/Gpu/power/A650Power.{cpp,h}`、`package/Gpu/gmu/A650GmuColdStart.cpp`、`package/Gpu/gmu/A650GmuAdapter.{cpp,h}`、`package/Gpu/core/GpuDevice.cpp`、`package/Gpu/core/GpuPlatformData.cpp`、`package/Gpu/board/a650/A650PlatformData.cpp`、`package/Gpu/cp/A650Cp.cpp`（仅 hw_init 段）、`package/Gpu/service/A650Accelerator.cpp`（仅 SetPriority 段）
> - feed kit（我方构建链接的实际电源实现）：`refs/dagu/UniXNU-sm8250-common/kits/Sm8250Platform/A650Gmu.c`、`A650GmuPower.c`
> - 参考实现：`refs/other/SM8250_UniXNU-tb371fc/package/Tb371fcGpu/GpuProbe.cpp`
> - msm 基准：`refs/dagu/Xiaomi_Kernel_OpenSource/drivers/gpu/msm/{adreno_a6xx_gmu.c, kgsl_gmu.c, kgsl_gmu.h, kgsl_hfi.c, kgsl_hfi.h, kgsl_gmu_core.h, adreno_a6xx.c, adreno.h, adreno.c}`
>
> 标注约定：**code_fact** = 读到的源码事实；**inference** = 推断（明确标注）。所有行号均为亲自读到。

---

## 1. 结论速览（top_issues，P0→P3）

本模块未发现 P0（当前启动路径单线程、无越界/竞态证据，且真机已验证 GMU 冷启动→GX→CP 自检）。以下按严重度：

| # | 级别 | 标题 | 一句话 |
|---|---|---|---|
| 1 | P1 | GMU AHB FENCE_RANGE 写入值与 msm 及本文件注释均不符 | 代码写 0x802800A0，注释与 msm 都是 0x80A008A0，缺 bit23/bit11 |
| 2 | P1 | setHwcg / RBBM_CLOCK_CNTL / SP 时钟编程整体缺失 | 参考实现实测：没有它 shader 不产出任何字/像素、UI 全零帧 |
| 3 | P1 | DDR 带宽投票两条路（GMU bw 表 + AP RSC TCS）均缺失 | msg30 的 bw 恒 0；参考实现默认开 AP 投票并实测帧率 38→44 |
| 4 | P1 | DCVS 运行时频率投票不存在：PowerGx 无调用方、SetPriority 只记账 | GPU 永远停在启动档；perf_index=0 被静默钳到 7 |
| 5 | P2 | 掉电路径不完整且从未被调用：CxOff 只清标志、GxOff 空、Stop() 只 delete | 无 CX GDSC/时钟/关 GX 的任何硬件动作 |
| 6 | P2 | OobSet(false) 语义与 kernel 不符且注释错误 | kernel oob_clear 写 HOST2GMU_INTR_SET BIT(31)，我们只清 GMU2HOST ack 锁存 |
| 7 | P2 | FW_INIT/HFI_CTRL 轮询预算 10 ms，msm 为 GMU_START_TIMEOUT=100 ms（10× 更紧） | 真机通过但无裕量 |
| 8 | P3 | 冷启动执行了 kernel 冷路径会跳过的 RSC 唤醒握手，函数内两条注释自相矛盾 | 与 kit/参考一致、真机工作，但语义偏离 msm 冷启动 |

其余 P3 级：死代码（LoadAndStartHfi / CleanRegion / RscInit / GxOn）、过时头文件注释（A650Power.h:5-8）、SptpracEnable 的论证错误（结论恰巧正确）、WaitFwInit 忽略 timeout_us 参数、OobSet(true) 缺少 HFI 协议完成态守卫。

---

## 2. 重点问题逐条回答

### 2.1 CX GDSC / GPUCC 时钟 / GX 上电的寄存器序列与 msm 对照

**CX GDSC（`gmu_enable_gdsc`，msm `kgsl_gmu.c:1465-1476`）**
- msm：`regulator_enable(gmu->cx_gdsc)` → RPMh 投 CX 电源轨 + 内核 clk 驱动做 votable GDSC toggle（清 SW_COLLAPSE、轮询 GDS_HW_CTRL）。
- 我们：`A650Power::CxOn()`（`A650Power.cpp:44-57`）调 kit `A650GpuBringup(mode 3)`（`A650Power.cpp:51`）。kit 的实现（`A650GmuPower.c:193-222`）只做 GDSCR 清 SW_COLLAPSE（:204）→ 等 1 us → 轮询 `GDS_HW_CTRL` PWR_ON（:213），**不做任何 AP 侧 RPMh CX 电源轨投票**。分类②：GDSC toggle 语义与 msm clk 驱动一致，但 msm 的 `regulator_enable` 隐含的 CX 轨 RPMh 投票我们没有（参考实现同样没有，见 2.2）。

**GPUCC/GCC 时钟（`gmu_enable_clks`，msm `kgsl_gmu.c:1417-1443`）**
- msm：`clk_set_rate(clks[0], GMU_FREQUENCY=200 MHz)`（`kgsl_gmu.h:12`）+ 逐个 `clk_prepare_enable`。
- 我们：`A650Power::ClocksOn()`（`A650Power.cpp:86-92`）→ kit `A650GmuClocksEnable`（`A650GmuPower.c:359-437`）：GCC GPLL0 投票 → `gpu_cc_gmu_clk_src` RCG2 编程（sel 6 = GPLL0，hid 2 = /1.5 → 300/1.5 = **200 MHz**，:384）→ 5 个分支 CBCR 使能 + 轮询 CX_GMU CLK_OFF 清除（:398-403）。随后 `A650Power::EnableGpuMemBranches()`（`A650Power.cpp:58-85`）再补 `GCC_GPU_MEMNOC_GFX`（kit 已使能，重复写但幂等）与 `GCC_GPU_SNOC_DVM_GFX`。分类②：频率与分支集合等价（cfg_ahb + memnoc + snoc_dvm + ddrss_axi + cx_gmu + cxo + ahb 全部覆盖），但用裸寄存器写代替时钟框架；MEMNOC 被 kit 与 A650Power 各使能一次（`A650GmuPower.c:403` 与 `A650Power.cpp:66-73`）。

**GX 上电（对照 `a6xx_gmu_oob_set`，`adreno_a6xx_gmu.c:598-637` 与 HFI msg30）**
- msm HFI 平台：GX 由 GMU 固件在收到 `H2F_MSG_GX_BW_PERF_VOTE`（id=30，`kgsl_hfi.h:172`，结构 `kgsl_hfi.h:388-393`：`{ack_type, freq, bw}`）后自己拉起；`oob_gpu` 握手（`adreno.c:2147/2404`）用于 perfcounter/stop 保活，不是 GX 上电本身。内核投票：`gmu_dcvs_set`（`kgsl_gmu.c:504-555`），`ack_type=DCVS_ACK_BLOCK(1)`（`kgsl_hfi.h:67`），`freq = num_gpupwrlevels - pwrlevel - 1`，`bw = bus_level`。
- 我们：`A650GmuAdapter::OobSet(true)`（`A650GmuColdStart.cpp:675-757`）＝ msg30 投 `{1, perf, 0}`（:697-698）→ HOST2GMU bit30（:706-707）→ 轮询 GMU2HOST bit31 ack（最多 10000×100 us=1 s，:712-726，比 kit 的 100 次×100 us 宽 10 倍，注释记载 GX 爬坡实测超过 10 ms）→ 清 ack 锁存 → 读 SPTPRAC_PWR_CLK_STATUS 确认 `GX_HM_GDSC_POWER_OFF|GX_HM_CLK_OFF`（0xc0，:88）已清（:741-757）。分类②：与 kit `A650GmuPowerGx`（`A650Gmu.c:354-373`）逐条等价（真机已验证），比 msm 多了显式 OOB 握手——kit 注释引 vendor 二进制 `a6xx_gmu.c:255-300` 说明 OOB_GPU_SET 即上电请求，属 A650 固件契约内做法。
- **与 msm 不同点**：我们没有 msm 上电时的 `A6XX_GBIF_HALT=0`（`adreno_a6xx_gmu.c:381-386`，`adreno_has_gbif` 时在 CM3 释放前写）。我们改在 GX 上电后的 CP hw_init 清（`A650Cp.cpp:220-223` 写 `GBIF_HALT=0`/`RBBM_GBIF_HALT=0`），注释明确理由（GX 未上电时该空间不可访问，`A650GmuColdStart.cpp:502-505`），与参考实现位置一致（`GpuProbe.cpp:631-632`）。分类②，且有真机自检背书。

### 2.2 参考实现的 rpmhVoteDdr（DDR 带宽投票）与 sptprac

**DDR 带宽投票：两条路我们都没有。**
- 参考实现有两套（`GpuProbe.cpp`）：
  1. **GMU 侧**：boot-arg `tb371fc-gpu-bw` 设 kit 全局 `A650GmuDdrVote`（:328-332），使 `A650GmuBuildStartup` 建 2 级 bw 表（`A650Gmu.c:399-407`），msg30 的 bw 字段随之为 1。参考默认**关**（实测无用：帧时间与 scanout copy 不变，:329-330）。
  2. **AP 侧**：`rpmhVoteDdr()`（`GpuProbe.cpp:387-460`）直接写 apps RSC（0x18220000）active TCS0：MC0/SH0 `vote_x=vote_y=0x3fff`、ACV bit3。boot-arg `tb371fc-ddr-vote` 默认**开**，gxOn 后调用（:462）。参考实测（:378-385）：无投票时 DDR 整场停在 1555 MHz；投票后 scanout copy 2.69→1.66 ms、全屏 2.40→1.91 ms、帧率 38→44 fps。
- 我们：`OobSet` 的 vote 硬编码 `{1, perf, 0}`（`A650GmuColdStart.cpp:698`），bw 恒 0（bw 表只有 "off" 级）；`package/Gpu` 全树无 `A650GmuDdrVote` 赋值（grep 0 命中）；全树无 0x18220000 / RSC TCS / rpmhVoteDdr 等价物（grep 0 命中）。**code_fact + inference（后果）**：GPU 内存流量只能吃系统遗留 DDR 档位——与参考实测的 1555 MHz 场景相同。分类①，P1。

**sptprac**
- msm：`a6xx_gmu_fw_start` 在 `idle_level < GPU_HW_SPTP_PC` 时调 `a6xx_gmu_sptprac_enable`（`adreno_a6xx_gmu.c:1148-1153`）；`GPU_HW_ACTIVE=0 < GPU_HW_SPTP_PC=2`（`kgsl_gmu_core.h:80-81`）**恒成立**，但函数内部被 `adreno_has_sptprac_gdsc` 挡回——该特性只对 a630/a615 家族为真（`adreno.h:1792-1797`），a650 为假（`adreno_a6xx_gmu.c:770-772` 直接 return 0）。**code_fact**：a650 上 kernel 最终不写任何 sptprac 寄存器。
- 我们：`SptpracEnable()` 是显式 no-op（`A650GmuColdStart.cpp:541-550`），结果与 msm 等价。但注释的论证是错的——它说 "idle_level = ACTIVE → kernel 这条路也不走 SPTPRAC"，实际上 kernel 会进入该分支、是被 `sptprac_gdsc` 特性挡掉的。分类②（结果等价，理由错误），P3 文档问题。

### 2.3 setHwcg（硬件时钟门控）是否缺失、缺失的后果

**整体缺失，且参考实现记录了缺失的硬件后果。**
- msm：`a6xx_hwcg_set`（`adreno_a6xx.c:285-342`）：GMU AO CGC MODE/DELAY/HYST + GMU CX WFI_CONFIG（GMU 侧门控）→ 关 SP 时钟（SPTPRAC_CLOCK_CONTROL bit0）→ 写 hwcg 寄存器表（a650 49 项）→ 开 SP 时钟 → `RBBM_CLOCK_CNTL = 0x8aa8aa82`。在 `a6xx_start` 路径被调用（`adreno_a6xx.c:428`）。
- 参考实现：`setHwcg()`（`GpuProbe.cpp:608-630`）完整移植该序列（GPU 侧：SP 时钟开关 + 49 项表 + RBBM_CLOCK_CNTL），**并实测记录缺失后果**（`GpuProbe.cpp:610-612`）："Without it nothing that runs a shader wrote anything：compute shader wrote no word and its triangle no pixel，and the UI's frames were all zero"。boot-arg `tb371fc-gpu-hwcg=0` 写零（门控关、时钟跑）也能工作——即起决定作用的是 SP 时钟切换 + `RBBM_CLOCK_CNTL=0x8aa8aa82` 顶层使能，而不只是门控值本身。
- 我们：`package/Gpu` 全树 grep 无 `hwcg`/`0x00ae`（RBBM_CLOCK_CNTL）/`0x00b0`（SP0_CNTL）/`8aa8aa82` 任何命中；`A650Cp::HwInit()`（`A650Cp.cpp:213-234`）只有 GBIF halt 清零、CP_MEM_POOL_SIZE、ROQ 阈值、CP_AHB_CNTL、CP_APRIV、RBBM_INT0_MASK。**code_fact**。**inference（后果，有参考实测背书）**：当前只验证到 CP 消费 ring/CP_MEM_WRITE（不跑 shader），一旦进入真实渲染路径，SP 时钟/RBBM_CLOCK_CNTL 未编程将复现参考的"shader 全零"现象。分类①，P1。

### 2.4 DCVS/频率投票（A650GmuAdapter 是否只有冷启动一条路径）

**是，只有冷启动一条路径，且启动档位本身可疑。**
- 运行时投票入口 `A650GmuAdapter::PowerGx`（`A650GmuAdapter.cpp:275-280`）**全仓无生产调用方**（grep 仅定义+声明+测试 mock）；`A650Power::GxOn` 恒 `Unsupported`（`A650Power.cpp:100-103`）；`SetPriority` 只记录不投票（`A650Accelerator.cpp:635-642`，注释自认"我们还没有 DVFS 投票"）。对照 msm：每次 `kgsl_clk_set_rate`/`kgsl_bus_scale_request` 都走 `gmu_dcvs_set`（`kgsl_pwrctrl.c:234/259` → `kgsl_gmu.c:504-555`）+ devfreq 调速器。
- 唯一一次投票在 `OobSet(true)`（`A650GmuColdStart.cpp:697-698`）：`perf = (data_.perf_index >= 1 && <= 7) ? data_.perf_index : 7`。生产板级数据 **从未设置 `perf_index`**（`A650PlatformData.cpp:22-84` 无该字段赋值，`GpuPlatformData d{}` 零初始化 → 0），于是静默钳到 **7**。而 `GpuPlatformData::ValidateFirmware`（`GpuPlatformData.cpp:14-21`）要求 `1 <= perf_index <= gfx_count`——生产数据会挂掉自己的校验（该校验当前也无生产调用方）。**code_fact**。**inference**：无论 perf=7 是 670 MHz 顶档（kit 表 `A650Gmu.c:379` 升序：idx7=670 MHz，与 Linux `freq = num - pwrlevel - 1` 语义一致）还是参考注释所称的底档（`GpuProbe.cpp:448` 称 perf=1 才是顶档，两者矛盾未解），结果是 GPU 永久锁在启动档、无任何热/负载调节。分类①+③，P1。

### 2.5 掉电路径（ShutDown/CX off）是否完整、是否真的被调用

**不完整，且从未被调用。**
- `A650Power::CxOff()` 只把 `cx_on_` 置 false（`A650Power.cpp:107`），无 GCC/GPUCC 任何反向操作；`GxOff()` 是空函数（`A650Power.cpp:105`）。
- `GpuDevice::Stop()`（`GpuDevice.cpp:268-280`）逐层 `delete`，**不调用** `CxOff/GxOff/OobSet(false)/gmu 停止` 中的任何一个；`DaguGpuEntry.cpp` 的 ctx/smr 路径（:150-153 等）同样只停 SMMU、放内存，不回退电源。
- `A650GmuAdapter::OobSet(false)`（`A650GmuColdStart.cpp:676-682`）全仓无调用方，且语义有错（见 §4 问题 6）。
- 对照 msm：`gmu_disable_clks`（`kgsl_gmu.c:1446-1462`）逐个关时钟、`gmu_disable_gdsc`（`kgsl_gmu.c:1487-1490`）关 CX GDSC；GMU 掉电有完整 slumber 序列（`a6xx_gmu_suspend`，`adreno_a6xx_gmu.c:1320-1330` 起：sptprac_disable → rpmh 投票收敛 → FENCE 清 → SYSRESET=1 → RBBM_SW_RESET → GX GDSC 处理）。分类①+③，P2（当前内核驱动常驻不卸载，实际影响低；接口 `GpuPower::CxOff/GxOff` 的存在给出"已实现掉电"的假象）。

---

## 3. 三分类明细

### ① 他们有我们没有
| 项 | 参考/msm 证据 | 我方缺失证据 |
|---|---|---|
| AP 侧 DDR RSC TCS 投票（rpmhVoteDdr） | `GpuProbe.cpp:387-460`（默认开，:462 调用） | 全树无 0x18220000/RSC/TCS 命中 |
| GMU 侧 bw 表二级投票 | `GpuProbe.cpp:328-332`、`A650Gmu.c:399-407` | `package/Gpu` 无 `A650GmuDdrVote` 赋值，bw 恒 0（`A650GmuColdStart.cpp:698`） |
| setHwcg（SP 时钟切换 + 49 项表 + RBBM_CLOCK_CNTL=0x8aa8aa82） | `GpuProbe.cpp:608-630`、`adreno_a6xx.c:285-342` | 全树无 0x00ae/0x00b0/8aa8aa82 命中；`A650Cp.cpp:213-234` 无时钟编程 |
| 运行时 DCVS（频率/带宽投票路径） | `kgsl_gmu.c:504-555`（gmu_dcvs_set） | `PowerGx` 无调用方；`GxOn` 恒 Unsupported；`A650Accelerator.cpp:635-642` 自认无 DVFS |
| 掉电路径（关时钟/CX GDSC/GX slumber） | `kgsl_gmu.c:1446-1490`、`adreno_a6xx_gmu.c:1320-1345` | `CxOff` 只清标志（`A650Power.cpp:107`）、`GxOff` 空（:105）、`Stop()` 只 delete（`GpuDevice.cpp:268-280`） |
| GMU AO CGC / WFI 门控（GMU 侧 HWCG） | `adreno_a6xx.c:297-307` | 全树无 GMU CGC 寄存器命中 |
| CX/MX 电源轨 AP 侧 RPMh 投票（regulator_enable 隐含） | `kgsl_gmu.c:1472`（cx_gdsc regulator） | kit 只做 GDSCR toggle（`A650GmuPower.c:193-222`），无 RPMh 轨投票 |

### ② 我们做了但方式不同
| 项 | 说明 | 证据 |
|---|---|---|
| CX GDSC | msm 走 regulator→RPMh→clk 驱动 toggle；我们 kit 直接写 GDSCR/HW_CTRL（toggle 语义一致，轨投票缺失） | `A650GmuPower.c:193-222` vs `kgsl_gmu.c:1465-1476` |
| GMU 时钟 | msm 时钟框架；我们裸 RCG2 编程（200 MHz 等价，sel6/hid2） | `A650GmuPower.c:359-437` vs `kgsl_gmu.c:1417-1443`（`kgsl_gmu.h:12`） |
| GX 上电 | msm 只发 msg30 靠固件拉 GX；我们 msg30 + 显式 OOB bit30/31 握手 + SPTPRAC 状态确认（kit 同款，真机验证） | `A650GmuColdStart.cpp:675-757` vs `kgsl_gmu.c:504-555` |
| GBIF_HALT 清零时机 | msm 在 CM3 释放前（CX 即可访问）；我们在 GX 上电后 hwInit 清（注释给理由，参考同款） | `adreno_a6xx_gmu.c:381-386` vs `A650Cp.cpp:220-223`/`A650GmuColdStart.cpp:502-505`/`GpuProbe.cpp:631-632` |
| GX ack 轮询预算 | 我们 1 s（10000×100 us），宽于 kit 的 10 ms 与 msm 的 GPU_START_TIMEOUT（100 ms）——为真实爬坡留裕量 | `A650GmuColdStart.cpp:712-726` |
| RSC 唤醒握手 | 冷启动也执行 REQ=BIT(1)→ACK→busy→REQ=0；msm 冷路径因 SLEEP_SEQ_DONE 未置位直接 return（`adreno_a6xx_gmu.c:449-451`）。与 kit/参考一致、真机工作 | `A650GmuColdStart.cpp:287-330` |
| sptprac | 显式 no-op；msm 由 `sptprac_gdsc` 特性（a650 无）挡回——结果等价，我们注释论证错误 | `A650GmuColdStart.cpp:541-550` vs `adreno_a6xx_gmu.c:770-772`/`adreno.h:1792-1797` |
| 多分支时钟使能 | kit 5 分支 + `A650Power::EnableGpuMemBranches` 补 SNOC_DVM（MEMNOC 重复使能，幂等） | `A650GmuPower.c:398-403`、`A650Power.cpp:58-85` |

### ③ 我们做错了
| 项 | 错误 | 证据 |
|---|---|---|
| AHB FENCE_RANGE 值 | 代码写 `(1<<31)\|(0xA<<18)\|0xA0 = 0x802800A0`；本文件上一行注释与 msm 宏都是 `0x80A008A0`（缺 bit23/bit11）。注释明说 vendor 二进制立即数 0x80A008A0，代码却算成另一个值 | `A650GmuColdStart.cpp:76-77` vs `adreno_a6xx_gmu.c:1024`；kit 同错 `A650Gmu.c:33` |
| OobSet(false) 语义 | 只写 GMU2HOST_INTR_CLR bit31（清 ack 锁存）；msm `a6xx_gmu_oob_clear` 写 **HOST2GMU_INTR_SET BIT(31)**（向固件释放 OOB）。注释"kernel 的 oob_clear 只清 GMU2HOST 的 check 位"与源码不符 | `A650GmuColdStart.cpp:677-682` vs `adreno_a6xx_gmu.c:643-660` |
| 生产板级数据 perf_index=0 | 从未赋值，被 `OobSet` 静默钳到 7；同时违反自家 `ValidateFirmware` 的 `1..gfx_count` 约束（该校验无生产调用方，等于数据与契约脱钩） | `A650PlatformData.cpp:22-84`（无赋值）、`A650GmuColdStart.cpp:697`、`GpuPlatformData.cpp:19` |
| 函数内注释自相矛盾 | `RscPdcInit` 先论证"冷启动**不做** RSC 唤醒、做了会把 RSC 留在错误状态（旧 kit 记过 timeout）"，随后代码照样执行完整唤醒握手并注释"参考项目执行完整" | `A650GmuColdStart.cpp:287-299` vs :299-320 |
| 轮询预算 10× 偏紧 | FW_INIT/HFI_CTRL 均 `kPollBudget=100 × 100 us = 10 ms`；msm 两处都是 `GMU_START_TIMEOUT=100 ms` | `A650GmuColdStart.cpp:83/525/559` vs `adreno_a6xx_gmu.c:292-293/393-401/441-444` |

---

## 4. 逻辑缺陷 / 冗余 / 架构（对抗式）

1. **死代码（P3，code_fact）**：`A650GmuAdapter::LoadAndStartHfi`（`A650GmuAdapter.cpp:253-263`）无调用方（接口 `Gmu.h:33` 仍声明）；`CleanRegion`（:265-273）无调用方；`A650Power::RscInit` 恒 `Unsupported`（`A650Power.cpp:94-97`）无调用方；`GxOn` 恒 `Unsupported`（:100-103）无调用方。头文件注释已与实现脱节：`A650Power.h:7-8` 声称 "RscInit → the RSC/RSCC wake is inside A650GmuLoadAndStartHfi"（该函数已死）与 "GxOn/GxOff → A650GmuPowerGx, wired in M4"（实际恒 Unsupported）。
2. **GX/OOB 语义双份（P3，code_fact）**：`A650GmuAdapter::OobSet` 自实现 GX 上电（`A650GmuColdStart.cpp:675-757`），kit `A650GmuPowerGx`（`A650Gmu.c:354-373`）仍存在且被死代码 `PowerGx` 引用；`ARCHITECTURE.md:159` 所称 "Gmu::OobSet（恒 Unsupported）" 已过时（现在反而是 OobSet 真干活、PowerGx 死路）。kit 注释还记载了 `A650GmuPowerGx` 捆绑 OOB 的已知缺陷（重投票会等一个永远不会来的 ack，`A650Gmu.c:336-343`）——若未来有人"接上" PowerGx 会踩这个坑。
3. **OobSet(true) 缺少 HFI 协议完成态守卫（P3）**：kit `A650GmuPowerGx`/`A650GmuSetFreq` 都先查 `d->startup.completed`（`A650Gmu.c:345/360`）；我们直接 `AdrenoHfiExchange`，无 `hfi_started_`/poisoned 检查。当前唯一调用点 `GpuDevice::StartGmu`（`GpuDevice.cpp:185`）恰好跟在 `StartColdBoot` 之后，顺序安全；**inference**：若未来重排调用顺序则对零初始化 HFI 状态机发消息。
4. **WaitFwInit 忽略参数（P3）**：`(void)timeout_us;`（`A650GmuColdStart.cpp:489`），调用方传 100000 无效，实际预算被 `kPollBudget` 固定。
5. **失败路径可回滚性**：`StartColdBoot` 各阶段失败都会 `ResetAfterFailure()`（`A650GmuAdapter.cpp:222-238` 调用链），回滚=SYSRESET 复位（`A650GmuColdStart.cpp:140-147`）——与 msm `reset_after_failure` 语义一致。但 `OobSet(true)` 失败（如 ack 超时）**不会**清 HOST2GMU bit30 或投任何补偿（对比 msm `a6xx_gmu_gfx_rail_on` 失败时 `a6xx_gmu_oob_clear(oob_boot_slumber)`，`adreno_a6xx_gmu.c:1145-1147`），GMU 会一直挂着一个未应答的 OOB 请求。P3。
6. **依赖方向**：`A650Power` 反向依赖 feed kit（`A650GpuBringup`/`A650GmuClocksEnable` 都是 kit C 接口），而 `A650GmuAdapter` 又自己实现了 GMU 侧全套寄存器序列——同一"电源-时钟"职责被拆在 kit C 层 + A650Power + A650GmuColdStart 三层，且 GX 上电在 adapter 里、CX/时钟在 power 里，模块边界按"kit 窗口"而非"电源域"切分。**inference**：后续做掉电路径时容易再次产生第三份重复实现。

---

## 5. 缺失的系统节点（方向③，本模块范围）

1. **DDR 带宽投票节点**：AP 侧 RSC TCS 投票（参考 `rpmhVoteDdr`，`GpuProbe.cpp:387-460`，默认开）或 GMU bw 表二级（`A650Gmu.c:399-407`）——二选一或都做，当前两者皆无，GPU 吃系统遗留 DDR 档（参考实测 1555 MHz 上限）。
2. **DCVS 投票节点**：`Gmu::PowerGx` 到服务层/`SetPriority` 的接线（msm 等价物是 `gmu_dcvs_set`+devfreq，`kgsl_gmu.c:504-555`）；需要先决定 perf 索引语义（kit 表 idx7=670 MHz vs 参考注释称 idx1=顶档，`A650Gmu.c:379` vs `GpuProbe.cpp:448` 矛盾）。
3. **时钟门控编程节点**：setHwcg 等价物（SPTPRAC_CLOCK_CONTROL 切换 + a650 49 项 hwcg 表 + `RBBM_CLOCK_CNTL=0x8aa8aa82`），放 GX 上电后、CP/SQE 启动前的 hwInit（参考 `GpuProbe.cpp:608-630`，缺失后果实测于 :610-612）。
4. **掉电/回滚节点**：CxOff/GxOff/OobSet(false) 的硬件实现 + `GpuDevice::Stop()` 接线（对照 `kgsl_gmu.c:1446-1490` 关时钟/关 CX GDSC；`adreno_a6xx_gmu.c:1320-1345` slumber 序列）。
5. **启动频率策略节点**：`perf_index` 板级赋值（当前恒 0 被钳到 7）与 `ValidateFirmware` 的接入（当前校验无调用方，`GpuPlatformData.cpp:14-21`）。
6. **GMU 侧门控节点**（次要）：AO CGC MODE/DELAY/HYST + WFI_CONFIG（`adreno_a6xx.c:297-307`）——省电向，非正确性。

---

## 6. 与共享上下文（gpu-audit-context.md）的冲突点

无事实冲突。上下文"已确证事实"中"GMU 冷启动（fw_init=0x100）→ GX → CP 消费 ring → CP_MEM_WRITE 自检"与本模块源码路径一致（`GpuDevice::StartGmu` :161-188 = CX→时钟→SMMU→冷启动→OobSet(true)）。
补充两点上下文未覆盖的事实（code_fact）：①上下文"SetPriority 只记账"的根因在本模块——`PowerGx` 全仓无调用方、`GxOn` 恒 Unsupported；②上下文"hwInit 只到 CP 启动"在电源-时钟维度上表现为 setHwcg/RBBM_CLOCK_CNTL 整体缺失（参考实测后果：shader 零产出）。

---

## 7. 证据表（关键 file:line 索引）

### 我方
| 文件:行 | 内容 |
|---|---|
| A650Power.cpp:44-57 | CxOn → kit A650GpuBringup(mode 3)，have_windows=0xFF |
| A650Power.cpp:58-85 | EnableGpuMemBranches：MEMNOC+SNOC_DVM CBCR，1000×10us 轮询 |
| A650Power.cpp:86-92 | ClocksOn = A650GmuClocksEnable + EnableGpuMemBranches |
| A650Power.cpp:94-103 | RscInit/GxOn 恒 Unsupported |
| A650Power.cpp:105/107 | GxOff 空 / CxOff 只清标志 |
| A650Power.h:5-8 | 过时注释（RscInit/GxOn-GxOff 描述与实现不符） |
| A650GmuColdStart.cpp:76-77 | FENCE_RANGE 注释 0x80A008A0 vs 代码 0x802800A0 |
| A650GmuColdStart.cpp:83 | kPollBudget=100（×100 us=10 ms） |
| A650GmuColdStart.cpp:287-299 | 注释：冷启动不应做 RSC 唤醒（引 msm SLEEP_SEQ_DONE 早退） |
| A650GmuColdStart.cpp:299-320 | 代码：照样执行 REQ=BIT(1)→ACK→busy→REQ=0 |
| A650GmuColdStart.cpp:421-447 | BootCm3 12 寄存器（含 FENCE_RANGE、0x9c40400、RPMH_CTRL\|0xf11） |
| A650GmuColdStart.cpp:489 | WaitFwInit 忽略 timeout_us |
| A650GmuColdStart.cpp:497-505 | GBIF_HALT 不在 CM3 释放前清（注释给理由） |
| A650GmuColdStart.cpp:525/559 | FW_INIT / HFI_CTRL 轮询预算 10 ms |
| A650GmuColdStart.cpp:541-550 | SptpracEnable no-op（论证理由有误） |
| A650GmuColdStart.cpp:675-682 | OobSet(false)：只清 GMU2HOST ack 锁存，注释与 kernel 不符 |
| A650GmuColdStart.cpp:695-698 | perf 钳位（默认 7）、vote={1,perf,0}（bw 恒 0） |
| A650GmuColdStart.cpp:706-757 | OOB bit30→ack bit31（1 s 预算）→SPTPRAC 0xc0 检查 |
| A650GmuAdapter.cpp:253-273 | LoadAndStartHfi / CleanRegion（无调用方） |
| A650GmuAdapter.cpp:275-280 | PowerGx → kit A650GmuPowerGx（无调用方） |
| GpuDevice.cpp:185/268-280 | OobSet(true) 唯一调用点；Stop() 只 delete 不关电 |
| GpuPlatformData.cpp:14-21 | ValidateFirmware 要求 perf_index∈[1,gfx_count]（无生产调用方） |
| A650PlatformData.cpp:22-84 | 板级数据无 perf_index 赋值（恒 0）；bcm=0x50000/0x50004/0x5007c/0x50074 |
| A650Cp.cpp:213-234 | hw_init：GBIF_HALT 清零等，无任何时钟门控编程 |
| A650Accelerator.cpp:635-642 | SetPriority 只记账，自认"还没有 DVFS 投票" |

### kit（feed，我方构建链接）
| 文件:行 | 内容 |
|---|---|
| A650GmuPower.c:193-222 | mode 3：CX GDSCR 清 SW_COLLAPSE + 轮询 GDS_HW_CTRL |
| A650GmuPower.c:359-437 | A650GmuClocksEnable：GPLL0 投票、RCG2 200 MHz、5 分支 |
| A650Gmu.c:32-33 | RPMH_CTRL_VOTES=0xf11；FENCE_RANGE=0x802800A0（同错） |
| A650Gmu.c:230-243 | phase 5 寄存器序列（与我们 BootCm3 相同） |
| A650Gmu.c:328-333 | A650GmuDdrVote 全局（我方全树无赋值） |
| A650Gmu.c:336-343 | A650GmuPowerGx 捆绑 OOB 的已知缺陷记载 |
| A650Gmu.c:354-373 | A650GmuPowerGx（msg30+OOB 握手，真机验证版） |
| A650Gmu.c:399-407 | bw 表：A650GmuDdrVote=0 时只有 "off" 一级 |

### 参考实现
| 文件:行 | 内容 |
|---|---|
| GpuProbe.cpp:328-332 | tb371fc-gpu-bw → A650GmuDdrVote（默认关，实测无用） |
| GpuProbe.cpp:375-385 | 无投票时 DDR 停 1555 MHz；AP 投票的实测收益 |
| GpuProbe.cpp:387-460 | rpmhVoteDdr：apps RSC active TCS0，MC0/SH0 0x3fff+ACV bit3 |
| GpuProbe.cpp:462 | gxOn 后调 rpmhVoteDdr |
| GpuProbe.cpp:590-606 | kHwcg 49 项（Linux v6.6 a650_hwcg） |
| GpuProbe.cpp:608-630 | setHwcg：SP 时钟切换+表+RBBM_CLOCK_CNTL |
| GpuProbe.cpp:610-612 | 无 setHwcg 实测：shader 零产出、UI 零帧 |
| GpuProbe.cpp:631-632 | hwInit 里清 GBIF_HALT/RBBM_GBIF_HALT（GX 上电后） |

### msm 基准
| 文件:行 | 内容 |
|---|---|
| adreno_a6xx_gmu.c:292-293 | GMU_START_TIMEOUT=GPU_START_TIMEOUT=100 ms |
| adreno_a6xx_gmu.c:313-355 | a6xx_gmu_power_config（SYS_BUS/ICACHE/DCACHE=1、0x9C40400、RPMH_CTRL\|RPMH_ENABLE_MASK） |
| adreno_a6xx_gmu.c:363-401 | a6xx_gmu_start（BABEFACE 逻辑、GBIF_HALT=0 :381-386、CP_RESP=log_wptr_retention :388-389、释放+100 ms 轮询） |
| adreno_a6xx_gmu.c:441-455 | HFI_CTRL_INIT + rpmh_power_on_gpu 的 SLEEP_SEQ_DONE 早退（:449-451） |
| adreno_a6xx_gmu.c:598-660 | a6xx_gmu_oob_set（bit30 req/bit31 ack）/oob_clear（写 HOST2GMU_INTR_SET BIT(31)） |
| adreno_a6xx_gmu.c:763-790 | sptprac_enable（被 has_sptprac_gdsc 挡回 :770-772） |
| adreno_a6xx_gmu.c:1024 | GMU_FENCE_RANGE_MASK=((0x1<<31)\|((0xA<<2)<<18)\|(0x8A0))=0x80A008A0 |
| adreno_a6xx_gmu.c:1048-1153 | a6xx_gmu_fw_start 全序（FENCE :1099-1100、chipid :1135、log_info :1139-1143、sptprac 条件 :1148-1153） |
| kgsl_gmu.h:12/37/41-47 | GMU_FREQUENCY=200 MHz；MIN_BW=BIT(12)；RPMH_ENABLE_MASK=0xF11 |
| kgsl_gmu.c:504-555 | gmu_dcvs_set（msg30 {ACK_BLOCK, freq, bw}） |
| kgsl_gmu.c:1417-1490 | gmu_enable_clks / gmu_disable_clks / gmu_enable_gdsc / gmu_disable_gdsc |
| kgsl_hfi.h:66-67/172/388-393 | DCVS_ACK_BLOCK=1；H2F_MSG_GX_BW_PERF_VOTE=30；vote 结构 {hdr,ack,freq,bw} |
| kgsl_gmu_core.h:80-84 | GPU_HW_ACTIVE=0 < GPU_HW_SPTP_PC=2 |
| adreno_a6xx.c:285-342/428 | a6xx_hwcg_set 全序（GMU CGC、SP 时钟切换、表、RBBM_CLOCK_CNTL） |
| adreno.h:1792-1797 | has_sptprac_gdsc 仅 a630/a615 家族 |

---

*报告完。审计全程只读，未修改任何仓库源码、未运行构建。*
