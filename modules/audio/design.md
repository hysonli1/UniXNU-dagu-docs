# `dagu` 音频子系统（扬声器 + 麦克风）设计底账

> 状态：**M2 全部完成 —— Phase A / B / C / D / E 全部真机验收通过（2026-12-08，`v13`→`v14b`→`v15d`→`v16c`→`v18d`/`v18e`），M2 收口**——`v15d` 四扬声器 440/554/659/880 Hz 逐颗发声（`BR/BL/TL/TR` 四角声道全部确认）；`v16c` **CoreAudio HAL 系统出声 DONE & LIVE-VERIFIED**（`hal mount stage=5 status=0`、`host_clock 19200000 Hz`、`audio.ping 5 ms`，Settings → Sound 与音量键/控制中心滑块全部平滑）；**Phase E 麦克风录音与真全双工亦已真机验收通过**（2026-12-08，`v18d`/`v18e`，见 §2.3）：硬件结论已从「Bolero LPI DMIC」订正为「4× WCD938x 模拟麦经 `swr2` 进 Bolero TX Macro」，CoreAudio HAL 输入通路与真全双工同窗验证通过（`audio.cap 0 2000` → `gained_peak=932`；与 `audio.tone` 并发 `periods=347(+148) gained_peak=428`）。**S0 实证事实冻结在 [`s0-facts.md`](s0-facts.md)**（含两处 S0 订正：`NON-HLOS.bin` 实为 FAT16、TDM 必须发 `CLOCK_SET`；另有 Phase E 对 §3.4 DMIC 结论的订正）；Phase A/B/C 实测值见 §2.1、Phase D 见 §2.2、Phase E 见 §2.3；代码进度看仓库根 `package/drivers/Audio/`（`kernel/`、`userland/`、`dsp/`、`amp/`、`ipc/`、`board/`；原 `package/Audio/`）。**2026-12-17 路径同步**：模块已迁入四层 `package/{core,soc,drivers}` 布局；CoreAudio HAL 的用户态件在 `package/drivers/Audio/userland/`（`DaguAudioPlugIn.c` + `Info.plist`），构建/叠挂由 SysHook 声明式 Hook 编排（`package/core/SysHook/hooks/ipados-17.7.11-21H461/audio-hal.toml` + `scripts/dagu/userland/build-dagu-media-audio-hal.py`）。本文件不跟踪代码，避免双写。
> 证据来源：真机 stock FDT（`.cache/device-dump-20261201/fdt.dts`）、`partition.xml` / `rawprogram4.xml` / `NON-HLOS.bin` / `super.img` 离线解析、同代参考机 `j716f`（SM8250 + iPadOS 17.7.11 21H461 实机四声道出声 + 全双工已验证）。※ 工作区 `refs/dagu/Xiaomi_Kernel_OpenSource/techpack/` **不含 `audio`**（只有 `camera`/`display`/`video`）⇒ 音频 ASOC 常量取自 `j716f` 项目与离线取证，**勿按该路径回查**。

---

## 1. 硬件拓扑（已实证）

- **四扬声器功放（4× Cirrus CS35L41）**，双 I2C 总线 + 4 条独立 reset GPIO：
  - `BR`：`qupv3_se1_i2c`（`0x984000`）@ `0x40`，reset TLMM `6`，irq TLMM `7`
  - `BL`：`qupv3_se1_i2c`（`0x984000`）@ `0x41`，reset TLMM `62`，irq TLMM `67`
  - `TL`：`qupv3_se3_i2c`（`0x98c000`）@ `0x41`，reset TLMM `78`，irq TLMM `92`
  - `TR`：`qupv3_se3_i2c`（`0x98c000`）@ `0x43`，reset TLMM `144`，irq TLMM `129`
