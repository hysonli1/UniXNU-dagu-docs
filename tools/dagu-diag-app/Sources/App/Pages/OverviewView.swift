// DaguDiag v3 — overview: CPU 0..7 per-core table, GPU / Video / display, battery & charging.

import SwiftUI

struct OverviewView: View {
    @EnvironmentObject private var store: TelemetryStore

    var body: some View {
        ScrollView {
            MasonryLayout(minColumnWidth: 330, spacing: 12) {
                systemCard
                cpuCard
                hardwareCard
                batteryCard
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: System

    private var systemCard: some View {
        SectionCard("系统", systemImage: "desktopcomputer",
                    badge: store.mode == .mock ? .mock : .system) {
            MetricRow(label: "来源", value: store.sourceDescription, color: store.connection.color)
            MetricRow(label: "平台", value: store.snapshot.platform ?? "—", source: kernelBadge)
            MetricRow(label: "核心", value: "\(store.system.coreCount)")
            MetricRow(label: "内存", value: memoryText)
            MetricRow(label: "热状态", value: store.system.thermalState)
            MetricRow(label: "运行时间", value: store.systemUptimeText)
            if let error = store.lastError {
                Text("错误：\(error)")
                    .font(DiagFont.caption)
                    .foregroundStyle(DiagColor.warn)
                    .lineLimit(2)
            }
        }
    }

    private var memoryText: String {
        let total = Double(store.system.memoryTotalBytes) / 1_073_741_824
        guard total > 0 else { return "—" }
        let used = Double(store.system.memoryUsedBytes) / 1_073_741_824
        return String(format: "%.1f / %.1f GiB (%.0f%%)", used, total, used / total * 100)
    }

    // MARK: CPU

    private var cpuCard: some View {
        SectionCard("CPU 逐核", systemImage: "cpu") {
            if store.mode == .systemOnly {
                Text("仅系统模式：占用为系统 Mach 逐核负载；频率/温度需内核节点")
                    .font(DiagFont.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow {
                    Text("核")
                    Text("集群")
                    HStack(spacing: 3) {
                        Text("频率")
                        kernelTag
                    }
                    Text("占用")
                    HStack(spacing: 3) {
                        Text("温度")
                        kernelTag
                    }
                }
                .font(DiagFont.tableHeader)
                .foregroundStyle(.secondary)
                ForEach(0..<8, id: \.self) { core in
                    cpuRow(core)
                }
            }
        }
    }

    /// Badge for values read through dagu-diagd kernel nodes (mock data is marked 模拟).
    /// With no kernel connection (systemOnly / offline / connecting) there is no static 内核 badge.
    private var kernelBadge: DataSourceBadge? {
        if store.mode == .mock { return .mock }
        return store.connection == .online ? .kernel : nil
    }

    @ViewBuilder
    private var kernelTag: some View {
        if let badge = kernelBadge {
            SourceTag(badge)
        }
    }

    /// Per-core load source: mock → 模拟, live kernel `cpu.N.busy_pct` → 内核,
    /// otherwise (systemOnly / offline / missing node) the SystemProbe Mach load → 系统.
    private func cpuLoadBadge(_ core: Int) -> DataSourceBadge {
        if store.mode == .mock { return .mock }
        if store.mode == .dual, store.number("cpu.\(core).busy_pct") != nil { return .kernel }
        return .system
    }

    private func cpuRow(_ core: Int) -> some View {
        let cluster = clusterInfo(core)
        let frequency = store.number("cpu.\(core).freq_mhz")
        let load = store.cpuLoad(core: core)
        let temperature = store.cpuTemperature(core: core)
        return GridRow {
            Text("CPU\(core)")
                .font(DiagFont.monoMedium)
                .monospacedDigit()
                .fixedSize(horizontal: true, vertical: false)
            Text(cluster.name)
                .font(DiagFont.captionStrong)
                .foregroundStyle(cluster.color)
                .fixedSize(horizontal: true, vertical: false)
            Text(Fmt.withUnit(frequency, "MHz"))
                .font(DiagFont.mono.monospacedDigit())
                .fixedSize(horizontal: true, vertical: false)
            HStack(spacing: 4) {
                LevelBar(value: load.map { $0 / 100 }, color: DiagColor.load(load))
                    .frame(width: 22)
                Text(Fmt.percent(load))
                    .font(DiagFont.mono.monospacedDigit())
                    .frame(minWidth: 28, alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
                SourceTag(cpuLoadBadge(core))
            }
            Text(Fmt.withUnit(temperature, "°C", decimals: 1))
                .font(DiagFont.mono.monospacedDigit())
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func clusterInfo(_ core: Int) -> (name: String, color: Color) {
        if let domain = store.snapshot.raw("cpu.\(core).domain"), !domain.isEmpty {
            switch domain.lowercased() {
            case "little": return ("Little", DiagColor.little)
            case "big": return ("Big", DiagColor.big)
            case "prime": return ("Prime", DiagColor.prime)
            default: return (domain, .secondary)
            }
        }
        switch core {
        case 0...3: return ("Little", DiagColor.little)
        case 4...6: return ("Big", DiagColor.big)
        default: return ("Prime", DiagColor.prime)
        }
    }

    // MARK: GPU / Video / Display

    private var hardwareCard: some View {
        SectionCard("GPU / 视频 / 屏幕", systemImage: "display", badge: kernelBadge) {
            if store.mode == .systemOnly {
                Text("仅系统模式未读内核节点")
                    .font(DiagFont.caption)
                    .foregroundStyle(.secondary)
            } else if store.connection == .offlineFallback {
                Text("dagu-diagd 离线，内核节点暂不可用")
                    .font(DiagFont.caption)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("GPU")
                    .font(DiagFont.sectionTitle)
                    .foregroundStyle(DiagColor.gpu)
                MetricRow(label: "型号", value: store.firstText(["gpu.model"]) ?? "—")
                MetricRow(label: "频率", value: Fmt.withUnit(store.number("gpu.freq_mhz"), "MHz"))
                MetricRow(label: "温度", value: celsius(store.gpuTemperature()))
                MetricRow(label: "错误", value: store.text("gpu.errors"))
            }
            Divider()
            VStack(alignment: .leading, spacing: 5) {
                Text("Video")
                    .font(DiagFont.sectionTitle)
                    .foregroundStyle(DiagColor.vpu)
                MetricRow(label: "型号", value: store.firstText(["vpu.model", "video.model"]) ?? "—")
                MetricRow(label: "频率",
                          value: Fmt.withUnit(store.firstNumber(["vpu.freq_mhz", "video.freq_mhz"]), "MHz"))
                MetricRow(label: "状态", value: videoActiveText)
                MetricRow(label: "错误", value: store.text("vpu.errors"))
                MetricRow(label: "温度", value: celsius(store.videoTemperature()))
            }
            Divider()
            VStack(alignment: .leading, spacing: 5) {
                Text("屏幕")
                    .font(DiagFont.sectionTitle)
                MetricRow(label: "型号", value: store.firstText(["disp.model"]) ?? "—")
                MetricRow(label: "面板刷新率", value: Fmt.withUnit(store.displayRefreshRate(), "Hz"))
                MetricRow(label: "实测帧率", value: Fmt.withUnit(store.presentedFPS(), "fps"))
                MetricRow(label: "帧耗时",
                          value: Fmt.withUnit(store.displayFrameMs(), "ms", decimals: 1))
            }
        }
    }

    private var videoActiveText: String {
        if let active = store.firstNumber(["vpu.active", "video.active"]) {
            return active != 0 ? "活动" : "空闲"
        }
        return store.firstText(["vpu.active", "video.active"]) ?? "—"
    }

    // MARK: Battery & charging

    private var batteryCard: some View {
        // System API (SystemProbe / UIDevice): level + charging state.
        let systemPercent = store.system.batteryPercent.map(Double.init)
        // Kernel nodes (dagu-diagd): voltage / current / power / temperature / ICL / FCC, and SOC.
        let kernelPercent = store.firstNumber(["power.battery.soc", "power.soc", "battery.soc"])
        let percent = systemPercent ?? kernelPercent
        let percentSource: DataSourceBadge = {
            if store.mode == .mock { return .mock }
            if systemPercent != nil { return .system }
            if kernelPercent != nil { return .kernel }
            return .system
        }()
        let stateSource: DataSourceBadge = {
            if store.mode == .mock { return .mock }
            if store.system.batteryState != nil { return .system }
            if kernelPercent != nil, store.batteryStateText() != "—" { return .kernel }
            return .system
        }()
        let systemBadge: DataSourceBadge = store.mode == .mock ? .mock : .system
        let hardwareBadge: DataSourceBadge? = {
            if store.mode == .mock { return .mock }
            return store.connection == .online ? .kernel : nil
        }()
        let voltage = store.batteryVoltageMV()
        let current = store.batteryCurrentMA()
        let power: Double? = {
            guard let voltage = voltage, let current = current else { return nil }
            return voltage * current / 1_000_000
        }()
        let cpInputW = store.cpInputWatts()
        let cpPumps = store.cpActivePumps()
        let cpVbus = store.cpVbusMV()
        let cpIbus = store.cpIbusMA()
        let barColor = percent.map { $0 <= 15 ? DiagColor.bad : DiagColor.ok } ?? .secondary
        return SectionCard("电池", systemImage: "battery.100") {
            HStack(spacing: 5) {
                Text("系统")
                    .font(DiagFont.sectionTitle)
                SourceTag(systemBadge)
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Text("电量")
                    .font(DiagFont.metric)
                    .foregroundStyle(.secondary)
                LevelBar(value: percent.map { $0 / 100 }, color: barColor, height: 6)
                Text(Fmt.percent(percent))
                    .font(DiagFont.metricValue)
                    .monospacedDigit()
                    .frame(minWidth: 42, alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
                SourceTag(percentSource)
            }
            MetricRow(label: "状态", value: store.batteryStateText(), source: stateSource)
            Divider()
            HStack(spacing: 5) {
                Text("内核")
                    .font(DiagFont.sectionTitle)
                if let hardwareBadge = hardwareBadge { SourceTag(hardwareBadge) }
                Spacer(minLength: 0)
            }
            MetricRow(label: "电压", value: Fmt.withUnit(voltage, "mV"), source: hardwareBadge)
            MetricRow(label: "电流", value: signedCurrentText(current), source: hardwareBadge)
            MetricRow(label: "电池净功率", value: signedPowerText(power), source: hardwareBadge)
            if let cpW = cpInputW {
                MetricRow(label: "直充输入",
                          value: cpInputText(watts: cpW, vbusMv: cpVbus, ibusMa: cpIbus, pumps: cpPumps),
                          source: hardwareBadge)
            }
            MetricRow(label: "温度", value: celsius(store.batteryTemperature()), source: hardwareBadge)
            MetricRow(label: "输入限流", value: Fmt.withUnit(store.chargingICLMA(), "mA"), source: hardwareBadge)
            MetricRow(label: "快充限流", value: Fmt.withUnit(store.chargingFCCMA(), "mA"), source: hardwareBadge)
        }
    }

    private func celsius(_ value: Double?) -> String {
        Fmt.withUnit(value, "°C", decimals: 1)
    }

    private func signedCurrentText(_ value: Double?) -> String {
        guard let v = value, v.isFinite else { return "—" }
        let rounded = Int(v.rounded())
        if rounded > 5 { return "+\(rounded) mA（充电）" }
        if rounded < -5 { return "\(rounded) mA（放电）" }
        return "0 mA"
    }

    private func signedPowerText(_ value: Double?) -> String {
        guard let v = value, v.isFinite else { return "—" }
        if abs(v) < 0.05 { return "0.00 W" }
        if v > 0 { return String(format: "+%.2f W（充入）", v) }
        return String(format: "-%.2f W（耗电）", abs(v))
    }

    private func cpInputText(watts: Double, vbusMv: Double?, ibusMa: Double?, pumps: Int) -> String {
        let mode = pumps >= 2 ? "双泵" : "单泵"
        if let v = vbusMv, let i = ibusMa, v > 0, i > 0 {
            return String(format: "%.1f W（%.2fV · %.2fA · %@）", watts, v / 1000.0, i / 1000.0, mode)
        }
        return String(format: "%.1f W（%@）", watts, mode)
    }
}
