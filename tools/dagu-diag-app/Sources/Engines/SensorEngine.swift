// DaguDiag v3 — Phase 2 sensor engine (CoreMotion + UIDevice).
//
// iOS/iPadOS: CMMotionManager samples the accelerometer, gyroscope, magnetometer (when available)
// and deviceMotion attitude (roll / pitch / yaw) at 20 Hz; UIDevice orientation notifications are
// generated only while collecting. macOS has no built-in IMU, so the page degrades gracefully;
// when the store's data mode is `.mock`, a simple sine-wave attitude drives the bubble level
// preview (clearly marked "模拟" by the page); on iOS mock mode stops CoreMotion callbacks first.
// `stopAll()` is called from the page's onDisappear.
//
// Source honesty: kernel `sensor.mag.vec` / `sensor.accel.vec` fallbacks are only allowed when
// `allowKernelFallback` is true (dual track). In `.systemOnly` mode the engine publishes nothing
// but real CoreMotion callbacks; when CoreMotion has no data the page shows "CoreMotion 无数据".

import Foundation
import Combine

#if os(iOS)
import CoreMotion
import UIKit

/// Owns CMMotionManager outside the main actor so teardown is safe even if the engine is
/// deallocated without `stopAll()`. Samples are delivered on a private serial queue and the
/// engine hops back to the main actor before publishing anything.
private final class MotionDriver: @unchecked Sendable {
    private let manager = CMMotionManager()
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "org.unixnu.dagudiag.motion"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInteractive
        return queue
    }()

    var isAccelerometerAvailable: Bool { manager.isAccelerometerAvailable }
    var isGyroAvailable: Bool { manager.isGyroAvailable }
    var isMagnetometerAvailable: Bool { manager.isMagnetometerAvailable }
    var isDeviceMotionAvailable: Bool { manager.isDeviceMotionAvailable }

    func start(interval: TimeInterval,
               onAcceleration: @escaping (Double, Double, Double) -> Void,
               onRotation: @escaping (Double, Double, Double) -> Void,
               onMagnetometer: @escaping (Double, Double, Double) -> Void,
               onAttitude: @escaping (Double, Double, Double) -> Void) {
        manager.accelerometerUpdateInterval = interval
        manager.gyroUpdateInterval = interval
        manager.magnetometerUpdateInterval = interval
        manager.deviceMotionUpdateInterval = interval

        if manager.isAccelerometerAvailable {
            manager.startAccelerometerUpdates(to: queue) { data, _ in
                guard let acceleration = data?.acceleration else { return }
                onAcceleration(acceleration.x, acceleration.y, acceleration.z)
            }
        }
        if manager.isGyroAvailable {
            manager.startGyroUpdates(to: queue) { data, _ in
                guard let rotation = data?.rotationRate else { return }
                onRotation(rotation.x, rotation.y, rotation.z)
            }
        }
        if manager.isMagnetometerAvailable {
            manager.startMagnetometerUpdates(to: queue) { data, _ in
                guard let field = data?.magneticField else { return }
                onMagnetometer(field.x, field.y, field.z)
            }
        }
        if manager.isDeviceMotionAvailable {
            // xArbitraryZVertical keeps Z vertical, so roll / pitch are usable as a level.
            manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: queue) { motion, _ in
                guard let attitude = motion?.attitude else { return }
                onAttitude(attitude.roll, attitude.pitch, attitude.yaw)
            }
        }
    }

    func stop() {
        manager.stopAccelerometerUpdates()
        manager.stopGyroUpdates()
        manager.stopMagnetometerUpdates()
        manager.stopDeviceMotionUpdates()
    }

    deinit { stop() }
}
#endif

/// Lock-protected "latest sample" buffer written by the high-frequency CoreMotion callbacks.
///
/// The four CMMotionManager callbacks run on a private serial queue at 20 Hz each. Instead of
/// spawning a `Task { @MainActor }` and writing `@Published` properties on every callback (≈80
/// tasks and ≈340 publications per second), they only store the newest values here. The engine
/// drains this buffer from a single 80 ms (≈12.5 Hz) main-actor task and publishes once per
/// batch, and only when a new sample actually arrived.
private final class PendingMotionSnapshot: @unchecked Sendable {
    struct Vector: Sendable {
        var x: Double
        var y: Double
        var z: Double
    }

