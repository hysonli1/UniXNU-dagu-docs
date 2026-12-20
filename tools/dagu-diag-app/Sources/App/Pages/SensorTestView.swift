// DaguDiag v3 — Phase 2 sensors page: CoreMotion IMU at 20 Hz, bubble level and dagu-diagd
// sensor nodes. macOS shows an explicit "no built-in IMU" degradation and can preview the
// level with mock sine-wave attitude when the top-bar data mode is 模拟. In 仅系统 mode the
// page only ever shows real CoreMotion callbacks — kernel sensor nodes are never borrowed.

import SwiftUI
import Foundation
import Combine

struct SensorTestView: View {
    @EnvironmentObject private var store: TelemetryStore
    @StateObject private var engine = SensorEngine()

    var body: some View {
        ScrollView {
            MasonryLayout(minColumnWidth: 330, spacing: 12) {
                controlCard
                levelCard
                accelerometerCard
                gyroCard
                magnetometerCard
                attitudeCard
                kernelNodeCard
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            engine.setMockPreview(store.mode == .mock)
            engine.setKernelFallbackAllowed(store.mode == .dual)
            engine.start()
            engine.updateKernelSnapshot(store.snapshot)
        }
        .onDisappear {
            engine.stopAll()
        }
        .onChange(of: store.mode) { _, newMode in
            engine.setMockPreview(newMode == .mock)
            // Mock and system-only must both drop every kernel-derived fallback reading.
            engine.setKernelFallbackAllowed(newMode == .dual)
            engine.updateKernelSnapshot(store.snapshot)
        }
        .onReceive(store.$snapshot) { snapshot in
            engine.updateKernelSnapshot(snapshot)
        }
    }

    // MARK: Collection control

    private var controlCard: some View {
        SectionCard("采集", systemImage: "gyroscope") {
            HStack(spacing: 6) {
                StatusPill(collectionPillText, color: collectionPillColor)
                if engine.isSimulated {
                    StatusPill("模拟", color: .purple)
                }
                Spacer(minLength: 8)
                Button {
                    engine.toggleCollection()
                } label: {
                    Label(engine.isCollecting ? "暂停采集" : "继续采集",
                          systemImage: engine.isCollecting ? "pause.fill" : "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .font(DiagFont.button)
                .tint(engine.isCollecting ? .red : .accentColor)
            }
            MetricRow(label: "方向", value: engine.orientationText)
            MetricRow(label: "采样率",
                      value: engine.isSimulated
                          ? "模拟 20 Hz"
                          : Fmt.withUnit(engine.measuredHz, "Hz", decimals: 1))
            if let status = engine.statusMessage {
                Text(status)
                    .font(DiagFont.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if let error = engine.errorMessage {
                Text(error)
                    .font(DiagFont.body)
                    .foregroundStyle(DiagColor.bad)
            }
        }
    }

    private var collectionPillText: String {
        if engine.isSimulated { return "模拟中" }
        #if os(macOS)
        if engine.isCollecting { return "无传感器" }
        #endif
        return engine.isCollecting ? "采集中" : "已暂停"
    }

    private var collectionPillColor: Color {
        if engine.isSimulated { return .purple }
        #if os(macOS)
        if engine.isCollecting { return DiagColor.warn }
        #endif
        return engine.isCollecting ? DiagColor.ok : .secondary
    }

    // MARK: Bubble level

    private var levelCard: some View {
        SectionCard("水平仪", systemImage: "level", badge: badge(for: engine.attitudeSource)) {
            HStack(spacing: 6) {
                if store.mode != .mock {
                    StatusPill(engine.coreMotionDeviceMotionStatusText,
                               color: engine.hasCoreMotionDeviceMotion ? DiagColor.ok : .secondary)
                }
                if engine.attitudeSource != .none {
                    StatusPill(engine.attitudeSource.rawValue,
                               color: sourceColor(engine.attitudeSource))
                }
                Spacer(minLength: 6)
                if engine.isSimulated {
                    StatusPill("模拟", color: .purple)
                } else if !engine.isCollecting {
                    StatusPill("已停止", color: .secondary)
                }
            }
            if store.mode != .mock, engine.attitudeSource != .none,
               engine.attitudeSource != .coreMotion, engine.attitudeSource != .simulated {
                Text("兜底来源：\(engine.attitudeFallbackText)")
                    .font(DiagFont.caption2)
                    .foregroundStyle(.secondary)
            }
            if store.mode == .systemOnly, engine.attitudeSource == .none {
                Text("CoreMotion 无数据（仅系统模式不启用内核兜底）")
                    .font(DiagFont.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LevelBubbleView(rollDeg: engine.rollDeg, pitchDeg: engine.pitchDeg,
                            isSimulated: engine.isSimulated,
                            sourceText: engine.attitudeSource == .none ? "" : engine.attitudeSource.rawValue)
                .frame(height: 220)
        }
    }

    private func sourceColor(_ source: SensorSource) -> Color {
        switch source {
        case .coreMotion: return DiagColor.ok
        case .accelerometer: return .blue
        case .kernel: return DiagColor.gpu
        case .simulated: return .purple
        case .none: return .secondary
        }
    }

    // MARK: Accelerometer / gyroscope / magnetometer

    private var accelerometerCard: some View {
        SectionCard("加速度计", systemImage: "move.3d", badge: .system) {
            if engine.accelerometerAvailable,
               engine.accelX != nil || engine.accelY != nil || engine.accelZ != nil {
                axisRows(x: engine.accelX, y: engine.accelY, z: engine.accelZ,
                         unit: "g", decimals: 3)
            } else {
                coreMotionNoDataText
            }
        }
    }

    private var gyroCard: some View {
        SectionCard("陀螺仪", systemImage: "rotate.3d", badge: gyroBadge) {
            if hasCoreMotionGyro {
                axisRows(x: engine.gyroX, y: engine.gyroY, z: engine.gyroZ,
                         unit: "rad/s", decimals: 3)
            } else if hasKernelGyro {
                HStack(spacing: 4) {
                    Text("内核 · sensor.gyro.vec")
                        .font(DiagFont.sectionTitle)
                        .foregroundStyle(.secondary)
                    SourceTag(.kernel)
                    Spacer(minLength: 0)
                }
                axisRows(x: engine.kernelGyroX, y: engine.kernelGyroY, z: engine.kernelGyroZ,
                         unit: "rad/s", decimals: 3)
            } else {
                coreMotionNoDataText
            }
        }
    }

    private var hasCoreMotionGyro: Bool {
        engine.gyroAvailable
            && (engine.gyroX != nil || engine.gyroY != nil || engine.gyroZ != nil)
    }

    private var hasKernelGyro: Bool {
        engine.kernelGyroX != nil || engine.kernelGyroY != nil || engine.kernelGyroZ != nil
    }

    private var gyroBadge: DataSourceBadge? {
        if hasCoreMotionGyro { return .system }
        if hasKernelGyro { return .kernel }
        return nil
    }

    private var magnetometerCard: some View {
        SectionCard("磁力计", systemImage: "safari", badge: badge(for: engine.magnetometerSource)) {
            switch store.mode {
            case .dual:
                dualMagnetometerContent
            case .systemOnly:
                systemOnlyMagnetometerContent
            case .mock:
                mockMagnetometerContent
            }
        }
    }

    /// Dual track: CoreMotion (system API) and the kernel `sensor.mag.vec` reading are shown
    /// side by side with their own ✓ / ✗ status — neither value is ever disguised as the other.
    @ViewBuilder
    private var dualMagnetometerContent: some View {
        HStack(spacing: 6) {
            StatusPill(engine.coreMotionMagStatusText,
                       color: engine.hasCoreMotionMagnetometer ? DiagColor.ok : .secondary)
            StatusPill(engine.kernelMagMagnitudeUT != nil ? "内核 ✓" : "内核 ✗",
                       color: engine.kernelMagMagnitudeUT != nil ? Color.blue : .secondary)
            Spacer(minLength: 0)
        }
        HStack(spacing: 4) {
            Text("系统 API · CoreMotion")
                .font(DiagFont.sectionTitle)
                .foregroundStyle(.secondary)
            SourceTag(.system)
            Spacer(minLength: 0)
        }
        if engine.hasCoreMotionMagnetometer {
            axisRows(x: engine.coreMotionMagX, y: engine.coreMotionMagY, z: engine.coreMotionMagZ,
                     unit: "µT", decimals: 1)
            MetricRow(label: "|B|", value: Fmt.withUnit(engine.coreMotionMagMagnitudeUT, "µT", decimals: 1))
        } else {
            Text("CoreMotion 无数据")
                .font(DiagFont.body)
                .foregroundStyle(.secondary)
        }
        Divider()
        HStack(spacing: 4) {
            Text("内核 · sensor.mag.vec")
                .font(DiagFont.sectionTitle)
                .foregroundStyle(.secondary)
            SourceTag(.kernel)
            Spacer(minLength: 0)
        }
        if engine.kernelMagX != nil {
            axisRows(x: engine.kernelMagX, y: engine.kernelMagY, z: engine.kernelMagZ,
                     unit: "µT", decimals: 1)
            MetricRow(label: "|B|", value: Fmt.withUnit(engine.kernelMagMagnitudeUT, "µT", decimals: 1))
        } else {
            Text("内核无数据")
                .font(DiagFont.body)
                .foregroundStyle(.secondary)
        }
    }

    /// System-only: real CoreMotion callbacks only; kernel `sensor.mag.vec` is never borrowed.
    @ViewBuilder
    private var systemOnlyMagnetometerContent: some View {
        HStack(spacing: 6) {
            SourceTag(.system)
            StatusPill(engine.coreMotionMagStatusText,
                       color: engine.hasCoreMotionMagnetometer ? DiagColor.ok : .secondary)
            Spacer(minLength: 0)
        }
        if engine.hasCoreMotionMagnetometer {
            axisRows(x: engine.coreMotionMagX, y: engine.coreMotionMagY, z: engine.coreMotionMagZ,
                     unit: "µT", decimals: 1)
            MetricRow(label: "|B|", value: Fmt.withUnit(engine.coreMotionMagMagnitudeUT, "µT", decimals: 1))
            MetricRow(label: "来源", value: SensorSource.coreMotion.rawValue, color: DiagColor.ok)
        } else {
            Text("CoreMotion 无数据")
                .font(DiagFont.body)
                .foregroundStyle(.secondary)
            Text("仅系统模式：已禁用内核 sensor.mag.vec 兜底")
                .font(DiagFont.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var mockMagnetometerContent: some View {
        if engine.magX != nil || engine.magY != nil || engine.magZ != nil
            || engine.magnetometerSource != .none {
            axisRows(x: engine.magX, y: engine.magY, z: engine.magZ,
                     unit: "µT", decimals: 1)
            MetricRow(label: "|B|", value: Fmt.withUnit(engine.magMagnitudeUT, "µT", decimals: 1))
            MetricRow(label: "来源", value: engine.magnetometerSource.rawValue,
                      color: sourceColor(engine.magnetometerSource))
        } else {
            unavailableSensorText
        }
    }

    @ViewBuilder
    private func axisRows(x: Double?, y: Double?, z: Double?,
                          unit: String, decimals: Int) -> some View {
        MetricRow(label: "X", value: Fmt.withUnit(x, unit, decimals: decimals))
        MetricRow(label: "Y", value: Fmt.withUnit(y, unit, decimals: decimals))
        MetricRow(label: "Z", value: Fmt.withUnit(z, unit, decimals: decimals))
    }

    private var unavailableSensorText: some View {
        Text("不可用")
            .font(DiagFont.body)
            .foregroundStyle(.secondary)
    }

    /// Honest empty state: no CoreMotion callback has arrived, and nothing is borrowed to fill in.
    private var coreMotionNoDataText: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("CoreMotion 无数据")
                .font(DiagFont.body)
                .foregroundStyle(.secondary)
            Text(store.mode == .systemOnly
                 ? "仅系统模式：不启用内核 sensor.*.vec 兜底"
                 : "等待 CoreMotion 回调（本机无内置 IMU 时始终无数据）")
                .font(DiagFont.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Card badge follows the source of the data actually on screen, never the top-bar mode:
    /// CoreMotion / accelerometer are system, kernel fallback is kernel, simulation is mock,
    /// and no data gets no badge.
    private func badge(for source: SensorSource) -> DataSourceBadge? {
        switch source {
        case .coreMotion, .accelerometer: return .system
        case .kernel: return .kernel
        case .simulated: return .mock
        case .none: return nil
        }
    }

    // MARK: Attitude (roll / pitch / yaw)

    private var attitudeCard: some View {
        SectionCard("姿态", systemImage: "cube.transparent", badge: badge(for: engine.attitudeSource)) {
            HStack(spacing: 6) {
                if engine.attitudeSource != .none {
                    StatusPill("实时", color: sourceColor(engine.attitudeSource))
                }
                Spacer(minLength: 6)
                if engine.isSimulated {
                    StatusPill("模拟", color: .purple)
                } else if !engine.isCollecting {
                    StatusPill("已停止", color: .secondary)
                }
            }
            if store.mode != .mock {
                MetricRow(label: "deviceMotion",
                          value: engine.coreMotionDeviceMotionStatusText,
                          color: engine.hasCoreMotionDeviceMotion ? DiagColor.ok : .secondary)
            }
            MetricRow(label: "来源", value: engine.attitudeSource.rawValue,
                      color: sourceColor(engine.attitudeSource))
            if store.mode == .systemOnly {
                MetricRow(label: "兜底", value: "禁用（仅系统模式）")
            } else if store.mode == .dual {
                MetricRow(label: "兜底", value: engine.attitudeFallbackText)
            }
            if store.mode == .systemOnly, engine.attitudeSource == .none {
                Text("CoreMotion 无数据")
                    .font(DiagFont.body)
                    .foregroundStyle(.secondary)
            }
            MetricRow(label: "Roll", value: Fmt.withUnit(engine.rollDeg, "°", decimals: 1))
            MetricRow(label: "Pitch", value: Fmt.withUnit(engine.pitchDeg, "°", decimals: 1))
            MetricRow(label: "Yaw", value: Fmt.withUnit(engine.yawDeg, "°", decimals: 1))
            if engine.attitudeSource == .accelerometer || engine.attitudeSource == .kernel {
                Text("Roll / Pitch 由重力矢量解算；Yaw 仅 deviceMotion 提供")
                    .font(DiagFont.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: dagu-diagd kernel sensor nodes

    private struct KernelNode: Identifiable {
        let path: String
        let value: String
        let unit: String

        var id: String { path }

        var displayValue: String {
            unit.isEmpty ? value : "\(value) \(unit)"
        }
    }

    private var kernelNodes: [KernelNode] {
        let prefixes = ["sensor."]
        return store.snapshot.values.keys
            .filter { path in prefixes.contains { path.hasPrefix($0) } }
            .sorted()
            .map { path in
                KernelNode(path: path,
                           value: store.snapshot.raw(path) ?? "—",
                           unit: store.snapshot.units[path] ?? "")
            }
    }

    private var kernelNodeCardBadge: DataSourceBadge? {
        if store.mode == .mock { return .mock }
        if store.mode == .dual && store.connection == .online { return .kernel }
        return nil
    }

    private var kernelNodeCard: some View {
        SectionCard("内核节点", systemImage: "thermometer.medium", badge: kernelNodeCardBadge) {
            HStack(spacing: 6) {
                StatusPill(store.connection.title, color: store.connection.color)
                Text("\(kernelNodes.count) 项")
                    .font(DiagFont.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer(minLength: 0)
            }
            if kernelNodes.isEmpty {
                if store.mode == .systemOnly {
                    Text("仅系统模式未读内核节点")
                        .font(DiagFont.body)
                        .foregroundStyle(.secondary)
                    Text("切回「双轨」并连接 dagu-diagd 后可查看 sensor.* 节点")
                        .font(DiagFont.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("暂无节点")
                        .font(DiagFont.body)
                        .foregroundStyle(.secondary)
                    Text("请确认 dagu-diagd 在线；离线时可切换到「模拟」")
                        .font(DiagFont.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(kernelNodes) { node in
                            MetricRow(label: node.path, value: node.displayValue)
                        }
                    }
                }
                .frame(maxHeight: 190)
            }
        }
    }
}

// MARK: - Bubble level

/// Plain two-dimensional spirit level: a smaller bubble circle inside a circular dial.
/// Follows Apple `CMAttitude` axes: roll rotates around Y (right edge down -> +roll -> bubble
/// floats left) and pitch rotates around X (top edge up -> +pitch -> bubble floats up); both are
/// clamped to ±20° at the rim.
private struct LevelBubbleView: View {
    let rollDeg: Double?
    let pitchDeg: Double?
    let isSimulated: Bool
    var sourceText: String = ""

    private let fullScaleDegrees = 20.0

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { proxy in
                let side = min(proxy.size.width, proxy.size.height)
                let radius = max(50, side / 2 - 12)
                let hasValue = rollDeg != nil && pitchDeg != nil
                let roll = clamped(rollDeg ?? 0)
                let pitch = clamped(pitchDeg ?? 0)
                let offsetX = -roll / fullScaleDegrees * radius * 0.82
                let offsetY = -pitch / fullScaleDegrees * radius * 0.82
                let bubbleSize = max(22, radius * 0.24)

                ZStack {
                    Circle()
                        .fill(Color.primary.opacity(0.04))
                        .frame(width: radius * 2, height: radius * 2)
                    Circle()
                        .stroke(Color.primary.opacity(0.22), lineWidth: 2)
                        .frame(width: radius * 2, height: radius * 2)
                    Circle()
                        .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                        .frame(width: radius, height: radius)
                    Rectangle()
                        .fill(Color.primary.opacity(0.15))
                        .frame(width: radius * 2, height: 1)
                    Rectangle()
                        .fill(Color.primary.opacity(0.15))
                        .frame(width: 1, height: radius * 2)
                    Circle()
                        .fill(bubbleColor(hasValue: hasValue).opacity(hasValue ? 0.9 : 0.35))
                        .frame(width: bubbleSize, height: bubbleSize)
                        .overlay(Circle().stroke(Color.white.opacity(0.65), lineWidth: 1.5))
                        .offset(x: offsetX, y: offsetY)
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
            HStack(spacing: 6) {
                Text(footerText)
                    .font(DiagFont.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                Text(levelStateText)
                    .font(DiagFont.captionStrong)
                    .monospacedDigit()
                    .foregroundStyle(levelStateColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var footerText: String {
        if isSimulated { return "模拟 · ±20°" }
        return sourceText.isEmpty ? "±20°" : "\(sourceText) · ±20°"
    }

    private func clamped(_ value: Double) -> Double {
        max(-fullScaleDegrees, min(fullScaleDegrees, value))
    }

    private var tiltMagnitude: Double? {
        guard let roll = rollDeg, let pitch = pitchDeg else { return nil }
        return (roll * roll + pitch * pitch).squareRoot()
    }

    private func bubbleColor(hasValue: Bool) -> Color {
        guard hasValue, let tilt = tiltMagnitude else { return .secondary }
        if tilt <= 2 { return DiagColor.ok }
        if tilt <= 8 { return DiagColor.warn }
        return DiagColor.bad
    }

    private var levelStateText: String {
        guard let tilt = tiltMagnitude else { return "等待" }
        let rounded = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), tilt)
        if tilt <= 2 { return "水平 \(rounded)°" }
        if tilt <= 8 { return "轻微倾斜 \(rounded)°" }
        return "倾斜较大 \(rounded)°"
    }

    private var levelStateColor: Color {
        guard let tilt = tiltMagnitude else { return .secondary }
        if tilt <= 2 { return DiagColor.ok }
        if tilt <= 8 { return DiagColor.warn }
        return DiagColor.bad
    }
}
