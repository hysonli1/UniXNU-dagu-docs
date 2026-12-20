// DaguDiag v3 — Phase 2 video codec page (minimal twin-tab layout).
//
// [硬解播放] 16 real clips -> AVAssetReader -> VTDecompressionSession -> display layer.
// [硬编测试] synthetic frames -> hardware encode (source preview) -> loopback decode -> replay.
// Both tabs share the same upper preview/metrics/control layout and the same lower selector row.

import SwiftUI
import AVFoundation
import QuartzCore
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Compact typography (≈0.75x of the default type ramp, 10–12.5 pt)

private enum VType {
    /// Card / panel title.
    static let title = Font.system(size: 12.5, weight: .semibold)
    /// Label of a metric row.
    static let metricLabel = Font.system(size: 10.5)
    /// Primary value of a metric row.
    static let metricValue = Font.system(size: 11.5, weight: .medium)
    /// Secondary detail of a metric row.
    static let metricDetail = Font.system(size: 10)
    /// Selector capsule / pill text.
    static let capsule = Font.system(size: 11)
    /// Dense secondary text (group labels, hints, preview captions).
    static let small = Font.system(size: 10.5)
    /// Smallest helper text.
    static let tiny = Font.system(size: 10)
    /// Sync address field.
    static let field = Font.system(size: 11.5, design: .monospaced)
}

// MARK: - Navigation

enum VideoTestTab: String, CaseIterable, Identifiable {
    case playback
    case encode

    var id: String { rawValue }

    var title: String {
        switch self {
        case .playback: return "硬解播放"
        case .encode: return "硬编测试"
        }
    }
}

enum VideoFullscreenTarget: String, Identifiable {
    case playback
    case source
    case replay

    var id: String { rawValue }
}

// MARK: - AVSampleBufferDisplayLayer host ownership

/// The in-page preview is the primary host; the fullscreen sheet is a temporary overlay host.
enum VideoLayerHostRole {
    case primary
    case overlay
}

@MainActor
protocol VideoLayerHosting: AnyObject {
    var containerLayer: CALayer { get }
    func mountDisplayLayer(_ layer: AVSampleBufferDisplayLayer)
    func unmountDisplayLayer(_ layer: AVSampleBufferDisplayLayer)
}

/// Owns the single `superlayer` slot of each AVSampleBufferDisplayLayer.
///
/// SwiftUI may create or tear down hosts in almost any order (adaptive layout changes, tab
/// switches, fullscreen sheet presentation/dismissal). Previously each representable attached the
/// layer itself, so an off-screen candidate could remove the layer from the visible window. Here
/// exactly one host is attached at a time: the overlay (fullscreen) wins while it exists, and
/// releasing it immediately mounts the layer back on the primary (in-page) host.
@MainActor
final class VideoLayerHostRegistry {
    static let shared = VideoLayerHostRegistry()

    private final class Slot {
        weak var primary: VideoLayerHosting?
        weak var overlay: VideoLayerHosting?
        weak var layer: AVSampleBufferDisplayLayer?
    }

    private var slots: [ObjectIdentifier: Slot] = [:]

    func claim(layer: AVSampleBufferDisplayLayer, host: VideoLayerHosting, role: VideoLayerHostRole) {
        let key = ObjectIdentifier(layer)
        let slot = slots[key] ?? Slot()
        slot.layer = layer
        slots[key] = slot
        switch role {
        case .primary:
            slot.primary = host
            // While a fullscreen sheet exists it owns the layer; never steal it back.
            if let overlay = slot.overlay, overlay !== host { return }
            host.mountDisplayLayer(layer)
        case .overlay:
            slot.overlay = host
            host.mountDisplayLayer(layer)
        }
    }

    func release(layer: AVSampleBufferDisplayLayer, host: VideoLayerHosting) {
        let key = ObjectIdentifier(layer)
        guard let slot = slots[key] else { return }
        if slot.overlay === host {
            slot.overlay = nil
            // Fullscreen sheet closed: hand the layer straight back to the in-page preview.
            if let primary = slot.primary, primary !== host {
                primary.mountDisplayLayer(layer)
            }
        } else if slot.primary === host {
            slot.primary = nil
            if slot.overlay == nil {
                host.unmountDisplayLayer(layer)
            }
        }
        if slot.primary == nil && slot.overlay == nil {
            slots.removeValue(forKey: key)
        }
    }

    /// Mounts the layer on whichever host should currently be visible (if-any).
    func reclaim(layer: AVSampleBufferDisplayLayer) {
        let key = ObjectIdentifier(layer)
        guard let slot = slots[key] else { return }
        if let overlay = slot.overlay {
            overlay.mountDisplayLayer(layer)
        } else if let primary = slot.primary {
            primary.mountDisplayLayer(layer)
        } else {
            slots.removeValue(forKey: key)
        }
    }

    func reclaimAll() {
        for key in Array(slots.keys) {
            guard let layer = slots[key]?.layer else {
                slots.removeValue(forKey: key)
                continue
            }
            reclaim(layer: layer)
        }
    }
}

#if os(iOS)
final class VideoLayerHostView: UIView, VideoLayerHosting {
    weak var managedDisplayLayer: AVSampleBufferDisplayLayer?
    weak var hostedDisplayLayer: AVSampleBufferDisplayLayer?