    struct Batch: Sendable {
        var acceleration: Vector?
        var rotation: Vector?
        var magneticField: Vector?
        var attitude: Vector?
        /// Measured accelerometer callback rate over the last ~1 s, when it can be computed.
        var accelerationHz: Double?
    }

    private let lock = NSLock()
    private var acceleration: Vector?
    private var rotation: Vector?
    private var magneticField: Vector?
    private var attitude: Vector?
    private var dirty = false
    /// Arrival timestamps of the latest ~1 s of accelerometer callbacks, so `measuredHz` still
    /// reflects the real 20 Hz callbacks rather than the 12.5 Hz drain cadence.
    private var accelerationTimes: [TimeInterval] = []

    func storeAcceleration(x: Double, y: Double, z: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        acceleration = Vector(x: x, y: y, z: z)
        accelerationTimes.append(now)
        let cutoff = now - 1.0
        if let first = accelerationTimes.first, first < cutoff {
            accelerationTimes.removeAll { $0 < cutoff }
        }
        dirty = true
        lock.unlock()
    }

    func storeRotation(x: Double, y: Double, z: Double) {
        lock.lock()
        rotation = Vector(x: x, y: y, z: z)
        dirty = true
        lock.unlock()
    }

    func storeMagneticField(x: Double, y: Double, z: Double) {
        lock.lock()
        magneticField = Vector(x: x, y: y, z: z)
        dirty = true
        lock.unlock()
    }

    func storeAttitude(roll: Double, pitch: Double, yaw: Double) {
        lock.lock()
        attitude = Vector(x: roll, y: pitch, z: yaw)
        dirty = true
        lock.unlock()
    }

    /// Returns the newest sample of each kind since the last drain (nil when nothing arrived).
    func drain() -> Batch? {
        lock.lock()
        defer { lock.unlock() }
        guard dirty else { return nil }
        dirty = false
        var accelerationHz: Double?
        if acceleration != nil,
           let first = accelerationTimes.first,
           let last = accelerationTimes.last {
            let elapsed = last - first
            if elapsed >= 0.25 {
                accelerationHz = Double(max(0, accelerationTimes.count - 1)) / elapsed
            }
        }
        let batch = Batch(acceleration: acceleration,
                          rotation: rotation,
                          magneticField: magneticField,
                          attitude: attitude,
                          accelerationHz: accelerationHz)
        acceleration = nil
        rotation = nil
        magneticField = nil
        attitude = nil
        return batch
    }

    /// Drop buffered samples and the rate window (stop / start / clear).
    func reset() {
        lock.lock()
        acceleration = nil
        rotation = nil
        magneticField = nil
        attitude = nil
        accelerationTimes.removeAll()
        dirty = false
        lock.unlock()
    }
}

/// Where the displayed attitude / magnetic field currently comes from.
/// `accelerometer` and `kernel` are automatic fallbacks for devices where CoreMotion's
/// deviceMotion / magnetometer never deliver samples.
public enum SensorSource: String, Equatable {
    case none = "—"
    case coreMotion = "CoreMotion"
    case accelerometer = "加速度计"
    case kernel = "内核"
    case simulated = "模拟"
}

@MainActor
public final class SensorEngine: ObservableObject {
    // MARK: Published state

    @Published public private(set) var isCollecting = false
    /// True only while the macOS mock sine-wave attitude is driving the level.
    @Published public private(set) var isSimulated = false

