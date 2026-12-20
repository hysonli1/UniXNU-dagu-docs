// DaguDiag v3 — Phase 2 GPU & display engine.
//
// Metal device facts (name / threadgroup limits / working set / unified memory / GPU family),
// a runtime-compiled MSL renderer that draws a rotating gradient shape with selectable fragment
// load (1x / 8x / 32x) and reports FPS + last-60-frame average / P95 frame time, plus screen
// geometry and brightness. No precompiled .metallib is required; the shader source is compiled at
// runtime via `device.makeLibrary(source:options:)`.
//
// `GpuDisplayEngine` is @MainActor; `GpuMetalRenderer` is the MTKViewDelegate and hands stats back
// through a @Sendable closure that hops to the main actor.

import Foundation
import Combine
import Metal
import MetalKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Load level

public enum GPULoadLevel: String, CaseIterable, Identifiable, Sendable {
    case light
    case medium
    case heavy

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .light: return "轻载 1x"
        case .medium: return "中载 8x"
        case .heavy: return "重载 32x"
        }
    }

    /// Fragment shader loop iterations per pixel.
    public var fragmentIterations: Int {
        switch self {
        case .light: return 1
        case .medium: return 8
        case .heavy: return 32
        }
    }
}

// MARK: - Frame statistics

public struct GpuFrameStats: Sendable, Equatable {
    public let fps: Double
    public let averageFrameMs: Double
    public let p95FrameMs: Double
    public let frameCount: Int

    init(fps: Double, averageFrameMs: Double, p95FrameMs: Double, frameCount: Int) {
        self.fps = fps
        self.averageFrameMs = averageFrameMs
        self.p95FrameMs = p95FrameMs
        self.frameCount = frameCount
    }
}

// MARK: - Renderer (MTKViewDelegate)

/// Uniform block shared with the MSL shader. Field order/size must match `struct Uniforms` in the
/// shader source below (float, uint, float, float = 16 bytes).
private struct GpuMetalUniforms {
    var time: Float
    var work: UInt32
    var width: Float
    var height: Float
}

