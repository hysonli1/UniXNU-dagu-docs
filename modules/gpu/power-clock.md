# GPU 电源/时钟静态事实（2026-12-01）

来源：设备 DTS、开源 kernel（`gcc-kona.c`/`gpucc-kona.c`）、kit `A650GmuPower.h`。
不使用旧 framework 代码。

## 1. 时钟控制器基址（DTS，✅）

| 控制器 | 基址/大小 | DTS 节点 |
|---|---|---|
| GCC | `0x100000` / `0x1f0000` | `qcom,gcc@100000`（compatible `qcom,gcc-kona`） |
| GPUCC | `0x3d90000` / `0x9000` | `qcom,gpucc@3d90000`（compatible `qcom,gpucc-kona`） |

由此得到 GPU 窗口：

- `GCC_GPU` 窗口 `0x171000`：GCC base `0x100000` + 偏移 `0x71000`；
- `GCC_VOTE` 窗口 `0x152000`：GCC base `0x100000` + 偏移 `0x52000`。

## 2. GPUCC 分支（三方一致，✅）

kit `A650GmuPower.h` ↔ 开源 `gpucc-kona.c` ↔ DTS/GPUCC base：

| 名称 | 偏移 | 位 | 开源定义 |
|---|---|---|---|
| `gpu_cc_ahb_clk` | `0x1078` | bit0 | `halt_reg=0x1078`，`CLK_IS_CRITICAL` |
| `gpu_cc_cx_gmu_clk` | `0x1098` | bit0 | `halt_reg=0x1098`，parent `gpu_cc_gmu_clk_src` |
| `gpu_cc_cxo_clk` | `0x109c` | bit0 | `halt_reg=0x109c` |
| `gpu_cc_cx_snoc_dvm_clk` | `0x108c` | bit0 | `halt_reg=0x108c` |
| `gpu_cc_gmu_clk_src` | `0x1120` | RCG | `cmd_rcgr=0x1120` |
| `gpu_cc_pll1` | `0x100` | PLL | `.offset=0x100` |
| `gpu_cc_hlos1_vote_gpu_smmu_clk` | `0x5000` | — | kit 常量；DTS SMMU 时钟引用 |

`gpu_cc_gmu_clk_src` 频点（开源 freq_tbl，✅）：

| 频率 | 父源 |
|---|---|
| 19.2 MHz | `P_BI_TCXO` |
| 200 MHz | `P_GPLL0_OUT_MAIN_DIV`（分频 1.5） |
| 500 MHz | `P_GPU_CC_PLL1_OUT_MAIN` |

## 3. GCC GPU 分支（三方一致，✅）

GCC base `0x100000`；kit 窗口 `0x171000`：

| 名称 | GCC 偏移 | 绝对地址 | 位 | 开源定义 |
|---|---|---|---|---|
| `gcc_gpu_cfg_ahb_clk` | `0x71004` | `0x171004` | bit0 | `halt_reg=0x71004`，`CLK_IS_CRITICAL` |
| `gcc_gpu_memnoc_gfx_clk` | `0x7100c` | `0x17100c` | bit0 | `halt_reg=0x7100c` |
| `gcc_gpu_snoc_dvm_gfx_clk` | `0x71018` | `0x171018` | bit0 | `halt_reg=0x71018` |
| `gcc_gpu_gpll0_clk_src` | `0x52000` | `0x152000` | **bit15** | `enable_reg=0x52000`，`enable_mask=BIT(15)` |

## 4. GPU GDSC / PRR（DTS，✅）

| 名称 | 地址 | 说明 |
|---|---|---|
| `gpu_cx_gdsc` | `0x3d9106c` | `qcom,gdsc`，regulator-name `gpu_cx_gdsc`；`hw-ctrl-addr` 指向 `syscon@3d91540` |
| `gpu_gx_gdsc` | `0x3d9100c` | `qcom,gdsc`，regulator-name `gpu_gx_gdsc`；`domain-addr=syscon@3d91508`，`sw-reset=syscon@3d91008` |
| `gpu_cx_hw_ctrl` | `0x3d91540` | CX GDSC 硬件控制；DTS 属性 `qcom,clk-dis-wait-val=<0x08>`、`qcom,gds-timeout=<0x1f4>` |
| `gpu_gx_domain_addr` | `0x3d91508` | GX domain 控制 |
| `gpu_gx_sw_reset` | `0x3d91008` | GX 软复位 |

与 kit 常量对照：

- kit `A650_CC_CX_GDSCR=0x106c` → `0x3d90000+0x106c=0x3d9106c` ✅
- kit `A650_CC_GX_GDSCR=0x100c` → `0x3d9100c` ✅
- kit `A650_CC_CX_GDS_HW_CTRL=0x1540` → `0x3d91540` ✅

## 5. 供电父域（DTS，✅）

| 域 | 父 supply | RPMh 资源 |
|---|---|---|
| `gpu_cx_gdsc` | `parent-supply=<0x66>` = `pm8150_s3_level` | `cx.lvl`（`qcom,resource-name="cx.lvl"`） |
| `gpu_gx_gdsc` | `parent-supply=<0x74>` = `pm8150a_s1_level` | `gfx.lvl`（`qcom,rpmh-arc-regulator`） |

关键静态事实：GDSC 的父电源是 **RPMh ARC 资源** `cx.lvl` / `gfx.lvl`；
Linux 通过 regulator 框架投票，kit 只直接写 GDSC 寄存器（kit 源码中无 RPMh 调用）。

## 6. 待静态补齐

| 项 | 状态 | 缺什么 |
|---|---|---|
| GDSC 位定义（SW_COLLAPSE/PWR_ON 等） | ⚠️ | 开源源码 `gdsc` 数据未在 kona 文件中；需反汇编 GDSC 驱动或 DTS 属性推断 |
| RPMh `cx.lvl`/`gfx.lvl` 的等级值 | ⚠️ | cmd-db 有 gfx/mx/cx level 表；RPMh 投票协议需静态整理 |
| `gpu_cc_gmu_clk_src` 寄存器位域（CMD/RCGR/M/N/D） | ⚠️ | 需 vendor 反汇编 / kit 序列逐项标注 |
| GX 域上电顺序（domain-addr/sw-reset/hw-ctrl） | ❌ | DTS 只有寄存器地址，序列需反汇编 kgsl |
