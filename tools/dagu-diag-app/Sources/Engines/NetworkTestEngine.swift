// DaguDiag v3 — Phase 2 network / Bluetooth engine.
//
// NWPathMonitor (connectivity + interface type + expensive/constrained/IPv4/IPv6),
// POSIX getifaddrs (UP interfaces and their IPv4 / IPv6 addresses),
// NWConnection TCP handshake probe (3 s timeout, most recent 5 results),
// CoreBluetooth CBCentralManager (adapter state + passive BLE advertisement scan, RSSI sorted).
//
// All driver objects own their system resources and stop them in their own deinit; the page
// still calls `stopAll()` from onDisappear to cancel the path monitor, the active TCP probe and
// any BLE scan immediately.

import Foundation
import Combine
import Network
import CoreBluetooth
import Darwin

// MARK: - Value types

public enum NetworkPathState: Equatable {
    case checking
    case connected
    case disconnected
    case requiresConnection

    public var title: String {
        switch self {
        case .checking: return "检测中"
        case .connected: return "已连接"
        case .disconnected: return "未连接"
        case .requiresConnection: return "需连接"
        }
    }
}

public enum BluetoothAdapterState: Equatable {
    case unknown
    case resetting
    case unsupported
    case unauthorized
    case poweredOff
    case poweredOn

    public var title: String {
        switch self {
        case .unknown: return "未知"
        case .resetting: return "重置中"
        case .unsupported: return "不支持"
        case .unauthorized: return "未授权"
        case .poweredOff: return "已关闭"
        case .poweredOn: return "已开启"
        }
    }
}

public struct NetworkInterfaceInfo: Identifiable, Equatable {
    public let name: String
    public var ipv4: [String]
    public var ipv6: [String]

    public var id: String { name }

    public init(name: String, ipv4: [String] = [], ipv6: [String] = []) {
        self.name = name
        self.ipv4 = ipv4
        self.ipv6 = ipv6
    }
}

public struct BLEDeviceInfo: Identifiable, Equatable {
    public let id: UUID
    public var name: String
    /// RSSI in dBm; nil when CoreBluetooth reports 127 (unavailable).
    public var rssi: Int?

    public init(id: UUID, name: String = "", rssi: Int? = nil) {
        self.id = id
        self.name = name
        self.rssi = rssi
    }

    public var displayName: String { name.isEmpty ? "未命名" : name }
    public var uuidPrefix: String { String(id.uuidString.prefix(8)) }
}

public struct TCPProbeResult: Identifiable, Equatable {
    public let id: UUID
    public let target: String
    public let success: Bool
    public let rttMs: Double?
    public let error: String?
    public let timestamp: Date

    public init(id: UUID = UUID(), target: String, success: Bool, rttMs: Double?,
                error: String?, timestamp: Date = Date()) {
        self.id = id
        self.target = target
        self.success = success
        self.rttMs = rttMs
        self.error = error
        self.timestamp = timestamp
    }
}

// MARK: - Drivers (non-actor objects that own system resources)

private struct PathUpdate {
    let status: NWPath.Status
    let usesWiFi: Bool
    let usesWired: Bool
    let usesCellular: Bool
    let usesLoopback: Bool
    let usesOther: Bool
    let isExpensive: Bool
    let isConstrained: Bool
    let supportsIPv4: Bool
    let supportsIPv6: Bool
}

private final class PathMonitorDriver: @unchecked Sendable {
    let id = UUID()
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "org.unixnu.dagudiag.path-monitor")
    var onUpdate: ((PathUpdate) -> Void)?

    func start() {
        monitor.pathUpdateHandler = { [weak self] path in
            let update = PathUpdate(
                status: path.status,
                usesWiFi: path.usesInterfaceType(.wifi),
                usesWired: path.usesInterfaceType(.wiredEthernet),
                usesCellular: path.usesInterfaceType(.cellular),
                usesLoopback: path.usesInterfaceType(.loopback),
                usesOther: path.usesInterfaceType(.other),
                isExpensive: path.isExpensive,
                isConstrained: path.isConstrained,
                supportsIPv4: path.supportsIPv4,
                supportsIPv6: path.supportsIPv6
            )
            self?.onUpdate?(update)
        }
        monitor.start(queue: queue)
    }

    func stop() {
        monitor.pathUpdateHandler = nil
        monitor.cancel()
    }

    deinit { stop() }
}