- **音频数据总线**：**Tertiary TDM**（`LPASS_BE_TERT_TDM_RX_0/1`，`msm-dai-q6-tdm.36896/36898`，48 kHz / S16_LE），TLMM 引脚 `133 (sck) / 135 (ws) / 134 (data0) / 137 (data1)`。`wsa-macro` 已禁用，无 WSA881x。
- **麦克风**：~~**Bolero VA/TX Macro 数字 DMIC0..3**（LPI GPIO `6/7/8/9`，`TX_CODEC_DMA_TX_3`，micbias=`pm8150a_bob`），与 `j716f` 完全同构，无需 WCD938x / SoundWire。~~ **【Phase E `v18d` 实机订正】本机没有 Bolero LPI DMIC 物理焊接，上句作废（原文保留）；实际为 4× WCD938x 模拟麦经 TX SoundWire 主控 `swr2` 进 Bolero TX Macro DEC0 → `TX_CODEC_DMA_TX_3`。详见 §2.3.1 与 [`s0-facts.md`](s0-facts.md) §3.4 订正。**
- **DSP 与 IPC 地址（与 `j716f` 逐字节一致）**：
  - ADSP `qcom,lpass@17300000`（PAS 1，`0x8bb00000 + 37 MiB`）
  - SMEM `0x80900000`、IPCC `0x408000`（SPI 229）、AOSS QMP `0xC300000`、TCSR mutex `0x1F40000` idx 3、SMMU SID `0x1801`
  - 固件读取通道：`package/drivers/UfsDisk/` 导出 `native_ufs_part_find` / `native_ufs_part_read`（供读 `modem` 分区 ADSP 固件；原 `NativeUfs-dagu/NativeUfs.cpp` 已归档到 `package/_NO_USE/NativeUfs/`，符号与语义不变）。

---

## 2. 分阶段落地路线（可复用 `j716f` 60–70%）

1. **S0 前置取证**：**已完成**——`modem` 分区 ADSP 固件（`adsp.mdt` + `adsp.b00..b18`，37 MiB carveout）已离线解析并与 `j716f` 逐项对照（[`s0-facts.md`](s0-facts.md) §1/§3）；4 颗 CS35L41 的 TDM slot 映射已由 Phase C 逐颗纯音标定闭环（见下表）。
2. **Phase A 只读测绘 ✅**：`dagu-adsp` 读 SMEM/SMP2P/QMP/RSC，I2C 扫 4 颗 CS35L41 的 `DEVID/REVID`。
3. **Phase B 拉起 ADSP ✅**：PAS 1 启动 ADSP，打通 GLink `apr_audio_svc` 与 Q6AFE。
4. **Phase C 先出纯音 ✅**：`TERT_TDM_RX_0/1` + 4 颗 CS35L41 ASP 直通 DAC（绕过 Halo DSP，无需 `.wmfw`）逐颗发出 440/554/659/880 Hz，四声道标定完成。
5. **Phase D CoreAudio 接入 ✅（`v16c`）**：自研 `AudioServerPlugIn`（`DaguAudio.driver`）+ **19.2 MHz 时钟补丁**（必须，否则 IO 周期偏长 25% 导致卡顿）+ `boot.img` addon union-mount `/System/Library/Audio/Plug-Ins/HAL`。验收记录见 §2.2。
6. **Phase E 麦克风 ✅（`v18d` 内核 + `v18e` HAL 与真全双工，2026-12-08 已收口）**：订正硬件结论为 **4× WCD938x 模拟麦 → TX SoundWire `swr2` → Bolero TX Macro DEC0 → `TX_CODEC_DMA_TX_3`**（原 DMIC 假设不成立），`audio.mic 0..3` 四路实采全部 `rc=0`。**`v18e`：CoreAudio HAL 输入通路已验证**（`audio.cap 0 2000` → `periods=199(+199) peak=932 resync=0`）；与 `audio.tone 0xf` 并发 `periods=347(+148) gained_peak=428`，ASM session 1（播放）+ session 2（采集）同时 `rc=0`，真全双工成立。验收记录见 §2.3。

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

---

### 2.3 Phase E（内置麦克风录音）实机记录 —— `v18d`/`v18e`，2026-12-08 内核通路 + HAL 输入通路 + 真全双工 DONE & LIVE-VERIFIED

