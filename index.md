# UniXNU-dagu 工作记录（`_work`）

> 更新：**2026-12-28**
> 项目：用 UniXNU（XNU 内核移植）把 iPadOS 17.7.11（21H461）跑到小米平板 5 Pro 12.4（`dagu`，SM8250-AC，8+128）；与 Android 双系统（`boot_a`/`boot_b`，`unixnu` 分区 48 GiB）。
> 本文件只放**全局现状、子系统状态表、里程碑索引与路由指针**，长正文与细节归各自权威文档。

---

## 0. 当前现状与最新黄金基线

**当前状态（2026-12-27 ✅ 黄金基线 `02df537`；Wave D-2 Stage 1–3b 双电荷泵直充 + USB-PD 架构收口全线真机验通并本地提交）**：在 Waves A–C 四层架构收口（`b01b897`）、Wave D-1（`bcd7f58` + `b38e252`）、Safari `WebKit.GPU` 修复（`57716d9`）、SMP/SPMI 加固（`bd94919`）及横屏单趟直画 100–115 FPS / SDE Rotator R3 方案 I / Metal 前端瘦身（`4cae101`..`936653c`）的基础上，**Wave D-2 Stage 1–3b 已全部真机验通并本地提交**（`3ebce7e` / `512d6ed` → `e4862ea` → `a111466` → `17a867b` → `9cd5dbc` → **`02df537`**）：开机默认双 SC8551A 2:1 直充（逃生口 `dagu-cp=0`/`dagu-cp-dual=0`）、USB-PD Core FSM 统一 CP-PPS 策略权威与 AMS 串行化/防卡死恢复、非 PPS PD 默认 Fixed 9V/2A（纯 5V 主机保留 15W）、SC8551A 实时管脚 `masterVbatMv` 窗口守卫 + `ENABLE_CP→PRE_TUNE` 自愈、`DaguBatteryHub` 可中断快醒、`BUS_OCP 0xAF` 掩码、`4200/4450 mV` 压阶 `100 mV` 下行迟滞，以及 `power.cp.*` / `dagu-osd` / `DaguDiag` / `web-diag` 有符号净功率与直充输入功率闭环。热机 14% SOC 实测头端 **59.0 W** / 平板端 **53.0 W** / 电池净充 **+42.4 W（10.11 A）**；最终 `pdarch` 镜像 410/0 PD TX、3× C-to-C 一次拉起零 `HARD_RESET`/零 `cp-no-switch`、交叉 A-to-C 18 W / Mac 15 W 全通。下一焦点为 **Wave D-3**（USB OTG/DP、相机；键盘/笔暂缓）及 GPU 后续评估（`air2nir` 对比 `metal2vulkan`、可选移除 `writecombine.patch`）。

| 基线项 | 当前真值 |
|---|---|
| **代码仓本地 HEAD** | `UniXNU-dagu @ 9c9fbb0`（D-038 全阶段收口：`9823260` 公开主仓自洽化 + `521073d` 启动参数小写 `0x` 位掩码与日志解耦 + `9c9fbb0` 19 模块 `ARCHITECTURE.md` 标准化与门禁；`../UniXNU/` 零改动，全部未 push） |
| **文档仓本地 HEAD** | `_work @ HEAD`（已同步 `29dfd0e` / `02df537` 黄金基线：Wave D-2 Stage 3b 收口、路线图/资产/README 同步，未 push） |
| **最新真机黄金镜像（已实测）** | `gen/img/boot-waved2-stage3b-pdarch-20261227-2118.img`（`02df537` Wave D-2 Stage 3b 最终收口：双泵直充 + USB-PD 策略/AMS 架构重构 + 实时管脚 VBAT 自愈，`169,926,656 B` / 162.1 MiB，SHA-256 `f62482d8…`） |
| **最新 D-038 收口镜像（已实机点亮）** | `gen/img/boot-d038-refactor-20261228-0419.img`（`UniXNU-dagu @ 9c9fbb0`，含 `9823260` + `521073d` + `9c9fbb0`，`169,926,656 B` / 162.1 MiB，SHA-256 `cbf35996…`，2026-12-28 04:33 已实机点亮只读自检全绿：`usb-20261228-043327.log`，RTC `build-epoch=04:18:41`、8 核、16 DebugUtil 标签、`SysHook 6/6`、`Apps SMMU gfsr=0`、全子系统在线、`klog_lost=0`；接 Mac 5V 未测 C-to-C 快充，仅 140 s 见 1 条 BT `uartSendFrameTimed` 告警且 `bluetoothd` 未崩） |
| **上一真机黄金基线** | `gen/img/boot-waved2-stage2b-usbpd-elevate-20261224-2039.img`（`a111466` Wave D-2 Stage 2b：开机默认 USB-PD + 9V/PPS 升压 + 5 s keep-alive，SHA-256 `305a8c50…`） |
| **再上一基线（Safari）** | `gen/img/boot-webkit-gpu-mig-clean-20261224-1833.img`（`57716d9` Safari `WebKit.GPU` 持久 A650 VM + 6 项定向沙盒拒绝归零 + `AppleD5500` 574 帧零拷贝，SHA-256 `90fc33ff…`） |
| **Wave D-1 基线** | `gen/img/boot-waved1-spu-wifiloc-20261223-1257.img`（Wave D-1 6 轴 CoreMotion/磁力计 + Wi-Fi 定位/自动时区，SHA-256 `a518d9be…`） |
| **Payload / TrustCache / Addon** | 37 条显式 `board.toml` 参数口径（`dagu-cpu=4` / `dagu-gpu=0xfff` / `dagu-display=0x4` / `dagu-video=0x3d` / `dagu-audio=0x3f3` / `dagu-power=0x7f` / `dagu-sensor=0x67f` / `dagu-usb=0x3` / `dagu-bt=0x5` / `dagu-wifi=0x3` / `vsync=120` / `armcpu-edge=1`） / `audio-fw` / `gpu_addon` / `dagu-diagd` + `dagu-osd` + `dagu-tcrestore` / `data_ramdisk_sha256=null` |
| **离线全仓门禁** | `bash scripts/check-device.sh` **PASS**（44/44 suites；`macho_gate` 42/42；`check-modules.py --check-unixnu-clean` **PASS**：19/19 `build.mk`、19/19 模块 `ARCHITECTURE.md` 6 节/行数/自洽门禁、强符号 0 重复、0 静态构造器）；`DaguDiag` `CoreTests` **494/494 PASS** |

