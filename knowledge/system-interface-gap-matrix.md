# dagu iPadOS 17.7.11（21H461）全量系统接口缺口全景矩阵（v2 · 无盲区合流版）

> 更新日期：**2026-12-21**（v2 终版：Round 1 日志/崩溃/ADT × 方案 B1/B2 离线用户态反扫 × 方案 A 真机 4 门 XNU IOKit 探针开机+5 分钟交互全量合流）
> 依据证据（四路完整留存）：
> 1. **Round 1 静态+日志+崩溃**：`out/ipsw/21H461/kernelcache.decompressed`（237 kext / 862 personality / 47 `IOUserClientClass`）、`payload.img` 实注 `kernel.macho.adt`、`gen/bootlog/usb-20261221-013052.log`（74.5 分钟 / 775 次 Sandbox 拒绝）、`/tmp/dagu-crash-audit/`（272 份 `.ips`：89 真崩溃 / 60 ExcUserFault / 25 Jetsam / 79 OTA）。
> 2. **方案 B1（离线用户态反扫 · UI/显示/电源/HID）**：21H461 原版 `powerd`、`backboardd`、`SpringBoard.framework`、`CoreBrightness.framework`、`BrightnessControl.framework`、`IOMobileFramebuffer.framework`（全量 `IOConnectCall*Method` selector `0x03..0x77`）、`ProgressUI.framework`、`libMobileGestalt.dylib`、`BackBoardServices`/`BackBoardHIDEventFoundation`/`MultitouchHID`。
> 3. **方案 B2（离线用户态反扫 · 守护进程与门控）**：21H461 原版全部 **523 份 `LaunchDaemons/*.plist`** + **16 份 `LaunchAgents/*.plist`** 的 `com.apple.iokit.matching` 硬件门控全扫，以及 `wifid`、`bluetoothd`、`runningboardd`（`RunningBoard.framework`）、`locationd`、`PerfPowerServices`（`PowerlogCore`/`PowerlogLiteOperators`）、`mediaserverd`/`audiomxd`（`CoreAudio`/`MediaToolbox`）、`lockdownd`/`softwareupdated`。
> 4. **方案 A（真机 4 门 XNU 探针 · 静默失败无盲区捕获）**：临时挂钩 XNU `IOUserClient.cpp` 的 `matching miss / open fail / externalMethod fail / property miss` 静态 512 槽表，采得两份完整快照：
>    - 开机→桌面基线：`_work/tmp/iokit-audit-boot-20261221.txt`（`used=512/512`，`match=907 / open=127 / method=2,070 / prop=4,369`）
>    - 5 分钟全场景交互扫网（reset 后采集）：`_work/tmp/iokit-audit-interactive-20261221.txt`（`used=512/512`，`match=17,333 / open=469 / method=104,991 / prop=47,013`）

---

## 一、总览与关键突破（方案 A + B 新揭露的盲区）

相比仅靠日志看到的局部问题，本轮「静态反扫 + 动态 4 门探针」彻底摸清了 **21H461 全量系统接口边界**，最重大的 6 项新实证发现如下：