> 本节只写**已实机核实**的事实；Phase E 截至 `v18e` 已无未验证环节，未实测内容不写入。Phase A..D 内容未改动，与本阶段冲突处已在原处加注保留原文（见 §1 「麦克风」行、[`s0-facts.md`](s0-facts.md) §3.4）。

**归档镜像**：`gen/img/boot-v18d-audio-phasee-wcd938x-20261208.img`（`169,926,656 B`，SHA-256 `c90294ef2b53e35739a684ef8a7b1b8e96a76e52ef02a64bcfca084940a5d983`，内核麦克风通路打通）；`gen/img/boot-v18e-audio-phasee-captest-20261208.img`（`169,926,656 B`，SHA-256 `fd46e78c02a2d7632ca94e9c0cff2ab4577182850b4776287c7837ee55846321`，HAL 输入通路 + 真全双工验证）；host 单测 **9/9 套全过，共 3,284 CHECK**。

#### 2.3.1 硬件结论：不是 DMIC，是 4× WCD938x 模拟麦（推翻 Phase E 前置假设）

**判决证据**：`v17` 用 `audio.mic 0..3` 实扫 LPI GPIO `6/7/8/9`（即原假设的 DMIC clk/data），四路采样**精确全 0**。⇒ dagu（Xiaomi Pad 5 Pro 12.4 / SM8250-AC）**没有 Bolero LPI DMIC 物理焊接**。

**交叉印证**：原厂 MIUI `super.img` 的 `vendor_a` 内 `/vendor/etc/mixer_paths_overlay_static.xml` 与 `audio_platform_info.xml`。取法：**不需要解压 8.6 GB 镜像**，用 Python 流式解析 sparse + LP metadata + ext4 即可直接抽出目标文件。

**实际拓扑**：4 颗内置麦全部是 **WCD938x 模拟麦**，经 **TX SoundWire 主控 `swr2`** 进 Bolero TX Macro：

| 通道 | 走线 | MICBIAS |
|---|---|---|
| ADC1 | AMIC1（硬连） | MIC BIAS1 |
| ADC2 | INP3 | MIC BIAS2 |
| ADC3 | INP4 | MIC BIAS4 |
| ADC4 | INP5 | MIC BIAS3 |

- MICBIAS 全部 **2750 mV**（寄存器值 `(mv-1000)/50 = 0x23`），由 `pm8150a_bob`（**3.312 V**）供电；IO/buck 由 `pm8150_s4`（**1.8 V**）供电。
- WCD938x 完整控制 regmap 挂在 **TX** slave（`wcd938x-tx-slave`，reg `0x0d 0x1170223`）⇒ **不需要 RX SoundWire（`swr1 @ 0x03210000`）**。

#### 2.3.2 裸机实现要点（新增文件与关键改动）

| 项 | 内容 |
|---|---|
| 新增驱动 | `package/drivers/Audio/dsp/DaguSwrWcd.{h,cpp}`：裸机 **QCOM SoundWire v1.5 主控** + WCD938x 驱动（`swr2 @ 0x03230000`，`HW_VERSION = 0x01050001`） |
| 复位脚 | WCD938x 复位 = **TLMM SOUTH GPIO 32**（`0x0F520000`） |
| SWR 引脚 | LPI TX SWR 引脚 = **LPI GPIO 0/1/2** |
| 访问前置条件 | 访问 `0x032x` / `0x033x` MMIO 前**必须**先发 Q6AFE **`LPASS_HW_VOTE`**（`MACRO=3`、`DCODEC=4`）+ **4 路 Bolero MCLK**（`0x30B/0x30C/0x30D/0x310`，均 **19.2 MHz**） |
| 采集路径 | Bolero TX Macro 采集改走 **DEC0** 的 `SWR_MIC` 路径 → `TX_CODEC_DMA_TX_3 (0xB037)` |