---

## 1. 全机子系统现状一览（`2026-12-27` 核验）

| 层级 / 模块 | 代码路径（19 模块 = 19 `.a`） | 状态 | 关键实测 | 权威文档 |
|---|---|---|---|---|
| **Core 公共底座 / 观测** | `package/core/Common/`（`debug`/`hwmonitor`/`mmio`/`fs`/`init`/`bootlog`/`types.h`） | ✅ | `HWMonitor` v3 85+ 节点在线、`STATS v=3`；`dagu-diagd` 新增 `/api/app/{install,uninstall,list}` + `dagu-tcrestore` 开机恢复；宿主机 `dagu-install.py` + `DaguDiag` App 实机全通 | `knowledge/soc-architecture-refactor.md`、`../package/core/Common/ARCHITECTURE.md` |
| **Core 板级真源与编排** | `package/core/Board/`（5 张真源表 + `DaguBoardInit` L0–L6 + `DaguBoardCmds`） | ✅ | `dagu_board_init_run_bsd()` 统一收口 L0–L3 早启（含 L2 动态 TrustCache），XNU 早启补丁 3→1 | `knowledge/soc-architecture-refactor.md` |
| **Core OS 适配与 Hook** | `package/core/OsProfile/`（产 `libSysHook.a`）+ `scripts/dagu/compose-hooks.py` | ✅ 动态 TC | `mode=manifest` + 零 XNU 补丁动态 TrustCache + `PacCompat.h` / `OsIdentity.h` / `DaguHidStage.h` / `profiles/<os>/OsAbiOffsets.h` | `knowledge/syshook-architecture.md` |
| **SoC SM8250 单主权** | `package/soc/Qcom/`（`QcomSocConfig.h` + 18 IP：`adc/apr/clk/dpu/epss/geni/ipc/iris/pcie/pinctrl/rpmh/scm/slpi/smmu/spmi/tsens/ufs/usb`） | ✅ | 18 个片内控制器单一硬件主权；`apps_smmu` `gfsr=0x0`、`kept_fw=1`；SPMI 共享锁 `perr=0` | `knowledge/soc-architecture-refactor.md` |
| **存储 (UFS / 单 APFS)** | `package/drivers/UfsDisk/`（→ `libUfsDisk.a`） | ✅ Wave 2 | 单 47 GiB 动态 APFS 整盘容器（OS+Data 共享空间，无 Data seed）+ 33 预装系统应用叠挂自愈（旧三容器 `NativeUfs` 已随 D-038 退役移除，历史见 git） | `../package/drivers/UfsDisk/ARCHITECTURE.md`、`modules/storage/single-apfs-design.md` |
| **显示 & 背光** | `package/drivers/Display/`、`package/drivers/Backlight/` | ✅ | DPU 零拷贝直扫接线 `QcomDpuScanout`（`60/120 Hz`）+ `GainMapVersion`/`dot-pitch`/`canvas-width|height`；原生 `AppleARMBacklight` 双 KTZ8866（17 营销/10 校准表 `2/140/600 nits` + 自动息亮屏） | `modules/display/status.md` |
| **GPU (Adreno 650)** | `package/drivers/Adreno650/`（5 块目录 + `shaders/`，单 `.a`） | ✅ 横屏直画 100–115 FPS | `dagu-gpu-dcvs=1`（305–670 MHz）、无阻塞 `BoFree`（−97.9%）；方向 A `QuartzCore` `text_fixups` 横屏单趟直画 `1600×2560, rot=0` 实测 **100–115 FPS** 与竖屏持平、`disp.rotstatus jobs=0`；保留 SDE Rotator R3（方案 I）并退役用户态旋转补丁 + 前端瘦身（`4cae101`..`936653c`） | `../package/drivers/Adreno650/ARCHITECTURE.md` |
| **Safari / `WebKit.GPU` 渲染** | `../patches/xnu/fixes/dagu-native-sandbox-mig-map.patch`（+ `patches/xnu/series`） | ✅ 2026-12-24 | `NativeSandboxGrantProcess` 扩到 `WebKit.GPU` MIG/trap/syscall 过滤（`57716d9`）：6 项定向沙盒拒绝归零、保持持久 A650 VM（`id=27 asid=68`），`WebKit.GPU` CPU 140.2 s → 7.3 s（19×），GPU `iss=ret=5838` 0 err/hang，`AppleD5500` 574 帧 100% 零拷贝 | `../patches/README.md`、`modules/gpu/` |
| **CPU 调频 & 温控** | `package/drivers/Performance/`（`governor/` + `thermal/`；`epss/` 已下沉 `soc/Qcom/epss/`） | ✅ Wave 2 | `dagu-epss=4` 50 ms 动态 DVFS + Prime 核读回同步 + 主板 5 NTC `VIRTUAL-SENSOR` + TSENS 硬顶温控闭环 + 1500 ms 触摸保底 | `knowledge/dagu-roadmap.md` §M4 |
| **电源 / 充电 / RTC** | `package/drivers/Power/`（`platform/battery/charging/rtc`） | ✅ Wave D-2 收口 | 双 BQ27Z561 1S2P（SBS 充正放负 + 可中断 200 ms 快醒）；SMB5 `2500mA` + SW JEITA；PM8150 RTC 2026 年正常；Stage 1–3b 全线验通（`17a867b`/`9cd5dbc`/`02df537`）：默认双 SC8551A 2:1 直充 50/50 均流（热机头端 **59.0 W** / 平板端 **53.0 W**，25°C 冷机 ~44 W）、USB-PD 统一策略权威与 AMS 串行化（410/0 TX、3× C-to-C 零 `HARD_RESET`/零 `cp-no-switch`）、A-to-C 18 W / Mac 15 W 正常及 `power.cp.*` / OSD / `DaguDiag` / `web-diag` 展示闭环 | `modules/charging/status.md` |
| **触摸 / 按键 / 传感器** | `package/drivers/{Touch,Buttons,Sensors,KeyStore}/` | ✅ Wave D-1 | HX83121A 110 Hz（9B 压力宽高 + 四边 `FromEdgeTip`）；PM8150 按键（80 ms 脉宽）；SLPI FastRPC+SEE（Accel/Gyro 25 Hz、Mag 10 Hz）+ 6 轴 CoreMotion/磁力计（`0xFF00` 双顶层 + `ReportInterval` 动态 10/50 Hz）+ ALS 4 s 短突发 | `modules/sensors/design.md` |
| **音频 (Audio)** | `package/drivers/Audio/`（`kernel/` + 纯用户态 `userland/`） | ✅ Halo DSP + ACDB | ADSP ping `6 ms`；4×CS35L41 Halo DSP `0x400a4 v0.43.1`（OTP 98 项 + `dac=0x32` + 4 颗阻抗校准 `set=2` + 热恢复零重载）；高通 AVCS/Q6ADM ACDB 扬声器（`dev=15/0x10010314`）& 2ch 双麦（`dev=15002/0x10010316`）双端 `fb=0`；WCD938x 模拟麦全双工 + CoreAudio HAL 全通 | `modules/audio/design.md`、`s0-facts.md` |
| **视频 (Video IRIS2)** | `package/drivers/Video/`（`codec/core/services` 单 `.a`；硬件层下沉 `soc/Qcom/iris/`） | ✅ 解编全通 | `AppleD5500` 硬解（`allow-oold` 4B LE `OSData` + `HEVCSupported=true` + 4K60 零拷贝 + 4 档 OPP）+ `VtParavirt` `,ver=3` 硬编全绿 | `../package/drivers/Video/ARCHITECTURE.md` |
| **蓝牙 (QCA6390)** | `package/drivers/Bluetooth/` | ✅ | SE6 SPI 607 + Skywalk `ok=1`、`bluetoothd` 0 丢包、真实蓝牙音箱配对连接通过 | `modules/bluetooth/status.md` |
| **Wi-Fi (QCA6390)** | `package/drivers/Wifi/` | ✅ Wave D-1 | `ath11k` + DW MSI + `en0` 5 GHz 联网 + 动态硬件信道表 / `IOC 423` / 真实 `SCAN_CACHE_CLEAR`；`locationd` Wi-Fi 定位与自动时区已验通 | `modules/wifi/status.md` |
| **USB / usbmux** | `package/drivers/Usb/`（→ `libUsb.a`） | ✅ | Apple 复合身份（CDC 串口 + 原生 usbmux），`bad=0 tx_dropped=0 timeouts=0`，`pymobiledevice3` 全通 | `modules/usb/status.md` |

