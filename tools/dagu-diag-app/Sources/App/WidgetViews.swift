// DaguDiag — SwiftUI renderers for the eight declarative widget types.
//
// One code path for macOS 14+ and iOS/iPadOS 17+.  Only system SwiftUI + Foundation are used;
// charts are hand-drawn with Canvas (no Swift Charts), and every platform-specific call is behind
// `#if os(iOS)` / `#if os(macOS)`.

import SwiftUI
import Combine
import Foundation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Shared look & helpers

enum DaguTheme {
    static let cardFill = Color.gray.opacity(0.12)
    static let cardStroke = Color.gray.opacity(0.18)
    static let panelFill = Color.gray.opacity(0.08)
    static let palette: [Color] = [
        Color(red: 0.30, green: 0.76, blue: 1.00),
        Color(red: 1.00, green: 0.71, blue: 0.33),
        Color(red: 0.49, green: 0.89, blue: 0.55),
        Color(red: 1.00, green: 0.42, blue: 0.51),
        Color(red: 0.70, green: 0.53, blue: 1.00),
        Color(red: 1.00, green: 0.88, blue: 0.40),
    ]
}

extension View {
    /// The rounded card surface shared by every widget.
    func daguCard() -> some View {
        self
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DaguTheme.cardFill))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(DaguTheme.cardStroke, lineWidth: 0.5))
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

extension Color {
    static func daguHex(_ hex: String?, fallback: Color) -> Color {
        guard let raw = hex?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return fallback }
        var text = raw
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6 || text.count == 8, let value = UInt64(text, radix: 16) else {
            return fallback
        }
        if text.count == 6 {
            return Color(.sRGB,
                         red: Double((value >> 16) & 0xFF) / 255.0,
                         green: Double((value >> 8) & 0xFF) / 255.0,
                         blue: Double(value & 0xFF) / 255.0,
                         opacity: 1.0)
        }
        return Color(.sRGB,
                     red: Double((value >> 24) & 0xFF) / 255.0,
                     green: Double((value >> 16) & 0xFF) / 255.0,
                     blue: Double((value >> 8) & 0xFF) / 255.0,
                     opacity: Double(value & 0xFF) / 255.0)
    }
}

/// Short display label: last two dot-components of a node path.
func daguShortLabel(_ path: String) -> String {
    let parts = path.split(separator: ".").map(String.init)
    guard parts.count > 2 else { return path }
    return parts.suffix(2).joined(separator: ".")
}

struct IndexedWidget: Identifiable {
    let index: Int
    let config: WidgetConfig
    var id: Int { index }
}

enum WidgetGroup: Identifiable {
    case cards([IndexedWidget])
    case single(IndexedWidget)

    var id: Int {
        switch self {
        case .cards(let items): return items.first?.index ?? -1
        case .single(let item): return item.index
        }
    }

    /// Consecutive cards share an adaptive grid; every other widget spans the full width.
    static func groups(for widgets: [WidgetConfig]) -> [WidgetGroup] {
        var result: [WidgetGroup] = []
        var pendingCards: [IndexedWidget] = []
        func flushCards() {
            if !pendingCards.isEmpty {
                result.append(.cards(pendingCards))
                pendingCards = []
            }
        }
        for (index, widget) in widgets.enumerated() {
            let item = IndexedWidget(index: index, config: widget)
            if widget.type == .card || widget.type == .sparkCard {
                pendingCards.append(item)
            } else {
                flushCards()
                result.append(.single(item))
            }
        }
        flushCards()
        return result
    }
}

struct WidgetView: View {
    let widget: WidgetConfig

    var body: some View {
        switch widget.type {
        case .card: CardWidgetView(config: widget)
        case .chart: ChartWidgetView(config: widget)
        case .segmented: SegmentedWidgetView(config: widget)
        case .slider: SliderWidgetView(config: widget)
        case .toggle: ToggleWidgetView(config: widget)
        case .action: ActionWidgetView(config: widget)
        case .log: LogWidgetView(config: widget)
        case .grid: GridWidgetView(config: widget)
        case .cpuCores: CpuCoresWidgetView(config: widget)
        case .sparkCard: SparkCardWidgetView(config: widget)
        case .powerBrief: PowerBriefWidgetView(config: widget)
        case .autoGroup: AutoGroupWidgetView(config: widget)
        case .unknown(let raw): UnknownWidgetView(config: widget, rawType: raw)
        }
    }
}

// MARK: - 1. card

struct CardWidgetView: View {
    let config: WidgetConfig
    @EnvironmentObject private var store: HwStore

    var body: some View {
        let mainPath = config.path ?? ""
        let mainText = store.formattedValue(mainPath, scale: config.scale, unit: config.unit)
        let numeric = store.scaledNumber(mainPath, scale: config.scale)
        let specs = config.resolvedCardMetrics
        VStack(alignment: .leading, spacing: 8) {
            Text(config.title ?? mainPath)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.secondary)
                .lineLimit(1)
            Text(mainText)
                .font(.system(size: 30, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(thresholdColor(numeric))
                .lineLimit(1)
                .minimumScaleFactor(0.55)
            if !specs.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(metricRows(specs).indices), id: \.self) { rowIndex in
                        let row = metricRows(specs)[rowIndex]
                        HStack(alignment: .top, spacing: 12) {
                            ForEach(row.indices, id: \.self) { cellIndex in
                                MetricCellView(spec: row[cellIndex])
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            if row.count == 1 {
                                Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                            }
                        }
                    }
                }
            }
        }
        .daguCard()
    }

    private func metricRows(_ specs: [MetricSpec]) -> [[MetricSpec]] {
        stride(from: 0, to: specs.count, by: 2).map { start in
            Array(specs[start..<min(start + 2, specs.count)])
        }
    }

    private func thresholdColor(_ value: Double?) -> Color {
        guard let value = value else { return Color.secondary }
        if let crit = config.critAbove, value >= crit { return Color.red }
        if let warn = config.warnAbove, value >= warn { return Color.orange }
        return Color.primary
    }
}

