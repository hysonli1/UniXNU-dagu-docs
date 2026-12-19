// DaguDiag — declarative JSON schema (`dagu.app/1`).
//
// This file is deliberately UI-free: the same code compiles into the macOS app, the iOS app
// and the host test binary.  Every widget in the config maps to one of eight declarative
// component types; the UI layer (Sources/App/WidgetViews.swift) only renders these structs.
//
// The JSON contract is documented in README.md.  Security-relevant policy (the POST whitelist)
// lives here too so both the config validator and the networking layer share one source of truth.

import Foundation

public enum DaguSchema {
    /// The version emitted by the bundled default config.  `dagu.app/1` remains accepted so an
    /// older `push-config` override keeps loading unchanged.
    public static let version = "dagu.app/2"
    public static let versions = ["dagu.app/1", "dagu.app/2"]
    public static let supportedVersions: Set<String> = Set(versions)
    public static func isSupported(_ schema: String) -> Bool {
        supportedVersions.contains(schema)
    }
}

/// The only endpoints a config (or a widget) may POST to.  Everything else is rejected before
/// a single byte hits the network.  This mirrors dagu-diagd's mutating routes exactly.
public enum DaguPostPolicy {
    public static let allowedPaths: Set<String> = ["/api/node", "/api/mask", "/api/stop"]

    public static func isAllowed(_ path: String) -> Bool {
        allowedPaths.contains(path)
    }
}

/// Field rules copied from dagu-diagd (`diagd_write_field_ok`, `handle_mask`, `source_is_valid`).
public enum DaguFields {
    /// 1..48 bytes, no whitespace and no control characters (dagu-diagd's write constraint).
    public static func isWritable(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 48 else { return false }
        return bytes.allSatisfy { $0 >= 0x21 && $0 != 0x7F }
    }

    /// Read-side node path (a little looser than a write value, but still non-empty and printable).
    public static func isNodePath(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 255 else { return false }
        return bytes.allSatisfy { $0 >= 0x21 && $0 != 0x7F }
    }

    /// dagu-diagd's POST /api/mask accepts a group of 1..31 printable non-space bytes.
    public static func isMaskGroup(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 31 else { return false }
        return bytes.allSatisfy { $0 >= 0x21 && $0 != 0x7F }
    }

    /// dagu-diagd's log source: 1..15 chars of [A-Za-z0-9._-].
    public static func isLogSource(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 15 else { return false }
        return bytes.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
                || b == 0x2E || b == 0x5F || b == 0x2D
        }
    }

    /// An absolute http(s) base URL with a non-empty host.
    public static func isValidHTTPBase(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let comps = URLComponents(string: trimmed) else { return false }
        guard let scheme = comps.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        guard let host = comps.host, !host.isEmpty else { return false }
        return true
    }
}

public enum ConfigError: Error, LocalizedError, Equatable {
    case invalidSchema(String)
    case invalid(String)
    case empty(String)
    case unreadable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSchema(let detail): return "schema 错误: \(detail)"
        case .invalid(let detail): return "配置错误: \(detail)"
        case .empty(let detail): return detail
        case .unreadable(let detail): return "无法读取配置: \(detail)"
        }
    }
}

// MARK: - JSON value (for action bodies and segment option values)

public enum JSONValue: Codable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
            return
        }
        if let value = try? container.decode(Double.self) {
            self = .number(value)
            return
        }
        if let value = try? container.decode(String.self) {
            self = .string(value)
            return
        }
        if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
            return
        }
        if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
            return
        }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "不支持的 JSON 值")
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    /// A Foundation-compatible representation for JSONSerialization.
    public var any: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .number(let value): return NSNumber(value: value)
        case .string(let value): return value
        case .array(let value): return value.map { $0.any }
        case .object(let value): return value.mapValues { $0.any }
        }
    }

    /// String or numeric scalar (used for node values in action bodies / segment options).
    public var scalarString: String? {
        switch self {
        case .string(let value): return value
        case .number(let value): return JSONValue.numberString(value)
        default: return nil
        }
    }

    /// Object payload when this value is a JSON object.
    public var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    /// Array payload when this value is a JSON array.
    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    /// String only.
    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    /// Integral numbers only (dagu-diagd requires a JSON integer for a mask).
    public var strictInt: Int? {
        guard case .number(let value) = self else { return nil }
        guard value.isFinite, value == value.rounded(), abs(value) <= 9_000_000_000_000_000 else {
            return nil
        }
        return Int(value)
    }

    /// Integer from a number or from a decimal string (config convenience only).
    public var intValue: Int? {
        switch self {
        case .number: return strictInt
        case .string(let value): return Int(value)
        default: return nil
        }
    }

    public static func numberString(_ value: Double) -> String {
        guard value.isFinite else { return "" }
        if value == value.rounded(), abs(value) <= 9_000_000_000_000_000 {
            return String(Int64(value))
        }
        return String(value)
    }
}