1. **GPU Sandbox 白名单实际漏了 8 个活跃进程（不只是 5 个），直接破案 `ScreenshotServicesService` 7 连崩**：5 分钟交互探针当场抓到 `ScreenshotServicesService` 被 `AGXAccelerator` MACF 拒绝 **174 次**（`0xe00002e2`），同时新抓到 `com.apple.social.*`（49 次）与 `CoreLocationVanillaWhenInUseAuthPromptPlugin`（49 次）；加上此前已知的 `com.apple.quicklook`（48 次，10 连崩）、`MediaRemoteUI`（53+58 次）、`mediaserverd`（6+58 次）、`com.apple.MapKit`（60 次）、`VoiceMemos`（58 次），共 **8 项**一次可清。
2. **开机进度窗 `unsupported screen class` 根因 100% 实锤**：B1 反汇编定位字面量归属 `ProgressUI.framework`（非 SpringBoard），它经 `libMobileGestalt` 依赖 `IOMobileFramebufferGetDisplaySize(0x08)` + `GetDotPitch(0x1c=28)` + `IODeviceTree:/product/display-corner-radius`；方案 A 当场抓到 `MobileGestaltHelper → IOMFB sel=28` 返回 `0xe00002f0 (kIOReturnNotFound)`（因 display provider 缺 `dot-pitch` 属性）。
3. **自动息屏/电源键链路的完整断点已钉死**：除 `board.toml` 的 `sleep-disabled=1`、缺 `DisplayDims`、`DaguBacklight` 缺 `IOPowerManagement` 外，方案 A 现场抓到两项关键实证：① 按电源键时 `backboardd → IOMFB sel=12 (_kern_RequestPowerChange)` 直接返回 **`0xe00002c7 (kIOReturnUnsupported)`**（开机 1 次 + 交互 2 次）；② `backboardd` 5 分钟内高频轮询 `NativeLegacyDisplay.underrun`（**23,714 次**）和 `IdleState`（**9,528 次**）全部 miss。
4. **所有 App 启动都在高频 miss 5 个 `/product` ADT 平台属性**：方案 A 实测 `Files`/`Photos`/`Preferences`/`mediaplaybackd`/`QuickLook`/`SpringBoard`/`backboardd` 累计 miss `soc-generation`（210 次）、`graphics-featureset-class`（52 次）、`device-perf-memory-class`（49 次）、`artwork-dynamic-displaymode`（49 次）、`graphics-featureset-fallbacks`（34 次），外加 `display-corner-radius` 与 `builtin-battery`。
5. **523 份 `LaunchDaemons` 硬件门控已确认无 P0/P1 遗漏**：全系统 23 个带 `com.apple.iokit.matching` 的 daemon 中，唯一因缺服务永不触发且与 dagu 硬件有关的是 **`watchdogd`（`IOWatchdog`）**（方案 A 开机阶段同样抓到 `watchdogd → IOWatchdog` miss），其余 22 个均已绕过或属无硬件（相机/NFC/UWB/SEP/USB Host）。
6. **`DaguPowerSource` 与 `AppleKeyStoreUserClient` 的精确缺失接口已摸清**：`SpringBoard`/`locationd`/`PerfPowerServices` 5 分钟内轮询 `DaguPowerSource` 的 `AdapterDetails`（2,550 次，内含 `FamilyCode`）、`AdapterInfo`（1,275 次）、`CapacityEstimated`（1,275 次）、`ChargingParameters`（1,275 次）全 miss；`keybagd`/`profiled`/`Preferences`/`SpringBoard` 频繁调用 `AppleKeyStoreUserClient` `sel=31`（43 次）与 `sel=8`（21 次）返 `kIOReturnUnsupported`。

---

## 二、分波次适配路线图（Waves A–D）