struct MetricCellView: View {
    let spec: MetricSpec
    @EnvironmentObject private var store: HwStore

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(daguShortLabel(spec.path))
                .font(.caption2)
                .foregroundStyle(Color.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(store.formattedValue(spec.path, scale: spec.scale, unit: spec.unit))
                .font(.callout.weight(.medium))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.65)
        }
    }
}

// MARK: - 2. chart (pure Canvas, no Swift Charts)

struct ChartWidgetView: View {
    let config: WidgetConfig
    @EnvironmentObject private var store: HwStore

    private var seriesList: [SeriesSpec] { config.series ?? [] }
    private var plotWindow: Int { config.resolvedChartWindow }
    private var factor: Double { config.scale ?? 1 }

    var body: some View {
        let seriesValues: [[Double]] = seriesList.map { spec in
            store.history(for: spec.path, window: plotWindow).map { $0 * factor }
        }
        let flattened = seriesValues.flatMap { $0 }
        let bounds = axisBounds(flattened)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(config.title ?? "折线图")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if let unit = config.unit, !unit.isEmpty {
                    Text(unit)
                        .font(.caption.monospaced())
                        .foregroundStyle(Color.secondary)
                }
            }
            ZStack(alignment: .topLeading) {
                Canvas { context, size in
                    drawChart(context: context, size: size, seriesValues: seriesValues, bounds: bounds)
                }
                if flattened.isEmpty {
                    Text("—")
                        .font(.title2)
                        .foregroundStyle(Color.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(alignment: .leading) {
                        Text(HwStore.formatNumber(bounds.high))
                        Spacer()
                        Text(HwStore.formatNumber(bounds.low))
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Color.secondary)
                    .padding(.vertical, 4)
                }
            }
            .frame(height: CGFloat(max(80, config.height ?? 160)))
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DaguTheme.panelFill))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            legend
        }
        .daguCard()
    }

    private var legend: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8, alignment: .leading)],
                  alignment: .leading,
                  spacing: 4) {
            ForEach(seriesList.indices, id: \.self) { index in
                let spec = seriesList[index]
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color.daguHex(spec.color,
                                            fallback: DaguTheme.palette[index % DaguTheme.palette.count]))
                        .frame(width: 8, height: 8)
                    Text(spec.label ?? daguShortLabel(spec.path))
                        .font(.caption)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(store.formattedValue(spec.path, scale: config.scale, unit: config.unit))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private func axisBounds(_ values: [Double]) -> (low: Double, high: Double) {
        guard let low = values.min(), let high = values.max() else { return (0, 1) }
        if high == low {
            let pad = Swift.max(abs(high) * 0.1, 1)
            return (low - pad, high + pad)
        }
        let pad = (high - low) * 0.08
        return (low - pad, high + pad)
    }

    private func drawChart(context: GraphicsContext,
                           size: CGSize,
                           seriesValues: [[Double]],
                           bounds: (low: Double, high: Double)) {
        let plot = CGRect(x: 38,
                          y: 8,
                          width: Swift.max(size.width - 46, 1),
                          height: Swift.max(size.height - 16, 1))
        for step in 0...3 {
            let y = plot.minY + plot.height * CGFloat(step) / 3
            var line = Path()
            line.move(to: CGPoint(x: plot.minX, y: y))
            line.addLine(to: CGPoint(x: plot.maxX, y: y))
            context.stroke(line, with: .color(Color.gray.opacity(0.2)), lineWidth: 0.5)
        }
        let span = bounds.high - bounds.low
        guard span > 0 else { return }
        let slots = Swift.max(plotWindow, 2)
        for (index, values) in seriesValues.enumerated() where !values.isEmpty {
            let color = Color.daguHex(seriesList[safe: index]?.color,
                                      fallback: DaguTheme.palette[index % DaguTheme.palette.count])
            let offset = slots - values.count
            var path = Path()
            var lastPoint: CGPoint?
            for (i, value) in values.enumerated() {
                let x = plot.minX + plot.width * CGFloat(offset + i) / CGFloat(slots - 1)
                let normalized = (value - bounds.low) / span
                let y = plot.maxY - plot.height * CGFloat(normalized)
                let point = CGPoint(x: x, y: y)
                if i == 0 {
                    path.move(to: point)
                } else {
                    path.addLine(to: point)
                }
                lastPoint = point
            }
            context.stroke(path,
                           with: .color(color),
                           style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            if let lastPoint = lastPoint {
                let dot = Path(ellipseIn: CGRect(x: lastPoint.x - 2.2,
                                                 y: lastPoint.y - 2.2,
                                                 width: 4.4,
                                                 height: 4.4))
                context.fill(dot, with: .color(color))
            }
        }
    }
}

// MARK: - 3. segmented (mask bits or node presets)

struct SegmentedWidgetView: View {
    let config: WidgetConfig
    @EnvironmentObject private var store: HwStore
    @State private var pending = false
    @State private var errorText: String?

    private var options: [SegmentOption] { config.options ?? [] }
    private var target: String { config.resolvedTarget }
    private var group: String { config.group ?? "" }
    private var nodePath: String { config.path ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(config.title ?? "选项")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Text(statusText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                if pending { ProgressView().controlSize(.small) }
            }
            HStack(spacing: 0) {
                ForEach(options.indices, id: \.self) { index in
                    let option = options[index]
                    let selected = isSelected(option)
                    Button {
                        tap(option)
                    } label: {
                        Text(option.label)
                            .font(.callout.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Color.white : Color.primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(selected ? Color.accentColor : Color.clear)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(pending || !available)
                    if index != options.count - 1 {
                        Rectangle()
                            .fill(Color.gray.opacity(0.25))
                            .frame(width: 0.5)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.gray.opacity(0.3), lineWidth: 0.5))
            .opacity(available ? 1 : 0.45)
            if !available {
                Text(availableHint).font(.caption).foregroundStyle(Color.secondary)
            }
            if let errorText = errorText {
                Text(errorText).font(.caption).foregroundStyle(Color.red).lineLimit(2)
            }
        }
        .daguCard()
    }

    private var available: Bool {
        if target == "mask" { return store.masks[group] != nil }
        return store.rawValue(nodePath) != nil
    }

    private var availableHint: String {
        if target == "mask" {
            return "尚未拿到 group \(group) 的掩码（等待 /api/mask）"
        }
        return "节点 \(nodePath) 不可用或缺失"
    }

    private var statusText: String {
        if target == "mask" {
            if let mask = store.masks[group] {
                return "\(group) mask=0x\(String(mask, radix: 16).uppercased())"
            }
            return "\(group) mask=—"
        }
        return store.formattedValue(nodePath)
    }

    private func isSelected(_ option: SegmentOption) -> Bool {
        if target == "mask" {
            let mask = store.masks[group] ?? 0
            let bit = option.maskBit ?? 0
            return bit != 0 && (mask & bit) == bit
        }
        guard let expected = option.nodeValue, let current = store.rawValue(nodePath) else {
            return false
        }
        return current == expected
    }

    private func tap(_ option: SegmentOption) {
        guard !pending, available else { return }
        errorText = nil
        if target == "mask" {
            guard let group = config.group, let bit = option.maskBit else { return }
            let current = store.masks[group] ?? 0
            let next = HwStore.toggledMask(current: current, bit: bit)
            pending = true
            Task { @MainActor in
                let result = await store.postMask(group: group, mask: next)
                pending = false
                if case .failure(let error) = result {
                    errorText = error.localizedDescription
                }
            }
        } else {
            guard let path = config.path, let value = option.nodeValue else { return }
            pending = true
            Task { @MainActor in
                let result = await store.postNode(path: path, value: value)
                pending = false
                if case .failure(let error) = result {
                    errorText = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - 4. slider (debounced POST /api/node)

struct SliderWidgetView: View {
    let config: WidgetConfig
    @EnvironmentObject private var store: HwStore
    @State private var localValue: Double = 0
    @State private var editing = false
    @State private var pending = false
    @State private var errorText: String?
    @State private var writeTask: Task<Void, Never>?

    private var nodePath: String { config.path ?? "" }
    private var lower: Double { config.min ?? 0 }
    private var step: Double { Swift.max(config.step ?? 1, 0.0001) }
    private var upper: Double {
        if let maxPath = config.maxPath, let value = store.doubleValue(maxPath), value > lower {
            return value
        }
        if let configured = config.max, configured > lower { return configured }
        return Swift.max(lower + 1, 2047)
    }

    var body: some View {
        let maxValue = upper
        let raw = store.rawValue(nodePath)
        let enabled = raw != nil
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(config.title ?? nodePath)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Text(valueLabel(raw: raw, maxValue: maxValue))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                if pending { ProgressView().controlSize(.small) }
            }
            Slider(value: Binding(get: {
                min(max(localValue, lower), maxValue)
            }, set: { newValue in
                localValue = newValue
                startWrite(value: newValue, delayMs: config.debounceMs ?? 180)
            }), in: lower...maxValue, step: step, onEditingChanged: { isEditing in
                editing = isEditing
                if !isEditing {
                    startWrite(value: localValue, delayMs: 0)
                }
            })
            .disabled(!enabled)
            HStack(spacing: 8) {
                Text(HwStore.formatNumber(lower))
                Spacer()
                Text(maxHint(maxValue: maxValue))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(Color.secondary)
            if let errorText = errorText {
                Text(errorText).font(.caption).foregroundStyle(Color.red).lineLimit(2)
            }
        }
        .daguCard()
        .onAppear { syncFromStore() }
        .onChange(of: store.rawValue(nodePath)) { _, _ in syncFromStore() }
        .onChange(of: upper) { _, newValue in
            if localValue > newValue { localValue = newValue }
        }
        .onDisappear { writeTask?.cancel() }
    }

    private func valueLabel(raw: String?, maxValue: Double) -> String {
        guard let raw = raw, let current = Double(raw) else { return "—" }
        return "\(HwStore.formatNumber(current)) / \(HwStore.formatNumber(maxValue))"
    }

    private func maxHint(maxValue: Double) -> String {
        if let maxPath = config.maxPath, let value = store.doubleValue(maxPath), value > 0 {
            return "上限 \(maxPath) = \(HwStore.formatNumber(value))"
        }
        if config.max != nil {
            return "上限 \(HwStore.formatNumber(maxValue))（默认）"
        }
        return "上限 \(HwStore.formatNumber(maxValue))"
    }

    private func syncFromStore() {
        guard let raw = store.rawValue(nodePath), let value = Double(raw) else { return }
        if !editing && !pending {
            localValue = min(max(value, lower), upper)
        }
    }

    private func startWrite(value: Double, delayMs: Int) {
        guard store.rawValue(nodePath) != nil else { return }
        writeTask?.cancel()
        let clamped = min(max(value, lower), upper)
        localValue = clamped
        let text = HwStore.formatNumber(clamped)
        let path = nodePath
        let delay = Swift.max(0, delayMs)
        pending = true
        errorText = nil
        writeTask = Task { @MainActor in
            if delay > 0 {
                do {
                    try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
                } catch {
                    return
                }
            }
            if Task.isCancelled { return }
            let result = await store.postNode(path: path, value: text)
            if Task.isCancelled { return }
            pending = false
            switch result {
            case .success:
                errorText = nil
            case .failure(let error):
                errorText = error.localizedDescription
            }
        }
    }
}

// MARK: - 5. toggle (read/write a 0/1 node)

struct ToggleWidgetView: View {
    let config: WidgetConfig
    @EnvironmentObject private var store: HwStore
    @State private var pending = false
    @State private var optimistic: Bool?
    @State private var errorText: String?

    private var nodePath: String { config.path ?? "" }
    private var available: Bool { store.rawValue(nodePath) != nil }
    private var shownOn: Bool { optimistic ?? store.isOn(nodePath) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(config.title ?? nodePath)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(available ? "POST /api/node · \(nodePath)" : "节点不可用 · \(nodePath)")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                if pending { ProgressView().controlSize(.small) }
                Toggle("", isOn: Binding(get: { shownOn }, set: { request($0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(!available || pending)
            }
            if let errorText = errorText {
                Text(errorText).font(.caption).foregroundStyle(Color.red).lineLimit(2)
            }
        }
        .daguCard()
        .onChange(of: store.rawValue(nodePath)) { _, _ in
            if !pending { optimistic = nil }
        }
    }

    private func request(_ on: Bool) {
        guard available, !pending else { return }
        let path = nodePath
        let value = on ? "1" : "0"
        optimistic = on
        pending = true
        errorText = nil
        Task { @MainActor in
            let result = await store.postNode(path: path, value: value)
            pending = false
            switch result {
            case .success:
                optimistic = nil
            case .failure(let error):
                optimistic = nil
                errorText = error.localizedDescription
            }
        }
    }
}

// MARK: - 6. action (whitelisted POST + optional confirm)

struct ActionWidgetView: View {
    let config: WidgetConfig
    @EnvironmentObject private var store: HwStore
    @State private var showConfirm = false
    @State private var pending = false
    @State private var resultText: String?
    @State private var resultIsError = false

    private var actionPath: String { config.path ?? "" }
    private var allowed: Bool { DaguPostPolicy.isAllowed(actionPath) }
    private var isDestructive: Bool { actionPath == "/api/stop" }

    var body: some View {
        let role: ButtonRole? = isDestructive ? .destructive : nil
        VStack(alignment: .leading, spacing: 8) {
            if let title = config.title, !title.isEmpty {
                Text(title).font(.subheadline.weight(.semibold))
            }
            HStack(spacing: 10) {
                Button(role: role) {
                    if config.confirm == true {
                        showConfirm = true
                    } else {
                        perform()
                    }
                } label: {
                    Label(config.label ?? config.title ?? "执行",
                          systemImage: isDestructive ? "stop.circle" : "bolt")
                }
                .disabled(pending || !allowed)
                if pending { ProgressView().controlSize(.small) }
                if !allowed {
                    Text("路径不在 POST 白名单").font(.caption).foregroundStyle(Color.red)
                }
                Spacer(minLength: 0)
            }
            if let resultText = resultText {
                Text(resultText)
                    .font(.caption)
                    .foregroundStyle(resultIsError ? Color.red : Color.secondary)
                    .lineLimit(3)
            }
        }
        .daguCard()
        .confirmationDialog(config.confirmTitle ?? "确认操作",
                            isPresented: $showConfirm,
                            titleVisibility: .visible) {
            Button("确认", role: isDestructive ? ButtonRole.destructive : nil) { perform() }
            Button("取消", role: .cancel) {}
        } message: {
            Text(config.confirmText ?? "将向 \(actionPath) 发送 POST 请求")
        }
    }

    private func perform() {
        guard allowed else {
            resultIsError = true
            resultText = "POST 路径不在白名单: \(actionPath)"
            return
        }
        guard !pending else { return }
        pending = true
        resultText = nil
        let path = actionPath
        let body = config.body
        Task { @MainActor in
            let result = await store.performAction(path: path, body: body)
            pending = false
            switch result {
            case .success(let data):
                resultIsError = false
                if path == "/api/stop" {
                    resultText = "已发送停止请求"
                } else if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    if let ok = object["ok"] as? Bool, ok == false {
                        resultIsError = true
                        resultText = object["error"] as? String ?? "失败"
                    } else {
                        resultText = "成功"
                    }
                } else {
                    resultText = "成功"
                }
            case .failure(let error):
                resultIsError = true
                resultText = error.localizedDescription
            }
        }
    }
}

// MARK: - 7. log (incremental cursor polling)

@MainActor
final class LogFeedModel: ObservableObject {
    @Published var state: KernelLogState
    @Published var paused = false
    @Published var fetching = false
    let source: String
    let maxBytes: Int
    let pollMs: Int

    init(source: String, maxBytes: Int, pollMs: Int, maxLines: Int) {
        self.source = source
        self.maxBytes = maxBytes
        self.pollMs = pollMs
        self.state = KernelLogState(maxLines: maxLines)
    }

    func clear() {
        var next = state
        next.clear()
        state = next
    }

    /// One poll loop; runs until the SwiftUI `.task` is cancelled or the user pauses.
    func poll(store: HwStore) async {
        while !Task.isCancelled {
            if paused { return }
            fetching = true
            let cursor = state.cursor
            let result = await store.fetchLog(source: source, cursor: cursor, maxBytes: maxBytes)
            fetching = false
            if Task.isCancelled { return }
            var next = state
            switch result {
            case .success(let chunk):
                next.consume(chunk)
            case .failure(let error):
                next.fail(error.localizedDescription)
            }
            state = next
            do {
                try await Task.sleep(nanoseconds: UInt64(Swift.max(50, pollMs)) * 1_000_000)
            } catch {
                return
            }
        }
    }
}

struct LogWidgetView: View {
    let config: WidgetConfig
    @EnvironmentObject private var store: HwStore
    @StateObject private var model: LogFeedModel
    @State private var filter = ""
    @State private var copied = false
    private let height: CGFloat

    init(config: WidgetConfig) {
        self.config = config
        let source = config.resolvedLogSource
        let maxBytes = min(max(Int(config.max ?? 16384), 1), 65536)
        let pollMs = max(100, config.pollMs ?? 1000)
        let maxLines = max(1, config.maxLines ?? 2000)
        self.height = CGFloat(max(160, config.height ?? 280))
        _model = StateObject(wrappedValue: LogFeedModel(source: source,
                                                        maxBytes: maxBytes,
                                                        pollMs: pollMs,
                                                        maxLines: maxLines))
    }

    var body: some View {
        let displayText = model.state.text(filter: filter)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(config.title ?? "内核日志")
                    .font(.subheadline.weight(.semibold))
                Text("source=\(model.source)")
                    .font(.caption.monospaced())
                    .foregroundStyle(Color.secondary)
                Spacer()
                if model.fetching { ProgressView().controlSize(.small) }
            }
            HStack(spacing: 8) {
                TextField("过滤关键字", text: $filter)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .autocorrectionDisabled(true)
                Button(model.paused ? "继续" : "暂停") { model.paused.toggle() }
                    .font(.caption)
                Button("清空") {
                    model.clear()
                    copied = false
                }
                .font(.caption)
                Button(copied ? "已复制" : "复制") {
                    copyToPasteboard(displayText)
                    copied = true
                }
                .font(.caption)
                .disabled(displayText.isEmpty)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(displayText.isEmpty ? "—" : displayText)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(height: 1).id("logBottom")
                    }
                    .padding(8)
                }
                .frame(height: height)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black.opacity(0.18)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.gray.opacity(0.2), lineWidth: 0.5))
                .onChange(of: model.state.revision) { _, _ in
                    if !model.paused {
                        proxy.scrollTo("logBottom", anchor: .bottom)
                    }
                }
            }
            HStack(spacing: 10) {
                Text("cursor \(model.state.cursor)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(Color.secondary)
                if model.state.lost > 0 {
                    Text("丢失 \(model.state.lost) B")
                        .font(.caption2)
                        .foregroundStyle(Color.orange)
                }
                Spacer()
                if let error = model.state.lastError {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(Color.red)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .daguCard()
        .task(id: model.paused) {
            if model.paused { return }
            await model.poll(store: store)
        }
        .onChange(of: filter) { _, _ in copied = false }
    }

    private func copyToPasteboard(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

// MARK: - 8. grid (all-nodes browser with search + group/perms filter)

struct GridWidgetView: View {
    let config: WidgetConfig
    @EnvironmentObject private var store: HwStore
    @State private var search = ""
    @State private var groupFilter = ""
    @State private var permFilter = ""
    @State private var refreshing = false

    var body: some View {
        let entries = filteredEntries
        let groups = Array(Set(store.catalog.values.map { $0.group }.filter { !$0.isEmpty })).sorted()
        let perms = Array(Set(store.catalog.values.map { $0.perms }.filter { !$0.isEmpty })).sorted()
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(config.resolvedGridTitle)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(entries.count) / \(store.catalog.count) 节点")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.secondary)
                if refreshing { ProgressView().controlSize(.small) }
                Button {
                    refreshing = true
                    Task { @MainActor in
                        _ = await store.refreshOnce()
                        refreshing = false
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("刷新节点")
            }
            HStack(spacing: 8) {
                TextField("搜索 path / group / unit", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .autocorrectionDisabled(true)
                Menu {
                    Button("全部 group") { groupFilter = "" }
                    ForEach(groups, id: \.self) { group in
                        Button(group) { groupFilter = group }
                    }
                } label: {
                    filterLabel("group: \(groupFilter.isEmpty ? "全部" : groupFilter)")
                }
                Menu {
                    Button("全部 perms") { permFilter = "" }
                    ForEach(perms, id: \.self) { perm in
                        Button(perm) { permFilter = perm }
                    }
                } label: {
                    filterLabel("perms: \(permFilter.isEmpty ? "全部" : permFilter)")
                }
            }
            if store.catalog.isEmpty {
                Text(store.connected ? "节点目录为空（/api/list 无数据）" : "离线：无法读取节点目录")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .padding(.vertical, 8)
            } else if entries.isEmpty {
                Text("没有匹配的节点")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .padding(.vertical, 8)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(entries) { entry in
                        NodeRow(entry: entry)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(DaguTheme.panelFill))
            }
        }
        .daguCard()
    }

    private var filteredEntries: [NodeCatalogEntry] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.catalog.values
            .filter { entry in
                if !groupFilter.isEmpty && entry.group != groupFilter { return false }
                if !permFilter.isEmpty && entry.perms != permFilter { return false }
                if query.isEmpty { return true }
                return entry.path.lowercased().contains(query)
                    || entry.group.lowercased().contains(query)
                    || entry.unit.lowercased().contains(query)
            }
            .sorted { $0.path < $1.path }
    }

    private func filterLabel(_ text: String) -> some View {
        HStack(spacing: 3) {
            Text(text).font(.caption)
            Image(systemName: "chevron.down").font(.caption2)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.gray.opacity(0.15)))
    }
}

struct NodeRow: View {
    let entry: NodeCatalogEntry
    @EnvironmentObject private var store: HwStore

    var body: some View {
        let value = store.formattedValue(entry.path)
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(entry.path)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text(value)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(value == "—" ? Color.secondary : Color.primary)
                    .lineLimit(1)
            }
            HStack(spacing: 5) {
                chip(entry.group)
                if !entry.unit.isEmpty { chip(entry.unit) }
                chip("perms=\(entry.perms.isEmpty ? "-" : entry.perms)")
                chip(levelName(entry.level))
                if !entry.enabled {
                    chip("disabled").foregroundStyle(Color.orange)
                }
                Spacer(minLength: 0)
                if !entry.kind.isEmpty {
                    Text(entry.kind).font(.caption2).foregroundStyle(Color.secondary)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.gray.opacity(0.15)).frame(height: 0.5)
        }
    }

    private func chip(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(Color.secondary)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(Color.gray.opacity(0.15)))
    }

    private func levelName(_ level: Int) -> String {
        switch level {
        case 0: return "lv0"
        case 1: return "BASIC"
        case 2: return "DETAIL"
        case 3: return "BASIC+DETAIL"
        case 4: return "DEBUG"
        case 5: return "BASIC+DEBUG"
        case 6: return "DETAIL+DEBUG"
        case 7: return "ALL"
        default: return "lvl \(level)"
        }
    }
}

// MARK: - 9. dagu.app/2 overview widgets (cpu_cores / spark_card / power_brief / unknown)

/// 4×2 grid of CPU 0..7 with cluster tag, frequency, busy percent and mC temperature.
struct CpuCoresWidgetView: View {
    let config: WidgetConfig
    @EnvironmentObject private var store: HwStore

    var body: some View {
        let count = config.resolvedCoreCount
        let busies: [Double] = (0..<count).compactMap { store.doubleValue("cpu.\($0).busy_pct") }
        let average = busies.isEmpty ? nil : busies.reduce(0, +) / Double(busies.count)
        let shell = store.doubleValue(config.resolvedShellTempPath,
                                      scale: config.resolvedShellTempScale)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(config.title ?? "CPU 0..\(count - 1)")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("平均 \(CpuCoreInfo.percentText(average))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                Text("壳温 \(CpuCoreInfo.degreesText(shell))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(shellColor(shell))
                    .lineLimit(1)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 8), count: 4),
                      alignment: .leading,
                      spacing: 8) {
                ForEach(0..<count, id: \.self) { index in
                    CpuCoreCellView(index: index,
                                    frequency: store.doubleValue("cpu.\(index).freq_mhz"),
                                    busy: store.doubleValue("cpu.\(index).busy_pct"),
                                    temperature: store.doubleValue("sensor.tsens.cpu\(index)"))
                }
            }
        }
        .daguCard()
    }

    private func shellColor(_ value: Double?) -> Color {
        guard let value = value else { return Color.secondary }
        if let crit = config.critAbove, value >= crit { return Color.red }
        if let warn = config.warnAbove, value >= warn { return Color.orange }
        return Color.secondary
    }
}

struct CpuCoreCellView: View {
    let index: Int
    let frequency: Double?
    let busy: Double?
    let temperature: Double?

    var body: some View {
        let cluster = CpuCoreInfo.clusterLabel(for: index)
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(CpuCoreInfo.name(for: index))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text(cluster)
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .foregroundStyle(clusterColor(cluster))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(clusterColor(cluster).opacity(0.16)))
                    .accessibilityLabel(CpuCoreInfo.clusterName(for: index))
                Spacer(minLength: 0)
            }
            Text(CpuCoreInfo.frequencyText(mhz: frequency))
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.55)
            HStack(spacing: 4) {
                Text(CpuCoreInfo.percentText(busy))
                    .font(.caption.monospacedDigit())
                    .lineLimit(1)
                Text(CpuCoreInfo.temperatureText(millidegrees: temperature))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DaguTheme.panelFill))
    }

    private func clusterColor(_ cluster: String) -> Color {
        switch cluster {
        case "S": return Color(red: 0.30, green: 0.76, blue: 1.00)
        case "G": return Color(red: 1.00, green: 0.71, blue: 0.33)
        default: return Color(red: 0.49, green: 0.89, blue: 0.55)
        }
    }
}

