# `dagu` 音频子系统（扬声器 + 麦克风）设计底账

> 状态：**S0 取证已完成并落盘（2026-12-08）→ 可启动 Phase A（I2C 扫 4 颗 CS35L41）**。**S0 实证事实（分区几何 / FAT32 容器 / `adsp.mdt` 段表与 37 MiB carveout / 4 颗功放 I2C+GPIO / Tertiary TDM / ADSP-IPC-SMMU 常量 / 与 `j716f` 差异项 / 待实机确认项）全部冻结在 [`s0-facts.md`](s0-facts.md)**，实现与实机判据以那份为准；代码进度看仓库根 `package/Audio/`（本文件不跟踪代码，避免双写）。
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

1. **S0 前置取证**：**固件侧已完成**——`modem` 分区 ADSP 固件（`adsp.mdt` + `adsp.b00..b18`，37 MiB carveout）已离线解析并与 `j716f` 逐项对照，见 [`s0-facts.md`](s0-facts.md) §1/§3；**仍缺** `/vendor/etc/mixer_paths*.xml` ⇒ 4 颗 CS35L41 的 TDM slot 映射未定，待 Phase C 逐颗发纯音标定（[`s0-facts.md`](s0-facts.md) §4.2 C-1）。
2. **Phase A 只读测绘**：`dagu-adsp=1` 读 SMEM/SMP2P/QMP/RSC，I2C 扫描 4 颗 CS35L41 的 `DEVID/REVID`。
3. **Phase B 拉起 ADSP**：PAS 1 启动 ADSP，打通 GLink `apr_audio_svc` 与 Q6AFE。
4. **Phase C 先出纯音**：配置 `TERT_TDM_RX_0/1` + 4 颗 CS35L41 ASP 直通 DAC（绕过 Halo DSP，无需 `.wmfw` 固件）播放测试音，并标定四声道 TDM slot。
5. **Phase D CoreAudio 接入**：移植 `AudioServerPlugIn` + **19.2 MHz 时钟补丁**（必须，否则 IO 周期偏长 25% 导致卡顿）+ union-mount `/System/Library/Audio/Plug-Ins/HAL`。
6. **Phase E 麦克风**：接通 Bolero VA/TX DMIC + `TX_CODEC_DMA_TX_3` + Q6ASM Session 2 全双工。
