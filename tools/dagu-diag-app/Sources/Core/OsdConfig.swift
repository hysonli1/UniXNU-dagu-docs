// DaguDiag v3 — shared OSD configuration, rotation/layout math and summary formatting.
//
// This file is the single source of truth shared by the in-app control page, the in-app
// CAContext / macOS panel renderers, the notification card and the host unit tests. Field names,
// defaults and ranges match the dagu-osd / dagu-diagd `/api/osd` JSON contract. The math is pure
// Foundation so it can be exercised on the macOS host without UIKit / AppKit.

import Foundation

// MARK: - Preset

public enum OsdPreset: String, CaseIterable, Codable, Identifiable {
    case minimal
    case compact
    case standard

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .minimal: return "极简"
        case .compact: return "紧凑"
        case .standard: return "完整"
        }
    }

    /// `极简 → 紧凑 → 完整 → 极简` (notification "切换样式" action).
    public var next: OsdPreset {
        switch self {
        case .minimal: return .compact
        case .compact: return .standard
        case .standard: return .minimal
        }
    }
}

// MARK: - Orientation

/// Kernel `sensor.motion.orient` string values (`"p" / "ud" / "ll" / "lr"`).
public enum OsdOrientation: String, CaseIterable, Codable, Equatable, Identifiable {
    case portrait = "p"
    case upsideDown = "ud"
    case landscapeLeft = "ll"
    case landscapeRight = "lr"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .portrait: return "竖屏"
        case .upsideDown: return "倒竖屏"
        case .landscapeLeft: return "横屏左"
        case .landscapeRight: return "横屏右"
        }
    }

    /// Parse a kernel orientation token (tolerant of case / whitespace / a trailing `(p)` style).
    public static func parse(_ raw: String) -> OsdOrientation? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = OsdOrientation(rawValue: token) { return exact }
        // Some sensor nodes report long names; accept the well-known spellings as well.
        switch token {
        case "portrait": return .portrait
        case "upsidedown", "upside_down", "portrait_upside_down", "portraitupsidedown": return .upsideDown
        case "landscapeleft", "landscape_left": return .landscapeLeft
        case "landscaperight", "landscape_right": return .landscapeRight
        default: return nil
        }
    }
}

// MARK: - Config

/// The one OSD model exchanged with dagu-diagd (`GET/POST /api/osd`).
///
/// `notifyControlEnabled` and `macClickThrough` are app-local preferences; the daemon ignores
/// them when present. Every initializer / property assignment / decode clamps into the contract
/// ranges, so an invalid daemon payload can never push the overlay off-screen or below 30 %.
public struct OsdConfig: Codable, Equatable {
    // Contract defaults and ranges.
    public static let defaultScale: Double = 1.25
    public static let scaleRange: ClosedRange<Double> = 0.75...2.0
    public static let defaultOpacity: Double = 0.78
    public static let opacityRange: ClosedRange<Double> = 0.30...0.95
    public static let defaultX: Double = 0.03
    public static let defaultY: Double = 0.04
    /// Overlay refresh tiers supported by the control page and the daemon (Hz).
    public static let supportedRefreshHz: [Int] = [1, 2, 5, 10, 20]

    public var enabled: Bool
    public var preset: OsdPreset
    public var scale: Double {
        didSet { scale = Self.clampScale(scale) }
    }
    public var opacity: Double {
        didSet { opacity = Self.clampOpacity(opacity) }
    }
    public var x: Double {
        didSet { x = Self.clampUnit(x) }
    }
    public var y: Double {
        didSet { y = Self.clampUnit(y) }
    }
    public var followRotation: Bool
    public var refreshHz: Int {
        didSet { refreshHz = Self.clampRefreshHz(refreshHz) }
    }
    public var showFps: Bool
    public var showCpu: Bool
    public var showGpu: Bool
    public var showVpu: Bool
    public var showPower: Bool
    public var showMem: Bool
    /// App-local preference: keep a notification-center quick control card in sync.
    public var notifyControlEnabled: Bool
    /// macOS only: lock click-through; when false the floating panel can be dragged directly.
    public var macClickThrough: Bool

    public init(enabled: Bool = false,
                preset: OsdPreset = .compact,
                scale: Double = OsdConfig.defaultScale,
                opacity: Double = OsdConfig.defaultOpacity,
                x: Double = OsdConfig.defaultX,
                y: Double = OsdConfig.defaultY,
                followRotation: Bool = true,
                refreshHz: Int = 1,
                showFps: Bool = true,
                showCpu: Bool = true,
                showGpu: Bool = true,
                showVpu: Bool = true,
                showPower: Bool = true,
                showMem: Bool = false,
                notifyControlEnabled: Bool = true,
                macClickThrough: Bool = false) {
        self.enabled = enabled
        self.preset = preset
        self.scale = Self.clampScale(scale)
        self.opacity = Self.clampOpacity(opacity)
        self.x = Self.clampUnit(x)
        self.y = Self.clampUnit(y)
        self.followRotation = followRotation
        self.refreshHz = Self.clampRefreshHz(refreshHz)
        self.showFps = showFps
        self.showCpu = showCpu
        self.showGpu = showGpu
        self.showVpu = showVpu
        self.showPower = showPower
        self.showMem = showMem
        self.notifyControlEnabled = notifyControlEnabled
        self.macClickThrough = macClickThrough
    }

    public static let `default` = OsdConfig()

    // MARK: Clamping

    public static func clampScale(_ value: Double) -> Double {
        guard value.isFinite else { return defaultScale }
        return min(max(value, scaleRange.lowerBound), scaleRange.upperBound)
    }

    public static func clampOpacity(_ value: Double) -> Double {
        guard value.isFinite else { return defaultOpacity }
        return min(max(value, opacityRange.lowerBound), opacityRange.upperBound)
    }