    var containerLayer: CALayer { layer }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncHostedLayerFrame()
    }

    func mountDisplayLayer(_ displayLayer: AVSampleBufferDisplayLayer) {
        managedDisplayLayer = displayLayer
        hostedDisplayLayer = displayLayer
        displayLayer.videoGravity = .resizeAspect
        displayLayer.isHidden = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if displayLayer.superlayer !== layer {
            displayLayer.removeFromSuperlayer()
            layer.addSublayer(displayLayer)
        }
        displayLayer.frame = bounds
        CATransaction.commit()
        setNeedsLayout()
    }

    func unmountDisplayLayer(_ displayLayer: AVSampleBufferDisplayLayer) {
        guard displayLayer.superlayer === layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.removeFromSuperlayer()
        CATransaction.commit()
        if hostedDisplayLayer === displayLayer { hostedDisplayLayer = nil }
    }

    func syncHostedLayerFrame() {
        guard let hosted = hostedDisplayLayer, hosted.superlayer === layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hosted.videoGravity = .resizeAspect
        hosted.frame = bounds
        CATransaction.commit()
    }
}

struct VideoLayerView: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    let role: VideoLayerHostRole

    final class Coordinator {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> VideoLayerHostView {
        let view = VideoLayerHostView()
        view.backgroundColor = .black
        view.clipsToBounds = true
        VideoLayerHostRegistry.shared.claim(layer: layer, host: view, role: role)
        return view
    }

    func updateUIView(_ uiView: VideoLayerHostView, context: Context) {
        VideoLayerHostRegistry.shared.claim(layer: layer, host: uiView, role: role)
    }

    static func dismantleUIView(_ uiView: VideoLayerHostView, coordinator: Coordinator) {
        guard let layer = uiView.managedDisplayLayer else { return }
        VideoLayerHostRegistry.shared.release(layer: layer, host: uiView)
    }
}
#else
final class VideoLayerHostView: NSView, VideoLayerHosting {
    weak var managedDisplayLayer: AVSampleBufferDisplayLayer?
    weak var hostedDisplayLayer: AVSampleBufferDisplayLayer?

    var containerLayer: CALayer {
        if let layer = layer { return layer }
        wantsLayer = true
        if let layer = layer { return layer }
        let created = CALayer()
        self.layer = created
        return created
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncHostedLayerFrame()
    }

    override func layout() {
        super.layout()
        syncHostedLayerFrame()
    }

    func mountDisplayLayer(_ displayLayer: AVSampleBufferDisplayLayer) {
        managedDisplayLayer = displayLayer
        hostedDisplayLayer = displayLayer
        displayLayer.videoGravity = .resizeAspect
        displayLayer.isHidden = false
        let container = containerLayer
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if displayLayer.superlayer !== container {
            displayLayer.removeFromSuperlayer()
            container.addSublayer(displayLayer)
        }
        displayLayer.frame = bounds
        CATransaction.commit()
        needsLayout = true
    }

    func unmountDisplayLayer(_ displayLayer: AVSampleBufferDisplayLayer) {
        guard displayLayer.superlayer === containerLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.removeFromSuperlayer()
        CATransaction.commit()
        if hostedDisplayLayer === displayLayer { hostedDisplayLayer = nil }
    }

    func syncHostedLayerFrame() {
        guard let hosted = hostedDisplayLayer, hosted.superlayer === containerLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hosted.videoGravity = .resizeAspect
        hosted.frame = bounds
        CATransaction.commit()
    }
}

struct VideoLayerView: NSViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    let role: VideoLayerHostRole

    final class Coordinator {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> VideoLayerHostView {
        let view = VideoLayerHostView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        view.layer?.masksToBounds = true
        VideoLayerHostRegistry.shared.claim(layer: layer, host: view, role: role)
        return view
    }

    func updateNSView(_ nsView: VideoLayerHostView, context: Context) {
        VideoLayerHostRegistry.shared.claim(layer: layer, host: nsView, role: role)
    }

    static func dismantleNSView(_ nsView: VideoLayerHostView, coordinator: Coordinator) {
        guard let layer = nsView.managedDisplayLayer else { return }
        VideoLayerHostRegistry.shared.release(layer: layer, host: nsView)
    }
}
#endif

// MARK: - Small UI pieces

private struct VideoPanel<Trailing: View, Content: View>: View {
    let title: String
    let systemImage: String
    let trailing: Trailing
    let content: Content

    init(_ title: String,
         systemImage: String,
         @ViewBuilder trailing: () -> Trailing,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self.trailing = trailing()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .foregroundStyle(.secondary)
                    .font(VType.small)
                Text(title)
                    .font(VType.title)
                Spacer(minLength: 0)
                trailing
            }
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .stroke(Color.primary.opacity(0.10), lineWidth: 0.5))
    }
}

private extension VideoPanel where Trailing == EmptyView {
    init(_ title: String, systemImage: String, @ViewBuilder content: () -> Content) {
        self.init(title, systemImage: systemImage, trailing: { EmptyView() }, content: content)
    }
}

/// Video-page metric row with the compact 0.75x type ramp (the shared `MetricRow` keeps its
/// global `.callout` sizes; this page opts into 10–11.5 pt so titles / metrics / capsules match
/// the rest of the compact shell).
private struct VideoMetricRow: View {
    let label: String
    let value: String
    var detail: String? = nil
    var color: Color = .primary

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(VType.metricLabel)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(VType.metricValue)
                .monospacedDigit()
                .foregroundStyle(color)
                .multilineTextAlignment(.trailing)
            if let detail = detail, !detail.isEmpty {
                Text(detail)
                    .font(VType.metricDetail)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }
}