/// GPU / Video card: big value + secondary metric + mini sparkline (+ optional on/off badge).
struct SparkCardWidgetView: View {
    let config: WidgetConfig
    @EnvironmentObject private var store: HwStore

    private var metrics: [MetricSpec] { config.resolvedCardMetrics }

    private var mainValue: String {
        store.formattedValue(config.path ?? "", scale: config.scale, unit: config.unit)
    }

    private var hasMainValue: Bool {
        guard let path = config.path else { return false }
        return store.rawValue(path) != nil
    }

    private var sparkValues: [Double] {
        let path = config.resolvedSparkChartPath
        guard !path.isEmpty else { return [] }
        let factor = config.scale ?? 1
        return store.history(for: path, window: config.resolvedSparkWindow).map { $0 * factor }
    }

    private var badge: (text: String, active: Bool)? {
        guard let path = config.statusPath else { return nil }
        guard let raw = store.rawValue(path)?.lowercased() else { return ("—", false) }
        let active = raw == "1" || raw == "true"
        return (active ? "活跃" : "空闲", active)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(config.title ?? (config.path ?? "—"))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let badge = badge {
                    StatusBadgeView(text: badge.text, active: badge.active)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(mainValue)
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(hasMainValue ? Color.primary : Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.55)
                ForEach(Array(metrics.indices), id: \.self) { index in
                    MetricCellView(spec: metrics[index])
                }
                Spacer(minLength: 0)
            }
            MiniSparklineView(values: sparkValues,
                              color: Color.daguHex(config.color, fallback: DaguTheme.palette[0]))
                .frame(height: 46)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DaguTheme.panelFill))
        }
        .daguCard()
    }
}

