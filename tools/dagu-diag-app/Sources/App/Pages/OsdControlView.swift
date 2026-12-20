// DaguDiag v3 — Phase 3 OSD control page.
//
// Four compact cards (same plain style / DiagFont as the rest of the app):
//   1. master card: on/off, active backend badge, notification quick-control switch + test button,
//      macOS click-through switch
//   2. interactive position board: drag the translucent OSD bar, five snap buttons
//   3. appearance: preset, scale (0.75–2.00x, default 1.25x + reset), opacity, refresh Hz,
//      follow-rotation with the currently detected orientation
//   4. metrics: six toggles + live text preview

import SwiftUI

// MARK: - Palette bridging (shared with OsdMacPanelController)

extension OsdRGB {
    var swiftUIColor: Color {
        Color(red: red, green: green, blue: blue).opacity(alpha)
    }
}

extension OsdColorLevel {
    /// Bright green / amber / red used by status chips and preview legends.
    var overlayColor: Color {
        switch self {
        case .normal: return Color(red: 0.34, green: 1.0, blue: 0.52)
        case .warning: return Color(red: 1.0, green: 0.72, blue: 0.22)
        case .critical: return Color(red: 1.0, green: 0.34, blue: 0.34)
        }
    }
}

struct OsdControlView: View {
    @EnvironmentObject private var engine: OsdEngine