    public static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }

    /// Snap an integer refresh rate to the closest supported tier in `supportedRefreshHz`.
    public static func clampRefreshHz(_ value: Int) -> Int {
        clampRefreshHz(Double(value))
    }

    /// Double overload used by JSON / `/api/osd` decoding. Thresholds sit halfway between tiers:
    /// < 1.5 → 1, < 3.5 → 2, < 7.5 → 5, < 15.0 → 10, else 20.
    public static func clampRefreshHz(_ value: Double) -> Int {
        guard value.isFinite else { return 1 }
        if value < 1.5 { return 1 }
        if value < 3.5 { return 2 }
        if value < 7.5 { return 5 }
        if value < 15.0 { return 10 }
        return 20
    }

    /// Compact interval label for a refresh tier: 1 → "1s", 2 → "500ms", 5 → "200ms",
    /// 10 → "100ms", 20 → "50ms".
    public static func refreshIntervalLabel(forHz hz: Int) -> String {
        switch clampRefreshHz(hz) {
        case 2: return "500ms"
        case 5: return "200ms"
        case 10: return "100ms"
        case 20: return "50ms"
        default: return "1s"
        }
    }

    // MARK: Codable (tolerant of older daemons / missing app-local keys)

    private enum CodingKeys: String, CodingKey {
        case enabled, preset, scale, opacity, x, y, followRotation, refreshHz
        case showFps, showCpu, showGpu, showVpu, showPower, showMem
        case notifyControlEnabled, macClickThrough
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func bool(_ key: CodingKeys, _ fallback: Bool) -> Bool {
            ((try? container.decodeIfPresent(Bool.self, forKey: key)) ?? nil) ?? fallback
        }
        func double(_ key: CodingKeys, _ fallback: Double) -> Double {
            ((try? container.decodeIfPresent(Double.self, forKey: key)) ?? nil) ?? fallback
        }
        let preset = ((try? container.decodeIfPresent(OsdPreset.self, forKey: .preset)) ?? nil) ?? .compact
        let refreshRaw = ((try? container.decodeIfPresent(Double.self, forKey: .refreshHz)) ?? nil) ?? 1
        self.init(
            enabled: bool(.enabled, false),
            preset: preset,
            scale: double(.scale, Self.defaultScale),
            opacity: double(.opacity, Self.defaultOpacity),
            x: double(.x, Self.defaultX),
            y: double(.y, Self.defaultY),
            followRotation: bool(.followRotation, true),
            refreshHz: Self.clampRefreshHz(refreshRaw),
            showFps: bool(.showFps, true),
            showCpu: bool(.showCpu, true),
            showGpu: bool(.showGpu, true),
            showVpu: bool(.showVpu, true),
            showPower: bool(.showPower, true),
            showMem: bool(.showMem, false),
            notifyControlEnabled: bool(.notifyControlEnabled, true),
            macClickThrough: bool(.macClickThrough, false))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(preset, forKey: .preset)
        try container.encode(scale, forKey: .scale)
        try container.encode(opacity, forKey: .opacity)
        try container.encode(x, forKey: .x)
        try container.encode(y, forKey: .y)
        try container.encode(followRotation, forKey: .followRotation)
        try container.encode(refreshHz, forKey: .refreshHz)
        try container.encode(showFps, forKey: .showFps)
        try container.encode(showCpu, forKey: .showCpu)
        try container.encode(showGpu, forKey: .showGpu)
        try container.encode(showVpu, forKey: .showVpu)
        try container.encode(showPower, forKey: .showPower)
        try container.encode(showMem, forKey: .showMem)
        try container.encode(notifyControlEnabled, forKey: .notifyControlEnabled)
        try container.encode(macClickThrough, forKey: .macClickThrough)
    }
}

// MARK: - Persistence (UserDefaults)

/// Local persistence for `OsdConfig`, shared by the app and the notification action handler
/// (so a notification action can run even before the engine has been created).
public enum OsdConfigStore {
    public static let defaultsKey = "org.unixnu.dagudiag.osd.config.v1"

    public static func load(from defaults: UserDefaults = .standard) -> OsdConfig? {
        guard let data = defaults.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(OsdConfig.self, from: data)
    }

    public static func save(_ config: OsdConfig, to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(config) else { return }
        defaults.set(data, forKey: defaultsKey)
    }

    /// Apply an action identifier without an engine (background launch). Returns the new config.
    @discardableResult
    public static func applyNotificationAction(_ actionIdentifier: String,
                                               to defaults: UserDefaults = .standard) -> OsdConfig {
        var config = load(from: defaults) ?? OsdConfig()
        switch actionIdentifier {
        case OsdNotificationContract.toggleAction:
            config.enabled = false
        case OsdNotificationContract.cyclePresetAction:
            config.preset = config.preset.next
        default:
            break
        }
        save(config, to: defaults)
        return config
    }
}

// MARK: - Notification contract

public enum OsdNotificationContract {
    public static let categoryID = "DAGU_OSD_CTRL"
    public static let notificationID = "org.unixnu.dagudiag.osd"
    public static let toggleAction = "OSD_TOGGLE"
    public static let cyclePresetAction = "OSD_CYCLE_PRESET"
    public static let openAction = "OSD_OPEN"
    public static let toggleTitle = "关闭悬浮窗"
    public static let cyclePresetTitle = "切换样式"
    public static let openTitle = "打开控制页"
    public static let runningTitle = "DaguDiag 悬浮窗运行中"
    public static let stoppedTitle = "DaguDiag 悬浮窗未开启"
}

// MARK: - Layout math