---

## 2. Wave D 推进顺序 & 尚未点亮的外围器件清单（真源：实机 `fdt.dts` + Android root 核验）

### 2.1 Wave D 实存外设与能力清单（按推进优先级排列）

| 优先级 / 类别 | 专题 / 外围器件 | 板载硬件（实机 `fdt.dts` & Android `i2c` 实证） | 状态 | 备注 |
|---|---|---|---|---|
| **Wave D-1 · 系统能力** | **Wi-Fi 定位 + SPU 6 轴 CoreMotion & 指南针** | 复用现有 `en0`（QCA6390）+ SLPI LSM6DSO/AK0991x | ✅ 已验通 | `bcd7f58` 真机确认 6 轴 CoreMotion/磁力计与 Wi-Fi 定位/自动时区全通；同步收尾 `ReportInterval=8000` 空闲回落 |
| **Wave D-2 · 电源快充** | **67W 双电荷泵快充 & USB-PD** | 双南芯 `SC8551A`（`bq2597x-master/slave`，wrap2 SE15/16 `0x66`）+ `pm8150b_pdphy`（PPID `0x217`） | ✅ 已验通 | Stage 1–3b 全线本地收口（`3ebce7e`/`512d6ed`/`e4862ea`/`a111466`/`17a867b`/`9cd5dbc`/`02df537`）：双泵默认开启、50/50 均流（热机头端 59 W / 平板端 53 W，25°C 冷机 ~44 W）、USB-PD Core FSM 统一策略与 AMS 串行化（410/0 TX、零 `HARD_RESET`/零 `cp-no-switch`）、交叉 A-to-C 18 W / Mac 15 W 与 `power.cp.*` 遥测闭环；物理口径：PDO#5 `67.1 W` 为头端/市电标称，1S2P 2:1 平板端极限 ~53–54 W |
| **Wave D-3 · 电源/接口** | **USB Host (OTG) & DP 外接显示** | DWC3 Host + `mi,ps5169`（SE17 `0x28`）+ `sde_dp_aux`（`i2c-11`）+ `fsa4480`（SE15 `0x42`） | ⬜ 未开始 | 当前 USB 仅 Device 侧（CDC + usbmux）；外接 U 盘/键鼠与 Type-C DP 输出 |
| **配件 / 交互** | **磁吸键盘（Pogo-Pin）** | `nanosic,803`（SE2 `0x4c`，GPIO 83/141/46/127/155） | ⬜ 暂缓（无实物） | 无固件依赖，有实体键盘套即可立项 |
| **配件 / 交互** | **主动触控笔 + 侧边无线充笔** | Himax `HX83121A` 笔模式 + `idt,p9418`（SE8 `0x3b`） | ⬜ 暂缓（无实物） | WEST 霍尔吸附检测（GPIO 136/138）已有，需实体笔测试 |
| **重型子系统** | **前后摄像头 & 闪光灯** | Spectra 480 ISP + `cam-sensor`/`actuator`/`flash` | ⬜ 未立项 | 工作量最大，需对接 iPadOS `CMIOExtension` / 相机框架 |
| **低优先级** | **SAR 人体接近电容感应** | `Semtech SX932x ×2`（挂 SLPI） | ⬜ 暂不做 | 仅用于无线电法规射频降功率，iPadOS 日常使用无感知 |

