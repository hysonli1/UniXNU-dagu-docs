// DaguDiag v3 — OSD notification bridge (control-plane only, zero platform UI code).
//
// Owns the single `UNUserNotificationCenterDelegate`, registers the `DAGU_OSD_CTRL`
// category + "关闭悬浮窗 / 切换样式 / 打开控制页" actions and delivers the one live
// quick-control card (`org.unixnu.dagudiag.osd`). Shared by the engine and the notification
// action handler (also before the engine exists); the CoreTests host build does not compile it.

import Foundation
import UserNotifications

#if os(macOS)
import AppKit
#endif

// MARK: - Notification names

public extension Notification.Name {
    /// Posted when the notification "打开控制页" action (or a card tap) asks the UI to show `.osd`.
    static let osdOpenControlPage = Notification.Name("org.unixnu.dagudiag.osd.openControlPage")
    /// Posted when a notification action changed the persisted config without an engine.
    static let osdConfigExternallyChanged = Notification.Name("org.unixnu.dagudiag.osd.configExternallyChanged")
}

// MARK: - Bridge

/// Single `UNUserNotificationCenterDelegate` + card delivery for the OSD quick-control card.
/// Kept free of actor isolation so the SDK delegate methods stay warning-free; engine work hops
/// to the main actor with `Task { @MainActor in ... }`.
public final class OsdNotificationBridge: NSObject, UNUserNotificationCenterDelegate {
    public static let shared = OsdNotificationBridge()

    /// The live engine (weak). Set from `OsdEngine.init` on the main actor.
    weak var engine: OsdEngine?
    private var installed = false
    private var refreshTask: Task<Void, Never>?

    /// Register the category, actions and delegate. Idempotent.
    public func install() {
        guard !installed else { return }
        installed = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let toggle = UNNotificationAction(identifier: OsdNotificationContract.toggleAction,
                                          title: OsdNotificationContract.toggleTitle,
                                          options: [])
        let cycle = UNNotificationAction(identifier: OsdNotificationContract.cyclePresetAction,
                                         title: OsdNotificationContract.cyclePresetTitle,
                                         options: [])
        let open = UNNotificationAction(identifier: OsdNotificationContract.openAction,
                                        title: OsdNotificationContract.openTitle,
                                        options: [.foreground])
        let category = UNNotificationCategory(identifier: OsdNotificationContract.categoryID,
                                              actions: [toggle, cycle, open],
                                              intentIdentifiers: [],
                                              options: [])
        center.setNotificationCategories([category])
    }

    // MARK: UNUserNotificationCenterDelegate

    public func userNotificationCenter(_ center: UNUserNotificationCenter,
                                       willPresent notification: UNNotification,
                                       withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // Keep the card quiet: deliver to Notification Center's list (no banner/sound spam while
        // the app is foreground and the user is adjusting sliders).
        completionHandler([.list])
    }

    public func userNotificationCenter(_ center: UNUserNotificationCenter,
                                       didReceive response: UNNotificationResponse,
                                       withCompletionHandler completionHandler: @escaping () -> Void) {
        let action: String?
        switch response.actionIdentifier {
        case OsdNotificationContract.toggleAction,
             OsdNotificationContract.cyclePresetAction,
             OsdNotificationContract.openAction:
            action = response.actionIdentifier
        case UNNotificationDefaultActionIdentifier:
            action = OsdNotificationContract.openAction
        default:
            action = nil
        }
        guard let action = action else {
            completionHandler()
            return
        }
        Task { @MainActor [weak self] in
            if let self = self, self.engine != nil {
                self.handleAction(action)
            } else {
                // Background launch before the engine exists: apply to persisted config so the
                // engine picks it up as soon as it is created.
                switch action {
                case OsdNotificationContract.toggleAction, OsdNotificationContract.cyclePresetAction:
                    OsdConfigStore.applyNotificationAction(action)
                    NotificationCenter.default.post(name: .osdConfigExternallyChanged, object: nil)
                case OsdNotificationContract.openAction:
                    NotificationCenter.default.post(name: .osdOpenControlPage, object: nil)
                default:
                    break
                }
            }
            OsdNotificationBridge.activateAppIfNeeded()
            completionHandler()
        }
    }