/// Pure placement math for the 4 physical orientations.
///
/// `x` / `y` are normalized (0...1) positions of the OSD box *center* inside the logical screen's
/// safe area (`x = 0` flush left, `x = 1` flush right, `y = 0` flush top, `y = 1` flush bottom).
/// `computePhysicalPlacement` maps that logical center onto the physical portrait pixel grid
/// (`W × H`, e.g. 1600 × 2560) exactly as the dagu-osd daemon does:
///   p  : center = (lcx, lcy),          angle = 0
///   ud : center = (W - lcx, H - lcy),  angle = π
///   ll : center = (W - lcy, lcx),      angle = +π/2   (logical screen is H × W)
///   lr : center = (lcy, H - lcx),      angle = -π/2   (logical screen is H × W)
/// Vertical OSD card geometry in logical points (all numbers match the system-side `osd-daemon-mm`).
public struct OsdCardGeometry: Equatable, Sendable {
    public let width: Double
    public let rowHeight: Double
    public let rowGap: Double
    public let padX: Double
    public let padY: Double
    public let fontSize: Double
    public let cornerRadius: Double

    public init(width: Double, rowHeight: Double, rowGap: Double,
                padX: Double, padY: Double, fontSize: Double, cornerRadius: Double) {
        self.width = width
        self.rowHeight = rowHeight
        self.rowGap = rowGap
        self.padX = padX
        self.padY = padY
        self.fontSize = fontSize
        self.cornerRadius = cornerRadius
    }

    /// Dynamic height for `rowCount` rows (`max(1, rowCount)`).
    public func height(rowCount: Int) -> Double {
        let rows = Double(max(1, rowCount))
        return padY * 2 + rows * rowHeight + (rows - 1) * rowGap
    }
}

public enum OsdLayoutMath {
    public static let marginX: Double = 28
    public static let marginTop: Double = 52
    public static let marginBottom: Double = 36

    /// Default row count (FPS/CPU/GPU/VPU/PWR) used by legacy `baseBoxSize`.
    public static let defaultRowCount = 5

    /// Vertical card geometry in logical points at `scale == 1`.
    /// Every number mirrors `PresetMetricsFor` in the system-side `osd-daemon-mm`; renderers multiply
    /// by `config.scale` (and by the screen scale for physical pixels on iOS).
    public static func cardGeometry(for preset: OsdPreset) -> OsdCardGeometry {
        switch preset {
        case .minimal:
            return OsdCardGeometry(width: 132, rowHeight: 20, rowGap: 2,
                                   padX: 10, padY: 7, fontSize: 11.5, cornerRadius: 10)
        case .compact:
            return OsdCardGeometry(width: 212, rowHeight: 22, rowGap: 3,
                                   padX: 11, padY: 8, fontSize: 12.0, cornerRadius: 11)
        case .standard:
            return OsdCardGeometry(width: 296, rowHeight: 22, rowGap: 3,
                                   padX: 11, padY: 8, fontSize: 11.5, cornerRadius: 12)
        }
    }

    /// Dynamic vertical-card size in logical points for `rowCount` rows:
    /// `height = padY*2 + n*rowHeight + (n-1)*rowGap`, with `n = max(1, rowCount)`.
    public static func boxSize(for preset: OsdPreset, rowCount: Int) -> (width: Double, height: Double) {
        let geometry = cardGeometry(for: preset)
        return (geometry.width, geometry.height(rowCount: rowCount))
    }

    /// Compatibility helper: base size pointing at the default 5-row card.
    public static func baseBoxSize(for preset: OsdPreset) -> (width: Double, height: Double) {
        boxSize(for: preset, rowCount: defaultRowCount)
    }

    /// Logical screen dimensions for an orientation (portrait-like → W×H, landscape → H×W).
    public static func logicalScreenSize(physicalWidth: Double,
                                         physicalHeight: Double,
                                         orientation: OsdOrientation) -> (width: Double, height: Double) {
        switch orientation {
        case .portrait, .upsideDown:
            return (physicalWidth, physicalHeight)
        case .landscapeLeft, .landscapeRight:
            return (physicalHeight, physicalWidth)
        }
    }

    /// Logical center of the OSD box inside the safe area, in logical screen units.
    public static func logicalPlacement(physicalWidth: Double,
                                        physicalHeight: Double,
                                        boxWidth: Double,
                                        boxHeight: Double,
                                        config: OsdConfig,
                                        orientation: OsdOrientation) -> (centerX: Double, centerY: Double,
                                                                          logicalWidth: Double, logicalHeight: Double) {
        let screen = logicalScreenSize(physicalWidth: physicalWidth,
                                       physicalHeight: physicalHeight,
                                       orientation: orientation)
        let spanX = max(0, screen.width - 2 * marginX - boxWidth)
        let spanY = max(0, screen.height - marginTop - marginBottom - boxHeight)
        let centerX = marginX + OsdConfig.clampUnit(config.x) * spanX + boxWidth / 2
        let centerY = marginTop + OsdConfig.clampUnit(config.y) * spanY + boxHeight / 2
        return (centerX, centerY, screen.width, screen.height)
    }

    /// Inverse of `logicalPlacement`: convert a logical box center (e.g. from a drag gesture) to
    /// normalized `(x, y)` for the given orientation.
    public static func normalizedPosition(logicalCenterX: Double,
                                          logicalCenterY: Double,
                                          physicalWidth: Double,
                                          physicalHeight: Double,
                                          boxWidth: Double,
                                          boxHeight: Double,
                                          orientation: OsdOrientation) -> (x: Double, y: Double) {
        let screen = logicalScreenSize(physicalWidth: physicalWidth,
                                       physicalHeight: physicalHeight,
                                       orientation: orientation)
        let spanX = screen.width - 2 * marginX - boxWidth
        let spanY = screen.height - marginTop - marginBottom - boxHeight
        let x = spanX > 0 ? (logicalCenterX - marginX - boxWidth / 2) / spanX : 0.5
        let y = spanY > 0 ? (logicalCenterY - marginTop - boxHeight / 2) / spanY : 0.5
        return (OsdConfig.clampUnit(x), OsdConfig.clampUnit(y))
    }

