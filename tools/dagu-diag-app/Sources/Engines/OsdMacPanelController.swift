// DaguDiag v3 — macOS OSD presentation: transparent vertical NSPanel + NSStatusItem menu bar.
//
// Everything AppKit/SwiftUI lives here; `OsdEngine` only drives it through `refresh/updatePanel/
// updateMenu`. The card mirrors the system-side `osd-daemon-mm` vertical table: per-tag colored
// labels, per-row-level value colors, dynamic height from `OsdLayoutMath.boxSize(for:rowCount:)`,
// standard row separators, and `scale` / `opacity` applied live.

#if os(macOS)
import AppKit
import SwiftUI
import Combine

private extension OsdRGB {
    var color: Color { Color(red: red, green: green, blue: blue).opacity(alpha) }
}

// MARK: - SwiftUI vertical card

private struct OsdRowGroup: Identifiable {
    let id: Int
    let rows: [OsdMetricRow]

    var isCoreBlock: Bool { rows.first?.corePair != nil }

    /// Split rows into ordinary single rows and contiguous `.standard` 2×4 CPU core blocks.
    static func groups(for rows: [OsdMetricRow]) -> [OsdRowGroup] {
        var result: [OsdRowGroup] = []
        var index = 0
        while index < rows.count {
            if rows[index].corePair != nil {
                var core: [OsdMetricRow] = []
                while index < rows.count, rows[index].corePair != nil {
                    core.append(rows[index])
                    index += 1
                }
                result.append(OsdRowGroup(id: result.count, rows: core))
            } else {
                result.append(OsdRowGroup(id: result.count, rows: [rows[index]]))
                index += 1
            }
        }
        return result
    }
}

/// Vertical frosted dark card: fixed-width colored tags on the left, right-aligned monospaced
/// values, thin separators between `standard` rows. `.standard` CPU rows render the same 2×4
/// per-core grid as the iOS renderer (cluster-colored `C0`..`C7`, per-core alert colors, 1px
/// vertical divider, no horizontal lines inside the core block). The panel applies `config.opacity`.
@MainActor
struct OsdOverlayCardView: View {
    @ObservedObject var engine: OsdEngine