struct StatusBadgeView: View {
    let text: String
    let active: Bool

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(active ? Color.green : Color.gray.opacity(0.6))
                .frame(width: 6, height: 6)
            Text(text)
                .font(.caption2.weight(.medium))
        }
        .foregroundStyle(active ? Color.green : Color.secondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill((active ? Color.green : Color.gray).opacity(0.12)))
    }
}

/// Minimal Canvas sparkline shared by the GPU/Video cards and Auto-Page gauges.
struct MiniSparklineView: View {
    let values: [Double]
    let color: Color

    var body: some View {
        ZStack {
            if values.isEmpty {
                Text("—")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Canvas { context, size in
                    guard let low = values.min(), let high = values.max() else { return }
                    let plot = CGRect(x: 2,
                                      y: 4,
                                      width: Swift.max(size.width - 4, 1),
                                      height: Swift.max(size.height - 8, 1))
                    let span = high - low
                    let count = values.count
                    var path = Path()
                    var lastPoint = CGPoint(x: plot.maxX, y: plot.midY)
                    for (index, value) in values.enumerated() {
                        let ratio: CGFloat = count <= 1 ? 1 : CGFloat(index) / CGFloat(count - 1)
                        let normalized: CGFloat = span > 0 ? CGFloat((value - low) / span) : 0.5
                        let x = plot.minX + plot.width * ratio
                        let y = plot.maxY - plot.height * normalized
                        let point = CGPoint(x: x, y: y)
                        if index == 0 {
                            path.move(to: point)
                        } else {
                            path.addLine(to: point)
                        }
                        lastPoint = point
                    }
                    if count > 1 {
                        context.stroke(path,
                                       with: .color(color),
                                       style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                    }
                    let dotRect = CGRect(x: lastPoint.x - 2, y: lastPoint.y - 2, width: 4, height: 4)
                    context.fill(Path(ellipseIn: dotRect), with: .color(color))
                }
            }
        }
    }
}

/// One-row power briefing: battery SOC, derived wattage (voltage × current) and battery temperature.
struct PowerBriefWidgetView: View {
    let config: WidgetConfig
    @EnvironmentObject private var store: HwStore