| 波次 | 主题 | 改动范围与投入 | 立即可见收益 |
|---|---|---|---|
| **Wave A（✅ 已实机验收 · `463cb34`）** | ① `SysHook` GPU 白名单补全 **8** 个进程；② `IO80211Interface` Sandbox 授权 + IOC 383；③ `DaguPowerSource` 补齐 `AdapterDetails(FamilyCode)` / `AdapterInfo` / `CapacityEstimated` / `ChargingParameters` / `ChargerData` / `BatteryData`；④ `/product` ADT 补齐标准只读身份属性 + display provider 补 `dot-pitch=264`；⑤ 清理 `NativeUfs` 22 次残留（`boot-wavea-sysiface-20261221-0811.img`） | **已完成** | 修好 **QuickLook** / **`ScreenshotServicesService`**、电池/Wi-Fi 轮询与 `GetDotPitch` / `ProgressUI` |
| **Wave B（✅ 已实机验收 · `ff6b7eb`/`b178b93`/`f4f442b`/`45d84c9`）** | ① **自动息屏/电源键亮熄屏与原生背光重构**：`IOMFB sel=12 (RequestPowerChange)` + `slot 298 updatePowerState` + `IdleState`/`underrun` + `IOMFBBrightnessLevel` 仅记录不驱背光 + 按 `21H461` `AppleARMBacklight` 原生契约重构 `DaguBacklight`（`IOCommandGate` + 17 项营销表/10 项校准表 `2/140/600 nits` + 四组 `IODisplayParameters` + ALS 微秒 `ReportInterval` 与 4 s 突发）+ `--no-auto-dim` 默认关闭；② CPU Prime 核 `845–2842 MHz` DVFS 读回延迟区分与同步（实测 `w=291 e=0 d=1`）；③ 触摸描述符补 `TipPressure/Width/Height` 与四边物理边框 `FromEdgeTip(0x800)`（`45d84c9` 兼容屏幕方向锁定与四边手势）（`boot-video-d5500-touch-edge-20261223-0236.img`） | **已完成** | **自动暗屏/自动锁屏、自动亮度与电源键亮熄屏全通**、Prime 核 0 错动态降频、方向锁定下四边手势正常 |
| **Wave C（✅ 已实机验收 · `3c25228`/`794c0ba`/`45d84c9`）** | ① **GPU DCVS `busy%` 7 档调频**（`A650DcvsCore` 采 19.2 MHz `GMU XOCLK_0` `gpu.busy_ticks` + `gpu.busy_pct` 节点，实测 31–34 FPS 轻载稳停 305 MHz、0 额外切频、0 错）；② **`IOMFB` 槽 232**（`sel=33 EnableDisableVideoPowerSavings` no-op）+ **`GainMapVersion=0` / `canvas-width` / `canvas-height`**（4B LE `OSData`）+ 清 `dagu_backlight_set_fixed_level` 死钩子；③ **`AppleD5500.allow-oold` 4B LE `OSData`（`<00000000>`）**（`45d84c9` 修复 `H264H8.videodecoder` `CFDataGetBytePtr` 类型契约，保留 `HEVCSupported=true`）；④ 经 21H461 反汇编 + 真机实证排除/延后项：`+0x1618` `defaultFbSurface` 会被 `WindowServer` 混入正常换帧序列致全黑帧闪黑（已回退）、`AegirPoster` XR10 延后、`AppleKeyStore sel=31/8` / `IOGPU type=1` / `watchdogd` / `DaguSensorHid` 日志均按原厂语义保留（`boot-video-d5500-touch-edge-20261223-0236.img`） | **已完成** | 轻载 31–34 FPS GPU 稳停 305 MHz 零锯齿降功耗、消除 `sel=33` 与 `allow-oold` 类型崩溃、彻底排除伪需求与闪黑坑 |
| **Wave D（实存外设与系统能力）** | ① Wi-Fi 定位 + SPU 6 轴 CoreMotion & 指南针（`0xFF00/0x0A`）；② 67W 双电荷泵快充+USB-PD（`bq2597x`+`pm8150b_pdphy`）+ 状态栏电量实时刷新；③ USB OTG/DP（`ps5169`+`sde_dp`）；④ 磁吸键盘 `nanosic,803`、主动笔+`p9418` 反充、Camera Spectra 480（已实证剔除不存在的 `aw8697` 马达与 `bcm4775` GNSS） | **大**（按专题逐项推进） | 补齐 Wi-Fi 定位/运动框架与实存外围硬件功能 |

---

## 三、全量系统接口缺口矩阵（P0–P3）

### P0 — 直接导致崩溃 / 核心功能缺失 / 高频阻塞