> **已证伪硬件不存在（2026-12-23 实机 Android root + `fdt.dts` 实锤，已移除）**：
> - **线性马达（`aw8697` / `pm8150b_haptics`）**：`aw8697@5A` 显式 `disabled` 且原 GPIO 130 已作屏幕 ENP；`CONFIG_INPUT_QTI_HAPTICS` 未开；Android `mVibratorControllers` 为空、无 vibrator HAL 二进制。
> - **GNSS 定位芯片（`bcm4775` / `airoha`）**：`dagu-sm8250.dtsi` 整段注释且原 GPIO 46 已作键盘 `status_pin`；真机 `fdt.dts` 零节点；Android 无 `android.hardware.location.gps`、无 GNSS HAL、无 `gps` provider（原厂仅走 Wi-Fi 网络定位）。

### 2.2 已有模块的已知尾项与顺延观察（不阻塞）

1. **明日待处理 · 充电长时直充 R1/R2/R3**：详见 [`modules/charging/status.md`](modules/charging/status.md) §0.4（原始日志 `gen/bootlog/usb-20261227-233636.log`、`charging-extract-usb-20261227-231819.txt`）：R1 动态降额 `Source_Capabilities` 下 9/9 次 `pps-lost → Fixed 9V → HARD_RESET` 循环；R2 26 min 末段 `TUNE` VBUS 过冲 `10256 mV` 触发 `VBUS_ERRORHI + slave-hard-fault` 锁 `FAULT_LATCHED`（考虑补 `deadHi` 守卫并将故障拍 `REG0A/0B/0D/10/11` 升为 `INFO/WARN`）；R3 `Tskin 41.0°C` 无迟滞抖动评估。
2. **远端推送**：所有本地提交均需经用户显式同意后推送至 `origin/main`（`UniXNU-dagu` ahead 3：`9823260`/`521073d`/`9c9fbb0`；`_work` ahead 3：`4cf12d5`/`e592ec9` + 本次充电取证记录提交）。
3. **电源/休眠（深睡遗留）**：自动息屏、电源键亮熄屏与原生 `AppleARMBacklight` 已闭环；长按物理电源键、设置页滑动关机与整机深睡（S2R）待后续评估。
4. **显示与输入细节**：软键盘 `.?123` 宽度与自签 IPA 黑边适配；横屏 DPU 旋转/UBWC 减拷贝观察。
5. **Sensors/亮度微调**：后置光感 `BU27030` 如需参与自动亮度可按 `0xFF00/0x08` 接入 `CBRearALSModule`；`sm8250_lsm6dso_0.json` `min_odr=20`（26 Hz）省电批处理观察。
6. **视频与多媒体观察项**：WebCodecs `latencyMode:'realtime'`（`ftvc`）与超长循环回放 `videocodecd` 内存增长观察。

---

## 3. 已完成里程碑速查表（按时间倒序）