    /// Accelerometer in g.
    @Published public private(set) var accelX: Double?
    @Published public private(set) var accelY: Double?
    @Published public private(set) var accelZ: Double?
    /// Gyroscope in rad/s.
    @Published public private(set) var gyroX: Double?
    @Published public private(set) var gyroY: Double?
    @Published public private(set) var gyroZ: Double?
    /// Magnetometer in µT.
    @Published public private(set) var magX: Double?
    @Published public private(set) var magY: Double?
    @Published public private(set) var magZ: Double?
    /// deviceMotion attitude in degrees.
    @Published public private(set) var rollDeg: Double?
    @Published public private(set) var pitchDeg: Double?
    @Published public private(set) var yawDeg: Double?
    /// Source of the current roll / pitch (deviceMotion, accelerometer fallback, kernel fallback or macOS simulation).
    @Published public private(set) var attitudeSource: SensorSource = .none
    /// Source of the current X / Y / Z magnetic field (CoreMotion or kernel `sensor.mag.vec`).
    @Published public private(set) var magnetometerSource: SensorSource = .none

    /// Whether dagu-diagd kernel sensor nodes may be borrowed as a fallback for CoreMotion.
    /// Driven by `TelemetryStore.mode == .dual`; `systemOnly` and `mock` both disable it. When
    /// false the engine only ever publishes real CoreMotion callbacks and drops any kernel-derived
    /// reading immediately.
    @Published public private(set) var allowKernelFallback = true

    /// Latest live CoreMotion magnetometer sample in µT (system API), kept apart from the kernel
    /// fallback so the dual-mode card can show both sources at the same time.
    @Published public private(set) var coreMotionMagX: Double?
    @Published public private(set) var coreMotionMagY: Double?
    @Published public private(set) var coreMotionMagZ: Double?
    /// Latest kernel `sensor.mag.vec` sample in µT (nT / 1000), independent of CoreMotion.
    @Published public private(set) var kernelMagX: Double?
    @Published public private(set) var kernelMagY: Double?
    @Published public private(set) var kernelMagZ: Double?
    /// Latest kernel `sensor.gyro.vec` sample in rad/s (mrad/s / 1000), independent of CoreMotion.
    @Published public private(set) var kernelGyroX: Double?
    @Published public private(set) var kernelGyroY: Double?
    @Published public private(set) var kernelGyroZ: Double?

    @Published public private(set) var orientationText = "—"
    @Published public private(set) var measuredHz: Double?
    @Published public private(set) var statusMessage: String?
    @Published public private(set) var errorMessage: String?

    /// 20 Hz capture interval (0.05 s).
    public let sampleRateHz: Double = 20.0

    // MARK: Availability

    public var accelerometerAvailable: Bool {
        #if os(iOS)
        return motion.isAccelerometerAvailable
        #else
        return false
        #endif
    }

    public var gyroAvailable: Bool {
        #if os(iOS)
        return motion.isGyroAvailable
        #else
        return false
        #endif
    }

    public var magnetometerAvailable: Bool {
        #if os(iOS)
        return motion.isMagnetometerAvailable
        #else
        return false
        #endif
    }

    public var deviceMotionAvailable: Bool {
        #if os(iOS)
        return motion.isDeviceMotionAvailable
        #else
        return false
        #endif
    }

    /// Total magnetic field strength |B| in µT, derived from the latest X / Y / Z sample.
    public var magMagnitudeUT: Double? {
        Self.magnitude(magX, magY, magZ)
    }

    /// |B| of the live CoreMotion magnetometer sample (system API, µT).
    public var coreMotionMagMagnitudeUT: Double? {
        Self.magnitude(coreMotionMagX, coreMotionMagY, coreMotionMagZ)
    }

    /// |B| of the latest kernel `sensor.mag.vec` sample (µT).
    public var kernelMagMagnitudeUT: Double? {
        Self.magnitude(kernelMagX, kernelMagY, kernelMagZ)
    }

    /// True once CoreMotion has delivered a real magnetometer callback this session.
    public var hasCoreMotionMagnetometer: Bool {
        coreMotionMagX != nil && coreMotionMagY != nil && coreMotionMagZ != nil
    }

    /// True once CoreMotion deviceMotion has delivered attitude this session.
    public var hasCoreMotionDeviceMotion: Bool {
        lastDeviceMotionAt != nil
    }

    /// "CoreMotion ✓ / ✗": ✓ means real CoreMotion magnetometer callbacks arrived (not just hardware availability).
    public var coreMotionMagStatusText: String {
        hasCoreMotionMagnetometer ? "CoreMotion ✓" : "CoreMotion ✗"
    }

