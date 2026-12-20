// DaguDiag v3 — OSD control plane (cross-platform) + daemon sync.
// Rendering: OsdIOSOverlayController.swift / OsdMacPanelController.swift. Notifications: OsdNotificationBridge.swift.
// P0-5: tickTimer only runs while enabled and the App itself renders (or the control page previews while the
// daemon draws); disabled → zero timer wakeups. P1-5: dragging mutates config.x/y in memory only, daemon
// position sync is throttled to 150 ms, persistence + one /api/osd push happen on commit.

import Foundation
import Combine
import UserNotifications
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

public enum OsdBackend: String, Equatable {
    case daemon, inAppCAContext, macOSPanel

    public var title: String {
        switch self {
        case .daemon: return "守护进程常驻"
        case .inAppCAContext: return "App 内即时"
        case .macOSPanel: return "macOS 悬浮窗"
        }
    }

    public var detail: String {
        switch self {
        case .daemon: return "由系统级 dagu-osd 24/7 绘制，杀掉 App 也不会消失"
        case .inAppCAContext: return "App 进程内 CAContext 即时绘制（无需刷入 dagu-osd，热装即可用）"
        case .macOSPanel: return "macOS 原生透明置顶浮窗，可通过菜单栏图标控制"
        }
    }
}

@MainActor
public final class OsdEngine: ObservableObject {
    @Published public var config: OsdConfig {
        didSet {
            let previous = oldValue
            guard previous != config else { return }
            handleConfigChanged(previous: previous)
        }
    }
    @Published public internal(set) var backend: OsdBackend
    @Published public private(set) var notificationAuthorized = false
    @Published public internal(set) var lastNotice: String?
    @Published public private(set) var overlaySummary: OsdSummary = .placeholder
    @Published public private(set) var currentOrientation: OsdOrientation = .portrait
    @Published public internal(set) var daemonInstalled = false
    @Published public var openControlPageToken = 0

    var store: TelemetryStore?
    private var cancellables = Set<AnyCancellable>()
    private var isApplyingRemote = false
    private var isStarted = false
    private var tickTimer: Timer?
    var daemonPushTask: Task<Void, Never>?
    private var daemonSyncInFlight = false
    private var externalObserver: NSObjectProtocol?
    private var controlPageVisible = false
    private var isDragSession = false
    var dragPushLoop: Task<Void, Never>?
    var dragPushDirty = false

    #if os(iOS)
    private let iosOverlay = OsdIOSOverlayController()
    private static let caContextFailureNotice = "CAContext 不可用，悬浮窗暂未绘制（可尝试重新开启）"
    #elseif os(macOS)
    private var macPanel: OsdMacPanelController?
    #endif

    // MARK: Init / bind

