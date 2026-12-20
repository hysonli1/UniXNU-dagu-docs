// DaguDiag v3 — iPadOS in-app OSD renderer: private CAContext bridge + vertical table bitmap.
//
// Mirrors the system-side `osd-daemon-mm` 1:1: the box is sized in logical points via
// `OsdLayoutMath.boxSize(for:rowCount:)`, scaled by `config.scale` and the display's native scale,
// rendered at exact physical pixels (`contentsScale = 1.0`) and mounted into the remote CAContext
// layer in raw portrait pixel coordinates. P0-5 dirty-check cache: identical rows/preset/scale/
// opacity/orientation/size skip `UIGraphicsImageRenderer` entirely; a position/rotation-only
// change touches just `layer.position` / `layer.transform` inside a disabled-actions transaction.

#if os(iOS)
import UIKit
import QuartzCore
import CoreGraphics
import ObjectiveC
import Darwin

// MARK: - Private QuartzCore runtime bridge

/// Minimal dynamic bridge to the private `CAContext` / `CADisplay` classes and the three
/// `kCAContext*` NSString constants (same symbols the dagu-osd daemon uses).
private enum OsdCAContextRuntime {
    private typealias NoArgReturningObject = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?
    private typealias OneObjectReturningObject = @convention(c) (AnyObject, Selector, AnyObject) -> Unmanaged<AnyObject>?
    private typealias NoArgVoid = @convention(c) (AnyObject, Selector) -> Void
    private typealias OneObjectVoid = @convention(c) (AnyObject, Selector, AnyObject) -> Void
    private typealias FloatSetter = @convention(c) (AnyObject, Selector, Float) -> Void
    private typealias NoArgUInt32 = @convention(c) (AnyObject, Selector) -> UInt32
    private typealias NoArgInt = @convention(c) (AnyObject, Selector) -> Int

    private static let quartzCore: UnsafeMutableRawPointer? =
        dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_LAZY)

    static func classNamed(_ name: String) -> AnyClass? {
        NSClassFromString(name)
    }

    static func implementation(of object: AnyObject, _ selector: Selector) -> IMP? {
        guard let cls = object_getClass(object) else { return nil }
        return class_getMethodImplementation(cls, selector)
    }

    /// Resolve `kCAContextDisplayable` / `kCAContextIgnoresHitTest` / `kCAContextDisplayId` via
    /// dlsym (the symbol is a global `NSString *const`), falling back to the probe's names.
    static func contextKey(_ symbol: String, fallback: String) -> String {
        let handle = quartzCore ?? UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let symbolPointer = dlsym(handle, symbol) else { return fallback }
        guard let raw = symbolPointer.load(as: UnsafeRawPointer?.self) else { return fallback }
        return Unmanaged<NSString>.fromOpaque(raw).takeUnretainedValue() as String
    }

    static func callClassNoArg(_ cls: AnyClass, _ name: String) -> AnyObject? {
        let selector = NSSelectorFromString(name)
        guard let imp = implementation(of: cls as AnyObject, selector) else { return nil }
        return unsafeBitCast(imp, to: NoArgReturningObject.self)(cls as AnyObject, selector)?.takeUnretainedValue()
    }

    static func callClassOneObject(_ cls: AnyClass, _ name: String, _ argument: AnyObject) -> AnyObject? {
        let selector = NSSelectorFromString(name)
        guard let imp = implementation(of: cls as AnyObject, selector) else { return nil }
        return unsafeBitCast(imp, to: OneObjectReturningObject.self)(cls as AnyObject, selector, argument)?.takeUnretainedValue()
    }

    static func callUInt32(_ object: AnyObject, _ name: String) -> UInt32? {
        let selector = NSSelectorFromString(name)
        guard let imp = implementation(of: object, selector) else { return nil }
        return unsafeBitCast(imp, to: NoArgUInt32.self)(object, selector)
    }

    static func callVoid(_ object: AnyObject, _ name: String) {
        let selector = NSSelectorFromString(name)
        guard let imp = implementation(of: object, selector) else { return }
        unsafeBitCast(imp, to: NoArgVoid.self)(object, selector)
    }

    static func setFloat(_ object: AnyObject, _ name: String, _ value: Float) {
        let selector = NSSelectorFromString(name)
        guard let imp = implementation(of: object, selector) else { return }
        unsafeBitCast(imp, to: FloatSetter.self)(object, selector, value)
    }

    static func setObject(_ object: AnyObject, _ name: String, _ value: AnyObject) {
        let selector = NSSelectorFromString(name)
        guard let imp = implementation(of: object, selector) else { return }
        unsafeBitCast(imp, to: OneObjectVoid.self)(object, selector, value)
    }
}