    /// Map the logical placement onto physical portrait pixels with the orientation's rotation.
    public static func computePhysicalPlacement(
        physicalWidth: Double,
        physicalHeight: Double,
        boxWidth: Double,
        boxHeight: Double,
        config: OsdConfig,
        orientation: OsdOrientation
    ) -> (centerX: Double, centerY: Double, rotationRadians: Double,
          logicalScreenWidth: Double, logicalScreenHeight: Double) {
        let local = logicalPlacement(physicalWidth: physicalWidth,
                                     physicalHeight: physicalHeight,
                                     boxWidth: boxWidth,
                                     boxHeight: boxHeight,
                                     config: config,
                                     orientation: orientation)
        let lcx = local.centerX
        let lcy = local.centerY
        let w = physicalWidth
        let h = physicalHeight
        switch orientation {
        case .portrait:
            return (lcx, lcy, 0, local.logicalWidth, local.logicalHeight)
        case .upsideDown:
            return (w - lcx, h - lcy, .pi, local.logicalWidth, local.logicalHeight)
        case .landscapeLeft:
            return (w - lcy, lcx, .pi / 2, local.logicalWidth, local.logicalHeight)
        case .landscapeRight:
            return (lcy, h - lcx, -.pi / 2, local.logicalWidth, local.logicalHeight)
        }
    }
}

// MARK: - Summary formatting

public enum OsdColorLevel: String, Equatable, Sendable {
    case normal
    case warning
    case critical

    public var title: String {
        switch self {
        case .normal: return "正常"
        case .warning: return "偏高"
        case .critical: return "过热"
        }
    }

    /// Ordering used to fold per-row levels into the summary's overall level.
    public var severity: Int {
        switch self {
        case .normal: return 0
        case .warning: return 1
        case .critical: return 2
        }
    }
}

/// CPU cluster of one core cell in the `.standard` 2×4 core grid.
/// C0..C3 → `little`, C4..C6 → `big`, C7 → `prime`.
public enum OsdCpuCluster: String, Equatable, Sendable {
    case little
    case big
    case prime
}

/// One core of the `.standard` 2×4 CPU grid (`label` = `"C0"`…`"C7"`).
public struct OsdCoreCell: Equatable, Sendable {
    public let label: String
    public let cluster: OsdCpuCluster
    public let value: String
    public let level: OsdColorLevel

    public init(label: String, cluster: OsdCpuCluster, value: String, level: OsdColorLevel) {
        self.label = label
        self.cluster = cluster
        self.value = value
        self.level = level
    }
}

/// Left / right core of one CPU grid row: `(C0, C4)`, `(C1, C5)`, `(C2, C6)`, `(C3, C7)`.
public struct OsdCorePair: Equatable, Sendable {
    public let left: OsdCoreCell
    public let right: OsdCoreCell

    public init(left: OsdCoreCell, right: OsdCoreCell) {
        self.left = left
        self.right = right
    }
}

/// One row of the vertical card: fixed-width colored tag on the left, value on the right,
/// colored by severity. Geometry / text formatting mirrors the system-side `osd-daemon-mm`.
/// `.standard` CPU rows additionally carry `corePair` for the 2×4 per-core grid.
public struct OsdMetricRow: Equatable, Sendable {
    public let tag: String      // "FPS" | "CPU" | "GPU" | "VPU" | "PWR" | "MEM" | "OSD"
    public let value: String    // e.g. "120 fps · 8.3ms" / "2419MHz · 44°C"
    public let level: OsdColorLevel
    /// Non-nil on the four `.standard` CPU grid rows (the row's `value` is the fallback text).
    public let corePair: OsdCorePair?

    public init(tag: String, value: String, level: OsdColorLevel = .normal, corePair: OsdCorePair? = nil) {
        self.tag = tag
        self.value = value
        self.level = level
        self.corePair = corePair
    }
}

/// RGB color shared by the iOS bitmap renderer, the macOS SwiftUI card and the control-page preview.
public struct OsdRGB: Equatable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }
}

/// Visual palette transcribed verbatim from the system-side `osd-daemon-mm` so app renders match the daemon:
/// per-tag label colors, per-level value colors, fixed green border and dark translucent fill.
public enum OsdPalette {
    public static func label(for tag: String) -> OsdRGB {
        switch tag {
        case "FPS": return OsdRGB(red: 0.50, green: 1.00, blue: 0.64)
        case "CPU": return OsdRGB(red: 0.48, green: 0.90, blue: 1.00)
        case "GPU": return OsdRGB(red: 0.58, green: 0.77, blue: 1.00)
        case "VPU": return OsdRGB(red: 0.79, green: 0.68, blue: 1.00)
        case "PWR": return OsdRGB(red: 1.00, green: 0.84, blue: 0.46)
        case "MEM": return OsdRGB(red: 0.86, green: 0.89, blue: 0.95)
        default: return OsdRGB(red: 0.70, green: 0.85, blue: 0.95)
        }
    }

    public static func value(for level: OsdColorLevel) -> OsdRGB {
        switch level {
        case .critical: return OsdRGB(red: 1.00, green: 0.34, blue: 0.34)
        case .warning: return OsdRGB(red: 1.00, green: 0.72, blue: 0.22)
        case .normal: return OsdRGB(red: 0.95, green: 0.97, blue: 1.00)
        }
    }

    /// Per-cluster color of the core label (`C0`..`C7`) in the `.standard` 2×4 CPU grid.
    public static func cluster(for cluster: OsdCpuCluster) -> OsdRGB {
        switch cluster {
        case .little: return OsdRGB(red: 0.48, green: 0.90, blue: 1.00)
        case .big: return OsdRGB(red: 0.42, green: 0.72, blue: 1.00)
        case .prime: return OsdRGB(red: 1.00, green: 0.80, blue: 0.36)
        }
    }

