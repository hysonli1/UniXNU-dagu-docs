// DaguDiag v3 — telemetry store: selectable 1–20 Hz dagu-diagd polling, auto CPU DETAIL mask, offline fallback
// to SystemProbe, and a single three-state `TelemetryMode` (dual / systemOnly / mock).
//
// Transport is injected so host tests can exercise the online / offline / mock paths without a
// network. Every read-side helper returns "—" (or nil) when the hardware value is missing; it is
// never invented. `SystemProbe` only fills CPU load (and on iOS battery level/state) when the
// corresponding dagu-diagd node is absent. In `.systemOnly` mode `dagu-diagd` HTTP is disabled
// entirely (no fetch, no POST) and only the pure system probe is sampled.

import Foundation
import Combine

// MARK: - Transport

public protocol DiagdTransport {
    func fetch(path: String) async throws -> Data
    func post(path: String, body: Data) async throws -> Data
}

public struct URLSessionDiagdTransport: DiagdTransport {
    public let baseURL: String

    public init(baseURL: String = DaguAPI.defaultBaseURL) {
        self.baseURL = baseURL
    }

    public func fetch(path: String) async throws -> Data {
        let url = try DaguAPI.endpointURL(base: baseURL, path: path)
        return try await DaguAPI.getData(url: url, timeout: 1.5)
    }

    public func post(path: String, body: Data) async throws -> Data {
        let request = try DaguAPI.makePOSTRequest(baseURLString: baseURL, path: path, body: body)
        let data = try await DaguAPI.perform(request)
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let ok = object["ok"] as? Bool, !ok {
            throw DaguAPIError.server(object["error"] as? String ?? "\(path): ok=false")
        }
        return data
    }
}

// MARK: - Data mode

/// Single source of truth for the top-bar data modes.
/// - `dual`: system API + kernel TCP (`dagu-diagd`)
/// - `systemOnly`: system API only; kernel `dagu-diagd` HTTP is disabled
/// - `mock`: offline SM8250 preview
public enum TelemetryMode: String, CaseIterable, Identifiable, Equatable {
    case dual
    case systemOnly
    case mock

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .dual: return "双轨"
        case .systemOnly: return "仅系统"
        case .mock: return "模拟"
        }
    }
}

// MARK: - Refresh rate

/// User-selectable sampling cadence for the main screen store: 1 Hz up to 20 Hz.
public enum TelemetryRefreshRate: Int, CaseIterable, Identifiable, Codable, Sendable {
    case ms1000 = 1000
    case ms500 = 500
    case ms200 = 200
    case ms100 = 100
    case ms50 = 50

    /// UserDefaults key storing the raw millisecond interval.
    public static let defaultsKey = "dagudiag.telemetry.refreshRateMs"

    public var id: Int { rawValue }

    public var hz: Int { 1000 / rawValue }

    public var nanoseconds: UInt64 { UInt64(rawValue) * 1_000_000 }

    /// Compact interval text used by the toolbar menu: "1s" / "500ms" / "200ms" / "100ms" / "50ms".
    public var shortLabel: String {
        rawValue % 1000 == 0 ? "\(rawValue / 1000)s" : "\(rawValue)ms"
    }

    /// Menu row text, e.g. "50ms (20Hz)".
    public var menuLabel: String { "\(shortLabel) (\(hz)Hz)" }

    /// Snap an arbitrary persisted millisecond value to the closest supported tier.
    public static func nearest(ms: Int) -> TelemetryRefreshRate {
        allCases.min { abs($0.rawValue - ms) < abs($1.rawValue - ms) } ?? .ms1000
    }
}

// MARK: - Connection state

public enum DiagdConnectionState: Equatable {
    case connecting
    case online
    case offlineFallback
    case systemOnly
    case mock

    public var title: String {
        switch self {
        case .connecting: return "连接中"
        case .online: return "在线"
        case .offlineFallback: return "离线·降级"
        case .systemOnly: return "仅系统"
        case .mock: return "模拟数据"
        }
    }
}

// MARK: - Store