// MARK: - Color helpers

private func osdColor(_ rgb: OsdRGB) -> UIColor {
    UIColor(red: CGFloat(rgb.red), green: CGFloat(rgb.green),
            blue: CGFloat(rgb.blue), alpha: CGFloat(rgb.alpha))
}

private extension OsdColorLevel {
    var cgColor: CGColor { osdColor(OsdPalette.value(for: self)).cgColor }
}

// MARK: - Vertical bitmap renderer (physical pixels, y-down UIKit context)

/// Draws the vertical rows into a `width x height` pixel bitmap at 1:1 (the layer mounts it with
/// `contentsScale = 1.0`). Geometry is `osd-daemon-mm`'s `PresetMetrics * 2.0 * scale` in pixels.
/// `.standard` CPU rows carry `corePair` and draw the 2×4 core grid (cluster-colored labels,
/// per-core alert colors, 1px vertical divider, no horizontal lines inside the core block).
private enum OsdOverlayImage {
    static func render(rows: [OsdMetricRow],
                       preset: OsdPreset,
                       scale: Double,
                       screenScale: CGFloat,
                       pixelSize: CGSize) -> CGImage? {
        let width = pixelSize.width
        let height = pixelSize.height
        guard width >= 1, height >= 1, !rows.isEmpty else { return nil }

        let geometry = OsdLayoutMath.cardGeometry(for: preset)
        let unit = screenScale * CGFloat(scale)
        let padX = CGFloat(geometry.padX) * unit
        let padY = CGFloat(geometry.padY) * unit
        var rowH = CGFloat(geometry.rowHeight) * unit
        var rowGap = CGFloat(geometry.rowGap) * unit
        var fontPx = CGFloat(geometry.fontSize) * unit

        let contentW = width - 2 * padX
        guard contentW >= 16 else { return nil }

        // Extreme clamp (tiny screens): shrink row height/gap/font equally into the available height.
        let n = rows.count
        let availH = height - 2 * padY
        let naturalH = CGFloat(n) * rowH + CGFloat(n - 1) * rowGap
        if availH > 0, naturalH > availH {
            var fit = availH / naturalH
            if fit < 0.25 { fit = 0.25 }
            rowH *= fit
            rowGap *= fit
            fontPx *= fit
            if fontPx < 5 { fontPx = 5 }
        }
        let contentH = CGFloat(n) * rowH + CGFloat(n - 1) * rowGap
        let contentTop = max(0, (height - contentH) / 2)

        let labelFont = UIFont(name: "Helvetica-Bold", size: fontPx)
            ?? UIFont.systemFont(ofSize: fontPx, weight: .bold)
        let coreFont = max(fontPx * 0.90, 5)
        let coreLabelFont = UIFont(name: "Helvetica-Bold", size: coreFont)
            ?? UIFont.systemFont(ofSize: coreFont, weight: .bold)
        let coreValueFont = UIFont(name: "Menlo-Bold", size: coreFont)
            ?? UIFont.monospacedSystemFont(ofSize: coreFont, weight: .bold)

        // Fixed tag column: widest candidate tag, left-aligned; the value column starts at the same x.
        // With the `.standard` 2×4 CPU grid the tag column is widened to the CPU label (~34 pt) so
        // both core halves line up across the whole card.
        let hasCoreGrid = rows.contains { $0.corePair != nil }
        var labelCol: CGFloat = 0
        for tag in ["FPS", "CPU", "GPU", "VPU", "PWR", "MEM", "OSD"] {
            let w = (tag as NSString).size(withAttributes: [.font: labelFont]).width
            if w > labelCol { labelCol = w }
        }
        labelCol = ceil(labelCol) + 1
        if hasCoreGrid { labelCol = max(labelCol, 34 * unit) }
        let gap = max(2, (fontPx * 0.42).rounded())
        let valueLeft = padX + labelCol + gap
        let valueRight = width - padX
        let valueCol = valueRight - valueLeft
        guard valueCol >= 4 else { return nil }

        // The value column is split into two equal halves around a 1px vertical divider.
        let coreEdgePad = max(2, (3 * unit).rounded())
        let dividerX = floor((valueLeft + valueRight) / 2)
        let leftHalfStart = valueLeft
        let leftHalfEnd = dividerX - coreEdgePad
        let rightHalfStart = dividerX + 1 + coreEdgePad
        let rightHalfEnd = valueRight

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false
        format.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(size: pixelSize, format: format)
        let image = renderer.image { context in
            let cg = context.cgContext
            cg.clear(CGRect(origin: .zero, size: pixelSize))

            // `standard` preset: faint 1px separators centered in each row gap (rgba 1,1,1,0.10).
            // The four CPU core rows form one block: no lines between them, only at the block's
            // head and tail (plus between ordinary rows).
            if preset == .standard, n > 1, rowGap >= 2 {
                cg.setFillColor(osdColor(OsdPalette.separator).cgColor)
                for i in 0..<(n - 1) {
                    if rows[i].corePair != nil, rows[i + 1].corePair != nil { continue }
                    let yTop = contentTop + CGFloat(i) * (rowH + rowGap) + rowH + rowGap / 2
                    let yUp = floor(height - yTop - 0.5)
                    let yDown = height - yUp - 1
                    cg.fill(CGRect(x: padX, y: yDown, width: width - 2 * padX, height: 1))
                }
            }

            // One continuous 1px vertical divider centered in the value column, spanning the whole
            // CPU core block (core rows are always contiguous).
            var coreStart: Int?
            for (index, row) in rows.enumerated() where row.corePair != nil {
                if coreStart == nil { coreStart = index }
            }
            if hasCoreGrid, let first = coreStart {
                var last = first
                while last + 1 < n, rows[last + 1].corePair != nil { last += 1 }
                let top = contentTop + CGFloat(first) * (rowH + rowGap)
                let bottom = contentTop + CGFloat(last) * (rowH + rowGap) + rowH
                cg.setFillColor(osdColor(OsdPalette.separator).cgColor)
                cg.fill(CGRect(x: dividerX, y: top, width: 1, height: bottom - top))
            }

            for (i, row) in rows.enumerated() {
                let rowTop = contentTop + CGFloat(i) * (rowH + rowGap)
                let labelColor = osdColor(OsdPalette.label(for: row.tag))
                let labelAttrs: [NSAttributedString.Key: Any] = [
                    .font: labelFont,
                    .foregroundColor: labelColor,
                ]
                if !row.tag.isEmpty {
                    let labelSize = (row.tag as NSString).size(withAttributes: labelAttrs)
                    let labelTop = rowTop + (rowH - labelSize.height) / 2
                    (row.tag as NSString).draw(at: CGPoint(x: padX, y: labelTop), withAttributes: labelAttrs)
                }

                if let pair = row.corePair {
                    drawCoreCell(pair.left, startX: leftHalfStart, endX: leftHalfEnd,
                                 rowTop: rowTop, rowH: rowH,
                                 labelFont: coreLabelFont, valueFont: coreValueFont)
                    drawCoreCell(pair.right, startX: rightHalfStart, endX: rightHalfEnd,
                                 rowTop: rowTop, rowH: rowH,
                                 labelFont: coreLabelFont, valueFont: coreValueFont)
                    continue
                }

                // Value: shrink by 0.5px steps until it fits the right column (never truncated/overlapping).
                let valueColor = osdColor(OsdPalette.value(for: row.level))
                var valueFont = UIFont(name: "Menlo-Bold", size: fontPx)
                    ?? UIFont.monospacedSystemFont(ofSize: fontPx, weight: .bold)
                var valueAttrs: [NSAttributedString.Key: Any] = [
                    .font: valueFont,
                    .foregroundColor: valueColor,
                ]
                var valueSize = (row.value as NSString).size(withAttributes: valueAttrs)
                var size = fontPx
                while valueSize.width > valueCol, size > 5.0 {
                    size -= 0.5
                    valueFont = UIFont(name: "Menlo-Bold", size: size)
                        ?? UIFont.monospacedSystemFont(ofSize: size, weight: .bold)
                    valueAttrs[.font] = valueFont
                    valueSize = (row.value as NSString).size(withAttributes: valueAttrs)
                }
                var x = valueRight - valueSize.width
                if x < valueLeft { x = valueLeft }
                let valueTop = rowTop + (rowH - valueSize.height) / 2
                (row.value as NSString).draw(at: CGPoint(x: x, y: valueTop), withAttributes: valueAttrs)
            }
        }
        return image.cgImage
    }

