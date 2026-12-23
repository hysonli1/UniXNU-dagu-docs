# dagu 硬件事实（从 HW-INVENTORY 提炼）

> 来源：旧 HW-INVENTORY（2026-11-30 已删）。数值是 FDT 事实，可用 `tools/forensics/fdt_inventory.py` 从原厂 `stock.fdt` 重新生成。
> 行号指原文；「待验证」＝原文未自证。已有更细结论的模块（kernel/storage/display/uefi/gpu）不在此复述。

## SoC / CPU / GIC / 定时器

- 平台 `qcom,kona`（SM8250-AC，`qcom,kona-mtp / qcom,kona`），`qcom,msm-id = 0x000000164 0x000020001` — 来源 `旧 HW-INVENTORY:13（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 本清单按子系统筛选，**没有** `/cpus`、GIC（`interrupt-controller@17…`）、armv8 timer 节点 ⇒ 基址/SPI 路由待验证（需回查 `inputs/stock.fdt`） — 已实测 — 旧 HW-INVENTORY（已删）全文无这些节点
- 中断控制器 PDC：`interrupt-controller@b220000`（`qcom,kona-pdc`），`reg 0xb220000+0x30000, 0x17c000f0+0x60` — 来源 `旧 HW-INVENTORY:1823（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- RPMH `apps_rsc`：`rsc@18200000`，`reg 0x18200000+0x10000, 0x18210000+0x10000, 0x18220000+0x10000`，IRQ `0x0 0x3 0x4 / 0x0 0x4 0x4 / 0x0 0x5 0x4` — 来源 `旧 HW-INVENTORY:1838（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 显示 RPMH `disp_rsc`：`rsc@af20000`，`reg 0xaf20000+0x10000`，IRQ `0x0 0x81 0x4` — 来源 `旧 HW-INVENTORY:1939（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- `cmd-db`：`reserved-memory@80860000`，`reg 0x80860000+0x20000`；`rpmh-master-stats@b221200`，`reg 0xb221200+0x60` — 来源 `旧 HW-INVENTORY:1950（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 真机 DT 就是 `inputs/stock.fdt`（`/sys/firmware/fdt` 939166 B 字节数一致）；小米开源仓无 dagu DTS，原 DTS 在 `dtbo.img` — 来源 `旧 HW-INVENTORY:130（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`

## 内存与保留区

- DRAM bank0 = `0x80000000+0x3bb00000`（≈954 MiB，hyp/smem/PIL/splash 都在里面）；bank1 = `0xc0000000+0x1c0000000`（7 GiB）— 来源 `旧 HW-INVENTORY:14-15（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- **XNU 拥有窗口现状 = 6 GiB（2026-12-08 v12h 实机验收）**：`board.toml:158 owned_memory_size = 0x180000000`（**6 GiB**），`dram_size` 仍 `0x1c0000000`（7 GiB），`dts/dagu.dts` 不动；真机 `vm_page_bootstrap: 1510324 free pages, 62540 wired pages`（合计 **1,572,864 页 = 精确 6.0 GiB**），桌面 `free: 2159M`（`act: 771M`、`wire: 845M`，此前 4 GiB 时仅 35~450 MiB），GPU SMMU `TTBR0=0xd72f4000`，连续运行 415 s+ 零报错 — 来源 v12h 真机日志（✅）
- **6 GiB 是 4 KiB bootstrap 的精确硬上限**：bootstrap 页表只有 **16 页**预算，6 GiB 已用满；想再涨（8 GiB）必须同时扩大 bootstrap 页表本身，只改 `owned_memory_size` 数字会在引导早期崩 — 来源 v12h 扩容推导（✅，改动前必须复算）
- splash/帧缓冲 = `0x9C000000`，由 UEFI 交给内核 — 来源 `旧 HW-INVENTORY:14（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- PIL 预留（全部 `removed-dma-pool`＝no-map，绝不能给内核用）：camera `0x86200000+0x500000`、wlan_fw `0x86700000+0x100000`、ipa_fw `0x86800000+0x10000`、ipa_gsi `0x86810000+0xa000`、gpu `0x8681a000+0x2000`、npu `0x86900000+0x500000`、video `0x86e00000+0x500000`、cvp `0x87300000+0x500000`、cdsp `0x87800000+0x1400000`、slpi `0x88c00000+0x2f00000`、adsp `0x8bb00000+0x2500000`、spss `0x8e000000+0x100000`、cdsp_secure_heap `0x8e100000+0x4600000` — 来源 `旧 HW-INVENTORY:1564（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- `secure_display_region` 是 `shared-dma-pool`（非 no-map），性质与上面 PIL 区不同 — 来源 `旧 HW-INVENTORY:838（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 清单里没有 UFS 保留区；UFS 的 DMA 依赖 apps-smmu：`apps-smmu@15000000`，`reg 0x15000000+0x100000`，TCU `0x15182000+0x20` — 来源 `旧 HW-INVENTORY:387（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`

## 时钟 / PMIC / regulator

- GPUCC：`gpucc@3d90000`（`qcom,gpucc-kona, syscon`），`reg 0x3d90000+0x9000` — 来源 `旧 HW-INVENTORY:210（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- GPU GDSC 寄存器（可直接读写）：`gpu_cx_gdsc` = `0x3d9106c`（供 `pm8150_s3`）、`gpu_gx_gdsc` = `0x3d9100c`（供 `pm8150a_s1`）；kgsl 消费 regulator.62/.63 — 来源 `旧 HW-INVENTORY:175（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- RPMH regulator 全部以名字挂在 `apps_rsc` 下（`mxlvl/cxlvl/lmxlvl/lcxlvl/gfxlvl/mmcxlvl/ebilvl`、`smpa4-6`、`smpc7-8`、`smpf1-2`、`ldoa2-18`、`ldoc1-11`、`ldof1-7`、`bobc1`），电压表在 RPMH 内部 ⇒ 只按名字引用，不要自己算电压 — 来源 `旧 HW-INVENTORY:1843-1937（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- SPMI `spmi@c440000` 上挂 PM8150 / pm8150b / pm8150l，其 `clock-controller@5b00|6000` 均为 `qcom,spmi-clkdiv`（clock `xo`）— 来源 `旧 HW-INVENTORY:1826-1836（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- PM8150L PWM-LPG：`pwms@b100` = `0xb10000000300+0x0, 0xb00000000100+0x0`、`pwms@bc00` = `0xbc0000000200+0x0`；PM8150B `pwms@b100` = `0xb10000000200+0x0`（背光备选通路）— 来源 `旧 HW-INVENTORY:844-852（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 背光温度区 `thermal-zones/backlight_therm`；真机 dmesg 另有 `virt zone sensor[gpuss-1-usr] read error:-22`（无害缺项）— 来源 `旧 HW-INVENTORY:843（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`