final class GpuMetalRenderer: NSObject, MTKViewDelegate {
    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float time;
        uint work;
        float width;
        float height;
    };

    struct VOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VOut gpu_display_vertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
        float2 corners[4] = { float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0), float2(1.0, 1.0) };
        float2 p = corners[vid] * 0.72;
        float angle = u.time * 0.8;
        float c = cos(angle);
        float s = sin(angle);
        float2 q = float2(p.x * c - p.y * s, p.x * s + p.y * c);
        // Keep the rotating quad square in pixel space regardless of the drawable aspect ratio.
        q.y *= (u.width / max(u.height, 1.0));
        VOut out;
        out.position = float4(q, 0.0, 1.0);
        out.uv = corners[vid] * 0.5 + 0.5;
        return out;
    }

    fragment float4 gpu_display_fragment(VOut in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
        float2 uv = in.uv;
        float3 color = float3(0.0);
        uint work = max(u.work, 1u);
        for (uint i = 0; i < work; ++i) {
            float fi = float(i);
            float t = u.time * (0.7 + 0.05 * fi) + fi * 0.618;
            float2 d = uv - 0.5;
            float c = cos(t);
            float s = sin(t);
            float2 r = float2(d.x * c - d.y * s, d.x * s + d.y * c);
            float wave = 0.5 + 0.5 * sin(18.0 * length(r) - u.time * 2.2 + fi);
            float3 tint = float3(0.5 + 0.5 * sin(r.x * 5.0 + t),
                                 0.5 + 0.5 * sin(r.y * 5.0 + t + 2.094),
                                 0.5 + 0.5 * sin((r.x + r.y) * 4.0 + t + 4.188));
            color += tint * (0.35 + 0.65 * wave);
        }
        color /= float(work);
        color = pow(max(color, 0.0), float3(1.0 / 2.2));
        return float4(color, 1.0);
    }
    """

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue?
    private let pipelineState: MTLRenderPipelineState?
    private let startTime: TimeInterval

    var load: GPULoadLevel
    var onStats: (@Sendable (GpuFrameStats) -> Void)?
    var onError: (@Sendable (String) -> Void)?

    private var lastFrameTime: TimeInterval?
    private var lastStatsPublish: TimeInterval = 0
    private var frameTimes: [Double] = []
    private var frameCount: Int = 0

    init(device: MTLDevice,
         load: GPULoadLevel,
         onStats: @escaping @Sendable (GpuFrameStats) -> Void,
         onError: @escaping @Sendable (String) -> Void) {
        self.device = device
        self.load = load
        self.onStats = onStats
        self.onError = onError
        self.startTime = ProcessInfo.processInfo.systemUptime
        self.commandQueue = device.makeCommandQueue()

        var pipeline: MTLRenderPipelineState?
        var setupError: String?
        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = "GpuDisplayPreviewPipeline"
            descriptor.vertexFunction = library.makeFunction(name: "gpu_display_vertex")
            descriptor.fragmentFunction = library.makeFunction(name: "gpu_display_fragment")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            setupError = "Metal 渲染管线创建失败: \(error.localizedDescription)"
        }
        self.pipelineState = pipeline
        super.init()
        if let setupError = setupError {
            onError(setupError)
        }
    }

    // MARK: Timing

    func resetTiming() {
        lastFrameTime = nil
        lastStatsPublish = 0
        frameTimes.removeAll(keepingCapacity: true)
        frameCount = 0
    }

    // MARK: MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // The vertex shader reads the drawable size from the uniform block every frame.
    }

    func draw(in view: MTKView) {
        let now = ProcessInfo.processInfo.systemUptime
        guard let pipelineState = pipelineState,
              let commandQueue = commandQueue,
              let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            return
        }

        var uniforms = GpuMetalUniforms(
            time: Float(now - startTime),
            work: UInt32(max(1, load.fragmentIterations)),
            width: Float(max(1, view.drawableSize.width)),
            height: Float(max(1, view.drawableSize.height))
        )
        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<GpuMetalUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<GpuMetalUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()

        // Frame timing: deltas > 0.5 s are treated as pause/resume gaps and ignored.
        if let last = lastFrameTime {
            let delta = now - last
            if delta > 0.0005 && delta < 0.5 {
                frameTimes.append(delta)
                if frameTimes.count > 60 {
                    frameTimes.removeFirst(frameTimes.count - 60)
                }
                frameCount += 1
                if now - lastStatsPublish >= 0.25 {
                    lastStatsPublish = now
                    publishStats()
                }
            }
        }
        lastFrameTime = now
    }

    private func publishStats() {
        guard !frameTimes.isEmpty, let onStats = onStats else { return }
        let milliseconds = frameTimes.map { $0 * 1000 }
        let average = milliseconds.reduce(0, +) / Double(milliseconds.count)
        let sorted = milliseconds.sorted()
        let rank = Int(ceil(0.95 * Double(sorted.count))) - 1
        let p95 = sorted[min(sorted.count - 1, max(0, rank))]
        let fps = average > 0 ? 1000 / average : 0
        onStats(GpuFrameStats(fps: fps,
                              averageFrameMs: average,
                              p95FrameMs: p95,
                              frameCount: frameCount))
    }
}

// MARK: - Engine

@MainActor
public final class GpuDisplayEngine: ObservableObject {
    // MARK: Metal device

    public let metalDevice: MTLDevice?
    @Published public private(set) var deviceAvailable: Bool
    @Published public private(set) var deviceName: String
    @Published public private(set) var maxThreadsPerThreadgroup: String
    @Published public private(set) var recommendedMaxWorkingSetSizeText: String
    @Published public private(set) var hasUnifiedMemory: Bool
    @Published public private(set) var supportsApple5: Bool
    @Published public private(set) var supportsMetal3: Bool
    @Published public private(set) var deviceNote: String?

    // MARK: Render state

    @Published public var loadLevel: GPULoadLevel = .light
    @Published public private(set) var isRendering = false
    @Published public private(set) var fps: Double?
    @Published public private(set) var averageFrameMs: Double?
    @Published public private(set) var p95FrameMs: Double?
    @Published public private(set) var renderedFrameCount = 0
    @Published public private(set) var renderError: String?

    // MARK: Display

    @Published public private(set) var displayNativeResolution = "—"
    @Published public private(set) var displayLogicalSize = "—"
    @Published public private(set) var displayScale: Double?
    @Published public private(set) var displayMaxFPS: Double?
    @Published public private(set) var preferredFPS = 60
    @Published public private(set) var brightness: Double = 0.5
    /// iOS: writes `UIScreen.brightness`. macOS: display-only slider.
    public let brightnessAdjustable: Bool
    @Published public private(set) var displayNote: String

    public init() {
        let device = MTLCreateSystemDefaultDevice()
        self.metalDevice = device
        if let device = device {
            self.deviceAvailable = true
            self.deviceName = device.name
            let threads = device.maxThreadsPerThreadgroup
            self.maxThreadsPerThreadgroup = "\(threads.width) × \(threads.height) × \(threads.depth)"
            let workingSet = device.recommendedMaxWorkingSetSize
            if workingSet > 0 {
                let gibibytes = Double(workingSet) / 1_073_741_824
                self.recommendedMaxWorkingSetSizeText = String(format: "%.2f GiB", locale: Locale(identifier: "en_US_POSIX"), gibibytes)
            } else {
                self.recommendedMaxWorkingSetSizeText = "—"
            }
            self.hasUnifiedMemory = device.hasUnifiedMemory
            self.supportsApple5 = device.supportsFamily(.apple5)
            self.supportsMetal3 = device.supportsFamily(.metal3)
            self.deviceNote = nil
        } else {
            self.deviceAvailable = false
            self.deviceName = "无可用 Metal 设备"
            self.maxThreadsPerThreadgroup = "—"
            self.recommendedMaxWorkingSetSizeText = "—"
            self.hasUnifiedMemory = false
            self.supportsApple5 = false
            self.supportsMetal3 = false
            self.deviceNote = "MTLCreateSystemDefaultDevice() 返回 nil，实时渲染与 GPU 能力查询不可用；显示参数与屏幕纯色检测仍可使用。"
        }

        #if os(iOS)
        self.brightnessAdjustable = true
        self.displayNote = "iOS：亮度滑块直接写入 UIScreen.main.brightness（0…1）。"
        #else
        self.brightnessAdjustable = false
        self.displayNote = "macOS：亮度滑块仅展示，不写入系统亮度。"
        #endif

        self.refreshDisplayInfo()
    }

    // MARK: Rendering control

    public func startRendering() {
        guard deviceAvailable else {
            renderError = deviceNote ?? "无可用 Metal 设备"
            return
        }
        renderError = nil
        fps = nil
        averageFrameMs = nil
        p95FrameMs = nil
        renderedFrameCount = 0
        isRendering = true
    }

    public func stopRendering() {
        isRendering = false
    }

    public func toggleRendering() {
        if isRendering {
            stopRendering()
        } else {
            startRendering()
        }
    }

    public func record(stats: GpuFrameStats) {
        guard isRendering else { return }
        fps = stats.fps
        averageFrameMs = stats.averageFrameMs
        p95FrameMs = stats.p95FrameMs
        renderedFrameCount = stats.frameCount
    }

    public func reportRenderError(_ message: String) {
        renderError = message
    }

    // MARK: Display info (refresh on appear)

    public func refreshDisplayInfo() {
        #if os(iOS)
        let screen = UIScreen.main
        let native = screen.nativeBounds.size
        displayNativeResolution = "\(Int(native.width.rounded())) × \(Int(native.height.rounded())) px"
        let bounds = screen.bounds.size
        displayLogicalSize = "\(Int(bounds.width.rounded())) × \(Int(bounds.height.rounded())) pt"
        displayScale = Double(screen.scale)
        displayMaxFPS = Double(screen.maximumFramesPerSecond)
        preferredFPS = max(30, min(120, screen.maximumFramesPerSecond))
        brightness = min(1, max(0, Double(screen.brightness)))
        #else
        if let screen = NSScreen.main {
            let frame = screen.frame
            let scale = screen.backingScaleFactor
            let maxFPS = screen.maximumFramesPerSecond
            displayLogicalSize = "\(Int(frame.width.rounded())) × \(Int(frame.height.rounded())) pt"
            displayNativeResolution = "\(Int((frame.width * scale).rounded())) × \(Int((frame.height * scale).rounded())) px"
            displayScale = Double(scale)
            displayMaxFPS = maxFPS > 0 ? Double(maxFPS) : nil
            preferredFPS = max(30, min(120, maxFPS > 0 ? maxFPS : 60))
        } else {
            displayNativeResolution = "—"
            displayLogicalSize = "—"
            displayScale = nil
            displayMaxFPS = nil
            preferredFPS = 60
        }
        brightness = 0.5
        #endif
    }

    /// iOS applies the value to the system screen brightness; macOS only updates the displayed value.
    public func setBrightness(_ value: Double) {
        let clamped = min(1, max(0, value))
        brightness = clamped
        #if os(iOS)
        UIScreen.main.brightness = CGFloat(clamped)
        #endif
    }
}