    /// Draw one core cell: cluster-colored `C0`..`C7` on the left, right-aligned value on the
    /// right of its half (shrinks below `fontSize * 0.90` only if the column is still too narrow).
    private static func drawCoreCell(_ cell: OsdCoreCell,
                                     startX: CGFloat,
                                     endX: CGFloat,
                                     rowTop: CGFloat,
                                     rowH: CGFloat,
                                     labelFont: UIFont,
                                     valueFont: UIFont) {
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: labelFont,
            .foregroundColor: osdColor(OsdPalette.cluster(for: cell.cluster)),
        ]
        let labelSize = (cell.label as NSString).size(withAttributes: labelAttrs)
        let labelTop = rowTop + (rowH - labelSize.height) / 2
        (cell.label as NSString).draw(at: CGPoint(x: startX, y: labelTop), withAttributes: labelAttrs)

        let cellGap = max(1, (labelFont.pointSize * 0.30).rounded())
        let available = max(1, endX - startX - labelSize.width - cellGap)
        let valueColor = osdColor(OsdPalette.value(for: cell.level))
        var font = valueFont
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: valueColor]
        var size = (cell.value as NSString).size(withAttributes: attrs)
        var pointSize = font.pointSize
        while size.width > available, pointSize > 5.0 {
            pointSize -= 0.5
            font = UIFont(name: "Menlo-Bold", size: pointSize)
                ?? UIFont.monospacedSystemFont(ofSize: pointSize, weight: .bold)
            attrs[.font] = font
            size = (cell.value as NSString).size(withAttributes: attrs)
        }
        var x = endX - size.width
        if x < startX + labelSize.width + cellGap { x = startX + labelSize.width + cellGap }
        let top = rowTop + (rowH - size.height) / 2
        (cell.value as NSString).draw(at: CGPoint(x: x, y: top), withAttributes: attrs)
    }
}