## UFS

- 本清单**不含** UFS 节点（全文无 `ufshc` / `ufs@`）⇒ 控制器 `0x1d84000`、PHY `0x1d87000`、GIC SPI 265、stream `0x0e0`&`0x4e0` 旧 storage 记录（已清理）中的结论，重新测量时再填 — 来源 `旧 HW-INVENTORY:1954（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 能从本文件拿到的 UFS 相关只有 apps-smmu 基址/TCU（见「内存与保留区」），无冲突保留区需额外排除 — 来源 `旧 HW-INVENTORY:387（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`

## 显示 / DSI / 背光

- SDE/MDP：`mdss_mdp@ae00000`，`reg 0xae00000+0x84208, 0xaeb0000+0x2008, 0xaeac000+0x214, 0xae8f000+0x2c, 0xaf50000+0x38`；SMMU 上下文 `smmu_sde_unsec_cb` / `smmu_sde_sec_cb` — 来源 `旧 HW-INVENTORY:564（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 旋转器 `mdss_rotator@aea8800`：`reg 0xae00000+0xac000, 0xaeb8000+0x3000`，IRQ `0x2 0x0`，时钟 `gcc_iface, gcc_bus, iface_clk, rot_clk` — 来源 `旧 HW-INVENTORY:701（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 显示 RSC 硬件：`sde_rscc@af20000`，`reg 0xaf20000+0x3c50, 0xaf30000+0x3fd4`，时钟 `vsync_clk, gdsc_clk, iface_clk` — 来源 `旧 HW-INVENTORY:694（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- DSI ctrl0 `0xae94000`：`reg 0xae94000+0x400, 0xaf08000+0x4, 0xae6b800+0x300`，IRQ `0x4 0x0`；ctrl1 `0xae96000`：`reg 0xae96000+0x400, 0xaf08000+0x4, 0xae6c000+0x300`，IRQ `0x5 0x0`；compatible `qcom,dsi-ctrl-hw-v2.4` — 来源 `旧 HW-INVENTORY:710（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- DSI PHY：`phy0@ae94400` = `0xae94400+0x7c0, 0xae94200+0x100`；`phy1@ae96400` = `0xae96400+0x7c0, 0xae96200+0x100`；`qcom,dsi-phy-v4.1` — 来源 `旧 HW-INVENTORY:722（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- DSI PLL（`qcom,mdss_dsi_pll_7nm_v4_1`）：PLL0 `0xae94900+0x260, 0xae94400+0x800, 0xaf03000+0x8, 0xae94200+0x100`；PLL1 `0xae96900+0x260, 0xae96400+0x800, 0xaf03000+0x8, 0xae96200+0x100`；真机 `ssc disable due to qcom,dsi-pll-ssc-disable` — 来源 `旧 HW-INVENTORY:730（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 实际面板 = **L81A** `qcom,mdss_dsi_l81a_42_04_0a_dual_dphy_video`（dual-DPHY、video 模式）；FDT 里只有通用模板（`sw43404*`/`sharp_4k*`），没有 `mdss-dsi-panel-name` ⇒ 面板由 vendor/UEFI 选定，我们不写面板驱动 — 来源 `旧 HW-INVENTORY:186（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 面板供电/上电引脚：pinctrl `pmx_sde/sde_dsi_active|suspend`、`sde_dsi1_*`、`display_panel_enp_default`、`enn_default`、`avdd_default`、`vci_default`；固定 regulator `display_gpio_regulator_enp/en` — 来源 `旧 HW-INVENTORY:42（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 背光 = KTZ8866 ×2，I2C 从地址均 `0x11`：`i2c@a84000`（`reg 0xa84000+0x4000`，IRQ SPI `0x162`）下 `ktz,ktz8866b`；`i2c@a8c000`（`reg 0xa8c000+0x4000`，IRQ SPI `0x164`）下 `ktz,ktz8866a` — 来源 `旧 HW-INVENTORY:966（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 真机 sysfs：`KTZ8866A` / `KTZ8866B` / `panel0-backlight` 三者 `max_brightness` 均 **2047**（默认 8）；i2c 5＝B、i2c 6＝A — 来源 `旧 HW-INVENTORY:115（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 我们只用背光、不用面板驱动（显示走 UEFI GOP 帧缓冲）— 来源 `旧 HW-INVENTORY:44（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`

## 触控 / 输入

- Himax @ QUP SPI：`spi@990000`（`qcom,spi-geni`，`reg 0x990000+0x4000`，IRQ SPI `0x25d`）下 `himax_ts@0`（`himax,hxcommon`，片选 0）— 来源 `旧 HW-INVENTORY:1127（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 真机：`spi0.0`、`modalias = spi:hxcommon`；坐标为 1600×2560：`himax,display-coords = <0 1600 0 2560>`，`himax,panel-coords` 同 — 来源 `旧 HW-INVENTORY:123（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 引脚：`himax,irq-gpio = <101 39 8200>`、`himax,rst-gpio = <101 100 0>`（第一 cell 是 GPIO 控制器 phandle；第 3 cell 语义未确认 ⇒ 待验证）— 来源 `旧 HW-INVENTORY:125（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- `himax,touch-game-param-config1..3` 各 5 个 cell，属调优参数，可忽略 — 来源 `旧 HW-INVENTORY:126（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`