    /// Engine entry point for notification actions (toggle / cycle preset / open control page).
    @MainActor
    private func handleAction(_ identifier: String) {
        guard let engine = engine else { return }
        switch identifier {
        case OsdNotificationContract.toggleAction:
            engine.setEnabled(false)
            UNUserNotificationCenter.current()
                .removeDeliveredNotifications(withIdentifiers: [OsdNotificationContract.notificationID])
        case OsdNotificationContract.cyclePresetAction:
            engine.cyclePreset()
            engine.setNotice("悬浮窗样式：\(engine.config.preset.title)")
        case OsdNotificationContract.openAction:
            engine.requestOpenControlPage()
        default:
            break
        }
    }

    // MARK: Authorization

    /// Refresh the engine's `notificationAuthorized` flag.
    @MainActor
    func refreshAuthorization() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        engine?.setNotificationAuthorized(Self.isAuthorized(settings.authorizationStatus))
    }

    /// Request notification permission if undetermined; returns whether delivery is allowed.
    @MainActor
    private func ensureNotificationAuthorization(manual: Bool = false) async -> Bool {
        let center = UNUserNotificationCenter.current()
        var settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            do {
                _ = try await center.requestAuthorization(options: [.alert])
            } catch {
                engine?.setNotice("通知授权失败: \(error.localizedDescription)")
            }
            settings = await center.notificationSettings()
        }
        let authorized = Self.isAuthorized(settings.authorizationStatus)
        engine?.setNotificationAuthorized(authorized)
        if !authorized, settings.authorizationStatus == .denied, manual || engine?.config.enabled == true {
            engine?.setNotice("通知权限未授权：请在系统设置中允许 DaguDiag 发送通知")
        }
        return authorized
    }

    private static func isAuthorized(_ status: UNAuthorizationStatus) -> Bool {
        status == .authorized || status == .provisional
    }

    // MARK: Card delivery

    /// Debounced card refresh so dragging sliders does not re-post every tick.
    @MainActor
    func scheduleRefresh(config: OsdConfig, summary: OsdSummary, immediate: Bool) {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            if !immediate {
                do {
                    try await Task.sleep(nanoseconds: 400_000_000)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self = self else { return }
            await self.refreshControlCard(config: config, summary: summary)
        }
    }

    /// Keep the single control card in sync with `config.enabled` / `notifyControlEnabled`.
    @MainActor
    func refreshControlCard(config: OsdConfig, summary: OsdSummary) async {
        let center = UNUserNotificationCenter.current()
        let identifier = OsdNotificationContract.notificationID
        guard config.enabled, config.notifyControlEnabled else {
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
            return
        }
        guard await ensureNotificationAuthorization() else { return }
        let content = UNMutableNotificationContent()
        content.title = OsdNotificationContract.runningTitle
        content.subtitle = OsdSummaryFormatter.subtitle(config: config)
        content.body = summary.notificationText
        content.categoryIdentifier = OsdNotificationContract.categoryID
        content.threadIdentifier = "org.unixnu.dagudiag.osd"
        content.sound = nil
        await deliver(content, identifier: identifier, center: center)
    }

    /// Manual "立即发通知" button: requests permission and pushes/refreshes the card even when the
    /// overlay is currently off (so the notification entry can be tested at any time).
    @MainActor
    func sendManualCard(config: OsdConfig, summary: OsdSummary) async {
        let center = UNUserNotificationCenter.current()
        let identifier = OsdNotificationContract.notificationID
        guard await ensureNotificationAuthorization(manual: true) else { return }
        let content = UNMutableNotificationContent()
        if config.enabled {
            content.title = OsdNotificationContract.runningTitle
            content.subtitle = OsdSummaryFormatter.subtitle(config: config)
            content.body = summary.notificationText
        } else {
            content.title = OsdNotificationContract.stoppedTitle
            content.subtitle = OsdSummaryFormatter.subtitle(config: config)
            content.body = "打开控制页开启悬浮窗，即可获得通知栏快捷控制卡片。"
        }
        content.categoryIdentifier = OsdNotificationContract.categoryID
        content.threadIdentifier = "org.unixnu.dagudiag.osd"
        content.sound = nil
        let delivered = await deliver(content, identifier: identifier, center: center)
        if delivered { engine?.setNotice("已推送/刷新通知栏快捷卡片") }
    }

    @MainActor
    @discardableResult
    private func deliver(_ content: UNMutableNotificationContent,
                        identifier: String,
                        center: UNUserNotificationCenter) async -> Bool {
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
        do {
            try await center.add(request)
            return true
        } catch {
            engine?.setNotice("通知栏快捷卡片投递失败: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: App activation

    @MainActor
    private static func activateAppIfNeeded() {
        #if os(macOS)
        NSApp.activate()
        #endif
    }
}