// MARK: - CAContext renderer with dirty-check cache

/// Owns the in-process CAContext (level 1e6, displayable, ignores hit tests).
/// Called on the main actor only; deinit invalidates the context as a safety net.
final class OsdCAContextRenderer {
    /// Everything that affects the bitmap. Position/rotation are intentionally excluded so a
    /// drag/reorientation only updates the layer transform.
    private struct RenderKey: Equatable {
        let rows: [OsdMetricRow]
        let preset: OsdPreset
        let scale: Double
        let opacity: Double
        let orientation: OsdOrientation
        let width: Double
        let height: Double
        let screenScale: Double
    }

    private var context: AnyObject?
    private var rootLayer: CALayer?
    private(set) var isActive = false

    private var cachedKey: RenderKey?
    private var cachedImage: CGImage?
    private var lastCenter: CGPoint?
    private var lastRotation: CGFloat?

    deinit {
        if let context = context {
            OsdCAContextRuntime.callVoid(context, "invalidate")
        }
    }

    func invalidate() {
        if let context = context {
            OsdCAContextRuntime.callVoid(context, "invalidate")
        }
        context = nil
        rootLayer = nil
        isActive = false
        cachedKey = nil
        cachedImage = nil
        lastCenter = nil
        lastRotation = nil
    }

    private func ensureContext() -> Bool {
        if context != nil { return true }
        guard let contextClass = OsdCAContextRuntime.classNamed("CAContext"),
              let displayClass = OsdCAContextRuntime.classNamed("CADisplay"),
              let display = OsdCAContextRuntime.callClassNoArg(displayClass, "mainDisplay"),
              let displayId = OsdCAContextRuntime.callUInt32(display, "displayId") else {
            return false
        }
        var options: [String: Any] = [:]
        options[OsdCAContextRuntime.contextKey("kCAContextDisplayable", fallback: "displayable")] = true
        options[OsdCAContextRuntime.contextKey("kCAContextIgnoresHitTest", fallback: "ignoresHitTest")] = true
        options[OsdCAContextRuntime.contextKey("kCAContextDisplayId", fallback: "displayId")] = NSNumber(value: displayId)
        guard let created = OsdCAContextRuntime.callClassOneObject(contextClass,
                                                                  "remoteContextWithOptions:",
                                                                  options as NSDictionary) else {
            return false
        }
        OsdCAContextRuntime.setFloat(created, "setLevel:", 1_000_000.0)
        context = created
        return true
    }

    private func ensureLayer(in context: AnyObject) -> CALayer {
        if let existing = rootLayer { return existing }
        let created = CALayer()
        created.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        created.contentsGravity = .center
        created.masksToBounds = true
        created.isOpaque = false
        if created.responds(to: NSSelectorFromString("setAllowsHitTesting:")) {
            created.setValue(false, forKey: "allowsHitTesting")
        }
        OsdCAContextRuntime.setObject(context, "setLayer:", created)
        rootLayer = created
        cachedKey = nil
        cachedImage = nil
        lastCenter = nil
        lastRotation = nil
        return created
    }