// MARK: - Widget-level building blocks

/// One secondary metric of a `card`: `"path"`, `"path|unit"` or `"path|scale|unit"`.
public struct MetricSpec: Equatable {
    public let path: String
    public let scale: Double?
    public let unit: String?

    public init?(raw: String) {
        let parts = raw.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        switch parts.count {
        case 1:
            guard !parts[0].isEmpty else { return nil }
            path = parts[0]
            scale = nil
            unit = nil
        case 2:
            guard !parts[0].isEmpty else { return nil }
            path = parts[0]
            scale = nil
            unit = parts[1]
        case 3:
            guard !parts[0].isEmpty, let scale = Double(parts[1]), scale.isFinite, scale != 0 else {
                return nil
            }
            path = parts[0]
            self.scale = scale
            unit = parts[2]
        default:
            return nil
        }
    }

    public init(path: String, scale: Double? = nil, unit: String? = nil) {
        self.path = path
        self.scale = scale
        self.unit = unit
    }
}

public struct SeriesSpec: Codable, Equatable {
    public var path: String
    public var label: String?
    public var color: String?

    public init(path: String, label: String? = nil, color: String? = nil) {
        self.path = path
        self.label = label
        self.color = color
    }
}

public struct SegmentOption: Codable, Equatable {
    public var label: String
    public var value: JSONValue?
    public var bit: Int?
    public var color: String?

    public init(label: String, value: JSONValue? = nil, bit: Int? = nil, color: String? = nil) {
        self.label = label
        self.value = value
        self.bit = bit
        self.color = color
    }

    /// For `target: "mask"`: the bit this segment toggles.
    public var maskBit: Int? {
        bit ?? value?.intValue
    }

    /// For `target: "node"`: the value written by this segment.
    public var nodeValue: String? {
        value?.scalarString
    }
}

// MARK: - Config model

public struct AgentConfig: Codable, Equatable {
    public var base: String
    public var macBase: String?
    public var pollMs: Int
    public var offlineBackoffMs: Int

    enum CodingKeys: String, CodingKey {
        case base, macBase, pollMs, offlineBackoffMs
    }

    public init(base: String = "http://127.0.0.1:8766",
                macBase: String? = nil,
                pollMs: Int = 1000,
                offlineBackoffMs: Int = 15000) {
        self.base = base
        self.macBase = macBase
        self.pollMs = pollMs
        self.offlineBackoffMs = offlineBackoffMs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        base = try container.decodeIfPresent(String.self, forKey: .base) ?? "http://127.0.0.1:8766"
        macBase = try container.decodeIfPresent(String.self, forKey: .macBase)
        pollMs = try container.decodeIfPresent(Int.self, forKey: .pollMs) ?? 1000
        offlineBackoffMs = try container.decodeIfPresent(Int.self, forKey: .offlineBackoffMs) ?? 15000
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(base, forKey: .base)
        try container.encodeIfPresent(macBase, forKey: .macBase)
        try container.encode(pollMs, forKey: .pollMs)
        try container.encode(offlineBackoffMs, forKey: .offlineBackoffMs)
    }

    /// macOS prefers `macBase` when it is set (e.g. a device agent on the LAN), iOS/iPadOS uses
    /// `base` (127.0.0.1 on the device).  Settings edits write both on macOS via ConfigStore.
    public func effectiveBase() -> String {
        #if os(macOS)
        if let macBase = macBase?.trimmingCharacters(in: .whitespacesAndNewlines), !macBase.isEmpty {
            return macBase
        }
        #endif
        return base
    }
}