    /// "CoreMotion deviceMotion ✓ / ✗" for the level / attitude cards.
    public var coreMotionDeviceMotionStatusText: String {
        hasCoreMotionDeviceMotion ? "CoreMotion deviceMotion ✓" : "CoreMotion deviceMotion ✗"
    }

    /// Where the current roll / pitch came from when deviceMotion is absent.
    public var attitudeFallbackText: String {
        switch attitudeSource {
        case .accelerometer: return "加速度计解算"
        case .kernel: return "内核"
        case .coreMotion: return "无（deviceMotion 正常）"
        case .simulated: return "模拟"
        case .none: return "无"
        }
    }

    // MARK: Private state

    #if os(iOS)
    private let motion = MotionDriver()
    private let pendingMotion = PendingMotionSnapshot()
    private var motionAggregatorTask: Task<Void, Never>?
    private var orientationActive = false
    private var orientationObserver: NSObjectProtocol?
    #endif
    private var simulationTask: Task<Void, Never>?
    private var mockPreview = false
    /// Session timing used to give CoreMotion's own callbacks a short head start before fallbacks.
    private var sessionStart: TimeInterval = 0
    private let kernelFallbackDelay: TimeInterval = 0.6
    /// A CoreMotion callback within this window counts as live; older data allows fallback.
    private let coreMotionFreshWindow: TimeInterval = 1.0
    private var lastDeviceMotionAt: TimeInterval?
    private var lastAccelAt: TimeInterval?
    private var lastMagCallbackAt: TimeInterval?
    private var gravityFilter: (x: Double, y: Double, z: Double)?
    private var kernelGravityFilter: (x: Double, y: Double, z: Double)?

    public init() {
        #if os(macOS)
        orientationText = "—（macOS 无设备方向）"
        #endif
    }

    // MARK: Lifecycle

    /// Start capturing. Safe to call repeatedly; does nothing while already collecting.
    public func start() {
        guard !isCollecting else { return }
        errorMessage = nil
        clearReadings()

        #if os(iOS)
        isCollecting = true
        if mockPreview {
            // Mock mode must stop real CoreMotion callbacks and drive the sine wave instead.
            startSimulation()
        } else {
            beginRealMotion()
        }
        #else
        isCollecting = true
        if mockPreview {
            startSimulation()
        } else {
            isSimulated = false
            statusMessage = "macOS 无内置惯性传感器；切换顶部数据模式到「模拟」可按正弦波模拟姿态角预览水平仪"
        }
        #endif
    }

    public func toggleCollection() {
        if isCollecting {
            stopAll()
        } else {
            start()
        }
    }

    /// Turn off every CMMotionManager update, orientation notification and simulation timer.
    public func stopAll() {
        #if os(iOS)
        motion.stop()
        stopOrientationUpdates()
        stopMotionAggregator()
        #endif
        stopSimulation()
        isCollecting = false
        isSimulated = false
        statusMessage = nil
        clearReadings()
    }

    /// Mirror `TelemetryStore.mode == .mock`. Enabling it stops every real CoreMotion callback
    /// and drives the sine-wave attitude instead; disabling it returns to real sampling.
    public func setMockPreview(_ enabled: Bool) {
        guard mockPreview != enabled else { return }
        mockPreview = enabled
        guard isCollecting else { return }
        if enabled {
            #if os(iOS)
            stopRealMotion()
            #endif
            startSimulation()
            return
        }
        stopSimulation()
        clearReadings()
        #if os(iOS)
        beginRealMotion()
        #else
        statusMessage = "macOS 无内置惯性传感器；切换顶部数据模式到「模拟」可按正弦波模拟姿态角预览水平仪"
        #endif
    }

    /// Mirror `TelemetryStore.mode != .systemOnly`. Disabling the fallback clears every
    /// kernel-derived reading so a stale kernel number can never pass for CoreMotion data.
    public func setKernelFallbackAllowed(_ allowed: Bool) {
        guard allowKernelFallback != allowed else { return }
        allowKernelFallback = allowed
        guard !allowed else { return }
        clearKernelMagnetometer()
        clearKernelAttitude()
        clearKernelGyro()
    }

