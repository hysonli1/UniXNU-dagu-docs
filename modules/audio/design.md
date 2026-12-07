# `dagu` 音频子系统（扬声器 + 麦克风）设计底账

> 状态：**Phase A / B / C 真机全绿（2026-12-08，`v13`→`v14b`→`v15d`）——`v15d` 四扬声器 440/554/659/880 Hz 逐颗发声验收通过（`BR/BL/TL/TR` 四角声道全部确认）；即将进入 Phase D CoreAudio HAL（系统出声 + 19.2 MHz 时钟补丁）**。**S0 实证事实 + Phase A/B/C 实测值全部冻结在 [`s0-facts.md`](s0-facts.md)**（含两处 S0 订正：`NON-HLOS.bin` 实为 FAT16、TDM 必须发 `CLOCK_SET`），实现与判据以那份为准；代码进度看仓库根 `package/Audio/`（本文件不跟踪代码，避免双写）。
> 证据来源：真机 stock FDT（`.cache/device-dump-20261201/fdt.dts`）、`partition.xml` / `rawprogram4.xml` / `NON-HLOS.bin` / `super.img` 离线解析、同代参考机 `j716f`（SM8250 + iPadOS 17.7.11 21H461 实机四声道出声 + 全双工已验证）。※ 工作区 `refs/dagu/Xiaomi_Kernel_OpenSource/techpack/` **不含 `audio`**（只有 `camera`/`display`/`video`）⇒ 音频 ASOC 常量取自 `j716f` 项目与离线取证，**勿按该路径回查**。

---

## 1. 硬件拓扑（已实证）

- **四扬声器功放（4× Cirrus CS35L41）**，双 I2C 总线 + 4 条独立 reset GPIO：
  - `BR`：`qupv3_se1_i2c`（`0x984000`）@ `0x40`，reset TLMM `6`，irq TLMM `7`
  - `BL`：`qupv3_se1_i2c`（`0x984000`）@ `0x41`，reset TLMM `62`，irq TLMM `67`
  - `TL`：`qupv3_se3_i2c`（`0x98c000`）@ `0x41`，reset TLMM `78`，irq TLMM `92`
  - `TR`：`qupv3_se3_i2c`（`0x98c000`）@ `0x43`，reset TLMM `144`，irq TLMM `129`
- **音频数据总线**：**Tertiary TDM**（`LPASS_BE_TERT_TDM_RX_0/1`，`msm-dai-q6-tdm.36896/36898`，48 kHz / S16_LE），TLMM 引脚 `133 (sck) / 135 (ws) / 134 (data0) / 137 (data1)`。`wsa-macro` 已禁用，无 WSA881x。
- **麦克风**：**Bolero VA/TX Macro 数字 DMIC0..3**（LPI GPIO `6/7/8/9`，`TX_CODEC_DMA_TX_3`，micbias=`pm8150a_bob`），与 `j716f` 完全同构，无需 WCD938x / SoundWire。
- **DSP 与 IPC 地址（与 `j716f` 逐字节一致）**：
  - ADSP `qcom,lpass@17300000`（PAS 1，`0x8bb00000 + 37 MiB`）
  - SMEM `0x80900000`、IPCC `0x408000`（SPI 229）、AOSS QMP `0xC300000`、TCSR mutex `0x1F40000` idx 3、SMMU SID `0x1801`
  - 固件读取通道：`NativeUfs.cpp` 已预留 `native_ufs_part_find` / `native_ufs_part_read`（供读 `modem` 分区 ADSP 固件）。

---

## 2. 分阶段落地路线（可复用 `j716f` 60–70%）

1. **S0 前置取证**：**已完成**——`modem` 分区 ADSP 固件（`adsp.mdt` + `adsp.b00..b18`，37 MiB carveout）已离线解析并与 `j716f` 逐项对照（[`s0-facts.md`](s0-facts.md) §1/§3）；4 颗 CS35L41 的 TDM slot 映射已由 Phase C 逐颗纯音标定闭环（见下表）。
2. **Phase A 只读测绘 ✅**：`dagu-adsp` 读 SMEM/SMP2P/QMP/RSC，I2C 扫 4 颗 CS35L41 的 `DEVID/REVID`。
3. **Phase B 拉起 ADSP ✅**：PAS 1 启动 ADSP，打通 GLink `apr_audio_svc` 与 Q6AFE。
4. **Phase C 先出纯音 ✅**：`TERT_TDM_RX_0/1` + 4 颗 CS35L41 ASP 直通 DAC（绕过 Halo DSP，无需 `.wmfw`）逐颗发出 440/554/659/880 Hz，四声道标定完成。
5. **Phase D CoreAudio 接入 ⏳ 下一步**：移植 `AudioServerPlugIn` + **19.2 MHz 时钟补丁**（必须，否则 IO 周期偏长 25% 导致卡顿）+ union-mount `/System/Library/Audio/Plug-Ins/HAL`。
6. **Phase E 麦克风**：接通 Bolero VA/TX DMIC + `TX_CODEC_DMA_TX_3` + Q6ASM Session 2 全双工。

### 2.1 Phase A / B / C 实机验收记录（真机全绿）

| 阶段 | 镜像 | 关键实测结论 |
|---|---|---|
| **A**（`v13`，commit `bf789d6`） | `gen/img/` 下 `v13` 系列 | 4 颗 CS35L41 全部读到 **Rev B2**：`DEVID` 掩码命中 `0x00035a40`、`REVID = 0xb2`；`VA/VP` **常供电成立**（复位释放即应答）；`NON-HLOS.bin` 实测为 **FAT16 / 4096 B 扇区**（`DaguFatFs` 兼支持 FAT16+FAT32）；`modem_a` 分区读取通路打通 |
| **B**（`v14b`，commit `e6643be`） | `v14b` 系列 | **ADSP 144 ms 启动**（PAS 1 + 37 MiB 固件铺放）；**RPMh 用 TCS 1**（TCS 0 被 USB 占用）；**GLink 6 ms** 建链；**Q6AFE 6 ms** 就绪 |
| **C**（`v15d`，commit `c2169b1`） | `v15d` 系列 | ADSP SMMU 用 **`0x80001801` bypass** + DMA 缓冲全部 **`<4 GiB`**；Tertiary TDM **6.144 MHz**（`CLOCK_SET` `TER_TDM_IBIT=0x204`、`clk_attri=0x1`）；4 颗功放 **`pup=1`**；**24/24 DMA 完成**；四角逐颗纯音确认：`440 Hz→BR`、`554 Hz→BL`、`659 Hz→TL`、`880 Hz→TR`，声道合成 **`L = BL(slot1) + TL(slot2)`**、**`R = BR(slot0) + TR(slot3)`** |

> 验收口径（已达成）：四颗各自单响 + 四声道同时响不破音；不是"有声音"。