    /// Render (or update) the overlay. Returns false when the private CAContext is unavailable.
    @discardableResult
    func render(config: OsdConfig, summary: OsdSummary, orientation: OsdOrientation) -> Bool {
        guard config.enabled else {
            invalidate()
            return true
        }
        guard ensureContext(), let context = context else { return false }

        let screen = UIScreen.main
        let physicalWidth = Double(screen.nativeBounds.width)
        let physicalHeight = Double(screen.nativeBounds.height)
        let screenScale = Double(screen.nativeScale)
        guard physicalWidth > 0, physicalHeight > 0, screenScale > 0 else { return false }

        let geometry = OsdLayoutMath.cardGeometry(for: config.preset)
        let rows = max(1, summary.rows.count)
        let heightPt = geometry.height(rowCount: rows)
        let unit = screenScale * config.scale
        let effectiveOrientation = orientation
        let logical = OsdLayoutMath.logicalScreenSize(physicalWidth: physicalWidth,
                                                      physicalHeight: physicalHeight,
                                                      orientation: effectiveOrientation)
        var boxWidth = (geometry.width * unit).rounded()
        var boxHeight = (heightPt * unit).rounded()
        if boxWidth > logical.width - 56 { boxWidth = max(1, logical.width - 56) }
        if boxHeight > logical.height - 88 { boxHeight = max(1, logical.height - 88) }
        let pixelSize = CGSize(width: boxWidth, height: boxHeight)
        let placement = OsdLayoutMath.computePhysicalPlacement(
            physicalWidth: physicalWidth,
            physicalHeight: physicalHeight,
            boxWidth: boxWidth,
            boxHeight: boxHeight,
            config: config,
            orientation: effectiveOrientation)
        let center = CGPoint(x: placement.centerX, y: placement.centerY)
        let rotation = CGFloat(placement.rotationRadians)

        let key = RenderKey(rows: summary.rows,
                            preset: config.preset,
                            scale: config.scale,
                            opacity: config.opacity,
                            orientation: effectiveOrientation,
                            width: boxWidth,
                            height: boxHeight,
                            screenScale: screenScale)
        let layer = ensureLayer(in: context)
        let needsBitmap = cachedKey != key || cachedImage == nil
        let needsPosition = lastCenter != center || lastRotation != rotation
        if !needsBitmap && !needsPosition {
            isActive = true
            return true
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if needsBitmap {
            let image = OsdOverlayImage.render(rows: summary.rows,
                                               preset: config.preset,
                                               scale: config.scale,
                                               screenScale: CGFloat(screenScale),
                                               pixelSize: pixelSize)
            layer.bounds = CGRect(origin: .zero, size: pixelSize)
            layer.cornerRadius = CGFloat(geometry.cornerRadius) * CGFloat(unit)
            layer.backgroundColor = osdColor(OsdRGB(red: OsdPalette.background.red,
                                                    green: OsdPalette.background.green,
                                                    blue: OsdPalette.background.blue,
                                                    alpha: config.opacity)).cgColor
            layer.borderWidth = CGFloat(1.5 * screenScale)
            layer.borderColor = osdColor(OsdPalette.border).cgColor
            layer.contentsScale = 1.0
            layer.contents = image
            cachedImage = image
            cachedKey = key
        }
        if needsPosition {
            layer.position = center
            layer.transform = CATransform3DMakeRotation(rotation, 0, 0, 1)
            lastCenter = center
            lastRotation = rotation
        }

        CATransaction.commit()
        CATransaction.flush()
        isActive = true
        return true
    }
}

// MARK: - iOS overlay host (lifecycle + background time + orientation detection)

/// Thin iOS host around `OsdCAContextRenderer`: owns UIKit lifecycle observers, the background
/// task that keeps the in-app CAContext alive, and orientation detection. `OsdEngine` keeps only
/// cross-platform control-plane logic.
@MainActor
final class OsdIOSOverlayController {
    private let renderer = OsdCAContextRenderer()
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    var onForeground: (() -> Void)?
    var onBackground: (() -> Void)?