| 日期 | 里程碑 | 关键提交 / 黄金镜像（`gen/img/`） | 核心成果 |
|---|---|---|---|
| **2026-12-28** | **D-038 全阶段收口：公开主仓自洽化 + 启动参数小写 `0x` 位掩码 + 19 模块 `ARCHITECTURE.md` 标准化** | `UniXNU-dagu@9823260`..`9c9fbb0` / `_work@4cf12d5`..`HEAD`<br>`boot-d038-refactor-20261228-0419.img`（`cbf35996…`，✅ 04:33 实机点亮只读自检全绿） | 6 个正式构建脚本迁入 `scripts/build/`（`_work/tools/build/` 留 3 个转发壳），清理 `package/_NO_USE/` 与冗余 tmp/资产；16 条自研启动参数收口为显式小写 `0x` 位掩码并解耦 `DebugUtil` 日志标签（`521073d`）；19 模块统一为唯一 6 节 `ARCHITECTURE.md`、删除 4 份退役根文档并接入 `check-modules.py` 门禁（`9c9fbb0`）；`build-all.sh kernel-boot` + `verify-boot-artifacts` + `check-device.sh` 44/44 全绿；2026-12-28 04:33 真机点亮自检全绿（`usb-20261228-043327.log`，接 Mac 5V 未测 C-to-C 快充，140 s 见 1 条 BT `uartSendFrameTimed` 告警且 `bluetoothd` 未崩） |
| **2026-12-27** | **Wave D-2 Stage 3a/3b：双 SC8551A 2:1 直充 + USB-PD 策略/AMS 架构收口** | `UniXNU-dagu@17a867b` / `9cd5dbc` / `02df537`<br>`boot-waved2-stage3b-pdarch-20261227-2118.img`（`f62482d8…`，✅ 已实测） | 开机默认双 SC8551A 2:1 直充（200 ms 节拍、`rampingUp` 禁卸副泵、`BUS_OCP 0xAF`、`4200/4450 mV` 压阶 `100 mV` 下行迟滞、空闲零 I2C）；USB-PD Core FSM 统一 CP-PPS 策略权威（降额 `Source_Capabilities` 保持 PPS）+ 非 PPS 默认 Fixed 9V/2A（保留纯 5V 15W）+ AMS 串行屏障与 1 s 超时恢复；`dagu_dc_cp_vbat_mv()` 实时管脚电压 + `VBUS_ERRORHI/LO` 守卫 + `ENABLE_CP→PRE_TUNE` 自愈 + `DaguBatteryHub` 零延迟唤醒；`power.cp.*` / OSD / `DaguDiag` / `web-diag` 闭环。热机 14% SOC 实测头端 **59.0 W** / 平板端 **53.0 W**（ΔI 11 mA）；`pdarch` 410/0 TX、3× C-to-C 一次拉起零 `HARD_RESET`/零 `cp-no-switch`、25°C 冷机 ~44 W 与 A-to-C 18 W / Mac 15 W 交叉全通；`check-device.sh` 44/44（charging 8,672 + battery 253 + diagd 542 checks）+ `CoreTests` 494/494 PASS |
| **2026-12-26–27** | **横屏单趟直画 100–115 FPS + SDE Rotator R3 方案 I + GPU 前端瘦身 + SMP/SPMI 加固** | `UniXNU-dagu@bd94919`、`4cae101`..`936653c`（本地提交，未 push） | SMP 启动变量 PoC 刷缓存与 SPMI 共享等待 `IODelay` 加固；SM8250 SDE Rotator R3（`mdss_rotator@aea8800` 460 MHz + UBWC 4.0）完整保留驱动与 `DRO0/1/2` 桥接；方向 A `QuartzCore` `text_fixups` 横屏单趟直画 `1600×2560, rot=0` 实测 **100–115 FPS** 与竖屏持平、`disp.rotstatus jobs=0`；退役用户态 Metal 旋转补丁并瘦身 iOS 17 前端补丁与台账 |
| **2026-12-24（晚）** | **Wave D-2 Stage 2b：USB-PD 9V/PPS 升压 + 5 s keep-alive + PowerSource 上报** | `UniXNU-dagu@a111466`<br>`boot-waved2-stage2b-usbpd-elevate-20261224-2039.img`（`305a8c50…`，✅ 已实测） | 开机默认 `dagu-pd=1`（`SAFE_5V`；`dagu-pd=0` 禁用、`dagu-pd-9v=1` 选 9 V）；SMB5 `USBIN_ADAPTER_ALLOW_OVR (0x1344)` 白名单 `{0x01,0x02,0x08}` 与 `CONTINUOUS -> REQUEST -> PS_RDY -> FORCE_9V/FORCE_5V` 精确时序；9 V 只夹输入 `ICL <= 2000 mA`、保留电池 `FCC = 3000 mA`；`DaguBatteryHub -> DaguPowerSource` 发布 `kIOPSFamilyCodeUSBCPD (0xE000400A)` + 真实电压/电流/瓦数。小米 90W C-to-C：6 PDO（含 `PDO#5 PPS 3600-11000mV 6100mA 67.10W`），Fixed 9V/2A 18 W（`allow 0x08 -> 0x02`，`pd-hv icl=2000mA fcc=3000mA`），PPS 8.5V/2A 17 W 持续 22.6 s、`ppsKA=4/0`；总 72/72 SPMI IRQ（0 spurious）、`tx=13/0`、`rx=26`、0 错误；host 7,201 checks PASS（charging 5,771 + battery 253 + spmi 1,177），`check-modules --check-unixnu-clean` PASS |
| **2026-12-24（晚）** | **Wave D-2 Stage 2a：TYPEC/PDPHY 中断 + 事件驱动 USB-PD 3.0 Sink** | `UniXNU-dagu@e4862ea`<br>`boot-waved2-stage2a-typec-irq-20261224-2002.img`（`90e6d899…`，✅ 已实测） | `qcomSpmiV5WriteBytes()` + `DaguUsbPdCore.h` / `DaguUsbPd.cpp`：TYPEC `0x215` attach/detach IRQ + PDPHY `0x217` IRQ + Hard Reset 全量 reopen + `ldoa2` RPMh vote；小米 90W C-to-C（6 PDO）、小米 120W A-to-C（Hard Reset 恢复 + 4 PDO）、Host PC USB-C（1 PDO，控制台不中断）；57/57 SPMI IRQ、0 spurious、0 错误 |
| **2026-12-24** | **Safari `WebKit.GPU` 沙盒 MIG/trap/syscall 修复** | `UniXNU-dagu@57716d9`<br>`boot-webkit-gpu-mig-clean-20261224-1833.img`（`90fc33ff…`，✅ 已实测） | `NativeSandboxGrantProcess` 扩到 `WebKit.GPU` 的 MIG/trap/syscall 过滤（`dagu-native-sandbox-mig-map.patch`）：严格放行 `IOConnectMapMemory64/UnmapMemory64`（`msgh_id 2863/2864`）与受限 self introspection（`mach_vm_region_recurse`、`thread_info`、`thread_self_trap`、`sigaltstack`）；`WebKit.GPU` 保持持久 A650 VM（`id=27 asid=68`），6 项定向沙盒拒绝（`syscall-mig 118/119/255/318`、`syscall-mach 27`、`syscall-unix 53`）= 0，CPU 140.2 s → 7.3 s（19×），GPU `iss=ret=5838` 0 err/hang，`AppleD5500` 574 帧 100% 零拷贝（均值 1.61 ms） |
| **2026-12-24** | **Wave D-2 Stage 1 完成（电源状态栏 + 快充只读探针）** | `UniXNU-dagu@3ebce7e`..`512d6ed` | `DaguPowerSource` OSBoolean/PD contract 完整属性（迟发布、单次发布、有效电量保真）；QUPv3 wrap2 `0x52010` clk + `QcomSpmiV5` 外设 IRQ / slot 锁 + PDPHY `irqApid` 加固；双 SC8551A / `0x217` 只读探针 + `chg.fastprobe`（只读、控制台触发）；用户 2026-12-24 真机确认状态栏电量百分比随充电自动刷新（10% → 35%+），Stage 1a 遗留 UI 检查关闭 |
| **2026-12-23** | **Wave D-1：SPU 6 轴 CoreMotion/磁力计 + Wi-Fi 定位/自动时区** | `UniXNU-dagu@bcd7f58` + `b38e252`<br>`boot-waved1-spu-wifiloc-20261223-1257.img`（`a518d9be…`，✅ 已实测） | SLPI 25/10 Hz 6 轴 CoreMotion/磁力计（`DaguDiag` Sensors 出数、零错）+ `en0` 动态信道表 / `IOC 423` / 真实 `SCAN_CACHE_CLEAR` 的 Wi-Fi 定位与自动时区；`IOHIDFamily` `ReportInterval=8000` 息屏空闲回落 |
| **2026-12-21** | **音频 Phase F：4×CS35L41 Halo DSP 功放保护/OTP 解包 + 高通 ACDB 扬声器 & 2ch 双麦校准闭环** | `UniXNU-dagu@33af9d1`..`1a7b6d4`<br>`boot-audio-halo-acdb-20261221-0018.img`（`ce9c2989…`，✅ 已实测） | 离线打包 `cs35l41-fw.bin` + `acdb-fw.bin`；4×CS35L41 补齐 `cs35l41_otp_unpack()`（98 项 `osc=0x88/ldoa=0x40a6`）、Rev B2 errata、去 `HALO_CORE_SOFT_RESET` 脉冲、清 `PLL_FORCE_EN`（`0x510`）与启核前 `ASP_RX1_EN`，4 颗全达 `halo=2 / fs=48000 / dac=0x32 / cal_set=2 / fb=0`；高通 ACDB 经 `AVCS_CMD_REGISTER_TOPOLOGIES (0x12923)` + `SET_PP_PARAMS_V6` 实装扬声器 `dev=15/0x10010314` 与 2ch 双麦 `dev=15002/0x10010316`，CoreAudio 实播 ~83.5 s + 双麦实录 ~17.4 s 零回退 |
| **2026-12-18（晚）** | **GPU & 屏幕 120 Hz 帧率优化 Wave 1** | `UniXNU-dagu@22753bc`..`1861227`<br>`boot-fps-w1-20261218-2221.img`（`2af03877…`，✅ 已实测） | 拆掉四大手刹：`boot_log_step` 门控去每 ioctl 2× UFS 同步刷盘 + 无锁 `recordMethod`；iOS 17 `AdrenoMetal` 关冗余 16 MiB×2 `sys_dcache_flush`；EPSS 新增 8 核 busy% 采样/`cpu.load`；`board.toml` 开 `armcpu-edge=1` 解锁大核调度 + 恢复 `vsync=120`。实测 `Swap→Retire` p50 `9.17→4.00 ms`、`Retire` p50 `8.38 ms`、`Swap ≤ 9 ms` `30.7%→69.9%`（均 `106.9 FPS`/峰值 `114.4 FPS`），8 核大核吃满负载、0 故障 |
| **2026-12-18（下午）** | **Display D1 + GPU 90°/270° 横屏旋转（含 `CABackdropLayer` 修复）+ 四层重构 + Sensors 降频** | `UniXNU-dagu@09e6f44`..`1e45e51` / `_work@b09d912`<br>`boot-sensors-throttle-20261218-1706.img`（`b8a385d3…`，✅ 已实测）<br>`boot-landscape-backdrop-fix-20261218-1519.img`（`2f88f052…`，✅ 已实测） | ① Common/Qcom/Audio/HID/Sensors 四层重构（空闲唤醒降 ~90%、SLPI 15 s watchdog、`DaguHidStage.h`）；② Display D1（`DaguDisplayMode` 单一真源 + stride 诊断）；③ `AdrenoMetal` bridge 逻辑影子纹理（`NativeMetalRotation.rs` + `rotate_convert.ll` + Apple 20/20 oracle）与 `PlaneBinding::physical_texture()` 修复横屏小组件四角与时钟/Dock 毛玻璃错位（实机全绿）；④ `1e45e51` Sensors 降频 + HID 静置死区门控实机验收通过（`polls=10/s`、`temp=每3s`、`als=每10s`、静置 HID `~59→4.89 份/s`、`drop=0 err=0`） |
| **2026-12-18（上午）** | **Sensors 全栈 S1–S3-2（SLPI FastRPC + SEE 5 颗物理传感器开机自启 + `web-diag` 22 节点）** | `UniXNU-dagu@307fda4`..`2c16fe6`<br>`boot-sensors-s32-live-v2-20261218-1035.img`（`b085e2f4…`） | 统一 Sensor Hub 仲裁 + AP TSENS/ADC5/WEST 霍尔 + CoreBrightness ALS 桥；SM8250 SLPI PAS-12、SMMU `0x541..43`、SCM `HYP_ASSIGN`、GLINK 延迟认领、FastRPC 反向 `apps_std`（含 `SC_METHOD==31` 扩展方法 `33=frename`）+ 512 KiB `HexFs`；开机 6 s 异步自启实时订阅 LSM6DSO（Accel/Gyro + 硬件自动旋转迟滞）、AK0991x（Mag）、TCS3701（前光感）、BU27030（后光感），全部直喂 HID/`HWMonitor` 22 节点/`web-diag`，与 Audio ADSP 共存零错 |
| **2026-12-17** | **Wave 2 单 47 GiB APFS + 33 应用自愈 + `package/` 四层重组 + SysHook Phase 3** | `UniXNU-dagu@3da895d`..`61f3cdb` / `_work@709fab5`..`8bdf5b5`<br>`boot-staged-apps-selfheal-20261217-0845.img`（`761b8dff…`） | 自研 `UfsDisk` 单 47 GiB 动态 APFS 容器 + 无 seed `boot.img` + `owner-staged-apps=1` 33 应用叠挂与 `IconState.plist` 自愈；`package/{core,soc,drivers,_NO_USE}` 重组 + `scripts/dagu/macho_gate.py` + `scripts/dagu/userland/`；`DaguBoardInit::dagu_board_init_run_bsd()` 统一早启，全仓补丁收敛至 18 条；`check-device.sh` 31/31 与真机全绿 |
| **2026-12-16** | **GNU Make `build.mk` + 19 目录 = 19 `.a` 统一重构** | `UniXNU-dagu@72b02b3` / `_work@31009a4`<br>`boot-mk-build-20261216-1721.img`（`a916a69f…`） | 删 17 个重复 Python 构建脚本，落地 `dagu.mk`+`module.mk`+`dagu-cc.py`+19 `build.mk`；`Media/{Audio,Video}` 归一；31/31 host 全绿，实机全子系统零异常 |
| **2026-12-16** | **SysHook Phase 1–2 落地** | `UniXNU-dagu@712bdce` / `_work@0b919e7`<br>`boot-syshook-20261216-0606.img` | 4 条 `dagu-*-mount.patch` 收口为 `dagu-syshook-mount.patch`；`SysHook` + `compose-hooks.py` 单趟编排 `addon.bin`/`hooks.manifest`/`owner-trust.bundle`；实机 `mode=manifest records=6 failed=0` |
| **2026-12-16** | **`HWMonitor` v3 + `Performance`/`Power`/`Sensors` 解耦** | `UniXNU-dagu@c28dcc7` / `_work@2a1b37b`<br>`boot-hwmon-power-sensors-20261216-0315.img`（`6ecc00f6…`） | 无锁 SeqLock 值槽节点中心、`STATS v=3`、`web-diag` `HwStore` 底层分割；移除 `dagu-diagd` 无效用户态 OSLog（CPU 降至 0.04%）；全链路单位换算核实闭环 |
| **2026-12-15** | **整仓高通 SoC 四层解耦（Wave 0–4）** | `ca7559e`..`55900d7`<br>`boot-refactor-w34-usbfix-20261215-2345.img`（`48c50f18…`） | 建立公共底座 / Qcom 单主权 / 板级真源四层 DAG，Apps SMMU/RPMh/SPMI/GCC/TLMM/GENI/SCM/IPC 全部收口单主权，`usb0` UEFI bypass 零写入保留 |
| **2026-12-13–15** | **Video M0–M5.1 硬解与硬编全线打通** | `boot-v159-vtpv-epfr-20261215-0756.img`（`37fe42d1…`）<br>`boot-v154-lock-split-20261214.img`（`3ac184dc…`） | IRIS2 HFI 4xx + `AppleD5500` 4K60 零拷贝硬解 + 4 档动态 OPP；路线 A `VtParavirt` `,ver=3`（含 `epfr`）WebCodecs H.264/HEVC 全绿 |
| **2026-12-12–13** | **GPU 架构重构与性能收底（GAP-22 + v115–v119）** | `UniXNU-dagu@f39f27f`..`c788262`<br>`boot-v119-60hz-20261213-0010.img`（`e0d059d5…`） | 每进程独立 SMMU 页表 + `CP_SMMU_TABLE_UPDATE(0x53)` 硬件切表 + `StatusPage`/`SubmitManifest` + `owner_uncached` 判据（`CacheMaint` 降 400×）+ `DebugTrace v2`/Perfetto/火焰图/SQLite 工具链 |
| **2026-12-11–12** | **v95b–v111 稳定性 / 真 `iPad7,1` / 设置与 RTC 闭环** | `ad66d7c` / `95c8c43`..`5a55461`<br>`boot-v111-gpu-bo-extents64k-20261212-0453.img` | `lockdownd` `create_cesm_context` 4B 补丁恢复原生 `iPad7,1` 与彩色壁纸；`dagu-premodload-lock-order.patch` 根治开机死锁；3-key `fairplayd` 摘除修好 `locationd`/`Preferences` hang；PM8150 RTC 恢复 2026 年 |
| **2026-12-09–11** | **M3 USB usbmux + M4 120Hz/EPSS/GPU-IRQ + M5 充电/蓝牙/Wi-Fi** | `ca71b5b` / `fde98c4` / `3cde262` / `c1aff5e` / `97679f2` / `47a9ceb` | 原生 usbmux（v50）、DPU 零拷贝 120 Hz（v55b）、EPSS 调频（v54）、SPI 300 GPU 真中断 + 异步 Submit（v56b/v58）、SMB5 2.5A 充电（v60）、QCA6390 蓝牙全栈（v87）与 Wi-Fi `ath11k` 联网（v95b） |
| **2026-12-06–08** | **GPU A6 全彩桌面 + M0/M1/M2 基础外设点亮** | `boot-fl55-20261205-2310.img`（`2ec3aef7…`）<br>v10 / v12h / v18e | Adreno 650 + ZAP PAS 13 全彩进桌面；触摸/双背光/按键；`debug` v2/HUD/PSCI；双 BQ27Z561/霍尔/Motion；4×CS35L41 + 4×WCD938x 全双工音频 + CoreAudio HAL |