| ID | 子系统 | 缺失/异常接口 | 四路交叉证据 | 根因与适配方向 | 成本 |
|---|---|---|---|---|---|
| **P0-1** | **GPU / SysHook 沙箱** | `AGXAccelerator` 的 `NativeSandboxGrantProcess` 白名单漏 **8** 个系统进程 | **方案 A 交互实测**（`0xe00002e2`）：`ScreenshotServicesService` **174 次**、`MediaRemoteUI` **53 次**、`com.apple.social.*` **49 次**、`CoreLocationVanillaWhenInUseAuthPromptPlugin` **49 次**、`com.apple.quicklook.extension.previewUI` **48 次**；**开机+Round 1**：`com.apple.MapKit` 60 次、`mediaserverd` 6+58 次、`VoiceMemos` 58 次；**CrashReporter**：QuickLook 33s 内 10 连崩、`ScreenshotServicesService` 7 崩 | 在 `package/core/SysHook/profiles/SysHookProfileIpados17.cpp` 的 `gGpuSandboxClients` 追加这 8 项（逐项核实 XNU 16 字节 `p_comm` 精确截断前缀，如 `ScreenshotServic`/`com.apple.quickl`/`com.apple.social`/`CoreLocationVani`/`com.apple.MapKit`/`MediaRemoteUI`/`mediaserverd`/`VoiceMemos`），同步更新 `test_syshook.cpp` 黄金串 | **极小** |
| **P0-2** | **Power / Display / Backlight** | **自动息屏、电源键亮熄屏与显示休眠全链路** | **静态+B1**：`board.toml:210` `sleep-disabled=1` 被 `IOPMrootDomain` 拒掉所有空闲/按键睡眠；`powerd` 检查 `IOPMrootDomain["Supported Features"]` 缺 `DisplayDims`；`DaguBacklight` 无 `PMinit`/`registerPowerDriver`/`setPowerState`；`IOMFBBrightnessLevel` 只记日志不生效；**方案 A 实测**：按电源键触发 `backboardd → IOMFB sel=12 (_kern_RequestPowerChange)` 返回 **`0xe00002c7 (Unsupported)`**（开机 1 + 交互 2）；`backboardd` 5 分钟轮询 `NativeLegacyDisplay.IdleState` **9,528 次**、`.underrun` **23,714 次** 全 miss | ① 核查 `IOMFB sel=12` 为何未命中 `NativeLegacyDisplay` 槽 344 并修通；② `NativeLegacyDisplay` 发布 `IdleState`/`underrun` 属性；③ 补 `DisplayDims` + `DaguBacklight` 标准 PM 状态机 + `IOMFBBrightnessLevel`（16.16 定点）真实驱动；④ 电源键/霍尔唤醒验证后再清 `sleep-disabled=1` | **中** |
| **P0-3** | **Display / MobileGestalt / ADT 平台身份** | Display provider 缺 `dot-pitch`、`/product` 缺 `display-corner-radius` 及 5 项平台能力属性 | **B1 反汇编**：`ProgressUI` `unsupported screen class` 源于 `libMobileGestalt` 调 `IOMFB GetDotPitch(0x1c)` + 读 `/product/display-corner-radius`；**方案 A 实测**：`MobileGestaltHelper → IOMFB sel=28 (0x1c)` 返 **`0xe00002f0 (NotFound)`**；5 分钟内多进程高频 miss `IOPlatformDevice` 的 `soc-generation`（210 次）、`graphics-featureset-class`（52 次）、`device-perf-memory-class`（49 次）、`artwork-dynamic-displaymode`（49 次）、`graphics-featureset-fallbacks`（34 次）、`builtin-battery`（4 次） | ① 在 `NativeLegacyDisplay` provider 发布正确 `dot-pitch`（对应 12.4" 2560×1600 ≈ 243–264 ppi 的 16.16 定点或原厂 J120 值）；② 对照原版 J120AP ADT 在 `board.toml` `/product` 补齐 `display-corner-radius` 与上述标准只读能力属性（不动 `model`/`product-id`）；③ 实机核验 `GetDotPitch` 与 `ProgressUI` 日志 | **小** |
| **P0-4** | **Metal / CoreImage 渲染栈** | `AegirPoster`（`CAMetalLayer setPixelFormat:`）、`KaleidoscopePoster`、`Measure` 崩溃 | **CrashReporter**：`AegirPoster` **28 崩**（26/28 `-[CAMetalLayer setPixelFormat:]` 抛异常，最新启动日志仍 11 次 `clientDied`）、`KaleidoscopePoster` 5 崩、`Measure` 5 崩（注：`ScreenshotServicesService` 7 崩极可能已由 P0-1 白名单直接解决，Wave A 后复测） | 核对 `NativeAdrenoMetal` 的 `CAMetalLayer` 支持像素格式列表（如 `BGRA10_XR` / `RGBA16Float` / `BGR10A2Unorm` 校验）与 `AGXAccelerator.BaseAddressAlignmentRequirement` 属性（方案 A 交互期捕获 3 次 miss） | **中** |

