// DaguDiag — Auto-Page builder and formatting helpers for the dagu.app/2 overview widgets.
//
// Pure Foundation code (no UI): host tests exercise the metadata → control mapping and the
// group discovery rules directly.  `dagu.app/1` configs keep loading; the same builder adds
// "扩展: <Group>" pages for every `/api/list` group not explicitly claimed by a tab.

import Foundation

// MARK: - Overview formatting helpers

public enum CpuCoreInfo {
    public static let defaultCoreCount = 8

    /// Cluster tag for CPU index: 0..3 Silver (S), 4..6 Gold (G), 7+ Prime (P) — matches the
    /// 4×2 grid layout in ARCHITECTURE-V2.
    public static func clusterLabel(for index: Int) -> String {
        if index < 4 { return "S" }
        if index < 7 { return "G" }
        return "P"
    }

    public static func clusterName(for index: Int) -> String {
        switch clusterLabel(for: index) {
        case "S": return "Silver"
        case "G": return "Gold"
        default: return "Prime"
        }
    }

    public static func name(for index: Int) -> String { "CPU \(index)" }

    /// MHz → "1.80 GHz" (>= 1000 MHz) or "670 MHz"; nil → "—".
    public static func frequencyText(mhz: Double?) -> String {
        guard let mhz = mhz, mhz.isFinite else { return "—" }
        if mhz >= 1000 {
            return String(format: "%.2f GHz", locale: Locale(identifier: "en_US_POSIX"), mhz / 1000)
        }
        return String(format: "%.0f MHz", locale: Locale(identifier: "en_US_POSIX"), mhz)
    }

    public static func percentText(_ percent: Double?) -> String {
        guard let percent = percent, percent.isFinite else { return "—" }
        return String(format: "%.0f%%", locale: Locale(identifier: "en_US_POSIX"), percent)
    }

    /// Millidegrees Celsius → "48.2°C"; nil → "—".
    public static func temperatureText(millidegrees: Double?) -> String {
        guard let millidegrees = millidegrees, millidegrees.isFinite else { return "—" }
        return degreesText(millidegrees / 1000)
    }

    public static func degreesText(_ celsius: Double?) -> String {
        guard let celsius = celsius, celsius.isFinite else { return "—" }
        return String(format: "%.1f°C", locale: Locale(identifier: "en_US_POSIX"), celsius)
    }
}

public enum PowerMath {
    /// Battery power in watts from voltage (mV) and signed current (mA); negative = discharging.
    public static func watts(voltageMillivolts: Double?, currentMilliamps: Double?) -> Double? {
        guard let voltage = voltageMillivolts, let current = currentMilliamps,
              voltage.isFinite, current.isFinite else { return nil }
        return voltage * current / 1_000_000.0
    }
}

// MARK: - Control mapping

public enum AutoControlKind: Equatable {
    /// Read-only gauge or default numeric/text node: compact value card, tap to expand sparkline.
    case gauge
    /// Read-only counter: value plus `/s` rate computed from consecutive samples.
    case counter
    /// Writable bool: Toggle (POST /api/node).
    case toggle
    /// Writable range with min/max: Slider (POST /api/node).
    case slider(min: Double, max: Double, step: Double)
    /// Writable enum with choices: segmented buttons (POST /api/node).
    case segmented(choices: [NodeChoice])
    /// Writable node without usable metadata: lightweight value editor (POST /api/node).
    case editor

    public var isReadOnly: Bool {
        switch self {
        case .gauge, .counter: return true
        case .toggle, .slider, .segmented, .editor: return false
        }
    }
}

public struct AutoControl: Equatable, Identifiable {
    public let path: String
    public let group: String
    public let label: String
    public let unit: String
    public let kind: AutoControlKind

    public var id: String { path }

    public init(path: String, group: String, label: String, unit: String, kind: AutoControlKind) {
        self.path = path
        self.group = group
        self.label = label
        self.unit = unit
        self.kind = kind
    }
}

public enum AutoPageBuilder {
    public static let autoTabPrefix = "auto-"
    public static let autoTitlePrefix = "扩展: "

    // MARK: Group discovery

