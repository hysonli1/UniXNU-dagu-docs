# `dagu` 音频子系统（扬声器 + 麦克风）设计底账

> 状态：**Phase A / B / C / D 全部真机验收通过（2026-12-08，`v13`→`v14b`→`v15d`→`v16c`）——`v15d` 四扬声器 440/554/659/880 Hz 逐颗发声（`BR/BL/TL/TR` 四角声道全部确认）；`v16c` **CoreAudio HAL 系统出声 DONE & LIVE-VERIFIED**（`hal mount stage=5 status=0`、`host_clock 19200000 Hz`、`audio.ping 5 ms`，Settings → Sound 与音量键/控制中心滑块全部平滑）；下一步 **Phase E Bolero VA/TX Macro DMIC 录音**。**S0 实证事实冻结在 [`s0-facts.md`](s0-facts.md)**（含两处 S0 订正：`NON-HLOS.bin` 实为 FAT16、TDM 必须发 `CLOCK_SET`）；Phase A/B/C 实测值见 §2.1、Phase D 见 §2.2；代码进度看仓库根 `package/Audio/`（本文件不跟踪代码，避免双写）。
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
5. **Phase D CoreAudio 接入 ✅（`v16c`）**：自研 `AudioServerPlugIn`（`DaguAudio.driver`）+ **19.2 MHz 时钟补丁**（必须，否则 IO 周期偏长 25% 导致卡顿）+ `boot.img` addon union-mount `/System/Library/Audio/Plug-Ins/HAL`。验收记录见 §2.2。
6. **Phase E 麦克风 ⏳ 当前**：接通 Bolero VA/TX DMIC + `TX_CODEC_DMA_TX_3` + Q6ASM Session 2 全双工。

### 2.1 Phase A / B / C 实机验收记录（真机全绿）

| 阶段 | 镜像 | 关键实测结论 |
|---|---|---|
| **A**（`v13`，commit `bf789d6`） | `gen/img/` 下 `v13` 系列 | 4 颗 CS35L41 全部读到 **Rev B2**：`DEVID` 掩码命中 `0x00035a40`、`REVID = 0xb2`；`VA/VP` **常供电成立**（复位释放即应答）；`NON-HLOS.bin` 实测为 **FAT16 / 4096 B 扇区**（`DaguFatFs` 兼支持 FAT16+FAT32）；`modem_a` 分区读取通路打通 |
| **B**（`v14b`，commit `e6643be`） | `v14b` 系列 | **ADSP 144 ms 启动**（PAS 1 + 37 MiB 固件铺放）；**RPMh 用 TCS 1**（TCS 0 被 USB 占用）；**GLink 6 ms** 建链；**Q6AFE 6 ms** 就绪 |
| **C**（`v15d`，commit `c2169b1`） | `v15d` 系列 | ADSP SMMU 用 **`0x80001801` bypass** + DMA 缓冲全部 **`<4 GiB`**；Tertiary TDM **6.144 MHz**（`CLOCK_SET` `TER_TDM_IBIT=0x204`、`clk_attri=0x1`）；4 颗功放 **`pup=1`**；**24/24 DMA 完成**；四角逐颗纯音确认：`440 Hz→BR`、`554 Hz→BL`、`659 Hz→TL`、`880 Hz→TR`，声道合成 **`L = BL(slot1) + TL(slot2)`**、**`R = BR(slot0) + TR(slot3)`** |

> 验收口径（已达成）：四颗各自单响 + 四声道同时响不破音；不是"有声音"。

### 2.2 Phase D（CoreAudio HAL 系统出声）实机验收记录 —— `v16c`，2026-12-08 DONE & LIVE-VERIFIED

**归档镜像**：`gen/img/boot-v16c-audio-phased-20261208.img`（`169,926,656 B`，SHA-256 `b6341ee1f28378448ae73685eaefd47e8fc1d907b83a913d87758fcecde7c063`）；HAL bundle `DaguAudio.driver` `cdhash 0f0d74cf204ab23707bb289681111ef372f767c3`、`page_size=4096`（见 `build/dagu-audio-hal/trust-audio.json`）。