---

### P1 — 明显功能缺损 / 高频错误 / 关键体验项

| ID | 子系统 | 缺失/异常接口 | 四路交叉证据 | 根因与适配方向 | 成本 |
|---|---|---|---|---|---|
| **P1-1** | **Wi-Fi 控制面与沙箱** | `IO80211Interface` 缺 `NativeSandboxGrantProcess`；未实现 4 个高频 `setProperty` + `kBandSupport`/`Cyclops IE` | **方案 A 开机+交互**：`configd`（3+2 次）与 `wifid`（3 次）`open IO80211Interface type=0` 返 `0xe00002e2`；**Round 1**：`DaguWifiNet.cpp:1030` 对 `ExternelPowerState`（每 2s）、`AppState`、`HeartBeat`、`AppAwareParams`、`kBandSupport(-3903)`、`Cyclops IE(-3900)` 返 `EOPNOTSUPP`；**方案 A 交互**：`mDNSResponder` 查 `mDNS_Keepalive` 99 次、`wifid`/`configd` 查 `IO80211VirtualInterfaceRole` 38 次 | 在 `SysHookProfileIpados17.cpp` 补 `SYSHOOK_ROLE_WIFI`（`wifid,configd`）并挂到 `IO80211Interface`；在 `DaguWifiNet.cpp` 按语义实现或干净应答上述 4 个 `setProperty` 与基础查询 | **小** |
| **P1-2** | **Power / Battery 元数据** | `DaguPowerSource` 缺 `AdapterDetails(FamilyCode)` / `AdapterInfo` / `CapacityEstimated` / `ChargingParameters` / `ChargerData` / `BatteryData` | **方案 A 5 分钟实测**：`AdapterDetails` **2,550 次**（`SpringBoard` 1,275 + `locationd` 1,275）、`AdapterInfo` **1,275 次**、`CapacityEstimated` **1,275 次**、`ChargingParameters` **1,275 次**（`PerfPowerServices`）、`AppleRawBatteryVoltage` 3 次；**B2 反汇编**：`locationd` 读 `AdapterDetails.FamilyCode`，`PowerlogLiteOperators` 读 `AppleRawAdapterDetails`/`ChargerData`/`BatteryData`/`AppleRawBatteryFlags`/`BatteryHealth` | 在 `DaguPowerSource::update()` 中统一发布 `AdapterDetails` 字典（含 `FamilyCode`/`Watts`/`Current`/`AdapterVoltage`/`Description`）、`AdapterInfo`、`CapacityEstimated=false`、`ChargingParameters`、`AppleRawBatteryVoltage` 及 `ChargerData`/`BatteryData` 基础字典 | **小** |
| **P1-3** | **CPU Performance (EPSS)** | Prime 核（Cluster 2）`845 MHz` 写频后回读仍为 `2842 MHz` | **Round 1 内核日志**：`DaguCpuDvfs.cpp:237` / `DaguEpss.cpp:554` 出现 `write 845 MHz failed; readback idx=0 2842MHz != req idx=0 845MHz`（2 `[E]` + 2 `[W]`） | 检查 `DaguEpss` Prime 簇 `perf_state` 索引/表项映射与 thermal floor 互锁，修复最低档降频逻辑 | **小–中** |
| **P1-4** | **Display / IOMFB 扩展 selector 与默认 surface** | `IOMFB` `sel=3` (`GetLayerDefaultSurface`)、`sel=33` (`VideoPowerSavings`)、`sel=79` (`GetBlock`)、`sel=50/55/68/57/22/73` 失败；provider 非 `AppleARMIODevice` | **方案 A 实测**：`backboardd` 调 `sel=3` 返 `0xe00002bc`、`sel=33`（8+1 次）/ `sel=79`（2+1 次）/ `sel=50`（2 次）/ `sel=55,68,57,22,27,29,84` 返 `0xe00002c7`、`sel=73` 返 `1`；`GainMapVersion`（6 次）/`PanelLayout`（2 次）miss；**Round 1**：`PosterBoard`/`CollectionsPoster` 24 次属性拒绝，`provider was not AppleARMIODevice`、`No Default FB Surface found` | ① 补完整 `installDefaultSurface()`（独立 IOSurface，严禁复用合成器 surface）；② 逐项核对 `sel=33/79/50/55/68` 是否可安全 no-op 或返回合理默认值；③ 补 `NativeLegacyDisplay` 只读属性（`GainMapVersion`/`PanelLayout`/`canvas-width`/`canvas-height`）并放行 `PosterBoard` 只读属性 | **中** |
| **P1-5** | **Touch HID 手势与压力** | 触摸描述符缺 `TipPressure`/`Width`/`Height`；`FromEdgeTip` 四边全置位 | **Round 1 + B1**：`HxTouchPoint.w` 未进 `DaguHidReport`（描述符缺 `0x0D/0x30`、`0x48`、`0x49`）；`FromEdgeTip(0x800)` 在 48 px 四边全置位而非仅当前底边；**方案 A**：`backboardd` 查 `IOHIDEventDriver` 的 `HIDEventServiceProperties`（121 次）、`displayUUID`（43 次），`IOHIDEventServiceUserClient sel=2` 返 `Unsupported`（21 次） | 在 `DaguHidReport.h` 补 `TipPressure`/`Width`/`Height`（保持 10 槽唯一 ID 全排列单测）；`FromEdgeTip` 按 `sensor.motion.orient` 仅置位当前底边 | **小–中** |