/// 16:9 preview window. Width is capped (never fixed wider than its container), so it can shrink
/// without distortion in portrait / narrow SplitView layouts.
private struct PreviewWindow: View {
    let layer: AVSampleBufferDisplayLayer
    let placeholder: String?
    let errorText: String?
    let maxWidth: CGFloat
    let onFullscreen: () -> Void

    init(layer: AVSampleBufferDisplayLayer,
         placeholder: String?,
         errorText: String?,
         maxWidth: CGFloat,
         onFullscreen: @escaping () -> Void) {
        self.layer = layer
        self.placeholder = placeholder
        self.errorText = errorText
        self.maxWidth = maxWidth
        self.onFullscreen = onFullscreen
    }

    var body: some View {
        ZStack {
            VideoLayerView(layer: layer, role: .primary)

            if let errorText = errorText, !errorText.isEmpty {
                Text(errorText)
                    .font(VType.tiny)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .padding(6)
                    .background(Color.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 6))
                    .padding(6)
            } else if let placeholder = placeholder, !placeholder.isEmpty {
                Text(placeholder)
                    .font(VType.small)
                    .foregroundStyle(.secondary)
            }

            VStack {
                HStack {
                    Spacer(minLength: 0)
                    Button {
                        onFullscreen()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 22, height: 22)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("全屏")
                }
                Spacer(minLength: 0)
            }
            .padding(6)
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .frame(maxWidth: maxWidth)
        .background(Color.black)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .stroke(Color.primary.opacity(0.12), lineWidth: 0.5))
    }
}

private struct TagFlowLayout: Layout {
    var spacing: CGFloat = 6