## GPU / GMU / SMMU

- `kgsl-3d0@3d00000`：`reg 0x3d00000+0x40000, 0x3d61000+0x800(cx_dbgc), 0x3de0000+0x10000(rscc), 0x3d8b000+0x2000(isense), 0x6900000+0x80000(qdss)`；IRQ SPI `0x12c`(＝300)，名 `kgsl_3d0_irq` — 来源 `旧 HW-INVENTORY:233（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- kgsl 时钟名 6 个：`rbbmtimer_clk, mem_clk, mem_iface_clk, gmu_clk, gpu_cc_ahb, l3_vote` — 来源 `旧 HW-INVENTORY:238（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- GMU：`gmu@3d6a000`，`reg 0x3d6a000+0x30000, 0xb290000+0x10000(pdc_cfg), 0xb490000+0x10000(pdc_seq)`；IRQ `0x0 0x130 0x4`(＝304) `kgsl_hfi_irq` / `0x0 0x131 0x4`(＝305) `kgsl_gmu_irq` — 来源 `旧 HW-INVENTORY:349（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- GPU SMMU：`kgsl-smmu@3da0000`（`qcom,qsmmu-v500`），`reg 0x3da0000+0x10000` ＋ TCU `0x3dc2000+0x20`；10 个 IRQ = SPI `0x2a0, 0x2a1, 0x2a6, 0x2a7, 0x2a8, 0x2a9, 0x2aa, 0x2ab, 0x2ac, 0x2ad`（均 `0x0 <n> 0x4`）— 来源 `旧 HW-INVENTORY:376（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- TBU：`gfx_0_tbu@3dc5000`（`reg 0x3dc5000+0x1000`，状态口 `0x3dc2200+0x8`）、`gfx_1_tbu@3dc9000`（`0x3dc9000+0x1000`，状态口 `0x3dc2208+0x8`）— 来源 `旧 HW-INVENTORY:381（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- SMMU 上下文 stream id：`gmu_user` = `iommus <0x182 0x4 0x400>`、`gmu_kernel` = `<0x182 0x5 0x400>`；真机 dmesg 里 group 号：gmu_user 32、gmu_kernel 33、gfx3d_user 34、gfx3d_secure 35 — 来源 `旧 HW-INVENTORY:482（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- GPU SMMU 特性（真机）：non-coherent table walk、`IDR0.CTTW overridden by FW`、stream matching 6 个 register group；apps-smmu 有 87 个 group — 来源 `旧 HW-INVENTORY:165（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- OPP：`gpu-pwrlevels-0..N` 七档 **305/400/441.6/490/525/587/670 MHz**；FDT bin0 顶频 587，但真机 `devfreq` 顶档 670 可用 ⇒ 按真机表配 OPP — 来源 `旧 HW-INVENTORY:26（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 真机 GPU 标识：`gpu_model = Adreno650v3`，`cur_freq 305` / `max_freq 670`，governor `msm-adreno-tz`；`gpu_speed_bin` 未暴露 — 来源 `旧 HW-INVENTORY:101（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- ZAP 由 TZ 经 `kgsl-hyp`（`qcom,pil-tz-generic`，`subsys-pil-tz soc:qcom,kgsl-hyp`）装载到 `0xea300000`；SQE/GMU 由 kgsl 自己 `request_firmware` — 来源 `旧 HW-INVENTORY:153（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 真机固件：`a650_gmu.bin` 41548 B（`df79fa84…`，与 Debian 版同）、`a650_sqe.fw` 31632 B（`b4c27420…`，≠ Debian 31964 B）、`a650_zap.{mdt,b00,b01,b02}` = 6860/148/6712/1676 B、`a650_zap.elf` 13964 B（`8c914261…`）⇒ SQE/ZAP 用真机版 — 来源 `旧 HW-INVENTORY:86-92（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- GPU PIL 落点 `pil_gpu_region@8681a000`（no-map，仅 `+0x2000`）；GPU 证据已随旧模块记录清理；结论见 `decisions.md` D-008 — 来源 `旧 HW-INVENTORY:1576（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`

## USB / PCIe / Wi-Fi / BT / 音频 / 电源

- 本清单**不含** USB / PCIe / Wi-Fi / BT 控制器节点 ⇒ 这些子系统的地址与 IRQ 待验证；唯一相关是互连 TBU `anoc_1_pcie_tbu@151a1000`（`0x151a1000+0x1000`，状态口 `0x15182238+0x8`）— 来源 `旧 HW-INVENTORY:412（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`。**M5 S0 已补 Wi-Fi/BT 控制器事实（见下节「M5 外设（S0 取证）」），USB 控制器仍待验证。**
- Wi-Fi/IPA 只留了固件与 SMMU 线索：`pil_wlan_fw_region@86700000+0x100000`；IPA 在 `ipa@1e00000`，其 4 个 CB `ipa_smmu_ap/wlan/uc/11ad` = `iommus <0x47 0x5c0..0x5c3 0x0>` — 来源 `旧 HW-INVENTORY:359（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 音频 Codec = **WCD938x**；`bolero-cdc` 下 `tx-macro@3220000`（`tx_swr_master`，`qcom,swr-mstr`，`swr_master_irq/swr_wake_irq`）、`rx-macro@3200000`（IRQ SPI `0x12a`）、`wsa-macro@3240000`（IRQ SPI `0xca`）— 来源 `旧 HW-INVENTORY:1309（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- SoundWire 从设备：`wcd938x-tx-slave` reg `0xd01170223`、`wcd938x-rx-slave` reg `0xd01170224`；WSA881x 四个 `@20170211/12/21170213/14` — 来源 `旧 HW-INVENTORY:1317（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 音频 SMMU：`msm-audio-ion` → `iommus <0x47 0x1801 0x0>`，DMA 池 `0x10000000+0x10000000` — 来源 `旧 HW-INVENTORY:1301（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 视频/NPU：`venus@aab0000`（legacy）＋ `vidc@aa00000`（新）；NPU 走 `qcom,glink/cdsp`（`cdsp_qrtr`、`msm_cdsprm_rpmsg`）＋ `thermal-zones/npu-step` — 来源 `旧 HW-INVENTORY:60（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- FDT 里唯一的固件名是 `CAMERA_ICP.elf`（`/soc/qcom,a5@ac00000` 的 `fw_name`）⇒ GPU/视频/音频固件名不在 DT 里 — 来源 `旧 HW-INVENTORY:1954（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`
- 电源/充电在小米开源仓 `dagu-s-oss` 有专属驱动可作寄存器参考：`bq27z561_fg_dagu.c`、`qpnp-smb5-dagu.c`、`smb5-lib-dagu.c`、`bq2597x_charger_dagu.c`、`pd_policy_manager_dagu.c`、`drivers/usb_dagu/`（USBC 只有这条路，DT 无节点）— 来源 `旧 HW-INVENTORY:137（已删，可用 tools/forensics/fdt_inventory.py 从 stock.fdt 重建）`