---

## 4. 路由

| 想知道 | 去哪 |
|---|---|
| **全机硬件模块点亮路线图（M0→M5）** | `knowledge/dagu-roadmap.md` |
| **整仓四层 SoC 架构规范与单主权边界** | `knowledge/soc-architecture-refactor.md` |
| **SysHook 架构契约（内核挂载 + 声明式构建编排）** | `knowledge/syshook-architecture.md` |
| **驱动移植通用流程、类型/日志硬门禁（D-019）** | `knowledge/bringup-playbook.md`、`decisions.md` |
| **公共底座 / 日志框架 / `HWMonitor` v3** | `../package/core/Common/ARCHITECTURE.md`、`../package/core/Common/hwmonitor/HWMonitor.h` |
| **存储（Wave 2 单 47 GiB APFS / `UfsDisk`）** | `../package/drivers/UfsDisk/ARCHITECTURE.md`、`modules/storage/single-apfs-design.md` |
| **板内/Web 硬件测试台 & 实时监控工具** | `tools/web-diag/README.md`、`tools/monitor/dagu-monitor.py`、`tools/forensics/dagu-{trace,cdc}.py` |
| **构建链封装、脚本目录与补丁目录** | `tools/README.md`、`knowledge/scripts-catalog.md`、`../patches/README.md` |
| **仓库落点、禁止项、提交规范、构建机制** | `knowledge/repo-placement.md`、`knowledge/project-mechanics.md`、`knowledge/unixnu-official-flow.md` |
| **硬件事实（地址/拓扑）与资产/启动状态** | `knowledge/hardware.md`、`assets.md`、`modules/bringup/status.md` |
| **显示子系统状态（零拷贝直扫 / 横屏专题）** | `modules/display/status.md`、`modules/display/notes.md` |
| **GPU（Adreno 650）计划、架构与硬件取证** | `../package/drivers/Adreno650/ARCHITECTURE.md`、`modules/gpu/` |
| **视频（IRIS2 / `AppleD5500` / `VtParavirt`）计划、架构与规格** | `../package/drivers/Video/ARCHITECTURE.md`、`modules/video/` |
| **音频 / 传感器 / 充电 / USB / 蓝牙 / Wi-Fi 状态与设计** | `modules/audio/{design,s0-facts}.md`、`modules/sensors/design.md`、`modules/charging/status.md`、`modules/usb/status.md`、`modules/bluetooth/status.md`、`modules/wifi/status.md` |
| **重大方向决策历史（D-001..D-038）** | `decisions.md` |