    /// P1-4: cache the measured capsule sizes / wrapped frames for the last width so
    /// `placeSubviews` reuses `sizeThatFits` instead of measuring every capsule again (2N -> N).
    struct Cache {
        var maxWidth: CGFloat = -1
        var spacing: CGFloat = -1
        var subviewCount: Int = -1
        var frames: [CGRect] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
        var valid = false
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(subviewCount: subviews.count)
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        // Subview identities / content (e.g. a capsule changing weight when selected) may have
        // changed: drop the cached sizes; width / count are re-validated in `ensureArrangement`.
        cache.valid = false
        cache.subviewCount = subviews.count
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let limit = proposal.width ?? .greatestFiniteMagnitude
        ensureArrangement(maxWidth: limit, subviews: subviews, cache: &cache)
        let width = proposal.width ?? cache.width
        return CGSize(width: width, height: cache.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        ensureArrangement(maxWidth: bounds.width, subviews: subviews, cache: &cache)
        for (index, subview) in subviews.enumerated() where index < cache.frames.count {
            let frame = cache.frames[index]
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }

    private func ensureArrangement(maxWidth: CGFloat, subviews: Subviews, cache: inout Cache) {
        let limit = maxWidth.isFinite ? max(1, maxWidth) : CGFloat.greatestFiniteMagnitude
        if cache.valid,
           cache.maxWidth == limit,
           cache.spacing == spacing,
           cache.subviewCount == subviews.count,
           cache.frames.count == subviews.count {
            return
        }
        let arranged = arrange(subviews: subviews, maxWidth: limit)
        cache.maxWidth = limit
        cache.spacing = spacing
        cache.subviewCount = subviews.count
        cache.frames = arranged.frames
        cache.width = arranged.width
        cache.height = arranged.height
        cache.valid = true
    }

    private func arrange(subviews: Subviews, maxWidth: CGFloat) -> (frames: [CGRect], width: CGFloat, height: CGFloat) {
        var frames: [CGRect] = []
        frames.reserveCapacity(subviews.count)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var contentWidth: CGFloat = 0
        let limit = maxWidth.isFinite ? max(1, maxWidth) : CGFloat.greatestFiniteMagnitude
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let width = min(size.width, limit)
            if x > 0, x + width > limit {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(CGRect(x: x, y: y, width: width, height: size.height))
            x += width + spacing
            contentWidth = max(contentWidth, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return (frames, contentWidth, y + rowHeight)
    }
}

private struct PlaybackSourceCapsule: View {
    let title: String
    let status: VideoSourceStatus
    let selected: Bool
    /// false = the clip is not on disk yet (tap opens the sync sheet).
    let available: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if available {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 6, height: 6)
                } else {
                    Image(systemName: "arrow.down.circle")
                        .font(VType.tiny)
                        .foregroundStyle(.secondary)
                }
                Text(title)
                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
                    .foregroundStyle(available ? Color.primary : Color.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(available
                ? (selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
                : Color.primary.opacity(0.025)))
            .overlay(Capsule().stroke(strokeColor, style: strokeStyle))
            .opacity(available ? 1 : 0.68)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(available ? "点击播放" : "未下载，点右上角「同步片源」")
    }

    private var strokeColor: Color {
        if selected { return Color.accentColor.opacity(0.55) }
        if !available { return Color.primary.opacity(0.22) }
        return .clear
    }

    private var strokeStyle: StrokeStyle {
        available ? StrokeStyle(lineWidth: 1) : StrokeStyle(lineWidth: 0.8, dash: [3, 2])
    }

    private var statusColor: Color {
        switch status {
        case .untested: return Color.secondary.opacity(0.55)
        case .pass: return DiagColor.ok
        case .fail: return DiagColor.bad
        }
    }
}

private struct EncodePresetCapsule: View {
    let preset: VideoEncodePreset
    let outcome: VideoEncodeOutcome?
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(preset.title)
                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
                if let outcome = outcome {
                    Text(outcomeText(outcome))
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(outcome.success ? DiagColor.ok : DiagColor.bad)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06)))
            .overlay(Capsule().stroke(selected ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func outcomeText(_ outcome: VideoEncodeOutcome) -> String {
        let mark = outcome.success ? "✓" : "✗"
        if let fps = outcome.fps {
            return String(format: "%.0f fps %@", locale: Locale(identifier: "en_US_POSIX"), fps, mark)
        }
        return mark
    }
}

private struct FullscreenVideoView: View {
    let layer: AVSampleBufferDisplayLayer
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black
                .ignoresSafeArea()
            VideoLayerView(layer: layer, role: .overlay)
                .ignoresSafeArea()
            Button {
                dismiss()
            } label: {
                Label("退出", systemImage: "xmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .padding(16)
        }
    }
}

// MARK: - Export document

/// Export-only document. The save panel asks for the wrapper once and writes the file that is
/// already on disk; the URL-backed `FileWrapper` stores no copy of the bytes in memory here, so
/// even a large playback clip is not loaded into the app.
/// Minimal Wi-Fi "同步片源" sheet. Address is persisted in UserDefaults via @AppStorage.
private struct VideoSyncSheet: View {
    @ObservedObject var engine: VideoTestEngine
    let hint: String?
    @Environment(\.dismiss) private var dismiss
    @AppStorage("dagudiag.videoSyncBaseURL") private var baseURL = VideoTestEngine.defaultSyncBaseURL

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "wifi")
                    .foregroundStyle(.secondary)
                Text("同步片源")
                    .font(VType.title)
                Spacer(minLength: 0)
                Button("关闭") { dismiss() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            Text("输入局域网中运行 web-diag（server.py）的地址，片源会下载到本机持久目录，重装 App 后仍保留。")
                .font(VType.small)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let hint, !engine.isSyncing {
                Text(hint)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(DiagColor.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }

            addressField
                .textFieldStyle(.roundedBorder)
                .font(VType.field)
                .disabled(engine.isSyncing)

            if baseURL.trimmingCharacters(in: .whitespacesAndNewlines) != VideoTestEngine.defaultSyncBaseURL {
                Button("恢复默认地址 \(VideoTestEngine.defaultSyncBaseURL)") {
                    baseURL = VideoTestEngine.defaultSyncBaseURL
                }
                .buttonStyle(.plain)
                .font(VType.tiny)
                .foregroundStyle(.secondary)
                .disabled(engine.isSyncing)
            }

            if engine.isSyncing {
                VStack(alignment: .leading, spacing: 5) {
                    ProgressView(value: engine.syncFraction)
                        .progressViewStyle(.linear)
                    Text(progressText)
                        .font(VType.small)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            if let error = engine.syncError {
                Text(error)
                    .font(VType.small)
                    .foregroundStyle(DiagColor.bad)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let summary = engine.syncSummary {
                Text(summary)
                    .font(VType.small)
                    .foregroundStyle(DiagColor.ok)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !engine.isSyncing, engine.syncError == nil, engine.syncSummary == nil {
                Text("点「开始同步」自动补齐缺失片源；本机已存在且大小一致的文件会自动跳过。")
                    .font(VType.tiny)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button(engine.isSyncing ? "同步中…" : "开始同步") {
                    engine.startSync(baseURLString: baseURL)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(engine.isSyncing)

                if engine.isSyncing {
                    Button("取消同步") { engine.cancelSync() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            // Migrate users whose stored value is empty (previous default) to the Mac address.
            if baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                baseURL = VideoTestEngine.defaultSyncBaseURL
            }
        }
    }

    private var progressText: String {
        guard engine.syncTotal > 0 else { return "正在连接服务器…" }
        return "同步中 \(engine.syncCompleted)/\(engine.syncTotal) · \(engine.syncCurrentFile)"
    }

    @ViewBuilder
    private var addressField: some View {
        #if os(iOS)
        TextField(VideoTestEngine.defaultSyncBaseURL, text: $baseURL)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        #else
        TextField(VideoTestEngine.defaultSyncBaseURL, text: $baseURL)
            .autocorrectionDisabled()
        #endif
    }
}

struct VideoFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.mpeg4Movie, .movie, .quickTimeMovie] }

    private let sourceURL: URL

    init(sourceURL: URL) {
        self.sourceURL = sourceURL
    }

    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.fileReadUnsupportedScheme)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try FileWrapper(url: sourceURL, options: [])
    }
}

// MARK: - Page

struct VideoTestView: View {
    @EnvironmentObject private var store: TelemetryStore
    @StateObject private var engine = VideoTestEngine()
    @State private var tab: VideoTestTab = .playback
    @State private var encodeMode: VideoEncodeMode = .realtime
    @State private var showImporter = false
    @State private var fullscreenTarget: VideoFullscreenTarget?
    /// Width of the page viewport, read once in a `.background(GeometryReader)` below.
    @State private var contentWidth: CGFloat = 900
    // Shared export sheet state (Tab 1 saves the selected clip, Tab 2 saves the encoded MP4).
    @State private var exportDocument: VideoFileDocument?
    @State private var isExportSheetPresented = false
    @State private var exportContentType: UTType = .mpeg4Movie
    @State private var exportDefaultFilename = "video.mp4"
    @State private var exportNotice: String?
    @State private var exportNoticeIsError = false
    @State private var exportTempURLToClean: URL?
    @State private var isEncodedExporting = false
    // Wi-Fi 片源同步弹窗状态
    @State private var showVideoSyncSheet = false
    @State private var videoSyncHint: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                topBar
                if tab == .playback {
                    playbackContent
                } else {
                    encodeContent
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Single width read: drives the AnyLayout swap below. No ViewThatFits anywhere near a
        // VideoLayerView, so a layer always has exactly one primary host.
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { contentWidth = proxy.size.width }
                    .onChange(of: proxy.size.width) { _, width in
                        contentWidth = width
                    }
            }
        )
        .onChange(of: tab) { _, _ in
            engine.stopAll()
            exportNotice = nil
        }
        .onChange(of: encodeMode) { _, _ in
            engine.stopEncode()
        }
        .onChange(of: fullscreenTarget) { _, newValue in
            guard newValue == nil else { return }
            // Closing the fullscreen sheet must hand the layer back to the in-page window. The
            // overlay's dismantle normally does this; reclaim is a no-op safety net if SwiftUI
            // already released the overlay.
            Task { @MainActor in
                VideoLayerHostRegistry.shared.reclaimAll()
            }
        }
        .onDisappear {
            engine.stopAll()
        }
        .onAppear {
            engine.refreshSources()
        }
        .sheet(isPresented: $showVideoSyncSheet) {
            #if os(macOS)
            VideoSyncSheet(engine: engine, hint: videoSyncHint)
                .frame(minWidth: 440, minHeight: 260)
            #else
            VideoSyncSheet(engine: engine, hint: videoSyncHint)
                .presentationDetents([.medium, .large])
            #endif
        }
        .fileExporter(isPresented: $isExportSheetPresented,
                      document: exportDocument,
                      contentType: exportContentType,
                      defaultFilename: exportDefaultFilename) { result in
            handleExportCompletion(result)
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.movie, .mpeg4Movie, .quickTimeMovie],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                engine.importLocalFiles(urls)
            }
        }
        #if os(iOS)
        .fullScreenCover(item: $fullscreenTarget) { target in
            videoFullscreenView(target)
        }
        #else
        .sheet(item: $fullscreenTarget) { target in
            videoFullscreenView(target)
                .frame(minWidth: 720, minHeight: 420)
        }
        #endif
    }