    /// Groups explicitly claimed as standalone pages: a tab's `group`, `groups[]` or `id`.
    /// Mask widgets that merely reference a group do not claim a page.
    public static func declaredGroups(in tabs: [TabConfig]) -> Set<String> {
        var groups = Set<String>()
        for tab in tabs {
            if tab.auto == true { continue }
            if let group = tab.group?.trimmingCharacters(in: .whitespacesAndNewlines), !group.isEmpty {
                groups.insert(group)
            }
            for group in tab.groups ?? [] {
                let trimmed = group.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { groups.insert(trimmed) }
            }
            if let id = tab.id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
                groups.insert(id)
            }
        }
        return groups
    }

    /// Every non-empty, non-wildcard group present in `/api/list`, sorted for a stable sidebar.
    public static func catalogGroups(in catalog: [String: NodeCatalogEntry]) -> [String] {
        let groups = Set(catalog.values.map {
            $0.group.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty && $0 != "*" })
        return groups.sorted()
    }

    /// Groups that deserve an Auto-Page: present in `/api/list`, not claimed by the JSON config.
    public static func autoGroups(in catalog: [String: NodeCatalogEntry],
                                  configuredTabs: [TabConfig]) -> [String] {
        let declared = declaredGroups(in: configuredTabs)
        return catalogGroups(in: catalog).filter { !declared.contains($0) }
    }

    /// Configured tabs first (original order), then one "扩展: <Group>" tab per auto group.
    public static func tabs(configuredTabs: [TabConfig],
                            catalog: [String: NodeCatalogEntry]) -> [TabConfig] {
        var result = configuredTabs
        for group in autoGroups(in: catalog, configuredTabs: configuredTabs) {
            guard !controls(in: group, catalog: catalog).isEmpty else { continue }
            result.append(TabConfig(id: autoTabPrefix + group,
                                    title: autoTitlePrefix + displayName(for: group),
                                    icon: icon(for: group),
                                    widgets: [WidgetConfig(type: .autoGroup,
                                                           title: displayName(for: group),
                                                           group: group)],
                                    group: group,
                                    auto: true))
        }
        return result
    }

    public static func displayName(for group: String) -> String {
        switch group.lowercased() {
        case "cpu": return "CPU"
        case "gpu": return "GPU"
        case "video": return "Video"
        case "sensor": return "Sensors"
        case "power": return "Power"
        case "perf": return "Perf"
        case "disp": return "Display"
        case "touch": return "Touch"
        case "audio": return "Audio"
        case "bt": return "BT"
        case "wifi": return "WiFi"
        case "mem": return "Memory"
        default:
            guard let first = group.first else { return group }
            return String(first).uppercased() + group.dropFirst()
        }
    }

    public static func icon(for group: String) -> String {
        switch group.lowercased() {
        case "cpu": return "cpu"
        case "gpu": return "gamecontroller"
        case "video": return "video"
        case "sensor": return "thermometer.medium"
        case "power": return "battery.75"
        case "perf": return "speedometer"
        case "disp": return "sun.max"
        case "touch": return "hand.tap"
        case "audio": return "speaker.wave.2"
        case "bt": return "wave.3.right"
        case "wifi": return "wifi"
        case "mem": return "memorychip"
        default: return "square.stack.3d.up"
        }
    }

    // MARK: Node → control

    /// Short display label: last two dot components of a node path.
    public static func displayLabel(for path: String) -> String {
        let parts = path.split(separator: ".").map(String.init)
        guard parts.count > 2 else { return path }
        return parts.suffix(2).joined(separator: ".")
    }

    /// The mapping rule from `/api/list` metadata + perms to an Auto-Page control.
    public static func controlKind(for entry: NodeCatalogEntry) -> AutoControlKind {
        if entry.isWritable {
            switch entry.semantic {
            case .some(.bool):
                return .toggle
            case .some(.range):
                if let lower = entry.min, let upper = entry.max,
                   lower.isFinite, upper.isFinite, lower < upper {
                    let rawStep = entry.step ?? 1
                    return .slider(min: lower, max: upper, step: rawStep > 0 ? rawStep : 1)
                }
                return .editor
            case .some(.enumeration):
                return entry.choices.isEmpty ? .editor : .segmented(choices: entry.choices)
            default:
                return .editor
            }
        }
        if entry.semantic == .counter { return .counter }
        return .gauge
    }

    public static func controls(in group: String,
                                catalog: [String: NodeCatalogEntry]) -> [AutoControl] {
        catalog.values
            .filter {
                $0.group.trimmingCharacters(in: .whitespacesAndNewlines) == group
            }
            .sorted { $0.path < $1.path }
            .map { entry in
                AutoControl(path: entry.path,
                            group: group,
                            label: displayLabel(for: entry.path),
                            unit: entry.unit,
                            kind: controlKind(for: entry))
            }
    }

    /// Counter rate label, e.g. "12.5/s" or "12.5 B/s"; nil rate → "—".
    public static func rateText(rate: Double?, unit: String) -> String {
        guard let rate = rate, rate.isFinite else { return "—" }
        let number = formatRate(rate)
        let trimmedUnit = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedUnit.isEmpty ? "\(number)/s" : "\(number) \(trimmedUnit)/s"
    }

    /// Same 2-decimal/trailing-zero rule as HwStore.formatNumber, kept nonisolated for tests.
    private static func formatRate(_ value: Double) -> String {
        var text = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        if text == "-0" { text = "0" }
        return text
    }
}