    /// Feed the latest dagu-diagd snapshot into the engine. When CoreMotion's deviceMotion or
    /// magnetometer callbacks are unavailable (or have gone stale) the engine falls back to the
    /// kernel sensors: `sensor.accel.vec` (mg) drives roll / pitch and `sensor.mag.vec` (nT)
    /// drives the X / Y / Z magnetic field (converted to µT).
    public func updateKernelSnapshot(_ snapshot: NodeSnapshot) {
        guard isCollecting, !isSimulated, allowKernelFallback else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // A missing node invalidates the previous kernel reading immediately: when the kernel
        // goes offline (or the page leaves dual mode) no stale kernel number may remain.
        if snapshot.raw("sensor.mag.vec") == nil { clearKernelMagnetometer() }
        if snapshot.raw("sensor.accel.vec") == nil { clearKernelAttitude() }
        if snapshot.raw("sensor.gyro.vec") == nil { clearKernelGyro() }
        guard now - sessionStart >= kernelFallbackDelay else { return }
        applyKernelMagnetometer(snapshot, now: now)
        applyKernelAttitude(snapshot, now: now)
        applyKernelGyro(snapshot)
    }

    // MARK: iOS sampling

    #if os(iOS)
    private var anyCoreMotionSensor: Bool {
        motion.isAccelerometerAvailable
            || motion.isGyroAvailable
            || motion.isMagnetometerAvailable
            || motion.isDeviceMotionAvailable
    }

    /// Start real CoreMotion sampling (or state why it is unavailable). Never used in mock mode.
    private func beginRealMotion() {
        isSimulated = false
        stopSimulation()
        guard anyCoreMotionSensor else {
            // No CoreMotion at all: keep collecting so the kernel-node fallback can drive the page.
            statusMessage = allowKernelFallback
                ? "CoreMotion 无可用传感器，使用 dagu-diagd 内核节点兜底…"
                : "CoreMotion 无可用传感器（仅系统模式不启用内核兜底）"
            return
        }
        statusMessage = "正在采集（\(Int(sampleRateHz)) Hz 采样 · 12.5 Hz 聚合刷新）…"
        beginOrientationUpdates()
        pendingMotion.reset()
        // Capture the lock-protected buffer directly: the background callbacks never touch the
        // main actor or allocate a Task, they only store the newest sample values.
        let pending = pendingMotion
        motion.start(
            interval: 1.0 / sampleRateHz,
            onAcceleration: { x, y, z in
                pending.storeAcceleration(x: x, y: y, z: z)
            },
            onRotation: { x, y, z in
                pending.storeRotation(x: x, y: y, z: z)
            },
            onMagnetometer: { x, y, z in
                pending.storeMagneticField(x: x, y: y, z: z)
            },
            onAttitude: { roll, pitch, yaw in
                pending.storeAttitude(roll: roll, pitch: pitch, yaw: yaw)
            }
        )
        startMotionAggregator()
    }

    /// Stop every real CoreMotion callback; readings are cleared by `startSimulation`.
    private func stopRealMotion() {
        motion.stop()
        stopOrientationUpdates()
        stopMotionAggregator()
        lastDeviceMotionAt = nil
        lastAccelAt = nil
        lastMagCallbackAt = nil
        gravityFilter = nil
    }

    // MARK: Aggregated 12.5 Hz publishing