    private var socText: String {
        guard let value = store.doubleValue(config.resolvedSocPath) else { return "—" }
        return "\(HwStore.formatNumber(value))%"
    }

    private var powerText: String {
        if let path = config.resolvedPowerPath {
            return store.formattedValue(path)
        }
        let watts = PowerMath.watts(voltageMillivolts: store.doubleValue(config.resolvedVoltagePath),
                                    currentMilliamps: store.doubleValue(config.resolvedCurrentPath))
        guard let watts = watts else { return "—" }
        return HwStore.withUnit(HwStore.formatNumber(watts), "W")
    }

    private var temperatureText: String {
        store.formattedValue(config.resolvedTempPath, scale: config.resolvedTempScale, unit: "°C")
    }

    var body: some View {
        HStack(spacing: 12) {
            if let title = config.title, !title.isEmpty {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
            PowerBriefCellView(label: "电量", value: socText)
            Divider().frame(height: 28)
            PowerBriefCellView(label: "功率", value: powerText)
            Divider().frame(height: 28)
            PowerBriefCellView(label: "电池温度", value: temperatureText)
        }
        .daguCard()
    }
}

struct PowerBriefCellView: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(Color.secondary)
                .lineLimit(1)
            Text(value)
                .font(.callout.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Soft degradation card for a `widget.type` this build does not know (forward compatibility).
struct UnknownWidgetView: View {
    let config: WidgetConfig
    let rawType: String

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "questionmark.square.dashed")
                .font(.title2)
                .foregroundStyle(Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(config.title ?? "未知组件")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text("当前版本不支持组件类型「\(rawType)」，已降级为占位卡；其他组件不受影响。")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .daguCard()
    }
}

// MARK: - 10. Auto-Page (renders one /api/list group by metadata)

struct AutoGroupWidgetView: View {
    let config: WidgetConfig
    @EnvironmentObject private var store: HwStore