private final class BluetoothDriver: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    let id = UUID()
    var onStateChange: ((CBManagerState) -> Void)?
    var onDiscover: ((UUID, String, Int?) -> Void)?
    private var central: CBCentralManager?

    func start() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionShowPowerAlertKey: true])
    }

    func beginScan() {
        guard let central, central.state == .poweredOn else { return }
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func stopScan() {
        central?.stopScan()
    }

    func stop() {
        central?.stopScan()
        central?.delegate = nil
        central = nil
    }

    deinit {
        central?.stopScan()
        central?.delegate = nil
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        onStateChange?(central.state)
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name: String
        if let localName, !localName.isEmpty {
            name = localName
        } else {
            name = peripheral.name ?? ""
        }
        let raw = RSSI.intValue
        // 127 means "RSSI not available" per CoreBluetooth.
        onDiscover?(peripheral.identifier, name, raw == 127 ? nil : raw)
    }
}

/// One TCP handshake attempt. All mutable state is confined to its private serial queue.
private final class TCPProbe: @unchecked Sendable {
    let id = UUID()
    private let target: String
    private let timeout: TimeInterval
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "org.unixnu.dagudiag.tcp-probe")
    private let startTime = DispatchTime.now()
    private let completion: (TCPProbeResult) -> Void
    private var finished = false
    private var timeoutItem: DispatchWorkItem?
    private var waitingReason: String?

    init(target: String, host: String, port: NWEndpoint.Port, timeout: TimeInterval,
         completion: @escaping (TCPProbeResult) -> Void) {
        self.target = target
        self.timeout = timeout
        self.completion = completion
        self.connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let now = DispatchTime.now().uptimeNanoseconds
                let elapsed = Double(now - self.startTime.uptimeNanoseconds) / 1_000_000.0
                self.finish(success: true, rttMs: elapsed, error: nil)
            case .failed(let error):
                self.finish(success: false, rttMs: nil, error: error.localizedDescription)
            case .waiting(let error):
                self.waitingReason = error.localizedDescription
            case .setup, .preparing, .cancelled:
                break
            @unknown default:
                break
            }
        }
        connection.start(queue: queue)
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.finished else { return }
            let seconds = Int(self.timeout)
            let reason = self.waitingReason.map { "连接超时（\(seconds) 秒）：\($0)" }
                ?? "连接超时（\(seconds) 秒）"
            self.finish(success: false, rttMs: nil, error: reason)
        }
        timeoutItem = item
        queue.asyncAfter(deadline: .now() + timeout, execute: item)
    }

    /// Stop without reporting a result (page teardown / a newer probe replaces this one).
    func cancel() {
        queue.async { [weak self] in
            guard let self, !self.finished else { return }
            self.finished = true
            self.timeoutItem?.cancel()
            self.timeoutItem = nil
            self.connection.stateUpdateHandler = nil
            self.connection.cancel()
        }
    }

    private func finish(success: Bool, rttMs: Double?, error: String?) {
        guard !finished else { return }
        finished = true
        timeoutItem?.cancel()
        timeoutItem = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        let result = TCPProbeResult(id: id, target: target, success: success,
                                    rttMs: rttMs, error: error, timestamp: Date())
        completion(result)
    }

    deinit {
        timeoutItem?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
    }
}

// MARK: - Engine

@MainActor
public final class NetworkTestEngine: ObservableObject {
    // MARK: Network path

    @Published public private(set) var pathState: NetworkPathState = .checking
    @Published public private(set) var activeInterfaceText = "—"
    @Published public private(set) var isExpensive = false
    @Published public private(set) var isConstrained = false
    @Published public private(set) var supportsIPv4 = false
    @Published public private(set) var supportsIPv6 = false

    public var isConnected: Bool { pathState == .connected }

    // MARK: Interfaces

    @Published public private(set) var interfaces: [NetworkInterfaceInfo] = []
    @Published public private(set) var interfacesUpdatedAt: Date?

    // MARK: TCP probe

    @Published public private(set) var isTestingTCP = false
    @Published public private(set) var currentTCPResult: TCPProbeResult?
    /// Newest first, capped at `tcpHistoryLimit`.
    @Published public private(set) var tcpHistory: [TCPProbeResult] = []
    @Published public private(set) var tcpMessage: String?

    public static let defaultTarget = "127.0.0.1:8766"
    public static let tcpTimeoutSeconds: TimeInterval = 3.0
    public static let tcpHistoryLimit = 5

    // MARK: Bluetooth