    var body: some View {
        ScrollView {
            MasonryLayout(minColumnWidth: 330, spacing: 12) {
                masterCard
                positionCard
                appearanceCard
                metricsCard
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { engine.setControlPageVisible(true) }
        .onDisappear { engine.setControlPageVisible(false) }
    }

    // MARK: - Bindings

    private func binding<T>(_ keyPath: WritableKeyPath<OsdConfig, T>) -> Binding<T> {
        Binding(
            get: { engine.config[keyPath: keyPath] },
            set: { newValue in
                var next = engine.config
                next[keyPath: keyPath] = newValue
                engine.config = next
            }
        )
    }

    private var backendColor: Color {
        switch engine.backend {
        case .daemon: return DiagColor.ok
        case .inAppCAContext: return Color.blue
        case .macOSPanel: return Color.accentColor
        }
    }

    // MARK: - 1. Master control

    private var masterCard: some View {
        SectionCard("悬浮窗总控", systemImage: "rectangle.on.rectangle") {
            HStack(spacing: 8) {
                Text("启用悬浮窗")
                    .font(DiagFont.bodyMedium)
                Spacer(minLength: 6)
                Toggle("", isOn: binding(\.enabled))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel("启用悬浮窗")
            }

            HStack(spacing: 5) {
                Text("运行模式")
                    .font(DiagFont.metric)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                StatusPill(engine.backend.title, color: backendColor)
            }
            Text(engine.backend.detail)
                .font(DiagFont.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            HStack(spacing: 8) {
                Text("通知栏快捷控制")
                    .font(DiagFont.bodyMedium)
                Spacer(minLength: 6)
                Toggle("", isOn: binding(\.notifyControlEnabled))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel("通知栏快捷控制")
            }
            HStack(spacing: 6) {
                Text(engine.notificationAuthorized ? "通知已授权" : "通知未授权")
                    .font(DiagFont.caption)
                    .foregroundStyle(engine.notificationAuthorized ? DiagColor.ok : .secondary)
                Spacer(minLength: 6)
                Button("立即发通知") { engine.sendNotificationNow() }
                    .font(DiagFont.button)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("推送/刷新通知栏快捷卡片")
                    .accessibilityLabel("推送/刷新通知栏快捷卡片")
            }
            Text("开启后投递单条通知（关闭悬浮窗 / 切换样式 / 打开控制页）。")
                .font(DiagFont.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let notice = engine.lastNotice, !notice.isEmpty {
                Text(notice)
                    .font(DiagFont.caption)
                    .foregroundStyle(DiagColor.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }

            #if os(macOS)
            Divider()
            HStack(spacing: 8) {
                Text("点击穿透（锁定拖动）")
                    .font(DiagFont.bodyMedium)
                Spacer(minLength: 6)
                Toggle("", isOn: binding(\.macClickThrough))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel("点击穿透")
            }
            Text("开启后鼠标事件完全透传；关闭后可直接拖拽悬浮窗移动位置。")
                .font(DiagFont.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            #endif
        }
    }

    // MARK: - 2. Position board

    private var positionCard: some View {
        SectionCard("位置拖动预览", systemImage: "move.3d") {
            HStack(spacing: 6) {
                Text("当前方向")
                    .font(DiagFont.metric)
                    .foregroundStyle(.secondary)
                Text("\(engine.displayOrientation.title)（\(engine.displayOrientation.rawValue)）")
                    .font(DiagFont.metricValue)
                Spacer(minLength: 6)
                Text(String(format: "x %.0f%% · y %.0f%%", engine.config.x * 100, engine.config.y * 100))
                    .font(DiagFont.monoMedium)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            OsdPositionPreviewBoard()
                .frame(height: 200)

            HStack(spacing: 6) {
                ForEach(OsdSnapPoint.all) { point in
                    Button(point.title) {
                        engine.setPosition(x: point.x, y: point.y)
                    }
                    .font(DiagFont.button)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                }
            }

            Text("直接拖拽竖排卡片预览即可实时修改 (x, y)，松手后统一持久化并同步到设备端。")
                .font(DiagFont.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 3. Appearance

    private var appearanceCard: some View {
        SectionCard("外观与显示", systemImage: "slider.horizontal.3") {
            Text("样式")
                .font(DiagFont.sectionTitle)
            Picker("样式", selection: binding(\.preset)) {
                ForEach(OsdPreset.allCases) { preset in
                    Text(preset.title).tag(preset)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Divider()

            HStack(spacing: 6) {
                Text("缩放")
                    .font(DiagFont.bodyMedium)
                Spacer(minLength: 6)
                Text(String(format: "%.2fx", engine.config.scale))
                    .font(DiagFont.monoMedium)
                    .monospacedDigit()
                Button("重置 1.25x") { engine.resetScale() }
                    .font(DiagFont.caption)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
            Slider(value: binding(\.scale), in: OsdConfig.scaleRange, step: 0.05)

            HStack(spacing: 6) {
                Text("透明度")
                    .font(DiagFont.bodyMedium)
                Spacer(minLength: 6)
                Text("\(Int((engine.config.opacity * 100).rounded()))%")
                    .font(DiagFont.monoMedium)
                    .monospacedDigit()
            }
            Slider(value: binding(\.opacity), in: OsdConfig.opacityRange, step: 0.01)

            Divider()

            HStack(spacing: 6) {
                Text("刷新频率")
                    .font(DiagFont.bodyMedium)
                Spacer(minLength: 6)
                Text("\(engine.config.refreshHz) Hz · \(OsdConfig.refreshIntervalLabel(forHz: engine.config.refreshHz))")
                    .font(DiagFont.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Picker("刷新频率", selection: binding(\.refreshHz)) {
                ForEach(OsdConfig.supportedRefreshHz, id: \.self) { hz in
                    Text(OsdConfig.refreshIntervalLabel(forHz: hz)).tag(hz)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(minWidth: 250, maxWidth: .infinity)
            .accessibilityLabel("刷新频率")

            HStack(spacing: 8) {
                Text("跟随屏幕旋转")
                    .font(DiagFont.bodyMedium)
                Spacer(minLength: 6)
                Toggle("", isOn: binding(\.followRotation))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel("跟随屏幕旋转")
            }
            HStack(spacing: 5) {
                Text("当前识别方向")
                    .font(DiagFont.metric)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                Text("\(engine.currentOrientation.title)（\(engine.currentOrientation.rawValue)）")
                    .font(DiagFont.metricValue)
            }
            Text(engine.config.followRotation
                 ? "悬浮窗按当前方向自动旋转并适配安全区。"
                 : "已关闭跟随：固定竖屏布局（p）。")
                .font(DiagFont.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 4. Metrics

    private var metricsCard: some View {
        SectionCard("显示指标", systemImage: "checklist") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 8, alignment: .leading)],
                      alignment: .leading, spacing: 6) {
                metricToggle("FPS 帧率", \.showFps)
                metricToggle("CPU", \.showCpu)
                metricToggle("GPU", \.showGpu)
                metricToggle("VPU", \.showVpu)
                metricToggle("功耗 / 电量", \.showPower)
                metricToggle("内存", \.showMem)
            }

            Divider()

            Text("实时预览")
                .font(DiagFont.sectionTitle)
            HStack(alignment: .top) {
                OsdVerticalCardPreview(rows: engine.overlaySummary.rows,
                                       preset: engine.config.preset,
                                       backgroundOpacity: engine.config.opacity)
                Spacer(minLength: 0)
            }
            Text("竖排卡片：左侧彩色标签 + 右侧等宽数值，\"完整\"样式行间带细分隔线。")
                .font(DiagFont.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 5) {
                Text("状态等级")
                    .font(DiagFont.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                Text(engine.overlaySummary.colorLevel.title)
                    .font(DiagFont.pill)
                    .foregroundStyle(engine.overlaySummary.colorLevel.overlayColor)
            }
            Text("颜色等级：正常（绿）/ 偏高（橙）/ 过热（红），由 CPU/GPU 负载与温度决定。")
                .font(DiagFont.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func metricToggle(_ title: String, _ keyPath: WritableKeyPath<OsdConfig, Bool>) -> some View {
        Toggle(title, isOn: binding(keyPath))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .font(DiagFont.body)
    }
}

// MARK: - Snap points

private struct OsdSnapPoint: Identifiable {
    let title: String
    let x: Double
    let y: Double

    var id: String { title }

    static let all: [OsdSnapPoint] = [
        OsdSnapPoint(title: "左上", x: 0, y: 0),
        OsdSnapPoint(title: "顶中", x: 0.5, y: 0),
        OsdSnapPoint(title: "右上", x: 1, y: 0),
        OsdSnapPoint(title: "左下", x: 0, y: 1),
        OsdSnapPoint(title: "右下", x: 1, y: 1),
    ]
}

// MARK: - Interactive preview board

/// Logical-screen canvas for the current orientation. The floating card is drawn at the real
/// vertical aspect ratio with live rows (preset / scale / checked metrics all reflected); dragging
/// updates the engine through the throttled `updateDragPosition` / `commitDragPosition` pair.
private struct OsdPositionPreviewBoard: View {
    @EnvironmentObject private var engine: OsdEngine

    private let physicalWidth = 1600.0
    private let physicalHeight = 2560.0
    /// Preview assumes the reference 2x retina panel (1600×2560 physical ↔ 800×1280 points).
    private let referenceScale = 2.0

    var body: some View {
        GeometryReader { proxy in
            let config = engine.config
            let orientation = engine.displayOrientation
            let summary = engine.overlaySummary
            let rows = summary.rows.isEmpty
                ? [OsdMetricRow(tag: "OSD", value: "--", level: .normal)]
                : summary.rows
            let logical = OsdLayoutMath.logicalScreenSize(physicalWidth: physicalWidth,
                                                          physicalHeight: physicalHeight,
                                                          orientation: orientation)
            let logicalWidth = logical.width
            let logicalHeight = logical.height
            let avatar = max(0.0001, min(proxy.size.width / logicalWidth, proxy.size.height / logicalHeight))
            let boardWidth = logicalWidth * avatar
            let boardHeight = logicalHeight * avatar
            let base = OsdLayoutMath.boxSize(for: config.preset, rowCount: rows.count)
            let boxWidth = base.width * referenceScale * config.scale
            let boxHeight = base.height * referenceScale * config.scale
            let placement = OsdLayoutMath.logicalPlacement(physicalWidth: physicalWidth,
                                                           physicalHeight: physicalHeight,
                                                           boxWidth: boxWidth,
                                                           boxHeight: boxHeight,
                                                           config: config,
                                                           orientation: orientation)
            // True vertical aspect ratio (width : height), enlarged only enough to stay grabbable.
            let visual = previewSize(boardWidth: boardWidth, boardHeight: boardHeight,
                                     boxWidth: boxWidth, boxHeight: boxHeight, avatar: avatar)
            let rawX = CGFloat(placement.centerX * avatar)
            let rawY = CGFloat(placement.centerY * avatar)
            let barX = min(max(rawX, visual.width / 2), boardWidth - visual.width / 2)
            let barY = min(max(rawY, visual.height / 2), boardHeight - visual.height / 2)
            let safeWidth = max(0, boardWidth - CGFloat(2 * OsdLayoutMath.marginX) * CGFloat(avatar))
            let safeHeight = max(0, boardHeight - CGFloat(OsdLayoutMath.marginTop + OsdLayoutMath.marginBottom) * CGFloat(avatar))

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color.primary.opacity(0.18), lineWidth: 0.8)
                    )
                if safeWidth > 0, safeHeight > 0 {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.20),
                                      style: StrokeStyle(lineWidth: 0.7, dash: [3, 3]))
                        .frame(width: safeWidth, height: safeHeight)
                        .position(x: boardWidth / 2,
                                  y: CGFloat(OsdLayoutMath.marginTop) * CGFloat(avatar) + safeHeight / 2)
                }
                previewCard(rows: rows, visualWidth: visual.width, visualHeight: visual.height)
                    .position(x: barX, y: barY)
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .named("osdBoard"))
                            .onChanged { value in
                                let normalized = normalizedPosition(value.location,
                                                                    avatar: avatar,
                                                                    boxWidth: boxWidth,
                                                                    boxHeight: boxHeight,
                                                                    orientation: orientation)
                                engine.updateDragPosition(x: normalized.x, y: normalized.y)
                            }
                            .onEnded { value in
                                let normalized = normalizedPosition(value.location,
                                                                    avatar: avatar,
                                                                    boxWidth: boxWidth,
                                                                    boxHeight: boxHeight,
                                                                    orientation: orientation)
                                engine.commitDragPosition(x: normalized.x, y: normalized.y)
                            }
                    )
            }
            .frame(width: boardWidth, height: boardHeight)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .coordinateSpace(name: "osdBoard")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Board-sized card extent preserving the exact vertical aspect ratio of `boxWidth : boxHeight`.
    private func previewSize(boardWidth: CGFloat,
                             boardHeight: CGFloat,
                             boxWidth: Double,
                             boxHeight: Double,
                             avatar: Double) -> CGSize {
        let aspect = max(0.05, CGFloat(boxWidth / boxHeight))
        var width = min(boardWidth, max(84, CGFloat(boxWidth * avatar)))
        var height = width / aspect
        if height > boardHeight {
            height = boardHeight
            width = height * aspect
        }
        return CGSize(width: width, height: height)
    }

    private func normalizedPosition(_ location: CGPoint,
                                    avatar: Double,
                                    boxWidth: Double,
                                    boxHeight: Double,
                                    orientation: OsdOrientation) -> (x: Double, y: Double) {
        OsdLayoutMath.normalizedPosition(logicalCenterX: Double(location.x) / avatar,
                                         logicalCenterY: Double(location.y) / avatar,
                                         physicalWidth: physicalWidth,
                                         physicalHeight: physicalHeight,
                                         boxWidth: boxWidth,
                                         boxHeight: boxHeight,
                                         orientation: orientation)
    }

    /// Draw the logical-size card and scale it to the board, preserving the exact aspect ratio.
    private func previewCard(rows: [OsdMetricRow], visualWidth: CGFloat, visualHeight: CGFloat) -> some View {
        let preset = engine.config.preset
        let geometry = OsdLayoutMath.cardGeometry(for: preset)
        let scale = visualWidth / CGFloat(geometry.width)
        return OsdVerticalCardPreview(rows: rows, preset: preset, backgroundOpacity: engine.config.opacity)
            .scaleEffect(scale, anchor: .topLeading)
            .frame(width: visualWidth, height: visualHeight, alignment: .topLeading)
            .contentShape(Rectangle())
    }
}

// MARK: - Reusable vertical card preview

private struct OsdPreviewRowGroup: Identifiable {
    let id: Int
    let rows: [OsdMetricRow]

    var isCoreBlock: Bool { rows.first?.corePair != nil }

    /// Split rows into ordinary single rows and contiguous `.standard` 2×4 CPU core blocks.
    static func groups(for rows: [OsdMetricRow]) -> [OsdPreviewRowGroup] {
        var result: [OsdPreviewRowGroup] = []
        var index = 0
        while index < rows.count {
            if rows[index].corePair != nil {
                var core: [OsdMetricRow] = []
                while index < rows.count, rows[index].corePair != nil {
                    core.append(rows[index])
                    index += 1
                }
                result.append(OsdPreviewRowGroup(id: result.count, rows: core))
            } else {
                result.append(OsdPreviewRowGroup(id: result.count, rows: [rows[index]]))
                index += 1
            }
        }
        return result
    }
}

/// Logical-size vertical card (geometry from `OsdLayoutMath.cardGeometry`), used by the metrics
/// preview and scaled inside the position board. Mirrors the macOS card / `osd-daemon-mm` palette:
/// per-tag colored labels, per-row-level values, `standard` row separators plus the same 2×4 CPU
/// core grid (cluster-colored `C0`..`C7`, per-core alert colors, 1px vertical divider).
private struct OsdVerticalCardPreview: View {
    let rows: [OsdMetricRow]
    let preset: OsdPreset
    var backgroundOpacity: Double = 0.92

    var body: some View {
        let geometry = OsdLayoutMath.cardGeometry(for: preset)
        let rowCount = max(1, rows.count)
        let contentHeight = geometry.height(rowCount: rowCount)
        let groups = OsdPreviewRowGroup.groups(for: rows)
        let hasCoreGrid = rows.contains { $0.corePair != nil }
        let baseLabelWidth = CGFloat(geometry.fontSize) * 2.65
        let labelWidth = hasCoreGrid ? max(baseLabelWidth, 34) : baseLabelWidth
        let fontSize = CGFloat(geometry.fontSize)
        let rowHeight = CGFloat(geometry.rowHeight)
        let rowGap = CGFloat(geometry.rowGap)

        VStack(alignment: .leading, spacing: rowGap) {
            ForEach(groups) { group in
                previewGroup(group,
                             showTopSeparator: preset == .standard && group.id > 0,
                             labelWidth: labelWidth,
                             rowHeight: rowHeight,
                             rowGap: rowGap,
                             fontSize: fontSize)
            }
        }
        .padding(.horizontal, CGFloat(geometry.padX))
        .padding(.vertical, CGFloat(geometry.padY))
        .frame(width: CGFloat(geometry.width), height: CGFloat(contentHeight), alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: CGFloat(geometry.cornerRadius), style: .continuous)
                .fill(OsdPalette.background.swiftUIColor.opacity(backgroundOpacity))
        )
        .overlay(
            RoundedRectangle(cornerRadius: CGFloat(geometry.cornerRadius), style: .continuous)
                .stroke(OsdPalette.border.swiftUIColor, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: CGFloat(geometry.cornerRadius), style: .continuous))
    }

    @ViewBuilder
    private func previewGroup(_ group: OsdPreviewRowGroup,
                              showTopSeparator: Bool,
                              labelWidth: CGFloat,
                              rowHeight: CGFloat,
                              rowGap: CGFloat,
                              fontSize: CGFloat) -> some View {
        Group {
            if group.isCoreBlock {
                coreBlock(group.rows,
                          labelWidth: labelWidth,
                          rowHeight: rowHeight,
                          rowGap: rowGap,
                          fontSize: fontSize)
            } else if let row = group.rows.first {
                regularRow(row, labelWidth: labelWidth, rowHeight: rowHeight, fontSize: fontSize)
            }
        }
        .overlay(alignment: .top) {
            if showTopSeparator {
                Rectangle()
                    .fill(OsdPalette.separator.swiftUIColor)
                    .frame(height: 0.5)
                    .offset(y: -rowGap / 2)
            }
        }
    }

    private func regularRow(_ row: OsdMetricRow,
                            labelWidth: CGFloat,
                            rowHeight: CGFloat,
                            fontSize: CGFloat) -> some View {
        HStack(spacing: 0) {
            Text(row.tag)
                .font(.system(size: fontSize, weight: .bold))
                .foregroundStyle(OsdPalette.label(for: row.tag).swiftUIColor)
                .lineLimit(1)
                .frame(width: labelWidth, alignment: .leading)
            Text(row.value)
                .font(.system(size: fontSize, weight: .bold, design: .monospaced))
                .foregroundStyle(OsdPalette.value(for: row.level).swiftUIColor)
                .lineLimit(1)
                .minimumScaleFactor(0.45)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(height: rowHeight)
    }

    /// 2×4 CPU grid: tag column on the left, two equal core columns on the right, one continuous
    /// 1px vertical divider over the whole block. Only the first row carries the `CPU` tag.
    private func coreBlock(_ rows: [OsdMetricRow],
                           labelWidth: CGFloat,
                           rowHeight: CGFloat,
                           rowGap: CGFloat,
                           fontSize: CGFloat) -> some View {
        let coreRows = rows.filter { $0.corePair != nil }
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: rowGap) {
                ForEach(Array(coreRows.enumerated()), id: \.offset) { _, row in
                    Text(row.tag)
                        .font(.system(size: fontSize, weight: .bold))
                        .foregroundStyle(OsdPalette.label(for: row.tag).swiftUIColor)
                        .lineLimit(1)
                        .frame(width: labelWidth, alignment: .leading)
                        .frame(height: rowHeight)
                }
            }
            .frame(width: labelWidth, alignment: .leading)

            VStack(spacing: rowGap) {
                ForEach(Array(coreRows.enumerated()), id: \.offset) { _, row in
                    if let pair = row.corePair {
                        HStack(spacing: 0) {
                            coreCellView(pair.left, fontSize: fontSize)
                                .padding(.trailing, 3)
                            coreCellView(pair.right, fontSize: fontSize)
                                .padding(.leading, 3)
                        }
                        .frame(height: rowHeight)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .overlay {
                Rectangle()
                    .fill(OsdPalette.separator.swiftUIColor)
                    .frame(width: 1)
            }
        }
    }

    private func coreCellView(_ cell: OsdCoreCell, fontSize: CGFloat) -> some View {
        HStack(spacing: 0) {
            Text(cell.label)
                .font(.system(size: fontSize * 0.90, weight: .bold))
                .foregroundStyle(OsdPalette.cluster(for: cell.cluster).swiftUIColor)
                .lineLimit(1)
            Spacer(minLength: 2)
            Text(cell.value)
                .font(.system(size: fontSize * 0.90, weight: .bold, design: .monospaced))
                .foregroundStyle(OsdPalette.value(for: cell.level).swiftUIColor)
                .lineLimit(1)
                .minimumScaleFactor(0.45)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