    // MARK: Top bar

    private var topBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                topPicker
                Spacer(minLength: 6)
                topCapabilities
                    .layoutPriority(1)
                topVPU
            }
            VStack(alignment: .leading, spacing: 6) {
                topPicker
                HStack(spacing: 8) {
                    topCapabilities
                    Spacer(minLength: 6)
                    topVPU
                }
            }
        }
    }

    private var topPicker: some View {
        Picker("测试模式", selection: $tab) {
            ForEach(VideoTestTab.allCases) { item in
                Text(item.title).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: 220)
    }

    private var topCapabilities: some View {
        HStack(spacing: 5) {
            ForEach(engine.codecCapabilities) { capability in
                StatusPill(capability.hardwareDecodeSupported ? "\(capability.name) ✓" : capability.name,
                           color: capability.hardwareDecodeSupported ? DiagColor.ok : .gray)
            }
        }
    }

    private var topVPU: some View {
        HStack(spacing: 5) {
            Text("VPU \(vpuInlineText)")
                .font(VType.small)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let badge = vpuSourceBadge {
                SourceTag(badge)
            }
        }
    }

    // MARK: - Tab 1: 硬解播放

    /// Wide page: preview | metrics+controls side by side. Narrow page: stacked. Both branches
    /// are the same single view tree rearranged by AnyLayout, so each AVSampleBufferDisplayLayer
    /// keeps exactly one in-page host for its whole lifetime.
    private var isWide: Bool { contentWidth >= 660 }

    private var playbackContent: some View {
        VStack(spacing: 10) {
            VideoPanel("硬解播放", systemImage: "play.rectangle") {
                playbackAdaptiveLayout
            }
            VideoPanel("测试片源", systemImage: "film.stack") {
                Button {
                    videoSyncHint = nil
                    showVideoSyncSheet = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: syncButtonIcon)
                        Text(syncButtonTitle)
                            .monospacedDigit()
                    }
                    .font(VType.capsule)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("通过局域网从 web-diag 同步片源到本机")
            } content: {
                playbackSources
            }
        }
    }

    private var syncButtonTitle: String {
        if engine.isSyncing {
            return engine.syncTotal > 0
                ? "同步中 \(engine.syncCompleted)/\(engine.syncTotal)"
                : "同步中…"
        }
        let available = engine.availableStandardSourceCount
        let total = engine.standardSourceCount
        if available >= total {
            return "已就绪 \(available)/\(total)"
        }
        return available > 0 ? "同步片源 \(available)/\(total)" : "同步片源"
    }

    private var syncButtonIcon: String {
        if engine.isSyncing { return "arrow.triangle.2.circlepath" }
        if engine.availableStandardSourceCount >= engine.standardSourceCount {
            return "checkmark.circle"
        }
        return "square.and.arrow.down"
    }

    private var playbackAdaptiveLayout: some View {
        let layout = isWide
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 14))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
        return layout {
            playbackPreview
                .frame(width: isWide ? 280 : nil)
            VStack(alignment: .leading, spacing: 7) {
                playbackMetrics
                playbackControls
                exportNoticeView
            }
            .frame(minWidth: isWide ? 250 : 0, maxWidth: .infinity, alignment: .leading)
        }
    }

    private var playbackPreview: some View {
        PreviewWindow(layer: engine.playbackLayer,
                      placeholder: playbackPlaceholder,
                      errorText: engine.playbackError,
                      maxWidth: 280) {
            fullscreenTarget = .playback
        }
    }

    private var playbackPlaceholder: String? {
        if engine.isPlaybackLoading { return "加载中" }
        if engine.selectedSourceID == nil { return "—" }
        return nil
    }

    private var playbackMetrics: some View {
        VStack(alignment: .leading, spacing: 7) {
            VideoMetricRow(label: "片源", value: playbackSourceText, color: playbackSourceColor)
            VideoMetricRow(label: "帧率",
                           value: Fmt.withUnit(engine.playbackFPS, "fps", decimals: 1),
                           detail: "首帧 \(Fmt.withUnit(engine.playbackFirstFrameMs, "ms", decimals: 1))")
            VideoMetricRow(label: "帧 / 掉帧", value: playbackFramesText)
            VideoMetricRow(label: "VPU", value: vpuInlineText)
        }
    }

    private var playbackSourceText: String {
        let title = engine.currentSourceTitle
        guard title != "—" else { return "—" }
        let badge: String
        if engine.isPlaybackLoading {
            badge = "…"
        } else if let hardware = engine.hardwareDecode {
            badge = hardware ? "硬解" : "软解"
        } else {
            badge = "—"
        }
        if engine.isPlaybackLoading {
            return "\(title) · \(badge)"
        }
        let audioTag = engine.playbackHasAudio ? (engine.isPlaybackMuted ? "静音" : "有声") : "无音轨"
        return "\(title) · \(badge) · \(audioTag)"
    }

    private var playbackSourceColor: Color {
        guard !engine.isPlaybackLoading, let hardware = engine.hardwareDecode else { return .primary }
        return hardware ? DiagColor.ok : DiagColor.warn
    }

    private var playbackFramesText: String {
        let total = engine.playbackTotalFrames
        let dropped = engine.playbackDroppedFrames
        guard total > 0 else { return "—" }
        let rate = Double(dropped) / Double(max(1, total)) * 100
        let rateText = String(format: "%.1f%%", locale: Locale(identifier: "en_US_POSIX"), rate)
        return "\(total) / \(dropped) · \(rateText)"
    }

    private var playbackControls: some View {
        HStack(spacing: 8) {
            Button(playbackToggleTitle) {
                engine.togglePlayback()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(engine.isPlaybackLoading)

            Button("下一个") {
                engine.nextSource()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("全测") {
                engine.playAllSources()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("停止") {
                engine.stopPlayback()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!engine.isPlaybackRunning && !engine.isPlaybackLoading)

            Button {
                engine.togglePlaybackMute()
            } label: {
                Image(systemName: engine.isPlaybackMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(engine.isPlaybackMuted ? "取消静音" : "静音")

            Button("保存") {
                presentPlaybackExport()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(engine.selectedSourceURL == nil)
            .help("将当前片源另存到文件")

            Spacer(minLength: 0)

            if engine.isPlaybackLoading {
                ProgressView()
                    .controlSize(.mini)
            }
        }
    }

    private var playbackToggleTitle: String {
        if engine.isPlaybackPaused { return "播放" }
        if engine.isPlaybackRunning { return "暂停" }
        return "播放"
    }

    private var playbackSources: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(VideoSourceGroup.allCases) { group in
                if group == .other || !sources(in: group).isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Text(group.title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 42, alignment: .leading)
                            .padding(.top, 4)

                        TagFlowLayout(spacing: 6) {
                            ForEach(sources(in: group)) { source in
                                PlaybackSourceCapsule(
                                    title: source.title,
                                    status: engine.sourceStatuses[source.id] ?? .untested,
                                    selected: engine.selectedSourceID == source.id,
                                    available: source.isAvailable
                                ) {
                                    if source.isAvailable {
                                        videoSyncHint = nil
                                        engine.play(sourceID: source.id)
                                    } else {
                                        videoSyncHint = "「\(source.title)」尚未下载，请点右上角「同步片源」"
                                        showVideoSyncSheet = true
                                    }
                                }
                            }
                            if group == .other {
                                Button {
                                    showImporter = true
                                } label: {
                                    Label("本地文件", systemImage: "plus")
                                        .font(.system(size: 11, weight: .medium))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                                        .overlay(Capsule().stroke(Color.primary.opacity(0.18), lineWidth: 0.5))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            if let importError = engine.localImportError {
                Text(importError)
                    .font(VType.tiny)
                    .foregroundStyle(DiagColor.bad)
                    .lineLimit(2)
            }
            if engine.availableStandardSourceCount < engine.standardSourceCount {
                Text("带下载图标的片源尚未下载，点右上角「同步片源」通过 Wi-Fi 补齐（重装后仍保留）。")
                    .font(VType.tiny)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func sources(in group: VideoSourceGroup) -> [VideoSource] {
        engine.sources.filter { $0.group == group }
    }

    // MARK: - Tab 2: 硬编测试

    private var encodeContent: some View {
        VStack(spacing: 10) {
            VideoPanel("硬编测试", systemImage: "waveform.badge.plus") {
                encodeAdaptiveLayout
            }
            VideoPanel("点击测试", systemImage: "hand.tap") {
                Picker("编码质量", selection: $encodeMode) {
                    ForEach(VideoEncodeMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 110)
                .controlSize(.small)
            } content: {
                encodePresets
            }
        }
    }

    private var encodeAdaptiveLayout: some View {
        let layout = isWide
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 14))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
        return layout {
            encodeDualPreview
            VStack(alignment: .leading, spacing: 7) {
                encodeMetrics
                encodeControls
                exportNoticeView
            }
            .frame(minWidth: isWide ? 250 : 0, maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The only two hosts for the encode tab's source/replay layers. Preview windows stay
    /// flexible (each capped at 240 pt by PreviewWindow) so the side-by-side layout fits the
    /// 660 pt breakpoint without overflowing.
    private var encodeDualPreview: some View {
        HStack(alignment: .top, spacing: 10) {
            previewColumn(title: "源画面") {
                encodeSourcePreview
            }
            previewColumn(title: "回放") {
                encodeReplayPreview
            }
        }
    }

    private func previewColumn<Content: View>(title: String,
                                              @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 4) {
            content()
            Text(title)
                .font(VType.small)
                .foregroundStyle(.secondary)
        }
    }

    private var encodeSourcePreview: some View {
        PreviewWindow(layer: engine.encodeSourceLayer,
                      placeholder: engine.encodeSourcePlaceholder,
                      errorText: nil,
                      maxWidth: 240) {
            fullscreenTarget = .source
        }
    }

    private var encodeReplayPreview: some View {
        PreviewWindow(layer: engine.encodeReplayLayer,
                      placeholder: engine.encodePreviewPlaceholder,
                      errorText: engine.encodeError,
                      maxWidth: 240) {
            fullscreenTarget = .replay
        }
    }

    private var currentEncodePreset: VideoEncodePreset? {
        engine.selectedEncodePresetID.flatMap { VideoEncodePreset.preset(id: $0) }
    }

    private var currentEncodeSummary: VideoEncodeSummary? {
        guard let summary = engine.currentEncodeSummary, summary.mode == encodeMode else { return nil }
        return summary
    }

    private var encodeMetrics: some View {
        VStack(alignment: .leading, spacing: 7) {
            VideoMetricRow(label: "目标", value: encodeSlotTitle, detail: encodeProgressDetail)
            VideoMetricRow(label: "实测", value: encodeVerifiedText, color: encodeVerifiedColor)
            VideoMetricRow(label: "速度", value: encodeSpeedText, detail: encodeSpeedDetail)
            VideoMetricRow(label: "硬件", value: encodeHardwareText, color: encodeHardwareColor)
            VideoMetricRow(label: "码率 / 体积", value: encodeBitrateText)
        }
    }

    private var encodeSlotTitle: String {
        guard let preset = currentEncodePreset else { return "—" }
        return "\(preset.codecTitle) \(preset.width)×\(preset.height) @ \(preset.fps) fps"
    }

    /// Codec × resolution × fps read back from the encoder's `CMFormatDescription` and sample PTS.
    private var encodeVerifiedText: String {
        guard let summary = currentEncodeSummary,
              let actual = summary.actualOutputText else { return "—" }
        let mark = summary.actualMatchesPreset && summary.success ? "✓" : "✗"
        return "\(actual) \(mark)"
    }

    private var encodeVerifiedColor: Color {
        guard let summary = currentEncodeSummary, summary.actualOutputText != nil else { return .secondary }
        return summary.actualMatchesPreset && summary.success ? DiagColor.ok : DiagColor.bad
    }

    private var encodeProgressDetail: String? {
        guard engine.isEncodeRunning else { return nil }
        return "\(engine.liveEncodedFrames)/\(engine.encodeFrameCount) → \(engine.liveDecodedFrames)/\(engine.encodeFrameCount)"
    }

    private var encodeSpeedText: String {
        guard let summary = currentEncodeSummary, summary.encodedFrames > 0 else { return "—" }
        return Fmt.withUnit(summary.encodeFPS, "fps", decimals: 1)
    }

    private var encodeSpeedDetail: String? {
        guard let summary = currentEncodeSummary, summary.encodedFrames > 0 else { return nil }
        return Fmt.withUnit(summary.averageEncodeMs, "ms/帧", decimals: 1)
    }

    private var encodeHardwareText: String {
        guard let summary = currentEncodeSummary else { return "—" }
        let hardwarePart: String
        if let hardware = summary.hardwareEncoder {
            hardwarePart = hardware ? "硬编 ✓" : "软编"
        } else {
            hardwarePart = "硬编 —"
        }
        let loopPassed = summary.encodedFrames >= summary.requestedFrames
            && summary.decodedFrames >= summary.requestedFrames
        return "\(hardwarePart) · \(loopPassed ? "回环 ✓" : "回环 ✗")"
    }

    private var encodeHardwareColor: Color {
        guard let summary = currentEncodeSummary else { return .secondary }
        return summary.success ? DiagColor.ok : DiagColor.bad
    }

    private var encodeBitrateText: String {
        guard let summary = currentEncodeSummary, let bitrate = summary.bitrateMbps else { return "—" }
        return String(format: "%.2f Mbps · %.2f MiB",
                      locale: Locale(identifier: "en_US_POSIX"),
                      bitrate,
                      summary.sizeMiB)
    }

    private var encodeControls: some View {
        HStack(spacing: 8) {
            Button("开始测试") {
                let preset = currentEncodePreset ?? VideoEncodePreset.all[0]
                engine.startEncodeTest(preset: preset, mode: encodeMode)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(engine.isEncodeRunning)

            Button("回放画面") {
                engine.replayEncoded()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(engine.isEncodeRunning || engine.isReplayRunning || !engine.canReplayEncoded)

            Button("全测") {
                engine.startEncodeAll(mode: encodeMode)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(engine.isEncodeRunning)

            Button("停止") {
                engine.stopEncode()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!engine.isEncodeRunning && !engine.isReplayRunning)

            Button("保存") {
                saveEncodedVideo()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!engine.canExportEncodedVideo || isEncodedExporting)
            .help("将已编码帧无损写入 MP4 并另存到文件")

            Spacer(minLength: 0)

            if engine.isEncodeRunning || engine.isReplayRunning || isEncodedExporting {
                ProgressView()
                    .controlSize(.mini)
            }
        }
    }

    private var encodePresets: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach([VideoCodecChoice.h264, VideoCodecChoice.hevc], id: \.self) { codec in
                HStack(alignment: .top, spacing: 8) {
                    Text(codec.shortName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 42, alignment: .leading)
                        .padding(.top, 4)

                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(["720p", "1080p", "4K"], id: \.self) { resolution in
                            HStack(alignment: .center, spacing: 8) {
                                Text(resolution)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 40, alignment: .leading)
                                TagFlowLayout(spacing: 6) {
                                    ForEach(presets(for: codec, resolution: resolution)) { preset in
                                        EncodePresetCapsule(
                                            preset: preset,
                                            outcome: engine.encodeOutcome(presetID: preset.id, mode: encodeMode),
                                            selected: engine.selectedEncodePresetID == preset.id
                                        ) {
                                            engine.startEncodeTest(preset: preset, mode: encodeMode)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func presets(for codec: VideoCodecChoice, resolution: String) -> [VideoEncodePreset] {
        VideoEncodePreset.presets(for: codec).filter { $0.resolutionTitle == resolution }
    }

    // MARK: - Save / export

    @ViewBuilder
    private var exportNoticeView: some View {
        if let notice = exportNotice {
            Text(notice)
                .font(VType.tiny)
                .foregroundStyle(exportNoticeIsError ? DiagColor.bad : DiagColor.ok)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func presentPlaybackExport() {
        guard let url = engine.selectedSourceURL else { return }
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "mov":
            exportContentType = .quickTimeMovie
        case "mp4", "m4v":
            exportContentType = .mpeg4Movie
        default:
            let type = UTType(filenameExtension: ext) ?? .mpeg4Movie
            exportContentType = type.conforms(to: .movie) ? type : .mpeg4Movie
        }
        exportDefaultFilename = url.lastPathComponent
        exportTempURLToClean = nil
        exportNotice = nil
        exportDocument = VideoFileDocument(sourceURL: url)
        isExportSheetPresented = true
    }

    private func saveEncodedVideo() {
        guard engine.canExportEncodedVideo, !isEncodedExporting else { return }
        isEncodedExporting = true
        exportNotice = nil
        Task { @MainActor in
            defer { isEncodedExporting = false }
            do {
                let url = try await engine.exportEncodedMP4()
                exportTempURLToClean = url
                exportContentType = .mpeg4Movie
                exportDefaultFilename = engine.encodedExportFilename
                exportDocument = VideoFileDocument(sourceURL: url)
                isExportSheetPresented = true
            } catch {
                exportNoticeIsError = true
                exportNotice = "导出失败：\(error.localizedDescription)"
            }
        }
    }

    private func handleExportCompletion(_ result: Result<URL, Error>) {
        if let temp = exportTempURLToClean {
            exportTempURLToClean = nil
            try? FileManager.default.removeItem(at: temp)
        }
        switch result {
        case .success(let url):
            exportNoticeIsError = false
            exportNotice = "已保存：\(url.lastPathComponent)"
        case .failure(let error):
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError {
                return
            }
            exportNoticeIsError = true
            exportNotice = "保存失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Fullscreen

    @ViewBuilder
    private func videoFullscreenView(_ target: VideoFullscreenTarget) -> some View {
        switch target {
        case .playback:
            FullscreenVideoView(layer: engine.playbackLayer)
        case .source:
            FullscreenVideoView(layer: engine.encodeSourceLayer)
        case .replay:
            FullscreenVideoView(layer: engine.encodeReplayLayer)
        }
    }

    // MARK: - VPU telemetry

    /// VPU frequency / thermal are kernel nodes, or mock values in 模拟 mode. In system-only
    /// mode and while offline there is no honest reading, so the row shows "—" with no badge.
    /// Frequency prefers the live kernel PULL node `vpu.freq_mhz`, falling back to `video.freq_mhz`.
    private var vpuReading: (frequency: Double?, temperature: Double?) {
        switch store.mode {
        case .systemOnly:
            return (nil, nil)
        case .mock:
            return (store.firstNumber(["vpu.freq_mhz", "video.freq_mhz"]),
                    store.snapshot.number("thermal.video_c") ?? store.videoTemperature())
        case .dual:
            guard store.connection == .online else { return (nil, nil) }
            return (store.firstNumber(["vpu.freq_mhz", "video.freq_mhz"]),
                    store.snapshot.number("thermal.video_c") ?? store.videoTemperature())
        }
    }

    private var vpuHasReading: Bool {
        let reading = vpuReading
        return reading.frequency != nil || reading.temperature != nil
    }

    private var vpuSourceBadge: DataSourceBadge? {
        switch store.mode {
        case .mock:
            return vpuHasReading ? .mock : nil
        case .dual:
            return (store.connection == .online && vpuHasReading) ? .kernel : nil
        case .systemOnly:
            return nil
        }
    }

    private var vpuInlineText: String {
        let reading = vpuReading
        if reading.frequency == nil && reading.temperature == nil { return "—" }
        return "\(Fmt.withUnit(reading.frequency, "MHz")) · \(Fmt.withUnit(reading.temperature, "°C", decimals: 1))"
    }
}