**真机遥测（907 s uptime）**

| 观测点 | 实测 |
|---|---|
| HAL 挂载 | `hal mount: stage=5 status=0` |
| 服务 | `service: published=1 opens=1` |
| 时钟 | `host_clock: kr=0x0 hz=19200000` |
| 音量 | `volume: scalar=353/1000 db=-31042mB sets=60` |
| 流 | `stream: init=1 active=0 starts=15 stops=15 written=7741920 consumed=5110184 sent=16129 done=16101 underruns=21 silence=7 rc=0 stage=15` |
| 环回 | `audio.ping` **5 ms** |

主观验收：Settings → Sound 实时响应；四颗扬声器同时播放 iPadOS 系统音频干净；音量键与「控制中心」滑块平滑、无卡顿无 zipper 噪声。

**落地形态（四条关键决策，详见 `decisions.md` D-020）**

1. **传输类型 `kAudioDeviceTransportTypeThunderbolt`**：21H461 的 `audiosessiond` 对 `BuiltIn` 设备强制校验 DataSource（`dSrc`/`dSNA`/`dSID`）family，本插件不实现即被拒建路由；`Thunderbolt` 走通用外置设备默认路由，与 `j716f` 参考实现一致。
2. **只经 `boot.img` 的 union-mount + TrustCache 部署**：boot arg `audio-addon=1`（与 `gpu-addon=1` 并存）把 addon（`/private/var/ngpu/audio`）union 叠到只读 `/System/Library/Audio/Plug-Ins/HAL`，白名单保留 `BTAudioHALPlugin.driver` 使蓝牙音频不失效；bundle CDHash 必须进 owner trust 模块，否则 AMFI 拒绝加载。不动分区/Data 卷，可随 `boot.img` 一起回滚。
3. **内核侧并发与生命周期**：`DaguAudioLink.cpp` 用真 `IOLock`（`IOLockAlloc` 竞态收敛，丢掉 v16b 的 200 ms 无锁 busy-wait「假锁」）；`StartIO` 非阻塞只投递请求，DMA 常驻不随每次 `StartIO`/`StopIO` 释放，`STOP_OUT` 后走 **5 s keep-alive**（`kSvcKeepMs`）再停服务线程。
4. **音量曲线**：线性 **`-48..0 dB`** 映射到硬件标量（每档精确落在 dB 网格），并对每帧样本做增益斜坡，滑块/音量键不产生阶跃（zipper）噪声。

**三轮 bring-up 根因**

| 轮次 | 症状 | 根因 | 修法 |
|---|---|---|---|
| `v16` | 系统里无音频设备 | `BuiltIn` 缺 DataSource family，`audiosessiond` 拒建路由 | 改 `Thunderbolt`（`v16b`） |
| `v16b` | 设备可见但无输出 / 卡顿 | `CLOCK_SET status=22 ADSP_ENOTREADY`（冷启动 AFE 未就绪）+ `DaguAudioLink.cpp` 200 ms 无锁 busy-wait 假锁 + 阻塞 `StartIO` + DMA 立即释放 | 见下 |
| `v16c` | ✅ 出声干净 | — | 真 `IOLock`；`CLOCK_SET` 重试 2.5 s；非阻塞请求 + DMA 常驻 + 5 s keep-alive；线性 dB + 逐样本斜坡 |

**Host 回归**：7 套 = **1,616 CHECK** 全绿（`-Wall -Wextra -Werror`）。新增 `audio_abi_test` 58 CHECK（钉 `DaguAudioAbi.h` 结构尺寸/字段偏移/控制页三区/`'DGAU'` 字节序）、`audio_stream_test` 306 CHECK（钉 `[R,L,L,R]` slot 标定、环消费与欠载补零、64 bit 帧计数、19.2 MHz `ticks_per_frame_q32`）。
