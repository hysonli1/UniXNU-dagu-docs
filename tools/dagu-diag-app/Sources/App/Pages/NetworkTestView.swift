// DaguDiag v3 — Phase 2 network / Bluetooth page: NWPathMonitor status, POSIX interface
// enumeration, NWConnection TCP handshake latency probe and CoreBluetooth BLE scanning.

import SwiftUI
import Foundation

struct NetworkTestView: View {
    @StateObject private var engine = NetworkTestEngine()
    @State private var target = NetworkTestEngine.defaultTarget

    private struct Preset: Identifiable {
        let id: String
        let title: String
        let target: String
    }

    private static let presets: [Preset] = [
        Preset(id: "dagu", title: "dagu-diagd", target: "127.0.0.1:8766"),
        Preset(id: "ali", title: "阿里 DNS", target: "223.5.5.5:53"),
        Preset(id: "cloudflare", title: "Cloudflare", target: "1.1.1.1:53"),
    ]

    var body: some View {
        ScrollView {
            MasonryLayout(minColumnWidth: 330, spacing: 12) {
                pathCard
                interfaceCard
                tcpCard
                bluetoothCard
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { engine.start() }
        .onDisappear { engine.stopAll() }
    }

    // MARK: Network path

    private var pathColor: Color {
        switch engine.pathState {
        case .checking: return .secondary
        case .connected: return DiagColor.ok
        case .disconnected: return DiagColor.bad
        case .requiresConnection: return DiagColor.warn
        }
    }

    private var pathCard: some View {
        SectionCard("网络路径", systemImage: "network") {
            HStack(spacing: 8) {
                StatusPill(engine.pathState.title, color: pathColor)
                Spacer(minLength: 0)
            }
            MetricRow(label: "状态", value: engine.pathState.title, color: pathColor)
            MetricRow(label: "接口", value: engine.activeInterfaceText)
            MetricRow(label: "受限", value: boolText(engine.isConstrained),
                      color: engine.isConstrained ? DiagColor.warn : .primary)
            MetricRow(label: "昂贵", value: boolText(engine.isExpensive),
                      color: engine.isExpensive ? DiagColor.warn : .primary)
            MetricRow(label: "IPv4", value: boolText(engine.supportsIPv4),
                      color: engine.supportsIPv4 ? DiagColor.ok : .secondary)
            MetricRow(label: "IPv6", value: boolText(engine.supportsIPv6),
                      color: engine.supportsIPv6 ? DiagColor.ok : .secondary)
        }
    }

    private func boolText(_ value: Bool) -> String {
        value ? "是" : "否"
    }

    // MARK: Interfaces

    private var interfaceCard: some View {
        SectionCard("网卡与 IP", systemImage: "list.bullet.rectangle") {
            HStack(spacing: 8) {
                Text("UP \(engine.interfaces.count)")
                    .font(DiagFont.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                if let updated = engine.interfacesUpdatedAt {
                    Text(updated, style: .time)
                        .font(DiagFont.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer(minLength: 8)
                Button {
                    engine.refreshInterfaces()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .font(DiagFont.button)
            }
            if engine.interfaces.isEmpty {
                Text("无 UP 接口")
                    .font(DiagFont.body)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(engine.interfaces) { item in
                        interfaceRow(item)
                    }
                }
            }
        }
    }

    private func interfaceRow(_ item: NetworkInterfaceInfo) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text(item.name)
                    .font(DiagFont.monoStrong)
                StatusPill("UP", color: DiagColor.ok)
                Spacer(minLength: 4)
            }
            if item.ipv4.isEmpty && item.ipv6.isEmpty {
                Text("无 IP")
                    .font(DiagFont.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(item.ipv4, id: \.self) { address in
                addressLine(tag: "IPv4", address: address)
            }
            ForEach(item.ipv6, id: \.self) { address in
                addressLine(tag: "IPv6", address: address)
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func addressLine(tag: String, address: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(tag)
                .font(DiagFont.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 28, alignment: .leading)
            Text(address)
                .font(DiagFont.mono)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    // MARK: TCP probe

    private var tcpCard: some View {
        SectionCard("TCP 延迟", systemImage: "timer") {
            HStack(spacing: 8) {
                TextField("host:port", text: $target)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled(true)
                    .font(DiagFont.mono)
                    .padding(6)
                    .background(Color.primary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .onSubmit { runTCPTest() }
                Button {
                    runTCPTest()
                } label: {
                    Label(engine.isTestingTCP ? "测试中…" : "测试",
                          systemImage: "bolt.horizontal.circle")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .font(DiagFont.button)
                .disabled(engine.isTestingTCP || target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 6)],
                      alignment: .leading, spacing: 6) {
                ForEach(Self.presets) { preset in
                    Button(preset.title) {
                        target = preset.target
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(DiagFont.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let message = engine.tcpMessage {
                Text(message)
                    .font(DiagFont.caption)
                    .foregroundStyle(DiagColor.warn)
            }
            if let result = engine.currentTCPResult {
                currentTCPResultView(result)
            }
            tcpHistoryView
        }
    }

    private func runTCPTest() {
        engine.testTCP(hostPort: target)
    }

    private func resultPill(_ result: TCPProbeResult) -> some View {
        StatusPill(result.success ? "成功" : "失败",
                   color: result.success ? DiagColor.ok : DiagColor.bad)
    }

    private func currentTCPResultView(_ result: TCPProbeResult) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                resultPill(result)
                Text(result.target)
                    .font(DiagFont.mono)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Text(result.rttMs.map { Fmt.withUnit($0, "ms", decimals: 1) } ?? "—")
                    .font(DiagFont.metricValue)
                    .monospacedDigit()
                    .fixedSize(horizontal: true, vertical: false)
            }
            if let error = result.error {
                Text(error)
                    .font(DiagFont.caption)
                    .foregroundStyle(DiagColor.bad)
                    .lineLimit(2)
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var tcpHistoryView: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("历史")
                .font(DiagFont.captionStrong)
                .foregroundStyle(.secondary)
            if engine.tcpHistory.isEmpty {
                Text("暂无记录")
                    .font(DiagFont.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(engine.tcpHistory) { result in
                    HStack(spacing: 6) {
                        resultPill(result)
                        Text(result.target)
                            .font(DiagFont.mono)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Text(historyResultText(result))
                            .font(DiagFont.caption.monospacedDigit())
                            .foregroundStyle(result.success ? Color.primary : DiagColor.bad)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Text(result.timestamp, style: .time)
                            .font(DiagFont.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
        }
    }

    private func historyResultText(_ result: TCPProbeResult) -> String {
        if result.success {
            return result.rttMs.map { Fmt.withUnit($0, "ms", decimals: 1) } ?? "成功"
        }
        return "失败"
    }

    // MARK: Bluetooth

    private var bluetoothColor: Color {
        switch engine.bluetoothStatus {
        case .poweredOn: return DiagColor.ok
        case .poweredOff: return DiagColor.bad
        case .unauthorized, .unsupported: return DiagColor.warn
        case .resetting, .unknown: return .secondary
        }
    }

    private var bluetoothCard: some View {
        SectionCard("蓝牙扫描",
                    systemImage: "antenna.radiowaves.left.and.right") {
            HStack(spacing: 8) {
                StatusPill(engine.bluetoothStatus.title, color: bluetoothColor)
                Spacer(minLength: 8)
                Button(engine.isScanning ? "停止扫描" : "开始扫描") {
                    if engine.isScanning {
                        engine.stopScan()
                    } else {
                        engine.startScan()
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .font(DiagFont.button)
                .tint(engine.isScanning ? .red : .accentColor)
                .disabled(!engine.isScanning && engine.bluetoothStatus != .poweredOn)
            }
            if let message = engine.bleMessage {
                Text(message)
                    .font(DiagFont.caption)
                    .foregroundStyle(DiagColor.warn)
            }
            if engine.isScanning {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.small)
                    Text("扫描中 · \(engine.bleDevices.count) 个")
                        .font(DiagFont.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            } else {
                Text(engine.bleDevices.isEmpty
                     ? "点击开始扫描"
                     : "\(engine.bleDevices.count) 个外设")
                    .font(DiagFont.caption)
                    .foregroundStyle(.secondary)
            }
            if !engine.bleDevices.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(engine.bleDevices) { device in
                        bleDeviceRow(device)
                    }
                }
            }
        }
    }

    private func bleDeviceRow(_ device: BLEDeviceInfo) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(device.displayName)
                    .font(DiagFont.bodyMedium)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text("UUID \(device.uuidPrefix)")
                    .font(DiagFont.mono)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(device.rssi.map { "\($0) dBm" } ?? "—")
                .font(DiagFont.monoMedium.monospacedDigit())
                .foregroundStyle(rssiColor(device.rssi))
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func rssiColor(_ rssi: Int?) -> Color {
        guard let rssi else { return .secondary }
        if rssi >= -60 { return DiagColor.ok }
        if rssi >= -80 { return DiagColor.warn }
        return DiagColor.bad
    }
}