/// Declarative widget kinds.  `unknown` carries the raw `type` string so a config authored for a
/// newer app still decodes (rendered as one placeholder card) instead of failing the whole document.
public enum WidgetKind: Equatable, Hashable {
    case card, chart, segmented, slider, toggle, action, log, grid
    /// Compact 4x2 CPU 0..7 grid with per-core frequency / busy / temperature (dagu.app/2).
    case cpuCores
    /// Value card with a mini sparkline (GPU / Video on the overview).
    case sparkCard
    /// One-row power briefing (battery / power / battery temperature).
    case powerBrief
    /// Auto-page container: renders the nodes of `group` from `/api/list` metadata.
    case autoGroup
    case unknown(String)

    public static let allCases: [WidgetKind] = [
        .card, .chart, .segmented, .slider, .toggle, .action, .log, .grid,
        .cpuCores, .sparkCard, .powerBrief, .autoGroup,
    ]

    public init(rawValue: String) {
        switch rawValue {
        case "card": self = .card
        case "chart": self = .chart
        case "segmented": self = .segmented
        case "slider": self = .slider
        case "toggle": self = .toggle
        case "action": self = .action
        case "log": self = .log
        case "grid": self = .grid
        case "cpu_cores", "core_grid": self = .cpuCores
        case "spark_card": self = .sparkCard
        case "power_brief": self = .powerBrief
        case "auto_group": self = .autoGroup
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .card: return "card"
        case .chart: return "chart"
        case .segmented: return "segmented"
        case .slider: return "slider"
        case .toggle: return "toggle"
        case .action: return "action"
        case .log: return "log"
        case .grid: return "grid"
        case .cpuCores: return "cpu_cores"
        case .sparkCard: return "spark_card"
        case .powerBrief: return "power_brief"
        case .autoGroup: return "auto_group"
        case .unknown(let raw): return raw
        }
    }

    public var isUnknown: Bool {
        if case .unknown = self { return true }
        return false
    }
}