#### 2.3.3 调试中定位并修复的 5 处寄存器级缺陷

逐条记「错在哪 / 证据 / 怎么改」。这 5 条是 `v18`→`v18d` 的主线，版本演进见 §2.3.5。

| # | 错在哪 | 证据 | 怎么改 |
|---|---|---|---|
| **1** | **LPI TX SWR 引脚 OE 误置**：双向 DATA 线被写成 `0x0207`（`OE=1` + `PULL_UP`）⇒ 从机无法 attach | `soc/pinctrl-lpi.c` 的 bias 编码：`DISABLE=0 / PULL_DOWN=1 / KEEPER=2 / PULL_UP=3`，`bit9 = OE`；与 `fdt.dts` 的 `tx_swr_*_active` 对照 | `CLK = 0x0004`、`DATA1/DATA2 = 0x0006`（`OE=0` + `KEEPER`/bus-hold），slew 三脚全开 `0x15` |
| **2** | **Bolero TX Macro SWR 复位脉冲缺失**（宏块侧 SWR 未进入可控态） | — | 写 `TOP_CSR_SWR_CTRL (0x0088)[3:0] = 0x0A`，并对 `CLK_RST_CTRL_SWR_CONTROL (0x0008)` 做 `0x02 → 0x01 → 清 0x02` 脉冲 |
| **3** | **SWRM 帧控制 `CLK_DIV` 写错**：`swrm_get_clk_div(9.6M, 9.6M)` 落到 `case 1 → 0`，端口活帧字写成了 `0x0005010F` | 正确活帧字应为 `0x0005000F`（`audio.wcd` 的 `frame: want=0x0005000f mcp1=0x0005000f` 对拍通过） | 按 `0x0005000F` 重算 `CLK_DIV`；**bank switch 后还要对旧 bank 镜像回写 DP 配置** |
| **4** | **WCD938x `ANA_TX_CH2/CH4` 的 TX-hold 位只置不清**：vendor 在同一个 ADC 上电事件里先置位再清零，净值 0；我们此前常置 1 ⇒ 等于把 TX FE 永久静音 | vendor `wcd938x.c:1681`（置位）与 `:1721`（清零）同属一次 ADC 上电事件 | 改为同一事件内「先置后清」，净值 0；另需补 `DIGITAL_CDC_REQ_CTL (0x3457)` 的 `0x02 → 0x02` 再 `0x01 → 0x00` 握手 |
| **5** | **Bolero `ADC_MUX0_CFG0` 选择器差 1（最致命）**：该字段是 **1-based**，写 `0..3` 会让 `mic 0` 选中 `ZERO`、`mic 1..3` 全部错位一路 | `smic_mux_text = {"ZERO","ADC0","ADC1","ADC2","ADC3",...}`，`BOLERO_ADC0 = 1` | 必须写 **`idx + 1`** |

**另有两条同属本次收口的细节**：

- **单通道 `TX_CODEC_DMA_TX_3` 应走 `DEC0`**（`active_channels_mask = 0x01`），对齐原厂 `va-enroll-mic` / `speaker-mic` 路径。
- **AMIC 的 `TX_PATH_SEC2` 闸门序列**：`0x02 → 25 µs → 0x01 → 6 ms`，**不可写 `0x00`**。

#### 2.3.4 实机验收数据（`v18d`，2026-12-08）

**`audio.wcd` 诊断输出（全部通过）**

```
wcd: probed=1 init=1 mic=1 rc=0 stage=12 hw=0x1050001
wcd dev: slv=1 dev=1 id=0x1170223/0xd chip=00000d01
wcd bus: bank=1 mcp=0x1 slv_st=0x4 irq=0x600
wcd regs: comp_st=0x1 cfg=0x3 params=0x36840c1 tx_swr=0x1 lpi=0x4/0x6/0x6 rst32=0x3c0/0x3
wcd frame: want=0x0005000f mcp0=0x002f0008 mcp1=0x0005000f rc=0/0
wcd codec: 300f=0x00 3457=0x02 scp44=0x40 scp_bit6=1 fails=0
wcd dp0: en=0x01 sc1=0x01 o1=0x01 o2=0x00 hc=0x00 lane=0x00
wcd dp1: en=0x01 sc1=0x01 o1=0x01 o2=0x00 hc=0x00 lane=0x00
```