@MainActor
public final class TelemetryStore: ObservableObject {
    @Published public private(set) var connection: DiagdConnectionState = .connecting
    @Published public private(set) var snapshot: NodeSnapshot = .empty
    @Published public private(set) var catalog: [NodeCatalogEntry] = []
    @Published public private(set) var masks: [String: Int] = [:]
    /// True only while `masks` reflects a successful `GET /api/mask` (or the mock catalog).
    @Published public private(set) var masksLoaded = false
    @Published public private(set) var system: SystemProbe.Snapshot = SystemProbe.Snapshot()
    @Published public private(set) var lastError: String?
    @Published public private(set) var lastSuccessAt: Date?
    @Published public private(set) var lastActionMessage: String?
    /// Bumped on every refresh; views can observe any @Published change, tick makes it explicit.
    @Published public private(set) var tick = 0

    /// Top-bar data mode. Switching drives the transport gate immediately:
    /// `.systemOnly` cancels kernel polling and never issues a `dagu-diagd` HTTP request.
    @Published public var mode: TelemetryMode = .dual {
        didSet {
            guard oldValue != mode else { return }
            applyModeChange(to: mode)
        }
    }

    /// Sampling cadence for the regular poll loop. Changing it at runtime persists the choice and,
    /// while the store is running, cancels the current sleep and restarts polling immediately so the
    /// new interval takes effect on the next tick instead of after the old one elapses.
    @Published public var refreshRate: TelemetryRefreshRate {
        didSet {
            guard oldValue != refreshRate else { return }
            preferences?.set(refreshRate.rawValue, forKey: TelemetryRefreshRate.defaultsKey)
            guard shouldRun else { return }
            pollTask?.cancel()
            pollTask = nil
            startPollingIfNeeded()
        }
    }

    /// Backwards-compatible one-switch mock property expressed in terms of `mode`.
    public var useMockData: Bool {
        get { mode == .mock }
        set {
            if newValue {
                mode = .mock
            } else if mode == .mock {
                mode = .dual
            }
        }
    }

    public let baseURL: String
    private let transport: DiagdTransport
    /// Persistence target for `refreshRate`; nil means "do not read or write any defaults".
    private let preferences: UserDefaults?
    private let probe = SystemProbe()
    private var pollTask: Task<Void, Never>?
    private var shouldRun = false
    /// Auto POST `/api/mask {"group":"cpu","mask":3}` is armed once per connection.
    private var cpuDetailArmed = false
    /// `systemUptime` of the last `/api/mask` sync attempt; nil forces an immediate sync. A real-time
    /// throttle (>= 10 s) keeps the 20 Hz tier from hammering `/api/mask`.
    private var lastMaskSyncUptime: TimeInterval?
    /// True once `/api/list` was fetched for the current connection, even if it legitimately
    /// returned an empty catalog; cleared on mode switches alongside `catalog`.
    private var catalogLoaded = false
    /// Bumped on every mode switch; stale in-flight polls compare against it and drop their result.
    private var modeEpoch = 0

    public init(baseURL: String = DaguAPI.defaultBaseURL,
                transport: DiagdTransport? = nil,
                defaults: UserDefaults? = nil,
                persistRefreshRate: Bool = false) {
        self.baseURL = baseURL
        self.transport = transport ?? URLSessionDiagdTransport(baseURL: baseURL)
        // Unit tests must never read or write the host's UserDefaults.standard: persistence only
        // turns on when the app opts in, or when the caller injects an explicit defaults suite.
        let storage = persistRefreshRate ? (defaults ?? .standard) : defaults
        self.preferences = storage
        let storedMs = storage?.integer(forKey: TelemetryRefreshRate.defaultsKey) ?? 0
        self.refreshRate = storedMs > 0 ? TelemetryRefreshRate.nearest(ms: storedMs) : .ms1000
        self.system = probe.sample()
    }

    // MARK: Lifecycle

    public func start() {
        shouldRun = true
        switch mode {
        case .mock: tickMock()
        case .systemOnly: tickSystemOnly()
        case .dual: break
        }
        startPollingIfNeeded()
    }

    public func stop() {
        shouldRun = false
        pollTask?.cancel()
        pollTask = nil
    }

    private func startPollingIfNeeded() {
        guard shouldRun, pollTask == nil else { return }
        pollTask = Task { [weak self] in
            await self?.pollLoop()
        }
    }