extension WidgetKind: Codable {
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = WidgetKind(rawValue: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct WidgetConfig: Codable, Equatable {
    public var id: String?
    public var type: WidgetKind
    public var title: String?

    // card
    public var path: String?
    public var unit: String?
    public var scale: Double?
    public var metrics: [String]?
    public var warnAbove: Double?
    public var critAbove: Double?

    // chart
    public var series: [SeriesSpec]?
    public var window: Int?
    public var height: Double?

    // segmented
    public var target: String?
    public var group: String?
    public var options: [SegmentOption]?

    // slider
    public var min: Double?
    public var max: Double?
    public var maxPath: String?
    public var step: Double?
    public var debounceMs: Int?

    // action
    public var body: JSONValue?
    public var confirm: Bool?
    public var confirmTitle: String?
    public var confirmText: String?
    public var label: String?

    // log
    public var source: String?
    public var maxLines: Int?
    public var pollMs: Int?

    // cpu_cores (dagu.app/2)
    public var cores: Int?
    public var shellTempPath: String?
    public var shellTempScale: Double?

    // spark_card (dagu.app/2)
    public var chartPath: String?
    public var statusPath: String?
    public var color: String?

    // power_brief (dagu.app/2)
    public var socPath: String?
    public var voltagePath: String?
    public var currentPath: String?
    public var tempPath: String?
    public var tempScale: Double?
    public var powerPath: String?

    public init(id: String? = nil,
                type: WidgetKind,
                title: String? = nil,
                path: String? = nil,
                unit: String? = nil,
                scale: Double? = nil,
                metrics: [String]? = nil,
                warnAbove: Double? = nil,
                critAbove: Double? = nil,
                series: [SeriesSpec]? = nil,
                window: Int? = nil,
                height: Double? = nil,
                target: String? = nil,
                group: String? = nil,
                options: [SegmentOption]? = nil,
                min: Double? = nil,
                max: Double? = nil,
                maxPath: String? = nil,
                step: Double? = nil,
                debounceMs: Int? = nil,
                body: JSONValue? = nil,
                confirm: Bool? = nil,
                confirmTitle: String? = nil,
                confirmText: String? = nil,
                label: String? = nil,
                source: String? = nil,
                maxLines: Int? = nil,
                pollMs: Int? = nil,
                cores: Int? = nil,
                shellTempPath: String? = nil,
                shellTempScale: Double? = nil,
                chartPath: String? = nil,
                statusPath: String? = nil,
                color: String? = nil,
                socPath: String? = nil,
                voltagePath: String? = nil,
                currentPath: String? = nil,
                tempPath: String? = nil,
                tempScale: Double? = nil,
                powerPath: String? = nil) {
        self.id = id
        self.type = type
        self.title = title
        self.path = path
        self.unit = unit
        self.scale = scale
        self.metrics = metrics
        self.warnAbove = warnAbove
        self.critAbove = critAbove
        self.series = series
        self.window = window
        self.height = height
        self.target = target
        self.group = group
        self.options = options
        self.min = min
        self.max = max
        self.maxPath = maxPath
        self.step = step
        self.debounceMs = debounceMs
        self.body = body
        self.confirm = confirm
        self.confirmTitle = confirmTitle
        self.confirmText = confirmText
        self.label = label
        self.source = source
        self.maxLines = maxLines
        self.pollMs = pollMs
        self.cores = cores
        self.shellTempPath = shellTempPath
        self.shellTempScale = shellTempScale
        self.chartPath = chartPath
        self.statusPath = statusPath
        self.color = color
        self.socPath = socPath
        self.voltagePath = voltagePath
        self.currentPath = currentPath
        self.tempPath = tempPath
        self.tempScale = tempScale
        self.powerPath = powerPath
    }

    // Resolved conveniences used by the views.
    public var resolvedTarget: String {
        if let target = target, !target.isEmpty { return target }
        return group != nil ? "mask" : "node"
    }

    public var resolvedGridTitle: String { title ?? "全部节点" }

    public var resolvedLogSource: String { source ?? "klog" }

    public var resolvedCoreCount: Int { Swift.min(Swift.max(cores ?? 8, 1), 32) }

    public var resolvedShellTempPath: String { shellTempPath ?? "perf.vskin_mc" }

    public var resolvedShellTempScale: Double { shellTempScale ?? 0.001 }

    public var resolvedSparkChartPath: String { chartPath ?? path ?? "" }

    public var resolvedSparkWindow: Int { Swift.max(2, window ?? 60) }

    public var resolvedSocPath: String { socPath ?? "power.battery.soc" }

    public var resolvedVoltagePath: String { voltagePath ?? "power.battery.voltage_mv" }

    public var resolvedCurrentPath: String { currentPath ?? "power.battery.current_ma" }

    public var resolvedTempPath: String { tempPath ?? "power.battery.temp_deci_c" }

    public var resolvedTempScale: Double { tempScale ?? 0.1 }

    public var resolvedPowerPath: String? {
        guard let path = powerPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return nil }
        return path
    }

    public var resolvedChartWindow: Int { Swift.max(2, window ?? 60) }

    public var resolvedCardMetrics: [MetricSpec] {
        (metrics ?? []).compactMap { MetricSpec(raw: $0) }
    }

    /// One-line description for settings previews.
    public var summary: String {
        switch type {
        case .card: return "card(\(path ?? "?"))"
        case .chart: return "chart(\((series ?? []).count) series)"
        case .segmented: return "segmented(\(resolvedTarget))"
        case .slider: return "slider(\(path ?? "?"))"
        case .toggle: return "toggle(\(path ?? "?"))"
        case .action: return "action(\(path ?? "?"))"
        case .log: return "log(\(resolvedLogSource))"
        case .grid: return "grid"
        case .cpuCores: return "cpu_cores(\(resolvedCoreCount))"
        case .sparkCard: return "spark_card(\(path ?? "?"))"
        case .powerBrief: return "power_brief"
        case .autoGroup: return "auto_group(\(group ?? "?"))"
        case .unknown(let raw): return "unknown(\(raw))"
        }
    }
}

public struct TabConfig: Codable, Equatable {
    public var id: String?
    public var title: String
    public var icon: String?
    public var widgets: [WidgetConfig]
    /// Groups explicitly claimed by this page (e.g. a hand-curated Touch page).  Auto-Page never
    /// synthesizes a second page for a group claimed here (via `group`, `groups` or the tab `id`).
    public var group: String?
    public var groups: [String]?
    /// True only for pages synthesized from `/api/list` by AutoPageBuilder.
    public var auto: Bool?

    public init(id: String? = nil,
                title: String,
                icon: String? = nil,
                widgets: [WidgetConfig] = [],
                group: String? = nil,
                groups: [String]? = nil,
                auto: Bool? = nil) {
        self.id = id
        self.title = title
        self.icon = icon
        self.widgets = widgets
        self.group = group
        self.groups = groups
        self.auto = auto
    }
}

public struct AppConfig: Codable, Equatable {
    public var schema: String
    public var title: String
    public var agent: AgentConfig
    public var tabs: [TabConfig]