    private var group: String { config.group ?? "" }
    private var controls: [AutoControl] {
        AutoPageBuilder.controls(in: group, catalog: store.catalog)
    }
    private var readOnlyControls: [AutoControl] {
        controls.filter { $0.kind.isReadOnly }
    }
    private var writableControls: [AutoControl] {
        controls.filter { !$0.kind.isReadOnly }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(config.title ?? AutoPageBuilder.displayName(for: group))
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                Text("group=\(group)")
                    .font(.caption.monospaced())
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("\(controls.count) 节点")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.secondary)
            }
            if controls.isEmpty {
                Text(store.connected ? "该分组暂无节点" : "离线：暂无节点目录")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .padding(.vertical, 8)
            } else {
                if !readOnlyControls.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 10, alignment: .top)],
                              alignment: .leading,
                              spacing: 10) {
                        ForEach(readOnlyControls) { control in
                            switch control.kind {
                            case .counter:
                                AutoCounterView(control: control)
                            default:
                                AutoGaugeView(control: control)
                            }
                        }
                    }
                }
                ForEach(writableControls) { control in
                    autoEditor(for: control)
                }
            }
        }
    }

    @ViewBuilder
    private func autoEditor(for control: AutoControl) -> some View {
        switch control.kind {
        case .toggle:
            ToggleWidgetView(config: WidgetConfig(type: .toggle,
                                                  title: control.label,
                                                  path: control.path))
        case .slider(let lower, let upper, let step):
            SliderWidgetView(config: WidgetConfig(type: .slider,
                                                  title: control.label,
                                                  path: control.path,
                                                  min: lower,
                                                  max: upper,
                                                  step: step,
                                                  debounceMs: 180))
        case .segmented(let choices):
            SegmentedWidgetView(config: WidgetConfig(type: .segmented,
                                                     title: control.label,
                                                     path: control.path,
                                                     target: "node",
                                                     options: choices.map {
                                                         SegmentOption(label: $0.label, value: .string($0.value))
                                                     }))
        default:
            AutoValueEditorView(control: control)
        }
    }
}