    private func pollLoop() async {
        while !Task.isCancelled {
            switch mode {
            case .mock:
                tickMock()
            case .systemOnly:
                // Pure system API: dagu-diagd is never contacted in this mode.
                tickSystemOnly()
            case .dual:
                _ = await refreshOnce()
            }
            if Task.isCancelled { break }
            // Online / systemOnly / mock follow the selected cadence (1 Hz … 20 Hz); offline
            // fallback keeps the 3 s retry backoff.
            let nanoseconds: UInt64 = (mode == .systemOnly || mode == .mock || connection == .online)
                ? refreshRate.nanoseconds : 3_000_000_000
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                break
            }
        }
    }

    /// Manual refresh from the toolbar; in mock mode it advances the simulated samples.
    public func refreshNow() async {
        switch mode {
        case .mock:
            tickMock()
        case .systemOnly:
            tickSystemOnly()
        case .dual:
            _ = await refreshDual(forceCatalogAndMask: true)
        }
    }

    // MARK: Polling

    /// One regular poll cycle. Every tick fetches `/api/nodes`; `/api/list` (the catalog) is only
    /// fetched when it is still empty (first connect / after a mode switch) and `/api/mask` is
    /// re-synced at most every 10 seconds of real time (or when forced). The auto
    /// `/api/mask` cpu DETAIL POST is armed once per connection. `refreshNow()` forces catalog
    /// and mask, while `refreshOnce()` keeps the regular throttled schedule.
    /// Any transport/decoding failure degrades to `SystemProbe`; returns false so the loop backs off.
    @discardableResult
    public func refreshOnce() async -> Bool {
        switch mode {
        case .mock:
            tickMock()
            return true
        case .systemOnly:
            tickSystemOnly()
            return false
        case .dual:
            return await refreshDual(forceCatalogAndMask: false)
        }
    }

    /// Dual-track poll: `/api/nodes` every tick, `/api/list` only on first connect / after a mode
    /// switch / `forceCatalogAndMask`, `/api/mask` on first load, at most every 10 seconds of real
    /// time or when forced, plus the auto CPU DETAIL mask POST once per connection.
    /// Every await is re-checked against the mode epoch so a response that lands after a mode
    /// switch is discarded instead of publishing kernel data into `systemOnly` / `mock`.
    private func refreshDual(forceCatalogAndMask: Bool = false) async -> Bool {
        let epoch = modeEpoch
        do {
            let nodesData = try await transport.fetch(path: "/api/nodes")
            guard mode == .dual, modeEpoch == epoch else { return false }
            let newSnapshot = try DiagdDecoder.decodeNodes(nodesData)
            // P0-4: `/api/list` is static for a connection. Fetch and decode it only when the
            // catalog is empty (first connect, or after a mode switch cleared it) or when the
            // caller explicitly forces a full refresh; the regular tick never re-parses it.
            var fetchedCatalog: [NodeCatalogEntry]?
            if forceCatalogAndMask || !catalogLoaded || catalog.isEmpty {
                let listData = try await transport.fetch(path: "/api/list")
                guard mode == .dual, modeEpoch == epoch else { return false }
                fetchedCatalog = try DiagdDecoder.decodeCatalog(listData)
                catalogLoaded = true
            }

            if !cpuDetailArmed {
                do {
                    let body = try DaguAPI.maskBody(group: "cpu", mask: 3)
                    _ = try await transport.post(path: "/api/mask", body: body)
                    guard mode == .dual, modeEpoch == epoch else { return false }
                    cpuDetailArmed = true
                    lastActionMessage = "已自动打开 cpu DETAIL（mask=3）"
                } catch {
                    guard mode == .dual, modeEpoch == epoch else { return false }
                    lastActionMessage = "自动打开 cpu DETAIL 失败: \(error.localizedDescription)"
                }
            }
            // P0-4: sync `/api/mask` at most once every 10 seconds of real time, on a forced
            // refresh, and on the first connect / after offline or a mode switch (both reset
            // `lastMaskSyncUptime` to nil). The tick rate can be as high as 20 Hz, so tick counts
            // are not a time base. The timestamp is recorded when the sync is attempted: a failing
            // mask endpoint is retried on the same 10 s cadence instead of every tick.
            let maskSyncNow = ProcessInfo.processInfo.systemUptime
            let maskSyncDue = lastMaskSyncUptime.map { maskSyncNow - $0 >= 10.0 } ?? true
            let shouldSyncMasks = forceCatalogAndMask || maskSyncDue
            var newMasks = masks
            var newMasksLoaded = masksLoaded
            if shouldSyncMasks {
                lastMaskSyncUptime = maskSyncNow
                newMasksLoaded = false
                if let maskData = try? await transport.fetch(path: "/api/mask"),
                   let decoded = try? DiagdDecoder.decodeMasks(maskData) {
                    newMasks = decoded
                    newMasksLoaded = true
                }
                guard mode == .dual, modeEpoch == epoch else { return false }
            }
            guard mode == .dual, modeEpoch == epoch else { return false }

            // Only publish collections that actually changed so identical 1 Hz data never
            // triggers a pointless SwiftUI redraw.
            if newSnapshot != snapshot { snapshot = newSnapshot }
            if let fetchedCatalog, fetchedCatalog != catalog { catalog = fetchedCatalog }
            if newMasks != masks { masks = newMasks }
            if newMasksLoaded != masksLoaded { masksLoaded = newMasksLoaded }
            connection = .online
            lastError = nil
            lastSuccessAt = Date()
            system = probe.sample()
            tick += 1
            return true
        } catch {
            // A cancelled / superseded poll must not mark the store offline.
            guard mode == .dual, modeEpoch == epoch else { return false }
            if Task.isCancelled { return false }
            cpuDetailArmed = false
            markOffline(error.localizedDescription)
            return false
        }
    }

    public func markOffline(_ message: String) {
        connection = .offlineFallback
        snapshot = .empty
        masksLoaded = false
        lastMaskSyncUptime = nil
        lastError = message
        system = probe.sample()
        tick += 1
    }

    // MARK: Mode switching

    private func applyModeChange(to newMode: TelemetryMode) {
        modeEpoch &+= 1
        cpuDetailArmed = false
        lastMaskSyncUptime = nil
        catalogLoaded = false
        // Restart the poll loop so an in-flight dagu-diagd request from the old mode is cancelled
        // and cannot publish after the switch.
        pollTask?.cancel()
        pollTask = nil
        switch newMode {
        case .systemOnly:
            snapshot = .empty
            catalog = []
            masks = [:]
            masksLoaded = false
            lastError = nil
            lastActionMessage = nil
            connection = .systemOnly
            system = probe.sample()
            tick += 1
        case .mock:
            tickMock()
            lastActionMessage = "离线模拟数据：SM8250 / Adreno 650 / Iris2 VPU"
        case .dual:
            snapshot = .empty
            catalog = []
            masks = [:]
            masksLoaded = false
            lastError = nil
            lastActionMessage = nil
            connection = .connecting
            system = probe.sample()
            tick += 1
        }
        startPollingIfNeeded()
    }

    /// System-only refresh: no HTTP, only the pure-system probe is sampled.
    private func tickSystemOnly() {
        snapshot = .empty
        catalog = []
        masks = [:]
        masksLoaded = false
        lastError = nil
        connection = .systemOnly
        system = probe.sample()
        tick += 1
    }

    // MARK: Mock mode

    private func tickMock() {
        let t = Double(tick) * 0.5
        snapshot = MockTelemetry.snapshot(t: t)
        catalog = MockTelemetry.catalog
        masks = ["cpu": 3, "gpu": 3, "sensor": 3, "perf": 3]
        masksLoaded = true
        system = MockTelemetry.system(t: t)
        connection = .mock
        lastError = nil
        tick += 1
    }

    // MARK: Read helpers (missing -> "—" / nil)

    public func text(_ path: String) -> String {
        snapshot.raw(path) ?? "—"
    }

    public func number(_ path: String) -> Double? {
        snapshot.number(path)
    }

    public func firstText(_ paths: [String]) -> String? {
        for path in paths {
            if let value = snapshot.raw(path) { return value }
        }
        return nil
    }

    public func firstNumber(_ paths: [String]) -> Double? {
        for path in paths {
            if let value = snapshot.number(path) { return value }
        }
        return nil
    }

    public static func format(_ value: Double?, decimals: Int = 0) -> String {
        guard let value = value, value.isFinite else { return "—" }
        return String(format: "%.\(decimals)f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    /// CPU load: dagu-diagd `cpu.N.busy_pct`, falling back to SystemProbe Mach sampling.
    public func cpuLoad(core: Int) -> Double? {
        if let value = number("cpu.\(core).busy_pct") { return value }
        guard core >= 0, core < system.cpuLoads.count else { return nil }
        return system.cpuLoads[core]
    }

    /// Per-core TSENS in mC -> °C; falls back to the zone node `sensor.tsens.cpu`.
    public func cpuTemperature(core: Int) -> Double? {
        if let value = number("sensor.tsens.cpu\(core)") ?? number("sensor.tsens.cpu") {
            return value / 1000
        }
        return nil
    }

    public func gpuTemperature() -> Double? {
        number("sensor.tsens.gpu").map { $0 / 1000 }
    }

    public func videoTemperature() -> Double? {
        number("sensor.tsens.video").map { $0 / 1000 }
    }

    public func batteryPercent() -> Double? {
        if let value = firstNumber(["power.battery.soc", "power.soc", "battery.soc"]) {
            return value
        }
        return system.batteryPercent.map(Double.init)
    }

    public func batteryVoltageMV() -> Double? {
        firstNumber(["power.battery.voltage_mv", "power.voltage_mv", "battery.voltage_mv"])
    }

    public func batteryCurrentMA() -> Double? {
        firstNumber(["power.battery.current_ma", "power.current_ma", "battery.current_ma"])
    }

    /// `power.battery.temp_deci_c` is the authoritative 0.1 °C node; `power.temp_c` is already °C;
    /// `sensor.adc.chg_temp` is mC.
    public func batteryTemperature() -> Double? {
        if let value = number("power.battery.temp_deci_c") { return value / 10 }
        if let value = number("power.temp_c") { return value }
        if let value = number("sensor.adc.chg_temp") { return value / 1000 }
        return nil
    }

    public func chargingICLMA() -> Double? {
        firstNumber(["power.charging.icl_ma", "charging.icl_ma"])
    }

    public func chargingFCCMA() -> Double? {
        firstNumber(["power.charging.fcc_ma", "charging.fcc_ma"])
    }

    /// Direct-charge pump active count (`0` off, `1` single-pump, `2` dual-pump).
    public func cpActivePumps() -> Int {
        Int(number("power.cp.active") ?? 0)
    }

    public func cpVbusMV() -> Double? {
        number("power.cp.vbus_mv")
    }

    public func cpIbusMA() -> Double? {
        number("power.cp.ibus_ma")
    }

    /// Live USB direct-charge input power in W (`VBUS * IBUS`) when CP is switching.
    public func cpInputWatts() -> Double? {
        guard cpActivePumps() > 0, let mw = number("power.cp.input_mw"), mw > 0 else { return nil }
        return mw / 1000.0
    }

    public func batteryStateText() -> String {
        let pumps = cpActivePumps()
        if pumps >= 2 { return "快充中（双泵）" }
        if pumps == 1 { return "快充中（单泵）" }
        if let state = system.batteryState { return state }
        if let chg = number("power.pmic.charging"), chg > 0 { return "充电中" }
        if let soc = batteryPercent(), soc >= 100 { return "已充满" }
        if let cur = batteryCurrentMA(), cur < -50 { return "放电中" }
        return "—"
    }

    public func displayRefreshRate() -> Double? {
        firstNumber(["disp.panel.hz"])
    }

    /// Real presented frames per second from the kernel retire path (`disp.fps`).
    public func presentedFPS() -> Double? {
        number("disp.fps")
    }

    /// Average presented frame time in milliseconds (`disp.frame_us` is µs).
    public func displayFrameMs() -> Double? {
        number("disp.frame_us").map { $0 / 1000.0 }
    }

    /// Source label shown on the overview page.
    public var sourceDescription: String {
        switch connection {
        case .online: return "dagu-diagd @ \(baseURL)"
        case .offlineFallback: return "系统 API 降级（dagu-diagd 不可达）"
        case .systemOnly: return "系统 API（仅系统模式，已停用内核 dagu-diagd）"
        case .mock: return "离线模拟数据（SM8250）"
        case .connecting: return "正在连接 dagu-diagd @ \(baseURL)"
        }
    }

    /// Host uptime from the system API. Mock data describes a different device, so it stays "—".
    public var systemUptimeText: String {
        guard mode != .mock else { return "—" }
        let seconds = Int(ProcessInfo.processInfo.systemUptime)
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        let minutes = (seconds % 3_600) / 60
        if days > 0 { return "\(days) 天 \(hours) 小时" }
        if hours > 0 { return "\(hours) 小时 \(minutes) 分" }
        return "\(minutes) 分"
    }

    // MARK: Mutations (all gated by DaguAPI.validatePOST)

    public func postNode(path: String, value: String) async -> Result<Data, DaguAPIError> {
        if mode == .systemOnly { return rejectInSystemOnly() }
        do {
            let body = try DaguAPI.nodeBody(path: path, value: value)
            if useMockData {
                snapshot.values[path] = value
                lastActionMessage = "模拟写入 \(path) = \(value)"
                tick += 1
                return .success(Data())
            }
            return await perform(path: "/api/node", body: body)
        } catch let error as DaguAPIError {
            lastActionMessage = error.errorDescription
            return .failure(error)
        } catch {
            let wrapped = DaguAPIError.network(error.localizedDescription)
            lastActionMessage = wrapped.errorDescription
            return .failure(wrapped)
        }
    }

    public func postMask(group: String, mask: Int) async -> Result<Data, DaguAPIError> {
        if mode == .systemOnly { return rejectInSystemOnly() }
        do {
            let body = try DaguAPI.maskBody(group: group, mask: mask)
            if useMockData {
                masks[group] = mask
                masksLoaded = true
                lastActionMessage = "模拟 mask：\(group) = \(mask)"
                tick += 1
                return .success(Data())
            }
            cpuDetailArmed = true
            return await perform(path: "/api/mask", body: body)
        } catch let error as DaguAPIError {
            lastActionMessage = error.errorDescription
            return .failure(error)
        } catch {
            let wrapped = DaguAPIError.network(error.localizedDescription)
            lastActionMessage = wrapped.errorDescription
            return .failure(wrapped)
        }
    }

    /// Flip one mask bit (BASIC=1 / DETAIL=2 / DEBUG=4) keeping the other bits intact.
    public func setMaskBit(group: String, bit: Int, enabled: Bool) async {
        let current = masks[group] ?? 0
        let next = (enabled ? (current | bit) : (current & ~bit)) & 0xFF
        _ = await postMask(group: group, mask: next)
    }

    private func perform(path: String, body: Data) async -> Result<Data, DaguAPIError> {
        if mode == .systemOnly { return rejectInSystemOnly() }
        let epoch = modeEpoch
        do {
            let data = try await transport.post(path: path, body: body)
            guard mode == .dual, modeEpoch == epoch else {
                let error = DaguAPIError.network("模式已切换，请求结果已丢弃")
                lastActionMessage = error.errorDescription
                return .failure(error)
            }
            lastActionMessage = "已执行 POST \(path)"
            if path == "/api/mask", let decoded = try? DiagdDecoder.decodeMasks(data) {
                masks = decoded
                masksLoaded = true
            }
            _ = await refreshOnce()
            return .success(data)
        } catch let error as DaguAPIError {
            lastActionMessage = error.errorDescription
            return .failure(error)
        } catch {
            let wrapped = DaguAPIError.network(error.localizedDescription)
            lastActionMessage = wrapped.errorDescription
            return .failure(wrapped)
        }
    }

    /// Reject a kernel write in system-only mode without touching the transport.
    private func rejectInSystemOnly() -> Result<Data, DaguAPIError> {
        let error = DaguAPIError.network("当前为仅系统模式，已停用内核 dagu-diagd，拒绝发送请求")
        lastActionMessage = error.errorDescription
        return .failure(error)
    }
}