---

### P2 — 系统完整度 / 调度优化 / 日志降噪

| ID | 子系统 | 缺失/异常接口 | 四路交叉证据 | 适配方向 | 成本 |
|---|---|---|---|---|---|
| **P2-1** | **KeyStore (`AppleKeyStoreUserClient`)** | `sel=31 (0x1f)`、`sel=8 (0x08)`、`sel=32/57/135` 返 `kIOReturnUnsupported` | **方案 A 开机+交互**：`sel=31` 被 `profiled`(17)/`keybagd`(12)/`Preferences`(11)/`SpringBoard`(3) 共调 **43 次**；`sel=8` 被 `SpringBoard` 调 **21 次**；`sel=32`(2)/`sel=57`(`sharingd`)/`sel=135`(1)/`sel=17`(`corespeechd` `NotFound`) | 核对 `package/drivers/KeyStore/` 与 21H461 `AppleKeyStore` selector 表，确认 `sel=31`/`sel=8` 语义（多为 passcode/lockstate/MKB 扩展查询），按无 SEP 语义返回合理值或留作已知限制 | **小–中** |
| **P2-2** | **RunningBoard GPU 调度角色** | `AGXAccelerator` 拒绝 native IOGPU `type=1` 打开 | **B2 反汇编**：`RunningBoard` 调 `IOGPUDeviceCreate`（`type=1`）→ `IOGPUDeviceSetAppGPURole` 管前后台 GPU QoS；**方案 A 开机**：`runningboardd` `match IOGPU`（1 次）、`backboardd` `open AGXAccelerator type=1` 返 `0xe00002c7`（`A650Publish.cpp:1236` 有意拒 `type=1`） | 评估是否补最小 `type=1` 只读/角色桩（仅响应 `setAppGPURole`），不影响当前渲染主链，中低优先 | **中** |
| **P2-3** | **GPU DCVS 轻载降频** | 当前按 250 ms 空闲超时而非 `gpu.busy_ticks` 降频 | 已有硬件 `gpu.busy_ticks`，轻载 5–20 Hz 动画/OSD 时锁 670 MHz | 将 `A650DcvsCore` 升级为 `busy%` 逐档升降频（305/442/670 MHz） | **中** |
| **P2-4** | **Sensors HID 描述符 & CoreMotion 6 轴** | 6 颗 `DaguSensorHid` 报 `Invalid digitizer transducer`；磁力计缺 `0xFF00/0x0A`+`Transport="SPU"`、6 轴 `deviceMotion` 缺 `ReportInterval`/`BatchInterval` | **Round 1**：开机 6 次 `Invalid digitizer transducer`；既有逆向记录：`CLIoHidInterface` 缺 SPU 属性致 `deviceMotion` 不可用；**方案 A**：`backboardd` 查 `IOHIDEventDriver` `SampleInterval`/`Orientation`/`Placement` | 修正 `DaguSensorHid` descriptor Usage/Collection；按需补磁力计 `0xFF00/0x0A` 与 SPU 属性响应以激活原生 6 轴 `deviceMotion` | **小–中** |
| **P2-5** | **UFS 残留 / Audio 临时目录 / akd TMPDIR** | 22 次 `Couldn't alloc class "NativeUfs"`；`audiomxd` `/private/var/tmp/AudioCapture` mkdir 拒 1 次；`akd` `/var/mobile/tmp` EPERM | **Round 1 内核日志 & syslog** | 清理 `NativeUfs` 残留 personality；早启预建 `/private/var/tmp/AudioCapture`；核查 `/private/var/mobile/tmp` 权限 | **极小** |
| **P2-6** | **Video (`AppleD5500`) 属性** | `AppleD5500.allow-oold` 缺失 | **方案 A 交互**：`mediaplaybackd` 播视频时查询 `AppleD5500.allow-oold` **12 次**均 miss | 核查 21H461 `MediaToolbox`/`AppleD5500` 对 `allow-oold` 的语义（Out-Of-Line Decode 开关），确认是否应置 `false` 或 `true` | **极小** |
| **P2-7** | **`watchdogd` (`IOWatchdog`)** | 523 份 `LaunchDaemons` 中唯一真硬件遗漏门控 | **B2 静态全扫 + 方案 A 开机**（`match #46 watchdogd key=IOWatchdog`）：`AppleARMWatchdogTimer.kext` 需 `wdt,s5l8960x` 节点 | 日常不阻塞；若需系统级卡死自动重启看门狗，可对接 SM8250 WDT 发布 `IOWatchdog` 兼容节点 | **中** |
| **P2-8** | **OTAUpdate 根设备 & NVRAM `/options`** | 缺 `EmbeddedDeviceTypeRoot` 与 `IODeviceTree:/options` NVRAM | 79 份 OTA restore 日志（`0xE00002E2`）；`softwareupdated`/`lockdownd` NVRAM 读写失败 | 移植机无需 Apple OTA，保持现状或静默后台检查即可 | **低** |