/// Read-only gauge/value card; tap anywhere to expand the realtime mini sparkline.
struct AutoGaugeView: View {
    let control: AutoControl
    @EnvironmentObject private var store: HwStore
    @State private var expanded = false

    private var samples: [Double] { store.history(for: control.path, window: 60) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(control.label)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(store.formattedValue(control.path))
                        .font(.title3.weight(.semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
                Spacer(minLength: 4)
                Image(systemName: expanded ? "chevron.up" : "chart.line.uptrend.xyaxis")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
            if expanded {
                if samples.isEmpty {
                    Text("暂无历史采样")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                } else {
                    MiniSparklineView(values: samples, color: DaguTheme.palette[0])
                        .frame(height: 44)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(DaguTheme.panelFill))
                }
            }
        }
        .daguCard()
        .contentShape(Rectangle())
        .onTapGesture { expanded.toggle() }
        .accessibilityLabel("\(control.label) \(store.formattedValue(control.path))")
        .accessibilityHint(expanded ? "点按收起折线" : "点按展开实时折线")
    }
}

/// Read-only counter card: accumulated value plus the `/s` rate from consecutive samples.
struct AutoCounterView: View {
    let control: AutoControl
    @EnvironmentObject private var store: HwStore

    var body: some View {
        let rate = store.counterRate(for: control.path)
        VStack(alignment: .leading, spacing: 2) {
            Text(control.label)
                .font(.caption)
                .foregroundStyle(Color.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(store.formattedValue(control.path))
                .font(.title3.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text("速率 \(AutoPageBuilder.rateText(rate: rate, unit: control.unit))")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Color.secondary)
                .lineLimit(1)
        }
        .daguCard()
    }
}

/// Lightweight value editor for a writable node without range/enum/bool metadata.
struct AutoValueEditorView: View {
    let control: AutoControl
    @EnvironmentObject private var store: HwStore
    @State private var text = ""
    @State private var pending = false
    @State private var errorText: String?
    @State private var resultText: String?
    @FocusState private var focused: Bool

