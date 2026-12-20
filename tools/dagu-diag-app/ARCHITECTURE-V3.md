# DaguDiag v3 架构设计蓝图

> 生效日期：2026-12-20 · 作者：Lead（架构契约，代码实现严格对齐本文）

## 1. 设计目标与边界

1. **彻底放弃通用 JSON 模板**（删除 v2 的 `Schema.swift`、`ConfigLoader.swift`、`AutoPages.swift`、`WidgetViews.swift`、`default-config.json`）。
2. **朴素实用、零花哨**：固定侧栏导航 + 清晰表格/数值卡片；不堆复杂动效与日志抓包。
3. **双数据源分层 + 优雅降级**：
   - **主动硬件测试（Audio / Touch / GPU / Video / Sensors / Network）**：100% 调用 iPadOS / macOS 正常系统公开 API（`AVFAudio`、`UIKit`、`Metal`、`VideoToolbox`、`CoreMotion`、`Network`），**零外部 server 依赖**，哪怕 `dagu-diagd` 离线也能完整运行。
   - **底层芯片遥测（8 核 CPU 频率/温度、GPU/VPU 频温、电池 mV/mA/W、驱动可写节点）**：通过本机 `dagu-diagd` HTTP（`http://127.0.0.1:8766`）读取与写入；iPad 本机直连，macOS 经 `iproxy 8766 8766` 远连。
   - **离线降级与 macOS 预览**：`dagu-diagd` 不可达时，总览页自动退回系统 API（`host_processor_info` / `host_statistics64` / `ProcessInfo.thermalState` / `UIDevice.batteryLevel`），缺失硬件值标 `—`；同时内置「离线模拟数据（Mock）」开关方便 macOS 验收 UI。

## 2. 固定 8 模块导航契约（`DiagPage`）

`NavigationSplitView` 严格绑定 `List(DiagPage.allCases, selection: $selectedPage)`（枚举值本身作 `Hashable` ID，禁止数组下标 `.tag`）：

| 序号 | 枚举值 | 标题 | Phase | 数据源 / 框架 |
|---|---|---|---|---|
| 1 | `.overview` | 总览 | Phase 1 | `dagu-diagd`（启动自动开 `cpu` DETAIL）+ `SystemProbe` |
| 2 | `.audio` | 音频测试 | Phase 1 | `AVFAudio`（左右声道/4方向 + 5s 录音回放 + 实时 dBFS 底噪 + 路由） |
| 3 | `.touch` | 触控测试 | Phase 1 | `UIKit` Multi-Touch 10 指画板（macOS 指针画板）+ 采样率 Hz |
| 4 | `.gpuDisplay` | GPU & 屏幕 | Phase 2 | `Metal` / `MetalKit` + `CADisplayLink` + `dagu-diagd` |
| 5 | `.video` | 视频编解码 | Phase 2 | `VideoToolbox` H.264/HEVC 自产帧硬编→硬解回环 + `dagu-diagd` |
| 6 | `.sensors` | 传感器 | Phase 2 | `CoreMotion` IMU + 4 方向 + `dagu-diagd` TSENS |
| 7 | `.network` | 网络 / Wi-Fi | Phase 2 | `Network` (`NWPathMonitor`) + `URLSession` |
| 8 | `.nodes` | 硬件节点 | Phase 1 | `dagu-diagd` `/api/list` + `/api/nodes` + `/api/node` + `/api/mask`（内核新节点免改 App 兜底） |

## 3. 目录结构

```text
_work/tools/dagu-diag-app/
├── ARCHITECTURE-V3.md
├── build.py                          # swiftc CLI 构建 macOS + iOS 4K 签名包 + host CoreTests
├── Resources/
│   └── DaguDiag.entitlements
├── Sources/
│   ├── Core/
│   │   ├── DiagPage.swift
│   │   ├── DiagdClient.swift         # /api/nodes, /api/list, /api/node, /api/mask
│   │   ├── SystemProbe.swift         # Mach host_processor_info / RAM / ProcessInfo / UIDevice
│   │   ├── MockTelemetry.swift       # SM8250 8核CPU + Adreno650 + Video + Battery 模拟快照
│   │   └── TelemetryStore.swift      # 1Hz 轮询 + 自动开 cpu DETAIL + 降级/Mock 切换
│   ├── Engines/
│   │   ├── AudioTestEngine.swift     # Phase 1
│   │   ├── MetalBenchEngine.swift    # Phase 2
│   │   ├── VideoLoopbackEngine.swift # Phase 2
│   │   ├── MotionSensorEngine.swift  # Phase 2
│   │   └── NetworkTestEngine.swift   # Phase 2
│   └── App/
│       ├── DaguDiagApp.swift
│       ├── Components.swift
│       └── Pages/
│           ├── OverviewView.swift
│           ├── AudioTestView.swift
│           ├── TouchTestView.swift
│           ├── GpuDisplayTestView.swift
│           ├── VideoTestView.swift
│           ├── SensorTestView.swift
│           ├── NetworkTestView.swift
│           └── NodesDebugView.swift
└── Tests/
    └── CoreTests.swift
```

## 4. `dagu-diagd` 接口契约（与 `package/core/Common/hwmonitor/diagd/dagu_diagd.mm` 对齐）