---

### P3 — 刻意取舍红线、正常轮询与明确忽略清单（绝不要盲目补！）

#### 1. 四条绝对不可触碰的红线
- **❌ 绝不给 `thermalmonitord` 暴露原厂 `J120AP` HID 温度传感器名**：会导致 heavy thermal 档直接下发 `dtBacklight=0` 黑屏（见 `_work/modules/sensors/design.md:23`）。当前由自研 `DaguThermal` + EPSS 控温。
- **❌ 绝不删除 `/defaults/vmm-present=1`**：`CONFIG_XNU_SHENG_PMGR=n` 下 AMFI 依赖它跳过 PMGR 检查。
- **❌ 绝不恢复 `com.apple.fairplayd*` 三个 Mach 名**：`wifi-supplicant.toml` 刻意摘除以防灰壁纸与卡死（方案 A 交互期 `lskdd`/`fairplayd.A2` 15,501 次 `com_apple_driver_FairPlayIOKit` miss 属预期无害结果）。
- **❌ 绝不在 ADT 伪造 `/arm-io/{pmgr,disp0,gpu,vxd}` 或 `/backlight`**：会触发原厂 Apple kext 按 Apple MMIO 地址盲探高通硬件导致内核崩溃。

#### 2. 方案 A 实证为「正常轮询 / 非故障」的项（不要误报）
- `IOMobileFramebufferUserClient sel=6 (SwapWait)` 返回 `0xe00002d5 (kIOReturnNotReady)`（56,008 次）—— 正常的非阻塞帧等待轮询。
- `AGXDeviceUserClient sel=0` 返回 `0xe00002d6 (kIOReturnTimeout)` / `0xe00002d5 (kIOReturnNotReady)`（~49,000 次）—— 正常的 GPU fence 等待轮询。
- `nfcd` 遍扫全树 `IONameMatch`、`MobileGestaltHelper` 遍扫 `IOClassNameOverride` / `mac-address-ethernet0`、`wifid`/`gamed` 查 `IO80211Interface` 可选 PPP/TTY/VMNET 属性（`IOTTYBaseName` 等 15 项）—— 系统枚举探测无害行为。