**`audio.mic 0..3 1000`**（48 kHz / 16-bit / 1000 ms；四路均 `rc=0 got=100/100 96000B`）

| 通道 | 物理路线 | peak | mean | nz/48000 | 范围 |
|---|---|---|---|---|---|
| mic 0 | ADC1 / AMIC1（主麦） | 6447 | 522 | 47955 | [-6304, 6447] |
| mic 1 | ADC2 | 102 | 19 | 47204 | [-88, 102] |
| mic 2 | ADC3 | 94 | 19 | 47244 | [-83, 94] |
| mic 3 | ADC4 / AMIC5 | 2225 | 336 | 47953 | [-1970, 2225] |
- 四路均有真实本底噪声与对称波形、**零直流偏置**；`mic0`/`mic3` 为主副拾音麦，`mic1`/`mic2` 本底热噪更低。

#### 2.3.4b HAL 输入通路与真全双工（`v18e`，2026-12-08）

**`audio.cap 0 2000`（HAL 输入通路自检，即 `DaguAudioStream` 的 ASM session 2 capture → 128 KiB mono ring）**

```
rc=0 adc=0 ms=2000 periods=199(+199) peak=932 resync=0 in_rc=0 stage=32 active=1
```

- `gained_peak=932` —— HAL 输入环里**确有真实数据**（无采集周期时 `rc=-10`）。
- **读法**：`in_peak` 是引擎生命周期内的单调最大值，**不能**用来判断「本次是否静音」；判断本次有无声音要看 `gained_peak`。

**真全双工**：`audio.tone 0xf 440 4000 -18 0123 1`（4× CS35L41 全部 `pup=1`、`wr=99/99`）与 `audio.cap 0 1500` 并发：

```
periods=347(+148) gained_peak=428
```

- ASM session 1（播放）与 session 2（采集）**同时 `rc=0`**，即真全双工成立。

#### 2.3.5 版本演进与当前状态

**演进链**：`v17`（DMIC 假设，采出全 0）→ `v18`（WCD938x 首次枚举失败）→ `v18b`（引脚 + 复位修复，枚举通过但仍全 0）→ `v18c`（SWR/WCD 侧帧与 hold 修复）→ `v18d`（Bolero 侧差 1 修复，全链路打通）→ **`v18e`（HAL 输入通路 + 真全双工打通，Phase E 完成）**。

| 项 | 状态 |
|---|---|
| **已验证** | WCD938x 枚举、寄存器读写、4 路模拟麦采集（内核 `audio.mic` 通路） |
| **已验证** | CoreAudio HAL 输入通路：`DaguAudioStream` 的 ASM session 2 capture → 128 KiB mono ring → HAL 输入流（`v18e`，`audio.cap 0 2000` → `periods=199(+199) gained_peak=932`） |
| **已验证** | 真全双工：`audio.tone 0xf` + `audio.cap 0 1500` 并发 → `periods=347(+148) gained_peak=428`，ASM session 1/2 同时 `rc=0` |
| 原验收口径不可用的原因 | 该设备 iOS 上**没有「语音备忘录」App**（原口径「语音备忘录可录得清晰人声」不成立），因此改以 `audio.cap` 命令行自检验证，`v18e` 已通过 |

**验收口径（本阶段）**：内核侧以 `audio.wcd` 全绿 + `audio.mic 0..3` 四路 `rc=0` 且有真实本底噪声/对称波形为零；HAL 输入侧以 `audio.cap` 的 `gained_peak` 非零 + 与 `audio.tone` 并发时 ASM session 1（播放）与 session 2（采集）同时 `rc=0` 为零。`v18e` 两侧均已达成。