- `GET /api/nodes`：读取当前所有启用节点值（`nodes: { "<path>": <number|string> }` 或数组格式，兼容现网 `dagu-diagd` JSON 结构）。
- `GET /api/list`：读取节点目录（`path`, `group`, `unit`, `kind`, `perms`, `level`, `enabled`）。
- `POST /api/mask`：`{"group": "cpu", "mask": 3}` — `TelemetryStore` 首次连上 `dagu-diagd` 时自动调用，打开 `cpu` `DETAIL`（位 1|2=3）以暴露 `cpu.0..7.{freq_mhz,busy_pct,domain}`。
- `POST /api/node`：`{"path": "<path>", "value": "<string>"}` — 仅由「硬件节点」页可写节点触发，严格保留白名单校验（仅允许 `/api/node`、`/api/mask`、`/api/stop`）。

## 5. 关键节点映射（总览页）

- **CPU 0..7**：`cpu.0..7.freq_mhz`（频率）、`cpu.0..7.busy_pct`（负载，缺失时退回 `SystemProbe` Mach 逐核采样）、`sensor.tsens.cpu0..7`（温度）、集群分组（0–3 Little / 4–6 Big / 7 Prime）。
- **GPU**：`gpu.model`、`gpu.freq_mhz`、`gpu.busy_pct`、`sensor.tsens.gpu`、`gpu.errors`。
- **Video (VPU)**：`vpu.model`、`video.freq_mhz`、`video.active`、`sensor.tsens.video`。
- **Display**：`disp.model`、`disp.fps` / `disp.refresh_hz`。
- **Battery & Charging**：`power.soc` / `battery.soc`、`power.voltage_mv`、`power.current_ma`、`power.temp_c` / `sensor.adc.batt_temp`、`charging.icl_ma` / `charging.fcc_ma`（缺失时由 `SystemProbe` 电量/状态兜底）。

## 6. 引擎生命周期与跨平台规则

1. **按页懒启停**：测试引擎只在用户点击「开始」时运行，`onDisappear` 必须立刻停止并释放音频/GPU/VPU/传感器资源。
2. **条件编译隔离**：`#if os(iOS)` 隔离 `UIKit`、`AVAudioSession`、`CoreMotion`、`CADisplayLink`；`#if os(macOS)` 提供 `AppKit` / 鼠标画板等价实现。
3. **权限与构建**：`Info.plist` 含 `NSMicrophoneUsageDescription`；`build.py` 递归扫描 `Sources/**/*.swift`，同时保证 `CoreTests`、macOS `.app` 与 iOS 4K 签名 `.app/.ipa` 三门全绿。

## 7. 全局半透明性能悬浮窗（OSD · Phase 3，2026-12-20 用户批准）

### 7.1 三层分离架构（控制面 / 渲染面 / 遥测面）

- **控制面（DaguDiag App）**：
  - 在 App 内新增「悬浮窗 (OSD)」控制面板/设置页，管理统一数据模型 `OsdConfig`：
    - `enabled: Bool`（总开关）
    - `locked: Bool`（固定/穿透态 vs 调整拖动态）
    - `style: .compact | .expanded`（紧凑条默认 / 8 核展开卡片）
    - `opacity: Double`（0.30..0.85）
    - `refreshHz: Int`（默认 1 Hz，可选 2 Hz）
    - `metrics: Set<OsdMetric>`（可多选：`fps`、`cpuSummary`、`cpuPerCore`、`gpu`、`vpu`、`temps`）
    - `anchor: (rx: Double, ry: Double)`（归一化相对位置 + 四角安全区吸附，旋转自动适配防飞出）
  - **macOS**：App 内直接管理原生透明 `NSPanel`（`.floating` + `.canJoinAllSpaces` + `ignoresMouseEvents = locked`）与顶部菜单栏 `NSStatusItem`（锁定态可直接在状态栏解锁或关闭）。
  - **iPadOS（路线 A）**：App 通过 `POST /api/osd/config`（新增白名单端点）写入 `dagu-diagd` 并持久化至 `/private/var/db/dagu/osd.json`；App 退后台或划掉均不影响悬浮窗常驻。
- **渲染面（iPadOS 独立轻进程 `dagu-osd`）**：
  - 纯 C/ObjC 轻进程（不启 SwiftUI），由 `dagu-diagd` 按 `enabled` 开关拉起/停止；
  - 走 21H461 `QuartzCore` 全局层机制（先由 `ipados-cacontext-osd-research` 逆向并做最小 5 秒真机探针核实 entitlement 与坐标/旋转语义，再正式实现）；
  - **调整态 vs 固定态**：调整态带边框可拖动定位并自动避让圆角/状态栏/Home 条；固定态无边框且 **100% 触摸穿透**；
  - **固定态关闭/解锁入口（iPadOS 无冲突设计）**：① 回 DaguDiag App；② 悬浮窗开启时下发常驻静默本地通知，下拉通知中心直接点「关闭悬浮窗 / 解锁拖动」动作（不强占原生状态栏手势）。
- **遥测面（极致低占用 + 内核全局实时 FPS）**：
  - **内核 `NativeLegacyDisplay` 全局实时 FPS**：在送屏 `retireSwap` 路径加无锁 O(1) 原子帧计数，向 HWMonitor 暴露只读节点 `display.fps`（500 ms~1 s 滑动窗口真实送屏帧率）与 `display.frame_ms`，覆盖桌面/视频/全屏游戏且零渲染干扰；
  - **按需采样与熄屏休眠**：`dagu-osd` 默认 1 Hz 精简拉取（或直读内核 sysctl，不走全量 `/api/nodes` JSON），未勾选 `cpuPerCore` 时不强制开启 `cpu` DETAIL mask，锁屏/熄屏自动停止采样与重绘（目标 CPU < 0.5%、内存 < 8 MB）。