## M5 外设（S0 取证，2026-12-10）

> 来源：厂商 `dagu-sm8250.dtsi` + 本仓 `dts/dagu.dts` + 平板 `/vendor/firmware_mnt/image/` 固件清单核对。只记 M5 立项前的硬件事实，驱动设计见 `modules/` 对应模块。

- **Nanosic NS803 磁吸键盘盖**：挂在 GENI I2C **SE2**（`0x988000`），7-bit 地址 **`0x4c`**；**无固件依赖**（HID 报文直接走 I2C 往返），可复用现有 `GeniI2c` + `DaguHidInput` 上报键盘/触控板 ⇒ **推荐作为 M5 首站**（链路最短、风险最低）。
- **QCA6390 Bluetooth**：走 GENI UART **SE5**（`0x994000`；FDT IRQ **SPI 606**、GPIO **12–15**、reset GPIO **21**、sw-ctrl GPIO **124**）；固件不在 AP 分区，需从平板 `/vendor/firmware_mnt/image/` 提取 `qca/*`（否则控制器停在 ROM 下载态）。
- **QCA6390 Wi-Fi**：`cnss-qca6390` + **PCIe0** 链路；依赖 `pil_wlan_fw_region@86700000`（no-map，1 MiB）、`amss.bin`、`m3.bin` 与**板级专属 BDF `bd_l81a.elf`**（`bd_l81a` 即本机 L81A 板型代号，通用 BDF 会因校准/电源表不匹配失败）。⚠️ 本仓 `dts/dagu.dts:44-57` 仍误写 `wcn6855`，**待修正为 QCA6390**（只影响节点描述与后续驱动匹配，不阻塞当前 bring-up）。
- **AW8697 / PM8150B 线性马达（2026-12-23 真机 Android root + `fdt.dts` 实锤不存在）**：`aw8697_haptic@5A` 在 `dagu-sm8250.dtsi:580` 与真机 `fdt.dts:33568` 均显式 `status = "disabled"`，且原 `reset-gpio` GPIO 130 已改作屏幕 +5.5V 供电 `display_panel_enp`；`dagu_user_defconfig:363` 未编 `CONFIG_INPUT_QTI_HAPTICS`；真机 Android `dumpsys vibrator_manager` `mVibratorControllers` 为空、无 vibrator HAL 二进制、I2C 无 `0x5a` 芯片。
- **BCM4775 / Airoha GNSS（2026-12-23 真机 Android root + `fdt.dts` 实锤不存在）**：`dagu-sm8250.dtsi:837-844` 整段注释 `bcm4775`，原 `gps-ldo` GPIO 46 已改作磁吸键盘 `nanosic@4c` 的 `status_pin`；真机 `fdt.dts` 零 GNSS 节点；真机 Android `pm list features` 无 `android.hardware.location.gps`、无 GNSS HAL、`dumpsys location` 无 `gps` provider（原厂仅走 Wi-Fi 网络定位）。
- **真机 Android 实测在线的 15 颗 I2C 设备全表（2026-12-23 `adb shell su` `/sys/bus/i2c/devices/`）**：已点亮 9 颗（`0-0055 bq27z561_slave`、`7-0055 bq27z561_master`、`1-0040/0041` & `3-0041/0043 cs35l41`、`5-0011 ktz8866b`、`6-0011 ktz8866a`）+ 未点亮 6 颗（`8-0066 bq2597x-master`、`9-0066 bq2597x-slave`、`8-0018 i2c-pmic`/`smb1390_slave`、`8-0042 fsa4480-i2c`、`10-0028 ps5169` + `i2c-11 sde_dp_aux`、`2-004c nanosic 803`、`4-003b idt p9418`）；67W 充电与 PD 真机现场 dump 已归档于 `refs/dagu/android-charging-dump/live-charging-pd-dump.txt`。

## 未覆盖章节（原文没有，别在这里找）

- **CPU 拓扑 / GIC / armv8 timer**：清单按子系统筛选，未收录 `/cpus`、`interrupt-controller@17…`、`timer` ⇒ 待验证（回查 `inputs/stock.fdt`）。
- **USB 控制器节点**：仍未收录（只有互连侧 `anoc_1_pcie_tbu` 与 IPA SMMU 线索）⇒ 待验证；Wi-Fi/BT 控制器事实已于 2026-12-10 M5 S0 取证补齐（见「M5 外设（S0 取证）」）。
- **KTZ8866 亮度编码与上限**：FDT 只有节点，`max_level` 在 vendor dtsi；已知只有 `max_brightness=2047` ⇒ 待验证。
- **Himax 实际 SPI 频率 / `spi-cpha` / 是否需固件**：FDT 的 `himax_ts@0` 只有 compatible 与两个 GPIO ⇒ 待验证。
- **ADSP/CDSP/SLPI 固件名与 GLINK/QRTR/IPCC 拓扑**：本清单只到预留区级别，未列固件名 ⇒ 待验证。