    public static let border = OsdRGB(red: 0.45, green: 1.0, blue: 0.62, alpha: 0.80)
    public static let background = OsdRGB(red: 0.02, green: 0.02, blue: 0.03, alpha: 1.0)
    public static let separator = OsdRGB(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.10)
}

public struct OsdSummary: Equatable, Sendable {
    public let rows: [OsdMetricRow]
    public let colorLevel: OsdColorLevel
    /// Single-line text for the notification card body.
    public let notificationText: String

    public init(rows: [OsdMetricRow], colorLevel: OsdColorLevel, notificationText: String? = nil) {
        self.rows = rows
        self.colorLevel = colorLevel
        let fallback = rows.map { "\($0.tag) \($0.value)" }.joined(separator: " · ")
        self.notificationText = notificationText ?? (fallback.isEmpty ? "DAGU OSD" : fallback)
    }

    /// Compatibility view: one `"TAG value"` string per row.
    public var lines: [String] { rows.map { "\($0.tag) \($0.value)" } }

    /// Multi-line text body (kept for older UI call sites).
    public var text: String { lines.joined(separator: "\n") }

    public static let placeholder = OsdSummary(
        rows: [OsdMetricRow(tag: "OSD", value: "--", level: .normal)],
        colorLevel: .normal)
}

/// System-probe side values that are not available as dagu-diagd kernel nodes (or act as fallback).
public struct OsdSystemMetrics: Equatable {
    public var fps: Double?
    public var cpuLoad: Double?
    public var cpuTempC: Double?
    public var gpuLoad: Double?
    public var gpuTempC: Double?
    public var vpuTempC: Double?
    public var powerWatts: Double?
    public var batteryPercent: Double?
    public var memoryUsedBytes: Double?
    public var memoryTotalBytes: Double?
    public var cpuCoreLoads: [Double]

    public init(fps: Double? = nil,
                cpuLoad: Double? = nil,
                cpuTempC: Double? = nil,
                gpuLoad: Double? = nil,
                gpuTempC: Double? = nil,
                vpuTempC: Double? = nil,
                powerWatts: Double? = nil,
                batteryPercent: Double? = nil,
                memoryUsedBytes: Double? = nil,
                memoryTotalBytes: Double? = nil,
                cpuCoreLoads: [Double] = []) {
        self.fps = fps
        self.cpuLoad = cpuLoad
        self.cpuTempC = cpuTempC
        self.gpuLoad = gpuLoad
        self.gpuTempC = gpuTempC
        self.vpuTempC = vpuTempC
        self.powerWatts = powerWatts
        self.batteryPercent = batteryPercent
        self.memoryUsedBytes = memoryUsedBytes
        self.memoryTotalBytes = memoryTotalBytes
        self.cpuCoreLoads = cpuCoreLoads
    }

    /// Build from the pure-system probe snapshot (CPU average load, RAM, battery).
    public init(system: SystemProbe.Snapshot) {
        self.init(cpuLoad: OsdSystemMetrics.average(system.cpuLoads),
                  batteryPercent: system.batteryPercent.map(Double.init),
                  memoryUsedBytes: Double(system.memoryUsedBytes),
                  memoryTotalBytes: Double(system.memoryTotalBytes),
                  cpuCoreLoads: system.cpuLoads)
    }

    static func average(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }
}

/// Builds the vertical card rows (plus overall status level and one-line notification text).
/// Used identically by the iOS CAContext renderer, the macOS panel and the notification card.
public enum OsdSummaryFormatter {
    public static func formatLines(config: OsdConfig,
                                   snapshot: NodeSnapshot,
                                   systemMetrics: OsdSystemMetrics = OsdSystemMetrics()) -> OsdSummary {
        let values = Values(snapshot: snapshot, metrics: systemMetrics)
        var rows: [OsdMetricRow] = []
        if config.showFps { rows.append(fpsRow(values, config: config)) }
        if config.showCpu { rows.append(contentsOf: cpuRows(values, config: config)) }
        if config.showGpu { rows.append(gpuRow(values, config: config)) }
        if config.showVpu { rows.append(vpuRow(values, config: config)) }
        if config.showPower { rows.append(powerRow(values, config: config)) }
        if config.showMem { rows.append(memoryRow(values, config: config)) }
        if rows.isEmpty { rows.append(OsdMetricRow(tag: "OSD", value: "--", level: .normal)) }
        let level = rows.reduce(OsdColorLevel.normal) { current, row in
            row.level.severity > current.severity ? row.level : current
        }
        let notification = notificationText(config: config, values: values, rows: rows)
        return OsdSummary(rows: rows, colorLevel: level, notificationText: notification)
    }

    /// Notification subtitle, e.g. `"紧凑 · 1.25x"`.
    public static func subtitle(config: OsdConfig) -> String {
        "\(config.preset.title) · \(scaleText(config.scale))x"
    }