    private var available: Bool { store.rawValue(control.path) != nil }

    private var trimmedInput: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var validInput: Bool { DaguFields.isWritable(trimmedInput) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(control.label)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text("POST /api/node · \(control.path)")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Text("当前 \(store.formattedValue(control.path))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
            HStack(spacing: 8) {
                TextField("新值（1..48 字节，无空白）", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.callout, design: .monospaced))
                    .autocorrectionDisabled(true)
                    .focused($focused)
                    .onSubmit { submit() }
                Button("写入") { submit() }
                    .disabled(pending || !available || !validInput)
                if pending { ProgressView().controlSize(.small) }
            }
            if !available {
                Text("节点不可用或缺失").font(.caption).foregroundStyle(Color.secondary)
            } else if let errorText = errorText {
                Text(errorText).font(.caption).foregroundStyle(Color.red).lineLimit(2)
            } else if let resultText = resultText {
                Text(resultText).font(.caption).foregroundStyle(Color.secondary).lineLimit(1)
            }
        }
        .daguCard()
        .onAppear { text = store.rawValue(control.path) ?? "" }
        .onChange(of: store.rawValue(control.path)) { _, newValue in
            if !focused && !pending {
                text = newValue ?? ""
            }
        }
    }

    private func submit() {
        guard available, !pending else { return }
        let value = trimmedInput
        guard DaguFields.isWritable(value) else {
            errorText = "值必须为 1..48 字节且不含空白"
            resultText = nil
            return
        }
        pending = true
        errorText = nil
        resultText = nil
        let path = control.path
        Task { @MainActor in
            let result = await store.postNode(path: path, value: value)
            pending = false
            switch result {
            case .success:
                resultText = "已写入"
            case .failure(let error):
                errorText = error.localizedDescription
            }
        }
    }
}