    @Published public private(set) var bluetoothStatus: BluetoothAdapterState = .unknown
    @Published public private(set) var isScanning = false
    @Published public private(set) var bleDevices: [BLEDeviceInfo] = []
    @Published public private(set) var bleMessage: String?

    // MARK: Private state

    private var pathDriver: PathMonitorDriver?
    private var bluetoothDriver: BluetoothDriver?
    private var activeProbe: TCPProbe?
    private var deviceMap: [UUID: BLEDeviceInfo] = [:]
    private var lastDevicePublish: TimeInterval = 0

    public init() {}

    deinit {
        pathDriver?.stop()
        bluetoothDriver?.stop()
        activeProbe?.cancel()
    }

    // MARK: Lifecycle

    /// Called from the page's onAppear. Idempotent.
    public func start() {
        if pathDriver == nil {
            pathState = .checking
            let driver = PathMonitorDriver()
            let token = driver.id
            driver.onUpdate = { [weak self] update in
                Task { @MainActor [weak self] in
                    guard let self, self.pathDriver?.id == token else { return }
                    self.applyPath(update)
                }
            }
            pathDriver = driver
            driver.start()
        }
        refreshInterfaces()
        ensureBluetooth()
    }

    /// Called from the page's onDisappear: cancel NWPathMonitor, NWConnection and BLE scanning.
    public func stopAll() {
        pathDriver?.stop()
        pathDriver = nil
        pathState = .checking
        activeInterfaceText = "—"
        isExpensive = false
        isConstrained = false
        supportsIPv4 = false
        supportsIPv6 = false

        activeProbe?.cancel()
        activeProbe = nil
        isTestingTCP = false
        tcpMessage = nil

        bluetoothDriver?.stopScan()
        bluetoothDriver?.stop()
        bluetoothDriver = nil
        bluetoothStatus = .unknown
        isScanning = false
        bleMessage = nil
        deviceMap = [:]
        bleDevices = []
    }

    // MARK: Network path

    private func applyPath(_ update: PathUpdate) {
        switch update.status {
        case .satisfied: pathState = .connected
        case .unsatisfied: pathState = .disconnected
        case .requiresConnection: pathState = .requiresConnection
        @unknown default: pathState = .disconnected
        }
        var kinds: [String] = []
        if update.usesWiFi { kinds.append("Wi-Fi") }
        if update.usesWired { kinds.append("有线") }
        if update.usesCellular { kinds.append("蜂窝") }
        if update.usesLoopback { kinds.append("回环") }
        if update.usesOther { kinds.append("其他") }
        activeInterfaceText = kinds.isEmpty ? "—" : kinds.joined(separator: " / ")
        isExpensive = update.isExpensive
        isConstrained = update.isConstrained
        supportsIPv4 = update.supportsIPv4
        supportsIPv6 = update.supportsIPv6
        // Routes can change together with the interface list; keep them in sync.
        refreshInterfaces()
    }

    // MARK: Interfaces (POSIX getifaddrs)

    /// Re-read every IFF_UP interface and its numeric IPv4 / IPv6 addresses.
    public func refreshInterfaces() {
        interfaces = Self.enumerateInterfaces()
        interfacesUpdatedAt = Date()
    }

    public nonisolated static func enumerateInterfaces() -> [NetworkInterfaceInfo] {
        var addresses: [String: (ipv4: [String], ipv6: [String])] = [:]
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            cursor = entry.pointee.ifa_next
            let flags = entry.pointee.ifa_flags
            guard (flags & UInt32(IFF_UP)) != 0 else { continue }
            guard let address = entry.pointee.ifa_addr else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            guard let pointer = entry.pointee.ifa_name else { continue }
            let name = String(cString: pointer)

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(address.pointee.sa_len)
            let status = getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            guard status == 0 else { continue }
            let text = String(cString: host)
            guard !text.isEmpty else { continue }

            var bucket = addresses[name] ?? ([], [])
            if family == AF_INET {
                if !bucket.ipv4.contains(text) { bucket.ipv4.append(text) }
            } else {
                if !bucket.ipv6.contains(text) { bucket.ipv6.append(text) }
            }
            addresses[name] = bucket
        }