    var body: some View {
        let summary = engine.overlaySummary
        let config = engine.config
        let geometry = OsdLayoutMath.cardGeometry(for: config.preset)
        let scale = CGFloat(config.scale)
        let rows = summary.rows.isEmpty
            ? [OsdMetricRow(tag: "OSD", value: "--", level: .normal)]
            : summary.rows
        let groups = OsdRowGroup.groups(for: rows)
        let hasCoreGrid = rows.contains { $0.corePair != nil }
        let corner = CGFloat(geometry.cornerRadius) * scale
        let baseLabelWidth = CGFloat(geometry.fontSize) * 2.65
        let labelWidth = (hasCoreGrid ? max(baseLabelWidth, 34) : baseLabelWidth) * scale
        let fontSize = CGFloat(geometry.fontSize) * scale
        let rowHeight = CGFloat(geometry.rowHeight) * scale
        let rowGap = CGFloat(geometry.rowGap) * scale

        VStack(alignment: .leading, spacing: rowGap) {
            ForEach(groups) { group in
                groupView(group,
                          showTopSeparator: config.preset == .standard && group.id > 0,
                          labelWidth: labelWidth,
                          rowHeight: rowHeight,
                          rowGap: rowGap,
                          fontSize: fontSize,
                          scale: scale)
            }
        }
        .padding(.horizontal, CGFloat(geometry.padX) * scale)
        .padding(.vertical, CGFloat(geometry.padY) * scale)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(OsdPalette.background.color.opacity(config.opacity))
        )
        .overlay(
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .stroke(OsdPalette.border.color, lineWidth: 1.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
    }

    @ViewBuilder
    private func groupView(_ group: OsdRowGroup,
                           showTopSeparator: Bool,
                           labelWidth: CGFloat,
                           rowHeight: CGFloat,
                           rowGap: CGFloat,
                           fontSize: CGFloat,
                           scale: CGFloat) -> some View {
        Group {
            if group.isCoreBlock {
                coreBlock(group.rows,
                          labelWidth: labelWidth,
                          rowHeight: rowHeight,
                          rowGap: rowGap,
                          fontSize: fontSize,
                          scale: scale)
            } else if let row = group.rows.first {
                regularRow(row, labelWidth: labelWidth, rowHeight: rowHeight, fontSize: fontSize)
            }
        }
        .overlay(alignment: .top) {
            if showTopSeparator {
                Rectangle()
                    .fill(OsdPalette.separator.color)
                    .frame(height: max(0.5, 0.5 * scale))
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
                .foregroundStyle(OsdPalette.label(for: row.tag).color)
                .lineLimit(1)
                .frame(width: labelWidth, alignment: .leading)
            Text(row.value)
                .font(.system(size: fontSize, weight: .bold, design: .monospaced))
                .foregroundStyle(OsdPalette.value(for: row.level).color)
                .lineLimit(1)
                .minimumScaleFactor(0.45)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(height: rowHeight)
    }

    /// 2×4 CPU grid: tag column on the left, two equal core columns on the right, one continuous
    /// 1px vertical divider over the whole block. First row carries the `CPU` tag, the rest are
    /// blank and naturally indent beneath it.
    private func coreBlock(_ rows: [OsdMetricRow],
                           labelWidth: CGFloat,
                           rowHeight: CGFloat,
                           rowGap: CGFloat,
                           fontSize: CGFloat,
                           scale: CGFloat) -> some View {
        let coreRows = rows.filter { $0.corePair != nil }
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: rowGap) {
                ForEach(Array(coreRows.enumerated()), id: \.offset) { _, row in
                    Text(row.tag)
                        .font(.system(size: fontSize, weight: .bold))
                        .foregroundStyle(OsdPalette.label(for: row.tag).color)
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
                            coreCellView(pair.left, fontSize: fontSize, scale: scale)
                                .padding(.trailing, 3 * scale)
                            coreCellView(pair.right, fontSize: fontSize, scale: scale)
                                .padding(.leading, 3 * scale)
                        }
                        .frame(height: rowHeight)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .overlay {
                Rectangle()
                    .fill(OsdPalette.separator.color)
                    .frame(width: max(0.5, 1))
            }
        }
    }

    private func coreCellView(_ cell: OsdCoreCell, fontSize: CGFloat, scale: CGFloat) -> some View {
        HStack(spacing: 0) {
            Text(cell.label)
                .font(.system(size: fontSize * 0.90, weight: .bold))
                .foregroundStyle(OsdPalette.cluster(for: cell.cluster).color)
                .lineLimit(1)
            Spacer(minLength: 2 * scale)
            Text(cell.value)
                .font(.system(size: fontSize * 0.90, weight: .bold, design: .monospaced))
                .foregroundStyle(OsdPalette.value(for: cell.level).color)
                .lineLimit(1)
                .minimumScaleFactor(0.45)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Panel + status item controller

/// Owns the floating panel and the menu bar entry. Called on the main actor by `OsdEngine`.
final class OsdMacPanelController: NSObject, NSMenuDelegate, @unchecked Sendable {
    private weak var engine: OsdEngine?
    private var panel: NSPanel?
    private var hostingView: NSHostingView<OsdOverlayCardView>?
    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private var lastConfig = OsdConfig()
    private var lastSummary = OsdSummary.placeholder
    private var moveObserver: NSObjectProtocol?
    private var isSyncingPanelFrame = false
    private var isDraggingPanel = false
    private var commitTask: Task<Void, Never>?
    private var pendingDragX: Double?
    private var pendingDragY: Double?

    private static let marginX: CGFloat = 12
    private static let marginTop: CGFloat = 12
    private static let marginBottom: CGFloat = 12

    init(engine: OsdEngine, config: OsdConfig) {
        self.engine = engine
        self.lastConfig = config
        super.init()
    }

    // MARK: Setup

    @MainActor
    func setup() {
        guard let engine = engine else { return }
        let base = OsdLayoutMath.boxSize(for: lastConfig.preset,
                                         rowCount: OsdLayoutMath.defaultRowCount)
        let width = CGFloat(base.width * lastConfig.scale)
        let height = CGFloat(base.height * lastConfig.scale)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered,
                            defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.ignoresMouseEvents = lastConfig.macClickThrough
        panel.isMovableByWindowBackground = !lastConfig.macClickThrough
        let hosting = NSHostingView(rootView: OsdOverlayCardView(engine: engine))
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        self.panel = panel
        self.hostingView = hosting
        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.panelDidMove() }
            }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let image = NSImage(systemSymbolName: "gauge.with.dots.needle.67percent",
                                accessibilityDescription: "DaguDiag 悬浮窗")
                ?? NSImage(systemSymbolName: "gauge", accessibilityDescription: "DaguDiag 悬浮窗")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "DaguDiag 悬浮窗"
        }
        menu.delegate = self
        item.menu = menu
        statusItem = item
        rebuildMenu(config: lastConfig)
    }

    // MARK: Engine hooks

    /// Update panel visibility/size/position/opacity plus menu state.
    @MainActor
    func refresh(config: OsdConfig, summary: OsdSummary) {
        updatePanel(config: config, summary: summary)
        updateMenu(config: config)
    }

    /// Recompute the panel frame from `config` + `summary.rows.count` and apply appearance.
    @MainActor
    func updatePanel(config: OsdConfig, summary: OsdSummary) {
        lastConfig = config
        lastSummary = summary
        guard let panel = panel else { return }
        panel.ignoresMouseEvents = config.macClickThrough
        panel.isMovableByWindowBackground = !config.macClickThrough

        let rows = max(1, summary.rows.count)
        let base = OsdLayoutMath.boxSize(for: config.preset, rowCount: rows)
        let width = CGFloat(base.width * config.scale)
        let height = CGFloat(base.height * config.scale)
        guard config.enabled else {
            commitTask?.cancel()
            commitTask = nil
            pendingDragX = nil
            pendingDragY = nil
            isDraggingPanel = false
            if panel.isVisible { panel.orderOut(nil) }
            return
        }
        guard !isSyncingPanelFrame, !isDraggingPanel else { return }
        let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let availW = max(0, visible.width - 2 * Self.marginX - width)
        let availH = max(0, visible.height - Self.marginTop - Self.marginBottom - height)
        let x = visible.minX + Self.marginX + CGFloat(config.x) * availW
        let y = visible.maxY - Self.marginTop - height - CGFloat(config.y) * availH
        let frame = NSRect(x: x, y: y, width: width, height: height)
        isSyncingPanelFrame = true
        if !panel.isVisible || panel.frame.size != frame.size
            || abs(panel.frame.origin.x - frame.origin.x) > 0.5
            || abs(panel.frame.origin.y - frame.origin.y) > 0.5 {
            panel.setFrame(frame, display: true)
        }
        panel.orderFrontRegardless()
        isSyncingPanelFrame = false
    }

    /// Rebuild the status menu only when `config` changes (never on every tick).
    @MainActor
    func updateMenu(config: OsdConfig) {
        lastConfig = config
        rebuildMenu(config: config)
    }

    /// Bring the main app window forward (notification "打开控制页" / menu action).
    @MainActor
    func activateMainWindow() {
        NSApp.activate()
        var found = false
        for window in NSApp.windows where !(window is NSPanel) && window.canBecomeMain {
            found = true
            window.makeKeyAndOrderFront(nil)
        }
        if !found {
            // WindowGroup's closed main window: ask AppKit to create/show a new one.
            _ = NSApp.sendAction(Selector(("newWindow:")), to: nil, from: nil)
        }
    }

    /// Closing the main window stops the store unless the floating panel is still on.
    @MainActor
    var hasVisibleMainWindow: Bool {
        NSApp.windows.contains { !($0 is NSPanel) && $0.isVisible && $0.canBecomeMain }
    }

    // MARK: Panel dragging (throttled: memory-only while moving, persist on settle)

    @MainActor
    private func panelDidMove() {
        guard let panel = panel, !isSyncingPanelFrame, lastConfig.enabled else { return }
        let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = panel.frame
        let availW = max(1, visible.width - 2 * Self.marginX - frame.width)
        let availH = max(1, visible.height - Self.marginTop - Self.marginBottom - frame.height)
        let nx = OsdConfig.clampUnit(Double((frame.minX - visible.minX - Self.marginX) / availW))
        let ny = OsdConfig.clampUnit(Double((visible.maxY - Self.marginTop - frame.height - frame.minY) / availH))
        if let px = pendingDragX, let py = pendingDragY, px == nx, py == ny { return }
        pendingDragX = nx
        pendingDragY = ny
        isDraggingPanel = true
        engine?.updateDragPosition(x: nx, y: ny)
        scheduleDragCommit()
    }

    @MainActor
    private func scheduleDragCommit() {
        commitTask?.cancel()
        commitTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            self?.commitPendingDrag()
        }
    }

    @MainActor
    private func commitPendingDrag() {
        guard let x = pendingDragX, let y = pendingDragY else {
            isDraggingPanel = false
            return
        }
        pendingDragX = nil
        pendingDragY = nil
        commitTask = nil
        isDraggingPanel = false
        engine?.commitDragPosition(x: x, y: y)
    }

    // MARK: Status menu

    private func rebuildMenu(config: OsdConfig) {
        menu.removeAllItems()

        let toggle = NSMenuItem(title: config.enabled ? "关闭悬浮窗" : "开启悬浮窗",
                                action: #selector(toggleOverlayAction(_:)), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)

        let styleItem = NSMenuItem(title: "切换样式", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for preset in OsdPreset.allCases {
            let item = NSMenuItem(title: preset.title,
                                  action: #selector(selectPresetAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.rawValue
            item.state = preset == config.preset ? .on : .off
            submenu.addItem(item)
        }
        styleItem.submenu = submenu
        menu.addItem(styleItem)

        let clickThrough = NSMenuItem(title: "点击穿透",
                                      action: #selector(toggleClickThroughAction(_:)), keyEquivalent: "")
        clickThrough.target = self
        clickThrough.state = config.macClickThrough ? .on : .off
        menu.addItem(clickThrough)

        menu.addItem(.separator())

        let open = NSMenuItem(title: "打开主窗口悬浮窗页",
                              action: #selector(openControlPageAction(_:)), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu(config: lastConfig)
    }

    @objc private func toggleOverlayAction(_ sender: Any?) {
        Task { @MainActor [weak self] in self?.engine?.toggleEnabled() }
    }

    @objc private func selectPresetAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        Task { @MainActor [weak self] in self?.engine?.selectPreset(raw) }
    }

    @objc private func toggleClickThroughAction(_ sender: Any?) {
        Task { @MainActor [weak self] in self?.engine?.toggleMacClickThrough() }
    }

    @objc private func openControlPageAction(_ sender: Any?) {
        Task { @MainActor [weak self] in self?.engine?.requestOpenControlPage() }
    }
}
#endif
