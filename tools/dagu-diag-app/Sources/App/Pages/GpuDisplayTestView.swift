// DaguDiag v3 — Phase 2 GPU & display page.
//
// Metal device facts, a live MTKView render preview (rotating gradient + 1x/8x/32x fragment load)
// with FPS / 60-frame average / P95 frame time, screen geometry & brightness, 6 full-screen solid
// colours for dead-pixel / uniformity checks, and GPU telemetry from `dagu-diagd` (or Mock).

import SwiftUI
import MetalKit

// MARK: - Solid colour test

enum ScreenSolidColor: Int, CaseIterable, Identifiable {
    case red
    case green
    case blue
    case white
    case black
    case gray

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .red: return "红色"
        case .green: return "绿色"
        case .blue: return "蓝色"
        case .white: return "白色"
        case .black: return "黑色"
        case .gray: return "灰阶"
        }
    }

    var color: Color {
        switch self {
        case .red: return .red
        case .green: return .green
        case .blue: return .blue
        case .white: return .white
        case .black: return .black
        case .gray: return Color(white: 0.5)
        }
    }

    /// Hint text contrast on the solid colour.
    var prefersDarkText: Bool {
        switch self {
        case .white, .green, .gray: return true
        case .red, .blue, .black: return false
        }
    }
}

struct ScreenColorTestView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var index: Int

    private let colors = ScreenSolidColor.allCases

    init(initialIndex: Int) {
        let upper = max(0, ScreenSolidColor.allCases.count - 1)
        let clamped = min(max(initialIndex, 0), upper)
        _index = State(initialValue: clamped)
    }

    var body: some View {
        let current = ScreenSolidColor(rawValue: index) ?? .black
        ZStack {
            current.color
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    guard !colors.isEmpty else { return }
                    index = (index + 1) % colors.count
                }

            VStack {
                HStack {
                    Spacer(minLength: 0)
                    Button {
                        dismiss()
                    } label: {
                        Label("退出", systemImage: "xmark.circle.fill")
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                }
                Spacer(minLength: 0)
                Text("\(current.title) · 点按切换 \(index + 1)/\(colors.count)")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(current.prefersDarkText ? Color.black.opacity(0.72) : Color.white.opacity(0.88))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .allowsHitTesting(false)
            }
            .padding(16)
        }
    }
}

// MARK: - MTKView representable

struct GpuPreviewView {
    let device: MTLDevice?
    let isRendering: Bool
    let load: GPULoadLevel
    let preferredFPS: Int
    let onStats: @Sendable (GpuFrameStats) -> Void
    let onError: @Sendable (String) -> Void

    final class Coordinator {
        var renderer: GpuMetalRenderer?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    private func makePreviewView(coordinator: Coordinator) -> MTKView {
        let view = MTKView(frame: .zero, device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1.0)
        view.framebufferOnly = true
        view.enableSetNeedsDisplay = false
        view.autoResizeDrawable = true
        view.preferredFramesPerSecond = max(30, min(120, preferredFPS))
        view.isPaused = !isRendering || device == nil
        if let device = device {
            let renderer = GpuMetalRenderer(device: device, load: load, onStats: onStats, onError: onError)
            coordinator.renderer = renderer
            view.delegate = renderer
        }
        return view
    }

    private func updatePreviewView(_ view: MTKView, coordinator: Coordinator) {
        guard let renderer = coordinator.renderer else {
            view.isPaused = true
            return
        }
        renderer.load = load
        renderer.onStats = onStats
        renderer.onError = onError
        let fps = max(30, min(120, preferredFPS))
        if view.preferredFramesPerSecond != fps {
            view.preferredFramesPerSecond = fps
        }
        let shouldPause = !isRendering
        if view.isPaused != shouldPause {
            view.isPaused = shouldPause
            if !shouldPause {
                renderer.resetTiming()
            }
        }
    }

}

#if os(iOS)
extension GpuPreviewView: UIViewRepresentable {
    func makeUIView(context: UIViewRepresentableContext<GpuPreviewView>) -> MTKView {
        makePreviewView(coordinator: context.coordinator)
    }

    func updateUIView(_ uiView: MTKView, context: UIViewRepresentableContext<GpuPreviewView>) {
        updatePreviewView(uiView, coordinator: context.coordinator)
    }