    /// Trim trailing zeros: 1.25 → "1.25", 2.0 → "2", 0.75 → "0.75".
    public static func scaleText(_ scale: Double) -> String {
        var text = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), scale)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    // MARK: Row builders (aligned with the system-side `osd-daemon-mm`)

    private static let dotSeparator = " · "

    // MARK: FPS

    private static func fpsRow(_ values: Values, config: OsdConfig) -> OsdMetricRow {
        guard let fps = values.fps, fps.isFinite else {
            return OsdMetricRow(tag: "FPS", value: "--", level: .normal)
        }
        let level: OsdColorLevel = fps < 35 ? .critical : (fps < 60 ? .warning : .normal)
        return OsdMetricRow(tag: "FPS", value: fpsValue(values, preset: config.preset), level: level)
    }

    /// `.minimal` → `"120"`; `.compact` / `.standard` → `"120 fps"` or `"120 fps · 8.3ms"`.
    private static func fpsValue(_ values: Values, preset: OsdPreset) -> String {
        guard let fps = values.fps, fps.isFinite else { return "--" }
        let fpsText = format(fps, decimals: 0)
        if preset == .minimal { return fpsText }
        if let frame = values.frameMs, frame.isFinite {
            return "\(fpsText) fps\(dotSeparator)\(format(frame, decimals: 1))ms"
        }
        return "\(fpsText) fps"
    }

    // MARK: CPU

    /// CPU rows. `.standard` emits the 2×4 per-core grid (4 rows) when kernel CPU nodes or
    /// 8 core loads exist; `.minimal` / `.compact` emit a single row.
    private static func cpuRows(_ values: Values, config: OsdConfig) -> [OsdMetricRow] {
        if values.cpuKernelMode {
            if config.preset == .standard { return cpuKernelCoreRows(values) }
            return [OsdMetricRow(tag: "CPU",
                                 value: cpuValue(values, preset: config.preset),
                                 level: tempLevel(values.cpuTempC))]
        }
        if config.preset == .standard, values.cpuCoreLoads.count >= 8 {
            return cpuLoadCoreRows(values)
        }
        // Pure system / no kernel nodes and no full 8-core load vector: average load row.
        guard let load = values.cpuLoad, load.isFinite else {
            return [OsdMetricRow(tag: "CPU", value: "--", level: .normal)]
        }
        return [OsdMetricRow(tag: "CPU",
                             value: "\(format(load, decimals: 0))%",
                             level: loadLevel(load))]
    }

    /// Single-line CPU text. `.minimal` shows one core value (freq → temp → `--`); `.compact` /
    /// `.standard` notification text joins the peak freq and peak temp with `" · "`.
    private static func cpuValue(_ values: Values, preset: OsdPreset) -> String {
        if values.cpuKernelMode {
            let freq = freqMHz(values.cpuFreqMHz)
            let temp = values.cpuTempC.map(tempText)
            if preset == .minimal { return freq ?? temp ?? "--" }
            return join([freq, temp], dotSeparator)
        }
        guard let load = values.cpuLoad, load.isFinite else { return "--" }
        return "\(format(load, decimals: 0))%"
    }

    /// Kernel-mode 2×4 grid: 4 rows paired `(C0,C4)`, `(C1,C5)`, `(C2,C6)`, `(C3,C7)`.
    private static func cpuKernelCoreRows(_ values: Values) -> [OsdMetricRow] {
        var rows: [OsdMetricRow] = []
        for pairIndex in 0..<4 {
            let left = coreCell(index: pairIndex, values: values)
            let right = coreCell(index: pairIndex + 4, values: values)
            rows.append(coreRow(OsdCorePair(left: left, right: right),
                                tag: pairIndex == 0 ? "CPU" : ""))
        }
        return rows
    }

    private static func coreCell(index: Int, values: Values) -> OsdCoreCell {
        let freq = values.cpuCoreFreqMHz.indices.contains(index) ? values.cpuCoreFreqMHz[index] : nil
        let temp = values.cpuCoreTempC.indices.contains(index) ? values.cpuCoreTempC[index] : nil
        let value = join([freqMHz(freq), temp.map(tempText)], " ")
        return OsdCoreCell(label: "C\(index)", cluster: cluster(for: index),
                           value: value, level: tempLevel(temp))
    }

    /// Pure-system fallback grid: per-core load percentages, 4 rows paired `(C0,C4)`…`(C3,C7)`.
    private static func cpuLoadCoreRows(_ values: Values) -> [OsdMetricRow] {
        var rows: [OsdMetricRow] = []
        for pairIndex in 0..<4 {
            let left = loadCell(index: pairIndex, loads: values.cpuCoreLoads)
            let right = loadCell(index: pairIndex + 4, loads: values.cpuCoreLoads)
            rows.append(coreRow(OsdCorePair(left: left, right: right),
                                tag: pairIndex == 0 ? "CPU" : ""))
        }
        return rows
    }

    private static func loadCell(index: Int, loads: [Double]) -> OsdCoreCell {
        let load = loads.indices.contains(index) ? loads[index] : nil
        let value = load.map { "\(format($0, decimals: 0))%" } ?? "--"
        return OsdCoreCell(label: "C\(index)", cluster: cluster(for: index),
                           value: value, level: loadLevel(load))
    }

    private static func cluster(for index: Int) -> OsdCpuCluster {
        if index < 4 { return .little }
        if index < 7 { return .big }
        return .prime
    }

    private static func coreRow(_ pair: OsdCorePair, tag: String) -> OsdMetricRow {
        let value = "\(pair.left.label) \(pair.left.value) | \(pair.right.label) \(pair.right.value)"
        let level = pair.left.level.severity >= pair.right.level.severity ? pair.left.level : pair.right.level
        return OsdMetricRow(tag: tag, value: value, level: level, corePair: pair)
    }

    // MARK: GPU / VPU / PWR / MEM

    private static func gpuRow(_ values: Values, config: OsdConfig) -> OsdMetricRow {
        OsdMetricRow(tag: "GPU",
                     value: gpuValue(values, preset: config.preset),
                     level: tempLevel(values.gpuTempC))
    }

    private static func gpuValue(_ values: Values, preset: OsdPreset) -> String {
        let freq = freqMHz(values.gpuFreqMHz)
        let temp = values.gpuTempC.map(tempText)
        if preset == .minimal { return freq ?? temp ?? "--" }
        return join([freq, temp], dotSeparator)
    }

    private static func vpuRow(_ values: Values, config: OsdConfig) -> OsdMetricRow {
        OsdMetricRow(tag: "VPU",
                     value: vpuValue(values, preset: config.preset),
                     level: tempLevel(values.vpuTempC))
    }

    private static func vpuValue(_ values: Values, preset: OsdPreset) -> String {
        let freq = freqMHz(values.vpuFreqMHz)
        let temp = values.vpuTempC.map(tempText)
        if preset == .minimal { return freq ?? temp ?? "--" }
        return join([freq, temp], dotSeparator)
    }

    private static func powerRow(_ values: Values, config: OsdConfig) -> OsdMetricRow {
        OsdMetricRow(tag: "PWR", value: powerValue(values, preset: config.preset), level: .normal)
    }

    private static func signedWattsText(_ watts: Double) -> String {
        if abs(watts) < 0.05 { return "0.0W" }
        let prefix = watts > 0 ? "+" : "-"
        return "\(prefix)\(format(abs(watts), decimals: 1))W"
    }

    private static func powerValue(_ values: Values, preset: OsdPreset) -> String {
        let soc = values.soc.map { "\(format($0, decimals: 0))%" }
        let watts = values.powerWatts.map { signedWattsText($0) }
        let cpIn: String? = values.cpInputWatts.map {
            preset == .standard ? "IN \(format($0, decimals: 1))W" : "IN \(format($0, decimals: 0))W"
        }
        if preset == .minimal { return watts ?? cpIn ?? soc ?? "--" }
        var parts: [String] = []
        if let soc = soc { parts.append(soc) }
        if let watts = watts {
            if let cpW = values.cpInputWatts, preset != .standard {
                parts.append("\(watts) (\(format(cpW, decimals: 0))W)")
            } else {
                parts.append(watts)
            }
        }
        if let cpIn = cpIn, preset == .standard || watts == nil {
            parts.append(cpIn)
        }
        return join(parts, dotSeparator)
    }

    private static func memoryRow(_ values: Values, config: OsdConfig) -> OsdMetricRow {
        OsdMetricRow(tag: "MEM", value: memoryValue(values, preset: config.preset), level: .normal)
    }

    private static func memoryValue(_ values: Values, preset: OsdPreset) -> String {
        let used = values.memUsedGiB
        let total = values.memTotalGiB
        if preset == .minimal {
            if let used = used {
                return "\(format(used, decimals: 1))G"
            } else if let total = total {
                return "\(format(total, decimals: 1))G"
            }
            return "--"
        }
        if let used = used, let total = total {
            return "\(format(used, decimals: 1)) / \(format(total, decimals: 1)) GiB"
        } else if let used = used {
            return "\(format(used, decimals: 1)) GiB"
        } else if let total = total {
            return "\(format(total, decimals: 1)) GiB"
        }
        return "--"
    }

    // MARK: Notification text

    /// Single-line notification body. `.standard` collapses the 2×4 CPU grid into one CPU peak
    /// line (e.g. `"CPU 3187MHz · 48°C"`) so the notification stays short and readable.
    private static func notificationText(config: OsdConfig, values: Values, rows: [OsdMetricRow]) -> String {
        guard config.preset == .standard else {
            let fallback = rows.map { "\($0.tag) \($0.value)" }.joined(separator: dotSeparator)
            return fallback.isEmpty ? "DAGU OSD" : fallback
        }
        var parts: [String] = []
        if config.showFps { parts.append("FPS \(fpsValue(values, preset: .compact))") }
        if config.showCpu { parts.append("CPU \(cpuValue(values, preset: .compact))") }
        if config.showGpu { parts.append("GPU \(gpuValue(values, preset: .compact))") }
        if config.showVpu { parts.append("VPU \(vpuValue(values, preset: .compact))") }
        if config.showPower { parts.append("PWR \(powerValue(values, preset: .compact))") }
        if config.showMem { parts.append("MEM \(memoryValue(values, preset: .compact))") }
        guard !parts.isEmpty else {
            let fallback = rows.map { "\($0.tag) \($0.value)" }.joined(separator: dotSeparator)
            return fallback.isEmpty ? "DAGU OSD" : fallback
        }
        return parts.joined(separator: dotSeparator)
    }

    // MARK: Row level helpers

    private static func tempLevel(_ celsius: Double?) -> OsdColorLevel {
        guard let celsius = celsius, celsius.isFinite else { return .normal }
        if celsius >= 80 { return .critical }
        if celsius >= 65 { return .warning }
        return .normal
    }

    private static func loadLevel(_ load: Double?) -> OsdColorLevel {
        guard let load = load, load.isFinite else { return .normal }
        if load >= 85 { return .critical }
        if load >= 65 { return .warning }
        return .normal
    }

    // MARK: Small formatters

    private static func join(_ parts: [String?], _ separator: String) -> String {
        let present = parts.compactMap { $0 }
        return present.isEmpty ? "--" : present.joined(separator: separator)
    }

    private static func tempText(_ celsius: Double) -> String {
        "\(format(celsius, decimals: 0))°C"
    }

    /// Every frequency is reported in MHz across all presets (`"2419MHz"`, `"587MHz"`, `"366MHz"`).
    private static func freqMHz(_ mhz: Double?) -> String? {
        guard let mhz = mhz, mhz.isFinite, mhz > 0 else { return nil }
        return "\(format(mhz, decimals: 0))MHz"
    }

    private static func format(_ value: Double, decimals: Int) -> String {
        guard value.isFinite else { return "—" }
        return String(format: "%.\(decimals)f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    // MARK: Value extraction (kernel snapshot first, pure-system fallback second)

    private struct Values {
        let fps: Double?
        let frameMs: Double?
        let cpuFreqMHz: Double?
        let cpuTempC: Double?
        let cpuLoad: Double?
        let cpuCoreFreqMHz: [Double?]
        let cpuCoreTempC: [Double?]
        let cpuCoreLoads: [Double]
        /// Kernel-mode CPU row: any real `cpu.*.freq_mhz` or `sensor.tsens.cpu*` node present.
        let cpuKernelMode: Bool
        let gpuFreqMHz: Double?
        let gpuTempC: Double?
        let vpuFreqMHz: Double?
        let vpuTempC: Double?
        let soc: Double?
        let powerWatts: Double?
        let cpInputWatts: Double?
        let memUsedGiB: Double?
        let memTotalGiB: Double?

        init(snapshot: NodeSnapshot, metrics: OsdSystemMetrics) {
            fps = snapshot.number("disp.fps")
                ?? snapshot.number("disp.panel.hz")
                ?? metrics.fps
            frameMs = snapshot.number("disp.frame_us").map { $0 / 1000 }

            var maxCPUFreq: Double?
            var maxCPUTempMilliC: Double?
            for (key, raw) in snapshot.values {
                guard let value = Double(raw), value.isFinite else { continue }
                if key.hasPrefix("cpu.") && key.hasSuffix(".freq_mhz") {
                    if maxCPUFreq == nil || value > maxCPUFreq! { maxCPUFreq = value }
                } else if key.hasPrefix("sensor.tsens.cpu") {
                    if maxCPUTempMilliC == nil || value > maxCPUTempMilliC! { maxCPUTempMilliC = value }
                }
            }
            cpuFreqMHz = maxCPUFreq
            cpuTempC = maxCPUTempMilliC.map { $0 / 1000 } ?? metrics.cpuTempC
            cpuLoad = metrics.cpuLoad
            cpuKernelMode = maxCPUFreq != nil || maxCPUTempMilliC != nil

            // Per-core grid: `cpu.0..7.freq_mhz` + `sensor.tsens.cpu0..7` (mC → °C). A missing
            // per-core temp falls back to the shared `sensor.tsens.cpu` node when present.
            var coreFreqs = [Double?](repeating: nil, count: 8)
            for index in 0..<8 {
                coreFreqs[index] = snapshot.number("cpu.\(index).freq_mhz")
            }
            let sharedCoreTempC = snapshot.number("sensor.tsens.cpu").map { $0 / 1000 }
            var coreTemps = [Double?](repeating: nil, count: 8)
            for index in 0..<8 {
                if let milliC = snapshot.number("sensor.tsens.cpu\(index)") {
                    coreTemps[index] = milliC / 1000
                } else if let shared = sharedCoreTempC {
                    coreTemps[index] = shared
                }
            }
            cpuCoreFreqMHz = coreFreqs
            cpuCoreTempC = coreTemps
            cpuCoreLoads = metrics.cpuCoreLoads

            gpuFreqMHz = snapshot.number("gpu.freq_mhz")
            gpuTempC = snapshot.number("sensor.tsens.gpu").map { $0 / 1000 } ?? metrics.gpuTempC
            vpuFreqMHz = snapshot.number("vpu.freq_mhz") ?? snapshot.number("video.freq_mhz")
            vpuTempC = snapshot.number("sensor.tsens.video").map { $0 / 1000 } ?? metrics.vpuTempC

            soc = snapshot.number("power.battery.soc")
                ?? snapshot.number("power.soc")
                ?? snapshot.number("battery.soc")
                ?? metrics.batteryPercent
            let voltage = snapshot.number("power.battery.voltage_mv")
                ?? snapshot.number("power.voltage_mv")
                ?? snapshot.number("battery.voltage_mv")
            let current = snapshot.number("power.battery.current_ma")
                ?? snapshot.number("power.current_ma")
                ?? snapshot.number("battery.current_ma")
            if let voltage = voltage, let current = current {
                powerWatts = (voltage * current) / 1_000_000
            } else if let nodeWatts = snapshot.number("power.watts") {
                powerWatts = nodeWatts
            } else {
                powerWatts = metrics.powerWatts
            }
            if let cpActive = snapshot.number("power.cp.active"), cpActive > 0,
               let cpMw = snapshot.number("power.cp.input_mw"), cpMw > 0 {
                cpInputWatts = cpMw / 1000.0
            } else {
                cpInputWatts = nil
            }

            // MEM — used/total GiB, matching the system-side OSD:
            //   1. SystemProbe / Mach memory (`memoryUsedBytes` / `memoryTotalBytes`, from
            //      host_statistics64 + hw.memsize) whenever present — same semantics as dagu-osd.
            //   2. Mock / unit-test fallback to the kernel nodes `mem.free_kb` / `mem.wired_kb`
            //      (KiB, divided by 1_048_576 to GiB).
            let gib = 1_073_741_824.0
            let machUsed = metrics.memoryUsedBytes.flatMap { $0.isFinite && $0 > 0 ? $0 / gib : nil }
            let machTotal = metrics.memoryTotalBytes.flatMap { $0.isFinite && $0 > 0 ? $0 / gib : nil }
            let freeKb = snapshot.number("mem.free_kb")
            let wiredKb = snapshot.number("mem.wired_kb")
            var used: Double?
            var total: Double? = machTotal
            if let machUsed = machUsed, let machTotal = machTotal {
                used = machUsed
                total = machTotal
            } else if let machTotal = machTotal, let freeKb = freeKb, freeKb >= 0 {
                used = max(0, machTotal - freeKb / 1_048_576)
            } else if let wiredKb = wiredKb, wiredKb >= 0 {
                used = wiredKb / 1_048_576
                if total == nil, let freeKb = freeKb, freeKb >= 0 {
                    total = (used ?? 0) + freeKb / 1_048_576
                }
            } else if let machUsed = machUsed {
                used = machUsed
            }
            memUsedGiB = used
            memTotalGiB = total
        }
    }
}