    public init(schema: String = DaguSchema.version,
                title: String,
                agent: AgentConfig = AgentConfig(),
                tabs: [TabConfig]) {
        self.schema = schema
        self.title = title
        self.agent = agent
        self.tabs = tabs
    }

    /// A tiny always-valid config used only when no config source can be parsed at all, so the
    /// app still opens and the status bar can explain the failure.  It is never treated as a
    /// successful load.
    public static var emergency: AppConfig {
        let grid = WidgetConfig(type: .grid, title: "节点浏览器（兜底）")
        return AppConfig(title: "DaguDiag",
                         agent: AgentConfig(),
                         tabs: [TabConfig(title: "配置错误", icon: "exclamationmark.triangle",
                                          widgets: [grid])])
    }

    public var widgetCount: Int {
        tabs.reduce(0) { $0 + $1.widgets.count }
    }

    public func validate() throws {
        guard DaguSchema.isSupported(schema) else {
            throw ConfigError.invalidSchema(
                "不支持的 schema \(schema.isEmpty ? "(缺失)" : schema)，需要 \(DaguSchema.versions.joined(separator: " 或 "))")
        }
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ConfigError.invalid("title 不能为空")
        }
        guard (100...600_000).contains(agent.pollMs) else {
            throw ConfigError.invalid("agent.pollMs 必须在 100..600000 之间")
        }
        guard (1_000...3_600_000).contains(agent.offlineBackoffMs) else {
            throw ConfigError.invalid("agent.offlineBackoffMs 必须在 1000..3600000 之间")
        }
        guard DaguFields.isValidHTTPBase(agent.base) else {
            throw ConfigError.invalid("agent.base 必须是 http(s) URL，当前为 \(agent.base)")
        }
        if let macBase = agent.macBase, !macBase.isEmpty,
           !DaguFields.isValidHTTPBase(macBase) {
            throw ConfigError.invalid("agent.macBase 必须是 http(s) URL，当前为 \(macBase)")
        }
        guard !tabs.isEmpty else {
            throw ConfigError.empty("配置没有任何标签页（tabs 为空）")
        }