    static func dismantleUIView(_ uiView: MTKView, coordinator: Coordinator) {
        uiView.isPaused = true
        uiView.delegate = nil
    }
}
#else
extension GpuPreviewView: NSViewRepresentable {
    func makeNSView(context: NSViewRepresentableContext<GpuPreviewView>) -> MTKView {
        makePreviewView(coordinator: context.coordinator)
    }

    func updateNSView(_ nsView: MTKView, context: NSViewRepresentableContext<GpuPreviewView>) {
        updatePreviewView(nsView, coordinator: context.coordinator)
    }

    static func dismantleNSView(_ nsView: MTKView, coordinator: Coordinator) {
        nsView.isPaused = true
        nsView.delegate = nil
    }
}
#endif

// MARK: - Page

struct GpuDisplayTestView: View {
    @EnvironmentObject private var store: TelemetryStore
    @StateObject private var engine = GpuDisplayEngine()
    @State private var showColorTest = false
    @State private var colorTestInitialIndex = 0

    var body: some View {
        ScrollView {
            MasonryLayout(minColumnWidth: 330, spacing: 12) {
                metalCard
                renderCard
                telemetryCard
                displayCard
                colorTestCard
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            engine.refreshDisplayInfo()
        }
        .onDisappear {
            engine.stopRendering()
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showColorTest) {
            ScreenColorTestView(initialIndex: colorTestInitialIndex)
        }
        #else
        .sheet(isPresented: $showColorTest) {
            ScreenColorTestView(initialIndex: colorTestInitialIndex)
                .frame(minWidth: 640, minHeight: 420)
        }
        #endif
    }

    // MARK: Metal device

    private var metalCard: some View {
        SectionCard("Metal 设备", systemImage: "cpu", badge: .system) {
            HStack(spacing: 8) {
                StatusPill(engine.deviceAvailable ? "可用" : "不可用",
                           color: engine.deviceAvailable ? DiagColor.ok : DiagColor.warn)
                Spacer(minLength: 8)
            }
            MetricRow(label: "设备", value: engine.deviceName)
            MetricRow(label: "线程组", value: engine.maxThreadsPerThreadgroup)
            MetricRow(label: "工作集", value: engine.recommendedMaxWorkingSetSizeText)
            MetricRow(label: "统一内存", value: engine.hasUnifiedMemory ? "是" : "否")
            MetricRow(label: "GPU Family 5", value: engine.supportsApple5 ? "是" : "否")
            MetricRow(label: "Metal 3", value: engine.supportsMetal3 ? "是" : "否")
            if let note = engine.deviceNote {
                Text(note)
                    .font(DiagFont.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Live render preview

    private var renderCard: some View {
        SectionCard("GPU 渲染", systemImage: "rectangle.on.rectangle", badge: .system) {
            if engine.deviceAvailable {
                GpuPreviewView(device: engine.metalDevice,
                               isRendering: engine.isRendering,
                               load: engine.loadLevel,
                               preferredFPS: engine.preferredFPS,
                               onStats: { [weak engine = self.engine] stats in
                                   Task { @MainActor in
                                       engine?.record(stats: stats)
                                   }
                               },
                               onError: { [weak engine = self.engine] message in
                                   Task { @MainActor in
                                       engine?.reportRenderError(message)
                                   }
                               })
                    .frame(height: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
            } else {
                Text("无 Metal 设备")
                    .font(DiagFont.body)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120, alignment: .topLeading)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    loadPicker
                        .frame(maxWidth: 260)
                    renderButton
                    Spacer(minLength: 8)
                    renderStatus
                }
                VStack(alignment: .leading, spacing: 6) {
                    loadPicker
                        .frame(maxWidth: .infinity)
                    HStack(spacing: 8) {
                        renderButton
                        Spacer(minLength: 8)
                        renderStatus
                    }
                }
            }

            MetricRow(label: "帧率", value: Fmt.number(engine.fps, decimals: 1))
            MetricRow(label: "平均帧时", value: Fmt.withUnit(engine.averageFrameMs, "ms", decimals: 2))
            MetricRow(label: "P95 帧时", value: Fmt.withUnit(engine.p95FrameMs, "ms", decimals: 2))
            MetricRow(label: "总帧数", value: engine.renderedFrameCount > 0 ? "\(engine.renderedFrameCount)" : "—")

            if let error = engine.renderError {
                Text(error)
                    .font(DiagFont.caption)
                    .foregroundStyle(DiagColor.bad)
            }

        }
    }

    private var loadPicker: some View {
        Picker("压测档位", selection: $engine.loadLevel) {
            ForEach(GPULoadLevel.allCases) { level in
                Text(level.title).tag(level)
            }
        }
        .pickerStyle(.segmented)
        .font(DiagFont.caption)
    }

    private var renderButton: some View {
        Button(engine.isRendering ? "暂停" : "开始") {
            if engine.isRendering {
                engine.stopRendering()
            } else {
                engine.startRendering()
            }
        }
        .buttonStyle(.borderedProminent)
        .font(DiagFont.button)
        .disabled(!engine.deviceAvailable)
    }

    private var renderStatus: some View {
        Text(engine.isRendering ? "渲染中 · \(engine.preferredFPS) Hz" : "已暂停")
            .font(DiagFont.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
    }

    // MARK: GPU telemetry

    private var telemetryCard: some View {
        SectionCard("GPU 遥测", systemImage: "thermometer.medium", badge: telemetryBadge) {
            if store.mode == .systemOnly {
                Text("仅系统模式已停用内核遥测")
                    .font(DiagFont.body)
                    .foregroundStyle(.secondary)
                Text("切回「双轨」并连接 dagu-diagd 后可读取 gpu.* 内核节点。")
                    .font(DiagFont.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    StatusPill(store.connection.title, color: store.connection.color)
                    Text(store.sourceDescription)
                        .font(DiagFont.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                MetricRow(label: "频率", value: Fmt.withUnit(gpuFrequency, "MHz"))
                MetricRow(label: "温度", value: Fmt.withUnit(gpuTemperature, "°C", decimals: 1))
                MetricRow(label: "错误", value: store.text("gpu.errors"))
            }
        }
    }

    /// GPU telemetry comes from dagu-diagd kernel nodes (Mock data is marked 模拟).
    /// Only mark `.kernel` when dual-mode is actually online; system-only/offline show no source badge.
    private var telemetryBadge: DataSourceBadge? {
        if store.mode == .mock { return .mock }
        if store.mode == .dual && store.connection == .online { return .kernel }
        return nil
    }

    private var gpuFrequency: Double? {
        store.snapshot.number("gpu.freq_mhz")
    }

    private var gpuTemperature: Double? {
        store.snapshot.number("gpu.temp_c") ?? store.gpuTemperature()
    }

    // MARK: Display & brightness

    private var displayCard: some View {
        SectionCard("显示", systemImage: "sun.max", badge: .system) {
            MetricRow(label: "分辨率", value: engine.displayNativeResolution)
            MetricRow(label: "逻辑尺寸", value: engine.displayLogicalSize)
            MetricRow(label: "倍率", value: scaleText)
            MetricRow(label: "最大刷新率", value: Fmt.withUnit(engine.displayMaxFPS, "Hz"))
            HStack(spacing: 8) {
                Image(systemName: "sun.min")
                    .foregroundStyle(.secondary)
                Slider(value: Binding(get: { engine.brightness },
                                      set: { engine.setBrightness($0) }),
                       in: 0...1)
                Image(systemName: "sun.max.fill")
                    .foregroundStyle(.secondary)
                Text(Fmt.percent(engine.brightness * 100, decimals: 0))
                    .font(DiagFont.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 36, alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
            }
            Text(engine.brightnessAdjustable ? "可调" : "仅展示")
                .font(DiagFont.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var scaleText: String {
        guard let scale = engine.displayScale else { return "—" }
        return String(format: "%.2fx", locale: Locale(identifier: "en_US_POSIX"), scale)
    }

    // MARK: Solid colour test

    private var colorTestCard: some View {
        SectionCard("纯色检测", systemImage: "rectangle.fill", badge: .system) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 6)],
                      alignment: .leading, spacing: 6) {
                ForEach(ScreenSolidColor.allCases) { swatch in
                    Button {
                        colorTestInitialIndex = swatch.rawValue
                        showColorTest = true
                    } label: {
                        HStack(spacing: 5) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(swatch.color)
                                .frame(width: 18, height: 18)
                                .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .stroke(Color.primary.opacity(0.25), lineWidth: 0.5))
                            Text(swatch.title)
                                .font(DiagFont.body)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            Button {
                colorTestInitialIndex = 0
                showColorTest = true
            } label: {
                Label("开始检测", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(.borderedProminent)
            .font(DiagFont.button)
        }
    }
}