#### 3. 无对应硬件 / 刻意不实现（归档忽略）
- **SEP / Biometric / Baseband / NFC / UWB / Camera**：`AppleCredentialManager`、`AppleAuthCP`、`AppleMesa`、`AppleBaseband`、`AppleStockholm*`、`rose`、`AppleH{6,9,10,13,16}CamIn`、`AppleJPEGDriver`、`AppleAVE2Driver`、`AppleVXD{375,390,393}`、`AppleSRSDriver`、`AppleM2ScalerCSCDriver`、`AppleCLCD/CLCD2/AppleH1CLCD/AppleM2CLCD`（仅 demo/legacy 探测，主显示走 `IOMobileFramebufferLegacy`）。
- **Broadcom 专用 / 配件栈**：`marconi-bt`、`AppleBCMWLANCoreFirmwareLoader`（**不要造壳**）、`AppleBluetoothModule`、`AppleBCMWLANBusInterfacePCIe`、`IOAccessory*`、`IOPortTransportState`、`AppleUSBHost*`、`AppleSmartBatteryManager`（1,647 次 BDC 探测，不影响电量百分比）、`AppleSMC`/`AppleBTM`/`ApplePPM`/`ApplePMGR`。
- **Wi-Fi 高级扩展**：8 个未实现 `APPLE80211_IOC_*`（AWDL/AirDrop/Ranging/Sensing/LQM-crashtracer/TRAP/Per-Ant Noise），基础联网与 5 GHz 不受影响。
- **LaunchDaemons 其余 22 项**：`accessoryd`、`device-o-matic`、`ioupsd`、`ptpd`、`gamecontrollerd`、`corecaptured`、`biometrickitd.mesa`、`nearbyd`、`nfcd`、`remoted`、`usbsmartcardreaderd`、`wifiFirmwareLoader`、`storage_mounter`、`mobilerepaird`、`dietapplecamerad`、`iomfb_fdr_loader`、`diskarbitrationd`/`userfsd`、`AppleCredentialManagerDaemon`、`analyticsd`、`lockdownd`（已由自建 `AppleUSBDeviceMux` marker 绕过）。