        var seenIDs = Set<String>()
        for (tabIndex, tab) in tabs.enumerated() {
            let tabLocation = "tabs[\(tabIndex)]"
            if let id = tab.id, !id.isEmpty, !seenIDs.insert(id).inserted {
                throw ConfigError.invalid("\(tabLocation).id 重复: \(id)")
            }
            guard !tab.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ConfigError.invalid("\(tabLocation).title 不能为空")
            }
            for (widgetIndex, widget) in tab.widgets.enumerated() {
                try validate(widget: widget,
                             location: "tabs[\(tabIndex)](\(tab.title)).widgets[\(widgetIndex)]")
            }
        }
    }

    private func validate(widget: WidgetConfig, location: String) throws {
        switch widget.type {
        case .card:
            guard let path = widget.path, DaguFields.isNodePath(path) else {
                throw ConfigError.invalid("\(location).path 缺失或非法")
            }
            if let metrics = widget.metrics {
                for raw in metrics {
                    guard MetricSpec(raw: raw) != nil else {
                        throw ConfigError.invalid("\(location).metrics 项非法: \(raw)")
                    }
                }
            }
            if let scale = widget.scale, !scale.isFinite || scale == 0 {
                throw ConfigError.invalid("\(location).scale 必须是非零有限数")
            }
            if let warn = widget.warnAbove, let crit = widget.critAbove, warn > crit {
                throw ConfigError.invalid("\(location).warnAbove 不能大于 critAbove")
            }

        case .chart:
            guard let series = widget.series, !series.isEmpty else {
                throw ConfigError.invalid("\(location).series 不能为空")
            }
            for (seriesIndex, spec) in series.enumerated() {
                guard DaguFields.isNodePath(spec.path) else {
                    throw ConfigError.invalid("\(location).series[\(seriesIndex)].path 缺失或非法")
                }
            }
            if let window = widget.window, window < 2 {
                throw ConfigError.invalid("\(location).window 至少为 2")
            }
            if let height = widget.height, !(height >= 40) {
                throw ConfigError.invalid("\(location).height 至少为 40")
            }
            if let scale = widget.scale, !scale.isFinite || scale == 0 {
                throw ConfigError.invalid("\(location).scale 必须是非零有限数")
            }

        case .segmented:
            let target = widget.resolvedTarget
            guard let options = widget.options, !options.isEmpty else {
                throw ConfigError.invalid("\(location).options 不能为空")
            }
            for (optionIndex, option) in options.enumerated() {
                guard !option.label.isEmpty else {
                    throw ConfigError.invalid("\(location).options[\(optionIndex)].label 不能为空")
                }
            }
            switch target {
            case "mask":
                guard let group = widget.group, DaguFields.isMaskGroup(group) else {
                    throw ConfigError.invalid("\(location).group 缺失或非法（mask 目标需要 1..31 字节的 group）")
                }
                for (optionIndex, option) in options.enumerated() {
                    guard let bit = option.maskBit, (1...255).contains(bit) else {
                        throw ConfigError.invalid(
                            "\(location).options[\(optionIndex)] mask 选项需要 1..255 的 bit（或整数 value）")
                    }
                }
            case "node":
                guard let path = widget.path, DaguFields.isWritable(path) else {
                    throw ConfigError.invalid("\(location).path 缺失或非法（node 目标需要可写节点路径）")
                }
                for (optionIndex, option) in options.enumerated() {
                    guard let value = option.nodeValue, DaguFields.isWritable(value) else {
                        throw ConfigError.invalid(
                            "\(location).options[\(optionIndex)].value 必须是字符串或数字（1..48 字节、无空白）")
                    }
                }
            default:
                throw ConfigError.invalid("\(location).target 必须是 \"mask\" 或 \"node\"")
            }

        case .slider:
            guard let path = widget.path, DaguFields.isWritable(path) else {
                throw ConfigError.invalid("\(location).path 缺失或非法（slider 需要可写节点路径）")
            }
            if let maxPath = widget.maxPath, !maxPath.isEmpty,
               !DaguFields.isNodePath(maxPath) {
                throw ConfigError.invalid("\(location).maxPath 非法")
            }
            if let min = widget.min, let max = widget.max, min >= max {
                throw ConfigError.invalid("\(location).min 必须小于 max")
            }
            if let step = widget.step, !(step > 0) {
                throw ConfigError.invalid("\(location).step 必须大于 0")
            }
            if let debounce = widget.debounceMs, !(0...10_000).contains(debounce) {
                throw ConfigError.invalid("\(location).debounceMs 必须在 0..10000 之间")
            }

        case .toggle:
            guard let path = widget.path, DaguFields.isWritable(path) else {
                throw ConfigError.invalid("\(location).path 缺失或非法（toggle 需要可写节点路径）")
            }

        case .action:
            guard let path = widget.path, DaguPostPolicy.isAllowed(path) else {
                throw ConfigError.invalid(
                    "\(location).path 不在 POST 白名单 (\(DaguPostPolicy.allowedPaths.sorted().joined(separator: ", "))): \(widget.path ?? "(缺失)")")
            }
            switch (path, widget.body) {
            case ("/api/node", .some(let body)):
                try AppConfig.validateNodeBody(body, location: location)
            case ("/api/node", .none):
                throw ConfigError.invalid("\(location).body 缺失（/api/node 需要 {\"path\":...,\"value\":...}）")
            case ("/api/mask", .some(let body)):
                try AppConfig.validateMaskBody(body, location: location)
            case ("/api/mask", .none):
                throw ConfigError.invalid("\(location).body 缺失（/api/mask 需要 {\"group\":...,\"mask\":...}）")
            default:
                break
            }

        case .log:
            let source = widget.resolvedLogSource
            guard DaguFields.isLogSource(source) else {
                throw ConfigError.invalid("\(location).source 必须为 1..15 个 [A-Za-z0-9._-] 字符")
            }
            if let maxBytes = widget.max {
                guard maxBytes.isFinite, maxBytes == maxBytes.rounded(),
                      (1...65536).contains(Int(maxBytes)) else {
                    throw ConfigError.invalid("\(location).max（字节）必须是 1..65536 的整数")
                }
            }
            if let maxLines = widget.maxLines, maxLines < 1 {
                throw ConfigError.invalid("\(location).maxLines 至少为 1")
            }
            if let poll = widget.pollMs, poll < 100 {
                throw ConfigError.invalid("\(location).pollMs 至少为 100")
            }
            if let height = widget.height, height < 100 {
                throw ConfigError.invalid("\(location).height 至少为 100")
            }

        case .grid:
            break

        case .cpuCores:
            if let cores = widget.cores, !(1...32).contains(cores) {
                throw ConfigError.invalid("\(location).cores 必须在 1..32 之间")
            }
            if let shellPath = widget.shellTempPath, !DaguFields.isNodePath(shellPath) {
                throw ConfigError.invalid("\(location).shellTempPath 缺失或非法")
            }
            if let scale = widget.shellTempScale, !scale.isFinite || scale == 0 {
                throw ConfigError.invalid("\(location).shellTempScale 必须是非零有限数")
            }
            if let warn = widget.warnAbove, let crit = widget.critAbove, warn > crit {
                throw ConfigError.invalid("\(location).warnAbove 不能大于 critAbove")
            }

        case .sparkCard:
            guard let path = widget.path, DaguFields.isNodePath(path) else {
                throw ConfigError.invalid("\(location).path 缺失或非法")
            }
            if let chartPath = widget.chartPath, !DaguFields.isNodePath(chartPath) {
                throw ConfigError.invalid("\(location).chartPath 非法")
            }
            if let statusPath = widget.statusPath, !DaguFields.isNodePath(statusPath) {
                throw ConfigError.invalid("\(location).statusPath 非法")
            }
            if let scale = widget.scale, !scale.isFinite || scale == 0 {
                throw ConfigError.invalid("\(location).scale 必须是非零有限数")
            }
            if let window = widget.window, window < 2 {
                throw ConfigError.invalid("\(location).window 至少为 2")
            }
            if let metrics = widget.metrics {
                for raw in metrics {
                    guard MetricSpec(raw: raw) != nil else {
                        throw ConfigError.invalid("\(location).metrics 项非法: \(raw)")
                    }
                }
            }

        case .powerBrief:
            let paths: [(String, String?)] = [
                ("socPath", widget.socPath),
                ("voltagePath", widget.voltagePath),
                ("currentPath", widget.currentPath),
                ("tempPath", widget.tempPath),
                ("powerPath", widget.powerPath),
            ]
            for (label, value) in paths {
                if let value = value, !DaguFields.isNodePath(value) {
                    throw ConfigError.invalid("\(location).\(label) 非法")
                }
            }
            if let scale = widget.tempScale, !scale.isFinite || scale == 0 {
                throw ConfigError.invalid("\(location).tempScale 必须是非零有限数")
            }

        case .autoGroup:
            guard let group = widget.group, DaguFields.isMaskGroup(group) else {
                throw ConfigError.invalid("\(location).group 缺失或非法（auto_group 需要 1..31 字节 group）")
            }
            if let title = widget.title, title.isEmpty {
                throw ConfigError.invalid("\(location).title 不能为空")
            }

        case .unknown:
            // Forward compatibility: a type this build does not know is rendered as a soft
            // placeholder card by WidgetViews, never rejected as a whole-config error.
            break
        }
    }

    static func validateNodeBody(_ body: JSONValue, location: String) throws {
        guard case .object(let object) = body else {
            throw ConfigError.invalid("\(location).body 必须是 JSON 对象")
        }
        guard let pathValue = object["path"], let path = pathValue.stringValue,
              DaguFields.isWritable(path) else {
            throw ConfigError.invalid("\(location).body.path 必须是可写节点路径（1..48 字节、无空白）")
        }
        guard let valueValue = object["value"], let value = valueValue.scalarString,
              DaguFields.isWritable(value) else {
            throw ConfigError.invalid("\(location).body.value 必须是字符串或数字（1..48 字节、无空白）")
        }
    }

    static func validateMaskBody(_ body: JSONValue, location: String) throws {
        guard case .object(let object) = body else {
            throw ConfigError.invalid("\(location).body 必须是 JSON 对象")
        }
        guard let groupValue = object["group"], let group = groupValue.stringValue,
              DaguFields.isMaskGroup(group) else {
            throw ConfigError.invalid("\(location).body.group 缺失或非法")
        }
        guard let maskValue = object["mask"], let mask = maskValue.strictInt,
              (0...255).contains(mask) else {
            throw ConfigError.invalid("\(location).body.mask 必须是 0..255 的 JSON 整数")
        }
    }
}