    init() {
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                           object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.onBackground?() }
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                           object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.onForeground?() }
        }
    }

    func render(config: OsdConfig, summary: OsdSummary, orientation: OsdOrientation) -> Bool {
        renderer.render(config: config, summary: summary, orientation: orientation)
    }

    func invalidate() {
        renderer.invalidate()
    }

    /// Keep the in-app CAContext overlay alive for as long as the system grants background time.
    func beginBackgroundTaskIfNeeded(enabled: Bool, backend: OsdBackend) {
        guard enabled, backend == .inAppCAContext, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "DaguDiagOSD") { [weak self] in
            Task { @MainActor in self?.endBackgroundTask() }
        }
    }

    func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// Kernel `sensor.motion.orient` on dual track; otherwise the active scene's interface orientation.
    static func readOrientation(store: TelemetryStore?) -> OsdOrientation {
        if let store = store, store.mode == .dual,
           let raw = store.snapshot.raw("sensor.motion.orient"),
           let parsed = OsdOrientation.parse(raw) {
            return parsed
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
        guard let scene = scene else { return .portrait }
        switch scene.interfaceOrientation {
        case .portrait: return .portrait
        case .portraitUpsideDown: return .upsideDown
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        default: return .portrait
        }
    }
}

// MARK: - OsdEngine iPadOS daemon transport

/// iPadOS-only half of the engine's daemon handshake, kept beside the iOS overlay host so
/// `OsdEngine.swift` stays a pure cross-platform control plane. Same `OsdEngine` type.
extension OsdEngine {
    func syncWithDaemon() async {
        guard let store = store, store.mode == .dual else { return }
        let transport = URLSessionDiagdTransport(baseURL: store.baseURL)
        do {
            let status = try await transport.fetchOsdStatus()
            guard store.mode == .dual else { return }
            daemonInstalled = status.daemonInstalled
            guard status.daemonInstalled else {
                fallBackToInApp("dagu-osd 未安装：已使用 App 内 CAContext 悬浮窗")
                return
            }
            if OsdConfigStore.load() == nil, let remote = status.config { applyRemoteConfig(remote) }
            backend = .daemon
            lastNotice = nil
            applyConfigToBackends()
            updateTimerState()
            await pushConfigToDaemon(config)
        } catch {
            guard store.mode == .dual else { return }
            daemonInstalled = false
            fallBackToInApp("未连接 dagu-osd（/api/osd 不可用）：已使用 App 内 CAContext 悬浮窗")
        }
    }

    private func fallBackToInApp(_ notice: String) {
        let wasOtherBackend = backend != .inAppCAContext
        daemonInstalled = false
        if wasOtherBackend { backend = .inAppCAContext }
        if wasOtherBackend || config.enabled { applyConfigToBackends() }
        updateTimerState()
        if lastNotice != notice { lastNotice = notice }
    }

    private func pushConfigToDaemon(_ snapshot: OsdConfig) async {
        guard let store = store, store.mode == .dual, backend == .daemon else { return }
        let transport = URLSessionDiagdTransport(baseURL: store.baseURL)
        do {
            let status = try await transport.pushOsdConfig(snapshot)
            guard store.mode == .dual, backend == .daemon else { return }
            if !status.daemonInstalled { fallBackToInApp("dagu-osd 不可用：已切换 App 内 CAContext 悬浮窗") }
        } catch {
            guard store.mode == .dual, backend == .daemon else { return }
            fallBackToInApp("同步 dagu-osd 失败：已切换 App 内 CAContext 悬浮窗")
        }
    }

    func scheduleDaemonPushIfNeeded() {
        guard backend == .daemon, let store = store, store.mode == .dual else { return }
        daemonPushTask?.cancel()
        let snapshot = config
        daemonPushTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.pushConfigToDaemon(snapshot)
        }
    }

    /// During a drag, push the in-memory position to the daemon at most every 150 ms.
    func requestDragDaemonPush() {
        guard backend == .daemon, let store = store, store.mode == .dual else { return }
        dragPushDirty = true
        guard dragPushLoop == nil else { return }
        dragPushLoop = Task { [weak self] in
            var first = true
            while let self = self, !Task.isCancelled {
                if !first {
                    do { try await Task.sleep(nanoseconds: 150_000_000) } catch { break }
                    if Task.isCancelled { break }
                }
                first = false
                guard self.backend == .daemon, self.dragPushDirty else { break }
                self.dragPushDirty = false
                await self.pushConfigToDaemon(self.config)
            }
            self?.dragPushLoop = nil
            if self?.dragPushDirty == true { self?.requestDragDaemonPush() }
        }
    }

    func cancelDragPush() {
        dragPushLoop?.cancel()
        dragPushLoop = nil
        dragPushDirty = false
    }
}
#endif