    /// One 80 ms main-actor task drains the pending buffer and publishes at most 12.5 times per
    /// second. It skips publishing entirely when no new CoreMotion sample arrived.
    private func startMotionAggregator() {
        motionAggregatorTask?.cancel()
        motionAggregatorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self = self else { break }
                self.drainPendingMotion()
                do {
                    try await Task.sleep(nanoseconds: 80_000_000)
                } catch {
                    break
                }
            }
        }
    }

    private func stopMotionAggregator() {
        motionAggregatorTask?.cancel()
        motionAggregatorTask = nil
        pendingMotion.reset()
    }

    private func drainPendingMotion() {
        guard isCollecting, !isSimulated, let batch = pendingMotion.drain() else { return }
        // Attitude goes first so a deviceMotion sample in this batch marks itself live before
        // the accelerometer fallback checks its freshness window.
        if let attitude = batch.attitude {
            applyAttitude(roll: attitude.x, pitch: attitude.y, yaw: attitude.z)
        }
        if let acceleration = batch.acceleration {
            applyAcceleration(x: acceleration.x, y: acceleration.y, z: acceleration.z)
            if let hz = batch.accelerationHz {
                measuredHz = hz
            }
        }
        if let rotation = batch.rotation {
            applyRotation(x: rotation.x, y: rotation.y, z: rotation.z)
        }
        if let magnetic = batch.magneticField {
            applyMagneticField(x: magnetic.x, y: magnetic.y, z: magnetic.z)
        }
    }

    private func applyAcceleration(x: Double, y: Double, z: Double) {
        guard isCollecting, !isSimulated else { return }
        accelX = x
        accelY = y
        accelZ = z
        let now = ProcessInfo.processInfo.systemUptime
        lastAccelAt = now
        updateAccelerometerAttitude(x: x, y: y, z: z, now: now)
    }

    /// Fallback attitude from the accelerometer's gravity vector when deviceMotion is not live.
    /// Uses a low-pass filtered gravity estimate so the bubble level does not jitter.
    private func updateAccelerometerAttitude(x: Double, y: Double, z: Double, now: TimeInterval) {
        guard !isSimulated else { return }
        let alpha = 0.15
        if let g = gravityFilter {
            gravityFilter = (g.x + alpha * (x - g.x),
                             g.y + alpha * (y - g.y),
                             g.z + alpha * (z - g.z))
        } else {
            gravityFilter = (x, y, z)
        }
        guard let g = gravityFilter else { return }
        if let lastMotion = lastDeviceMotionAt, now - lastMotion < coreMotionFreshWindow { return }
        guard now - sessionStart >= kernelFallbackDelay else { return }
        applyGravityAttitude(x: g.x, y: g.y, z: g.z, source: .accelerometer)
    }

    private func applyRotation(x: Double, y: Double, z: Double) {
        guard isCollecting, !isSimulated else { return }
        gyroX = x
        gyroY = y
        gyroZ = z
    }

    private func applyMagneticField(x: Double, y: Double, z: Double) {
        guard isCollecting, !isSimulated else { return }
        lastMagCallbackAt = ProcessInfo.processInfo.systemUptime
        coreMotionMagX = x
        coreMotionMagY = y
        coreMotionMagZ = z
        magX = x
        magY = y
        magZ = z
        magnetometerSource = .coreMotion
    }

    private func applyAttitude(roll: Double, pitch: Double, yaw: Double) {
        guard isCollecting, !isSimulated else { return }
        lastDeviceMotionAt = ProcessInfo.processInfo.systemUptime
        let toDegrees = 180.0 / Double.pi
        rollDeg = roll * toDegrees
        pitchDeg = pitch * toDegrees
        yawDeg = yaw * toDegrees
        attitudeSource = .coreMotion
    }

    // MARK: Orientation notifications (iOS only)

    private func beginOrientationUpdates() {
        guard !orientationActive else { return }
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        orientationActive = true
        refreshOrientation()
        if let observer = orientationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        // P0-3: event-driven orientation instead of a 5 Hz polling task. The notification is
        // delivered on the main queue and hops explicitly to the main actor.
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: UIDevice.current,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshOrientation()
            }
        }
    }

    private func stopOrientationUpdates() {
        if let observer = orientationObserver {
            NotificationCenter.default.removeObserver(observer)
            orientationObserver = nil
        }
        guard orientationActive else { return }
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
        orientationActive = false
    }

    private func refreshOrientation() {
        switch UIDevice.current.orientation {
        case .portrait: orientationText = "竖屏 (Portrait)"
        case .portraitUpsideDown: orientationText = "倒置竖屏 (PortraitUpsideDown)"
        case .landscapeLeft: orientationText = "横屏 (LandscapeLeft)"
        case .landscapeRight: orientationText = "横屏 (LandscapeRight)"
        case .faceUp: orientationText = "平放朝上 (FaceUp)"
        case .faceDown: orientationText = "平放朝下 (FaceDown)"
        default: orientationText = "未知"
        }
    }
    #endif

    // MARK: Mock preview (macOS preview and iOS 模拟 mode)

    private func startSimulation() {
        stopSimulation()
        clearReadings()
        isSimulated = true
        statusMessage = "模拟姿态角（Mock 预览，20 Hz）"
        let start = Date()
        simulationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard self != nil else { break }
                let t = Date().timeIntervalSince(start)
                self?.applySimulatedAttitude(t)
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    private func stopSimulation() {
        simulationTask?.cancel()
        simulationTask = nil
        isSimulated = false
    }

    /// Simple smooth roll / pitch / yaw curves so the bubble level is visible on macOS.
    private func applySimulatedAttitude(_ t: TimeInterval) {
        guard isSimulated else { return }
        rollDeg = 15.0 * sin(t * 0.9)
        pitchDeg = 12.0 * sin(t * 0.6 + 0.8)
        yawDeg = 30.0 * sin(t * 0.3)
        attitudeSource = .simulated
    }

    // MARK: Shared helpers

    /// Convert a gravity vector (in g) into roll / pitch in degrees matching Apple's
    /// `CMAttitude` convention (X right, Y up, Z out of screen, flat face-up = (0, 0, -1)):
    /// - Roll is rotation around Y (right edge down -> +x -> +roll, range [-180°, +180°]):
    ///   `roll = atan2(x, -z)`.
    /// - Pitch is rotation around X (top edge up -> -y -> +pitch, range [-90°, +90°]):
    ///   `pitch = atan2(-y, sqrt(x² + z²))`.
    /// At rest (0, 0, -1) both angles are 0°, consistent with CoreMotion `deviceMotion.attitude`.
    public static func attitudeFromGravity(x: Double, y: Double, z: Double) -> (rollDeg: Double, pitchDeg: Double) {
        let toDegrees = 180.0 / Double.pi
        let roll = atan2(x, -z) * toDegrees
        let pitch = atan2(-y, (x * x + z * z).squareRoot()) * toDegrees
        return (rollDeg: roll, pitchDeg: pitch)
    }

    /// Convert a gravity vector (in g) into roll / pitch in degrees and publish it with its source.
    /// Roll is the tilt around Y, pitch the tilt around X (matching `CMAttitude`); yaw is cleared
    /// whenever the source changes because only CoreMotion deviceMotion (and mock) provides yaw.
    private func applyGravityAttitude(x: Double, y: Double, z: Double, source: SensorSource) {
        let attitude = Self.attitudeFromGravity(x: x, y: y, z: z)
        guard attitude.rollDeg.isFinite, attitude.pitchDeg.isFinite else { return }
        rollDeg = attitude.rollDeg
        pitchDeg = attitude.pitchDeg
        if attitudeSource != source { yawDeg = nil }
        attitudeSource = source
    }

    private func applyKernelAttitude(_ snapshot: NodeSnapshot, now: TimeInterval) {
        guard allowKernelFallback else { return }
        // Live CoreMotion attitude or accelerometer samples always win over the kernel fallback.
        if let last = lastDeviceMotionAt, now - last < coreMotionFreshWindow { return }
        if let last = lastAccelAt, now - last < coreMotionFreshWindow { return }
        guard let vector = Self.parseVector(snapshot.raw("sensor.accel.vec")) else { return }
        // Kernel `sensor.accel.vec` is in mg; convert to g before the gravity-vector math.
        let ax = vector.0 / 1000
        let ay = vector.1 / 1000
        let az = vector.2 / 1000
        let alpha = 0.5
        if let g = kernelGravityFilter {
            kernelGravityFilter = (g.x + alpha * (ax - g.x),
                                   g.y + alpha * (ay - g.y),
                                   g.z + alpha * (az - g.z))
        } else {
            kernelGravityFilter = (ax, ay, az)
        }
        guard let g = kernelGravityFilter else { return }
        applyGravityAttitude(x: g.x, y: g.y, z: g.z, source: .kernel)
    }

    private func applyKernelMagnetometer(_ snapshot: NodeSnapshot, now: TimeInterval) {
        guard allowKernelFallback else { return }
        guard let vector = Self.parseVector(snapshot.raw("sensor.mag.vec")) else { return }
        // Kernel `sensor.mag.vec` is in nT; the UI displays µT.
        // Always keep the separate kernel reading for the dual-mode card.
        kernelMagX = vector.0 / 1000
        kernelMagY = vector.1 / 1000
        kernelMagZ = vector.2 / 1000
        // Live CoreMotion magnetometer samples always win over the kernel fallback.
        if let last = lastMagCallbackAt, now - last < coreMotionFreshWindow { return }
        magX = vector.0 / 1000
        magY = vector.1 / 1000
        magZ = vector.2 / 1000
        magnetometerSource = .kernel
    }

    /// Kernel gyroscope fallback: `sensor.gyro.vec` is in mrad/s, displayed as rad/s.
    /// Kept in its own fields so it is never mistaken for a CoreMotion gyro callback.
    private func applyKernelGyro(_ snapshot: NodeSnapshot) {
        guard allowKernelFallback else { return }
        guard let vector = Self.parseVector(snapshot.raw("sensor.gyro.vec")) else {
            clearKernelGyro()
            return
        }
        kernelGyroX = vector.0 / 1000
        kernelGyroY = vector.1 / 1000
        kernelGyroZ = vector.2 / 1000
    }

    private func clearKernelMagnetometer() {
        kernelMagX = nil
        kernelMagY = nil
        kernelMagZ = nil
        if magnetometerSource == .kernel {
            magX = nil
            magY = nil
            magZ = nil
            magnetometerSource = .none
        }
    }

    private func clearKernelAttitude() {
        kernelGravityFilter = nil
        if attitudeSource == .kernel {
            rollDeg = nil
            pitchDeg = nil
            yawDeg = nil
            attitudeSource = .none
        }
    }

    private func clearKernelGyro() {
        kernelGyroX = nil
        kernelGyroY = nil
        kernelGyroZ = nil
    }

    /// Parse a kernel vector such as "12.3,45.6,78.9" (tolerates spaces, parentheses and commas).
    private static func parseVector(_ raw: String?) -> (Double, Double, Double)? {
        guard let raw else { return nil }
        let cleaned = raw
            .replacingOccurrences(of: "，", with: ",")
            .trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n()[]{}<>"))
        let parts = cleaned.split(whereSeparator: { ", \t\r\n;".contains($0) })
        guard parts.count >= 3,
              let x = Double(String(parts[0])),
              let y = Double(String(parts[1])),
              let z = Double(String(parts[2])),
              x.isFinite, y.isFinite, z.isFinite else { return nil }
        return (x, y, z)
    }

    private static func magnitude(_ x: Double?, _ y: Double?, _ z: Double?) -> Double? {
        guard let x = x, let y = y, let z = z,
              x.isFinite, y.isFinite, z.isFinite else { return nil }
        let magnitude = (x * x + y * y + z * z).squareRoot()
        return magnitude.isFinite ? magnitude : nil
    }

    private func clearReadings() {
        accelX = nil
        accelY = nil
        accelZ = nil
        gyroX = nil
        gyroY = nil
        gyroZ = nil
        magX = nil
        magY = nil
        magZ = nil
        coreMotionMagX = nil
        coreMotionMagY = nil
        coreMotionMagZ = nil
        kernelMagX = nil
        kernelMagY = nil
        kernelMagZ = nil
        kernelGyroX = nil
        kernelGyroY = nil
        kernelGyroZ = nil
        rollDeg = nil
        pitchDeg = nil
        yawDeg = nil
        attitudeSource = .none
        magnetometerSource = .none
        lastDeviceMotionAt = nil
        lastAccelAt = nil
        lastMagCallbackAt = nil
        gravityFilter = nil
        kernelGravityFilter = nil
        sessionStart = ProcessInfo.processInfo.systemUptime
        measuredHz = nil
        #if os(iOS)
        pendingMotion.reset()
        #endif
    }
}