---

## 5. 文件地图（新增/删除 md 必须改这张表）

| 文件 | 性质 | 更新时机 |
|---|---|---|
| `index.md` | living | 全局焦点、基线镜像、子系统状态或路由/文件地图变化 |
| `decisions.md` | 只追加 | 重大方向与架构决定（D-001 起） |
| `assets.md` | living | 仓库/资产/产物/本机工具链变化 |
| `knowledge/dagu-roadmap.md` | living | 全机阶段路线、模块拆分或优先级变化 |
| `knowledge/soc-architecture-refactor.md` | living | 四层 SoC 公共底座与硬件单主权规范演进 |
| `knowledge/syshook-architecture.md` | living | SysHook 内核驱动、声明式 `hooks/` 与编排契约演进 |
| `knowledge/bringup-playbook.md` | living | 驱动移植规范、门禁或调试通道演进（含 D-019 硬门禁） |
| `knowledge/scripts-catalog.md` | living | `scripts/` 与 `scripts/dagu/`（`dagu.mk` 等）增删/引用变化 |
| `knowledge/repo-placement.md` | living | 落点/禁止清单变化 |
| `knowledge/hardware.md` | living | 硬件事实增补 |
| `knowledge/project-mechanics.md`、`unixnu-official-flow.md` | living | 构建机制 / 官方流程变化 |
| `tools/README.md`、`tools/forensics/bootlog-tools/README.md`、`tools/web-diag/README.md`、`tools/dagu-install/README.md`、`tools/dagu-diag-app/README.md` | living | `_work/tools/` 用法变化 |
| `modules/storage/single-apfs-design.md` | living | 单 47 GiB APFS 容器与预装应用叠挂规范 |
| `modules/bringup/status.md`、`notes.md` | living / 追加 | 真机启动状态与备忘 |
| `modules/display/status.md`、`notes.md` | living / 追加 | 显示子系统状态、零拷贝直扫与横屏专题 |
| `modules/gpu/hardware/*`、`evidence/*`、`known-facts.md`、`gpu-audit-master.md`、`irq-design.md` | living / 追加 | GPU 硬件事实、取证与审计底账（架构权威在 `../package/drivers/Adreno650/ARCHITECTURE.md`） |
| `modules/sensors/design.md`、`hardware/p0-facts.md` | living | 传感器 Hub 设计与 P0 硬件/ABI 事实 |
| `modules/audio/design.md`、`s0-facts.md` | living | 音频拓扑、S0 实证与分阶段路线 |
| `modules/usb/status.md` | living | USB 复合描述符、usbmux 因果链、`usb.*` 命令与验收 |
| `modules/charging/status.md` | living | SMB5 提流策略、SW JEITA、Wave D-2 快充/USB-PD 与 `chg.*` 验收 |
| `modules/bluetooth/status.md`、`phase-{b,c}-design.md`、`phase-c2-plan.md` | living | QCA6390 蓝牙全栈设计与实机验收 |
| `modules/wifi/status.md`、`phase-{b,c}-design.md`、`settings-interface-audit.md` | living | QCA6390 Wi-Fi（PCIe/SMMU/MHI/ath11k/en0）设计与验收 |
| `modules/video/design.md`、`m2-apple-d5500-spec.md`、`m2-iosurface-bind-table.md`、`m4-iosurface-nv12-spec.md`、`m5-iris2-encode-spec.md`、`m51-vtparavirt-ver3-spec.md` | living / 定稿 | IRIS2 / `AppleD5500` / `IOSurface` / `VtParavirt` `,ver=3` 硬件与协议权威规格（架构权威在 `../package/drivers/Video/ARCHITECTURE.md`） |