    public init() {
        self.config = OsdConfigStore.load() ?? OsdConfig()
        #if os(macOS)
        self.backend = .macOSPanel
        #else
        self.backend = .inAppCAContext
        #endif
        self.overlaySummary = OsdSummaryFormatter.formatLines(config: self.config, snapshot: .empty,
                                                              systemMetrics: OsdSystemMetrics())
        OsdNotificationBridge.shared.install()
        OsdNotificationBridge.shared.engine = self
        externalObserver = NotificationCenter.default.addObserver(
            forName: .osdConfigExternallyChanged, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.reloadExternalConfig() }
            }
        #if os(macOS)
        let controller = OsdMacPanelController(engine: self, config: config)
        macPanel = controller
        controller.setup()
        controller.refresh(config: config, summary: overlaySummary)
        #elseif os(iOS)
        iosOverlay.onForeground = { [weak self] in
            guard let self = self else { return }
            self.iosOverlay.endBackgroundTask()
            self.refreshNotificationAuthorization()
            self.updateOverlaySummary()
            self.updateTimerState()
            self.scheduleNotificationRefresh(immediate: false)
        }
        iosOverlay.onBackground = { [weak self] in
            guard let self = self else { return }
            self.iosOverlay.beginBackgroundTaskIfNeeded(enabled: self.config.enabled, backend: self.backend)
        }
        #endif
        refreshNotificationAuthorization()
        scheduleNotificationRefresh(immediate: true)
    }

    /// Bind to the telemetry store (called from `RootView.task`).
    public func bind(store: TelemetryStore) {
        if self.store !== store {
            self.store = store
            cancellables.removeAll()
            store.$mode.dropFirst().sink { [weak self] mode in
                Task { @MainActor in self?.handleModeChange(mode) }
            }.store(in: &cancellables)
            store.$connection.dropFirst().sink { [weak self] connection in
                Task { @MainActor in self?.handleConnectionChange(connection) }
            }.store(in: &cancellables)
        }
        if !isStarted {
            isStarted = true
            updateOverlaySummary()
            updateTimerState()
            #if os(macOS)
            macPanel?.refresh(config: config, summary: overlaySummary)
            #elseif os(iOS)
            evaluateBackend()
            #endif
        } else {
            updateOverlaySummary()
            #if os(iOS)
            evaluateBackend()
            #endif
        }
    }

    // MARK: Public control API

    private func update(_ mutate: (inout OsdConfig) -> Void) {
        var next = config
        mutate(&next)
        config = next
    }
    public func setEnabled(_ enabled: Bool) {
        guard config.enabled != enabled else { return }
        update { $0.enabled = enabled }
    }
    public func toggleEnabled() { setEnabled(!config.enabled) }
    public func cyclePreset() { update { $0.preset = $0.preset.next } }
    public func selectPreset(_ raw: String) {
        guard let preset = OsdPreset(rawValue: raw), preset != config.preset else { return }
        update { $0.preset = preset }
    }
    public func setPosition(x: Double, y: Double) {
        let nx = OsdConfig.clampUnit(x), ny = OsdConfig.clampUnit(y)
        guard config.x != nx || config.y != ny else { return }
        update { $0.x = nx; $0.y = ny }
    }
    public func resetScale() {
        guard config.scale != OsdConfig.defaultScale else { return }
        update { $0.scale = OsdConfig.defaultScale }
    }
    #if os(macOS)
    public func toggleMacClickThrough() { update { $0.macClickThrough.toggle() } }
    #endif

    // MARK: Drag (P1-5)
    /// Continue a drag with a memory-only position update: no UserDefaults write, no notification
    /// rebuild; renderers only move the card and the daemon gets a 150 ms-throttled position sync.
    public func updateDragPosition(x: Double, y: Double) {
        let nx = OsdConfig.clampUnit(x), ny = OsdConfig.clampUnit(y)
        isDragSession = true
        guard config.x != nx || config.y != ny else { return }
        update { $0.x = nx; $0.y = ny }
    }

    /// Gesture ended: persist the final position once and sync `/api/osd` once.
    public func commitDragPosition(x: Double, y: Double) {
        let wasDragging = isDragSession
        isDragSession = false
        cancelDragPush()
        let nx = OsdConfig.clampUnit(x), ny = OsdConfig.clampUnit(y)
        if config.x != nx || config.y != ny {
            update { $0.x = nx; $0.y = ny }
        } else if wasDragging {
            OsdConfigStore.save(config)
            applyConfigToBackends()
            #if os(iOS)
            if !isApplyingRemote { scheduleDaemonPushIfNeeded() }
            #endif
        }
    }

    /// Control page visibility: with `.daemon` the tick timer only runs for the in-page preview
    /// while this page is on screen; everywhere else it stays fully stopped.
    public func setControlPageVisible(_ visible: Bool) {
        guard controlPageVisible != visible else { return }
        controlPageVisible = visible
        if visible { updateOverlaySummary() }
        updateTimerState()
    }

    /// Ask the UI to show the OSD control page and bring the main window forward (macOS).
    public func requestOpenControlPage() {
        openControlPageToken &+= 1
        NotificationCenter.default.post(name: .osdOpenControlPage, object: nil)
        #if os(macOS)
        macPanel?.activateMainWindow()
        #endif
    }
    public func hasPendingOpenControlPage() -> Bool { openControlPageToken > 0 }
    public func acknowledgeOpenControlPage() { if openControlPageToken != 0 { openControlPageToken = 0 } }

    // MARK: Bridge callbacks
    func setNotice(_ text: String?) { if lastNotice != text { lastNotice = text } }
    func setNotificationAuthorized(_ value: Bool) {
        if notificationAuthorized != value { notificationAuthorized = value }
    }

    // MARK: Config changes
    private func isPositionOnlyChange(_ previous: OsdConfig) -> Bool {
        if previous.x == config.x && previous.y == config.y { return false }
        var probe = previous
        probe.x = config.x
        probe.y = config.y
        return probe == config
    }

    private func handleConfigChanged(previous: OsdConfig) {
        let positionOnly = isPositionOnlyChange(previous)
        if isDragSession {
            if positionOnly {
                applyConfigToBackends(dragging: true)
                return
            }
            isDragSession = false
            cancelDragPush()
        }
        OsdConfigStore.save(config)
        if !positionOnly {
            updateOverlaySummary()
            scheduleNotificationRefresh(immediate: false)
        }
        applyConfigToBackends()
        #if os(iOS)
        if !isApplyingRemote { scheduleDaemonPushIfNeeded() }
        #endif
        if previous.refreshHz != config.refreshHz {
            stopTimer()
            updateTimerState()
        } else if !positionOnly {
            updateTimerState()
        }
        #if os(macOS)
        if !positionOnly { macPanel?.updateMenu(config: config) }
        if !config.enabled { stopStoreIfNoMainWindow() }
        #endif
    }

    private func handleModeChange(_ mode: TelemetryMode) {
        #if os(iOS)
        if mode == .dual {
            evaluateBackend()
        } else {
            daemonInstalled = false
            if backend != .inAppCAContext {
                backend = .inAppCAContext
                lastNotice = "仅系统/模拟模式：使用 App 内 CAContext 悬浮窗"
                applyConfigToBackends()
                updateTimerState()
            }
        }
        #endif
    }

    private func handleConnectionChange(_ connection: DiagdConnectionState) {
        #if os(iOS)
        guard let store = store, store.mode == .dual else { return }
        if connection == .online, backend != .daemon { evaluateBackend() }
        #endif
    }

    private func reloadExternalConfig() {
        guard let saved = OsdConfigStore.load(), saved != config else { return }
        isApplyingRemote = true
        config = saved
        isApplyingRemote = false
        #if os(iOS)
        scheduleDaemonPushIfNeeded()
        #endif
    }

    func applyRemoteConfig(_ remote: OsdConfig) {
        var merged = remote
        merged.notifyControlEnabled = config.notifyControlEnabled
        merged.macClickThrough = config.macClickThrough
        if merged != config {
            isApplyingRemote = true
            config = merged
            isApplyingRemote = false
        } else {
            OsdConfigStore.save(merged)
        }
    }

    // MARK: Overlay summary / on-demand timer (P0-5)
    private func updateOverlaySummary() {
        let snapshot = store?.snapshot ?? .empty
        let metrics = store.map { OsdSystemMetrics(system: $0.system) } ?? OsdSystemMetrics()
        let summary = OsdSummaryFormatter.formatLines(config: config, snapshot: snapshot,
                                                      systemMetrics: metrics)
        if summary != overlaySummary {
            overlaySummary = summary
            #if os(macOS)
            macPanel?.updatePanel(config: config, summary: summary)
            #endif
        }
    }

    /// Tick only while enabled and the App itself renders (`.inAppCAContext` / `.macOSPanel`). With
    /// `.daemon` the 24/7 dagu-osd draws; only the control page's live preview needs ticks.
    private var needsTickTimer: Bool {
        guard isStarted, config.enabled else { return false }
        switch backend {
        case .inAppCAContext, .macOSPanel: return true
        case .daemon: return controlPageVisible
        }
    }

    func updateTimerState() {
        guard needsTickTimer else {
            stopTimer()
            return
        }
        guard tickTimer == nil else { return }
        let interval = 1.0 / Double(OsdConfig.clampRefreshHz(config.refreshHz))
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }
    private func stopTimer() { tickTimer?.invalidate(); tickTimer = nil }

    private func tick() {
        guard isStarted else { return }
        let orientation = readOrientation()
        if orientation != currentOrientation { currentOrientation = orientation }
        updateOverlaySummary()
        guard config.enabled else { return }
        #if os(iOS)
        if backend == .inAppCAContext { renderInAppOverlay() }
        #endif
    }

    // MARK: Orientation / backend application

    /// Orientation actually used for rendering (`followRotation == false` freezes portrait).
    public var displayOrientation: OsdOrientation {
        config.followRotation ? currentOrientation : .portrait
    }

    private func readOrientation() -> OsdOrientation {
        #if os(iOS)
        return OsdIOSOverlayController.readOrientation(store: store)
        #else
        return .portrait
        #endif
    }

    func applyConfigToBackends(dragging: Bool = false) {
        #if os(macOS)
        macPanel?.updatePanel(config: config, summary: overlaySummary)
        #elseif os(iOS)
        if dragging, backend == .daemon {
            requestDragDaemonPush()
            return
        }
        if backend == .inAppCAContext, config.enabled {
            renderInAppOverlay()
        } else {
            iosOverlay.invalidate()
        }
        #endif
    }

    // MARK: Notifications (logic lives in OsdNotificationBridge)

    private func refreshNotificationAuthorization() {
        Task { await OsdNotificationBridge.shared.refreshAuthorization() }
    }
    private func scheduleNotificationRefresh(immediate: Bool) {
        OsdNotificationBridge.shared.scheduleRefresh(config: config, summary: overlaySummary,
                                                     immediate: immediate)
    }
    public func sendNotificationNow() {
        Task { [weak self] in
            guard let self = self else { return }
            await OsdNotificationBridge.shared.sendManualCard(config: self.config,
                                                              summary: self.overlaySummary)
        }
    }

    // MARK: iPadOS backend selection + daemon sync
    #if os(iOS)
    private func renderInAppOverlay() {
        guard config.enabled, backend == .inAppCAContext else {
            iosOverlay.invalidate()
            return
        }
        let ok = iosOverlay.render(config: config, summary: overlaySummary, orientation: displayOrientation)
        if !ok, lastNotice != Self.caContextFailureNotice { lastNotice = Self.caContextFailureNotice }
    }

    private func evaluateBackend() {
        guard let store = store else { return }
        guard store.mode == .dual else {
            daemonInstalled = false
            if backend != .inAppCAContext {
                backend = .inAppCAContext
                applyConfigToBackends()
                updateTimerState()
            }
            return
        }
        guard !daemonSyncInFlight else { return }
        daemonSyncInFlight = true
        Task { [weak self] in
            await self?.syncWithDaemon()
            self?.daemonSyncInFlight = false
        }
    }

    #else
    private func cancelDragPush() {}
    #endif

    #if os(macOS)
    /// Closing the main window stops the store unless the floating panel is still on.
    private func stopStoreIfNoMainWindow() {
        guard !config.enabled, let store = store else { return }
        if (macPanel?.hasVisibleMainWindow ?? false) == false { store.stop() }
    }
    #endif
}