        return addresses.keys.sorted().map { name in
            let bucket = addresses[name] ?? ([], [])
            return NetworkInterfaceInfo(name: name, ipv4: bucket.ipv4, ipv6: bucket.ipv6)
        }
    }

    // MARK: TCP probe (NWConnection)

    public nonisolated static func parseHostPort(_ target: String) -> (host: String, port: UInt16)? {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let colon = trimmed.lastIndex(of: ":") else { return nil }
        var host = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
        let portText = String(trimmed[trimmed.index(after: colon)...])
            .trimmingCharacters(in: .whitespaces)
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        guard !host.isEmpty, let port = UInt16(portText), port > 0 else { return nil }
        return (host, port)
    }

    /// Start one TCP handshake probe; cancels any probe still in flight.
    public func testTCP(hostPort: String) {
        let target = hostPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let endpoint = Self.parseHostPort(target),
              let port = NWEndpoint.Port(rawValue: endpoint.port) else {
            tcpMessage = "请输入 host:port，例如 127.0.0.1:8766（端口 1–65535）"
            return
        }
        tcpMessage = nil
        activeProbe?.cancel()
        activeProbe = nil
        isTestingTCP = true

        let probe = TCPProbe(target: target, host: endpoint.host, port: port,
                             timeout: Self.tcpTimeoutSeconds) { [weak self] result in
            Task { @MainActor [weak self] in self?.finishTCPProbe(result) }
        }
        activeProbe = probe
        probe.start()
    }

    private func finishTCPProbe(_ result: TCPProbeResult) {
        // Ignore late callbacks from a probe that has already been replaced / cancelled.
        guard activeProbe?.id == result.id else { return }
        activeProbe = nil
        isTestingTCP = false
        currentTCPResult = result
        tcpHistory.insert(result, at: 0)
        if tcpHistory.count > Self.tcpHistoryLimit {
            tcpHistory = Array(tcpHistory.prefix(Self.tcpHistoryLimit))
        }
    }

    // MARK: Bluetooth (CoreBluetooth)

    private func ensureBluetooth() {
        guard bluetoothDriver == nil else { return }
        bluetoothStatus = .unknown
        let driver = BluetoothDriver()
        let token = driver.id
        driver.onStateChange = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.bluetoothDriver?.id == token else { return }
                self.applyBluetoothState(state)
            }
        }
        driver.onDiscover = { [weak self] identifier, name, rssi in
            Task { @MainActor [weak self] in
                guard let self, self.bluetoothDriver?.id == token else { return }
                self.recordDevice(id: identifier, name: name, rssi: rssi)
            }
        }
        bluetoothDriver = driver
        driver.start()
    }

    private func applyBluetoothState(_ state: CBManagerState) {
        let mapped: BluetoothAdapterState
        switch state {
        case .unknown: mapped = .unknown
        case .resetting: mapped = .resetting
        case .unsupported: mapped = .unsupported
        case .unauthorized: mapped = .unauthorized
        case .poweredOff: mapped = .poweredOff
        case .poweredOn: mapped = .poweredOn
        @unknown default: mapped = .unknown
        }
        bluetoothStatus = mapped
        if mapped != .poweredOn && isScanning {
            bluetoothDriver?.stopScan()
            isScanning = false
            publishDevices()
        }
    }

    /// Start a passive BLE scan (no connections). Requires the adapter to be powered on.
    public func startScan() {
        ensureBluetooth()
        guard bluetoothStatus == .poweredOn, let driver = bluetoothDriver else {
            bleMessage = bluetoothStatus == .unknown
                ? "蓝牙状态未知，请稍候再试"
                : "蓝牙未开启（\(bluetoothStatus.title)），无法扫描"
            return
        }
        bleMessage = nil
        deviceMap = [:]
        bleDevices = []
        lastDevicePublish = 0
        driver.beginScan()
        isScanning = true
    }

    public func stopScan() {
        bluetoothDriver?.stopScan()
        guard isScanning else { return }
        isScanning = false
        publishDevices()
    }

    private func recordDevice(id: UUID, name: String, rssi: Int?) {
        guard isScanning else { return }
        var device = deviceMap[id] ?? BLEDeviceInfo(id: id)
        if !name.isEmpty { device.name = name }
        device.rssi = rssi
        deviceMap[id] = device

        // Advertisements can arrive dozens of times per second; publish at most ~2.5 Hz.
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastDevicePublish >= 0.4 {
            lastDevicePublish = now
            publishDevices()
        }
    }

    private func publishDevices() {
        bleDevices = deviceMap.values.sorted { lhs, rhs in
            let left = lhs.rssi ?? Int.min
            let right = rhs.rssi ?? Int.min
            if left != right { return left > right }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }
}