---

## 6. `_work/` 目录布局

```text
_work/                         # 独立 git 仓（远端 UniXNU-dagu-docs）；顶层封闭白名单
├── index.md                   # 本文：全局焦点、基线、子系统表、里程碑与路由
├── decisions.md               # 重大方向决策（只追加）
├── assets.md                  # 资产清单
├── knowledge/                 # 跨模块通用知识（架构、路线、构建、脚本、硬件）
├── modules/<模块>/            # 按模块归口（代码仓已有 ARCHITECTURE.md 时不重复建）
├── tools/                     # 跨模块工具：build / forensics / dual_sys / monitor / web-diag
├── third-party/               # 第三方只读参考（含 LLM-Docs 上游镜像）
└── tmp/                       # 临时产出兜底（.gitignore 忽略，阶段结案清空）
```

## 7. 规则

- 仓库边界、命名、提交、验收规则见 [`../AGENTS.md`](../AGENTS.md) 与 [`../work-rules.md`](../work-rules.md)。
- 构建输出在 `../out/`，待测镜像归档在工作区顶层 `../../gen/img/`（**严禁**放进 `UniXNU-dagu/gen/img/`），密钥备份在 `../../gen/key/`。
- 临时产物一律写 `tmp/`（`_work/tmp/` 或 `_work/modules/<m>/tmp/`），不提交，阶段结束清空。
