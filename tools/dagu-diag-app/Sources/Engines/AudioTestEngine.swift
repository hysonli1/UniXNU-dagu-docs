// DaguDiag v3 — Phase 1 audio engine (AVFAudio).
//
// Tone playback: AVAudioEngine + AVAudioSourceNode (left 440 Hz, right 660 Hz, 1 s alternation,
// stereo). Microphone: 5 s AVAudioEngine input tap -> PCM .caf file (no AVAudioRecorder AQ
// callback lifetime races), per-buffer Peak / RMS metering -> Peak dBFS / Noise Floor dBFS, then
// one-tap AVAudioPlayer playback. Route / orientation are read live on iOS; macOS shows
// placeholder text. `stopAll()` is called from the page's onDisappear and tears everything down.

import Foundation
import AVFAudio
import Combine

#if os(iOS)
import UIKit
#endif

public enum AudioToneMode: String, CaseIterable, Identifiable {
    case left
    case right
    case alternate
    case stereo

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .left: return "左声道 (440Hz)"
        case .right: return "右声道 (660Hz)"
        case .alternate: return "左右交替 (1s)"
        case .stereo: return "双声道立体声"
        }
    }
}

/// Real-time render state; owned exclusively by the audio render callback once started.
private final class ToneGenerator {
    enum Mode { case left, right, alternate, stereo }

    let mode: Mode
    let sampleRate: Double
    private var phaseLeft: Double = 0
    private var phaseRight: Double = 0
    private var elapsed: Double = 0

    init(mode: Mode, sampleRate: Double) {
        self.mode = mode
        self.sampleRate = sampleRate
    }

    func render(frames: Int, abl: UnsafeMutableAudioBufferListPointer) {
        let amplitude = 0.2
        let twoPi = 2.0 * Double.pi
        let bufferCount = abl.count
        for frame in 0..<frames {
            let second = Int(elapsed / sampleRate)
            let leftOn: Bool
            let rightOn: Bool
            switch mode {
            case .left: leftOn = true; rightOn = false
            case .right: leftOn = false; rightOn = true
            case .alternate:
                leftOn = second % 2 == 0
                rightOn = second % 2 == 1
            case .stereo:
                leftOn = true
                rightOn = true
            }
            // Independent per-channel phases keep 440 Hz / 660 Hz continuous at the 1.0 wrap.
            let left = leftOn ? Float(sin(twoPi * phaseLeft) * amplitude) : 0
            let right = rightOn ? Float(sin(twoPi * phaseRight) * amplitude) : 0
            phaseLeft += 440.0 / sampleRate
            if phaseLeft >= 1 { phaseLeft -= 1 }
            phaseRight += 660.0 / sampleRate
            if phaseRight >= 1 { phaseRight -= 1 }
            elapsed += 1

            if bufferCount == 1 {
                guard let data = abl[0].mData else { continue }
                let pointer = data.assumingMemoryBound(to: Float.self)
                let channels = Int(abl[0].mNumberChannels)
                if channels >= 2 {
                    pointer[frame * channels] = left
                    pointer[frame * channels + 1] = right
                } else {
                    pointer[frame] = (left + right) * 0.5
                }
            } else {
                for channel in 0..<min(bufferCount, 2) {
                    guard let data = abl[channel].mData else { continue }
                    let pointer = data.assumingMemoryBound(to: Float.self)
                    pointer[frame] = channel == 0 ? left : right
                }
            }
        }
    }
}

/// State shared between the realtime input tap and the main-actor metering loop.
///
/// The tap takes a strong local reference to the `AVAudioFile` before writing, and the main actor
/// only releases the file after `removeTap(onBus:)` + `stop()`, so an in-flight tap callback can
/// never touch a deallocated file/recorder (the `AVAudioRecorder` AQ-callback UAF is gone).
private final class CaptureState: @unchecked Sendable {
    let lock = NSLock()
    private var file: AVAudioFile?
    private var peakHold: Float = 0
    private var hasPeak = false
    private var framesCaptured: Int = 0
    private var rmsWindows: [Double] = []
    private var writeErrorMessage: String?

    init(file: AVAudioFile) {
        self.file = file
    }

    func consume(_ buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData else { return }
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0 else { return }

        var bufferPeak: Float = 0
        var sumSquares: Double = 0
        for channel in 0..<channelCount {
            let samples = channelData[channel]
            for frame in 0..<frameCount {
                let sample = samples[frame]
                let magnitude = abs(sample)
                if magnitude > bufferPeak { bufferPeak = magnitude }
                sumSquares += Double(sample) * Double(sample)
            }
        }
        let rmsLinear = sqrt(sumSquares / Double(frameCount * channelCount))

        lock.lock()
        if bufferPeak > peakHold { peakHold = bufferPeak }
        hasPeak = true
        framesCaptured += frameCount
        rmsWindows.append(rmsLinear)
        let file = self.file
        lock.unlock()

        if let file = file {
            do {
                try file.write(from: buffer)
            } catch {
                let ns = error as NSError
                lock.lock()
                if writeErrorMessage == nil {
                    writeErrorMessage = "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
                }
                lock.unlock()
            }
        }
    }

    func snapshot() -> (peak: Float?, framesCaptured: Int, rmsWindows: [Double], writeError: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (hasPeak ? peakHold : nil, framesCaptured, rmsWindows, writeErrorMessage)
    }

    /// Drops the file and per-window buffers. Call only after the tap has been removed and the
    /// engine stopped.
    func close() {
        lock.lock()
        file = nil
        rmsWindows.removeAll()
        lock.unlock()
    }
}

@MainActor
public final class AudioTestEngine: ObservableObject {
    @Published public private(set) var isPlaying = false
    @Published public private(set) var activeMode: AudioToneMode?
    @Published public private(set) var isRecording = false
    @Published public private(set) var recordingSeconds: Double = 0
    @Published public private(set) var peakDBFS: Double?
    @Published public private(set) var noiseFloorDBFS: Double?
    @Published public private(set) var hasRecording = false
    @Published public private(set) var isPlayingRecording = false
    @Published public private(set) var outputRoute = "—"
    @Published public private(set) var inputRoute = "—"
    @Published public private(set) var orientationText = "—"
    @Published public private(set) var statusMessage: String?
    @Published public private(set) var errorMessage: String?

    public let recordingDuration: Double = 5.0

    private enum SessionKind { case playback, playAndRecord }

    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var captureEngine: AVAudioEngine?
    private var captureState: CaptureState?
    private var captureSampleRate: Double = 0
    private var captureChannels: AVAudioChannelCount = 0
    private var player: AVAudioPlayer?
    private var recordingURL: URL?
    private var meterTask: Task<Void, Never>?
    private var playbackTask: Task<Void, Never>?
    private var startedAt: Date?

    public init() {
        refreshRoute()
    }

    // MARK: Tone generation

    public func toggle(mode: AudioToneMode) {
        if isPlaying && activeMode == mode {
            stopTone()
            statusMessage = nil
        } else {
            startTone(mode)
        }
    }

    public func startTone(_ mode: AudioToneMode) {
        stopTone()
        stopPlayback()
        if isRecording { stopRecording() }
        errorMessage = nil
        guard configureSession(.playback) else { return }

        let engine = AVAudioEngine()
        let hardwareRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let rate = hardwareRate > 0 ? hardwareRate : 48_000
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else {
            errorMessage = "无法创建音频输出格式"
            return
        }
        let generatorMode: ToneGenerator.Mode
        switch mode {
        case .left: generatorMode = .left
        case .right: generatorMode = .right
        case .alternate: generatorMode = .alternate
        case .stereo: generatorMode = .stereo
        }
        let generator = ToneGenerator(mode: generatorMode, sampleRate: rate)
        let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            generator.render(frames: Int(frameCount),
                             abl: UnsafeMutableAudioBufferListPointer(audioBufferList))
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            engine.stop()
            errorMessage = "音频输出启动失败: \(error.localizedDescription)"
            return
        }
        self.engine = engine
        self.sourceNode = node
        self.activeMode = mode
        self.isPlaying = true
        self.statusMessage = "正在播放：\(mode.title)"
    }

    public func stopTone() {
        if let engine = engine {
            engine.stop()
            if let node = sourceNode { engine.detach(node) }
        }
        engine = nil
        sourceNode = nil
        isPlaying = false
        activeMode = nil
    }

    // MARK: Recording (5 s + metering)

    public func startRecording() {
        if isRecording {
            stopRecording()
            return
        }
        stopTone()
        stopPlayback()
        errorMessage = nil
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if granted {
                    self.beginRecording()
                } else {
                    self.errorMessage = "未获得麦克风权限，请在系统设置中允许 DaguDiag 使用麦克风"
                }
            }
        }
    }

    private func beginRecording() {
        guard configureSession(.playAndRecord) else { return }
        errorMessage = nil
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("dagudiag-recording.caf")
        try? FileManager.default.removeItem(at: url)

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.inputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            errorMessage = "未检测到可用麦克风输入通道（channels=\(format.channelCount), sampleRate=\(format.sampleRate)）"
            return
        }

        let file: AVAudioFile
        do {
            file = try AVAudioFile(forWriting: url,
                                   settings: format.settings,
                                   commonFormat: .pcmFormatFloat32,
                                   interleaved: false)
        } catch {
            errorMessage = "无法创建录音文件: \(Self.describe(error))"
            return
        }

        let state = CaptureState(file: file)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            state.consume(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            // Never leave a tap attached to an engine that failed to start, and never crash:
            // surface the concrete NSError domain/code/description instead.
            input.removeTap(onBus: 0)
            engine.stop()
            state.close()
            errorMessage = "录音启动失败（AVAudioEngine.start）: \(Self.describe(error))"
            return
        }

        self.captureEngine = engine
        self.captureState = state
        self.captureSampleRate = format.sampleRate
        self.captureChannels = format.channelCount
        self.recordingURL = url
        self.hasRecording = false
        self.isRecording = true
        self.peakDBFS = nil
        self.noiseFloorDBFS = nil
        self.recordingSeconds = 0
        self.startedAt = Date()
        self.statusMessage = "正在录音（最长 5 秒，\(Int(format.sampleRate.rounded())) Hz / \(format.channelCount) 声道）…"
        self.meterTask?.cancel()
        self.meterTask = Task { @MainActor [weak self] in
            await self?.meterLoop()
        }
    }

    private func meterLoop() async {
        while !Task.isCancelled && isRecording {
            refreshRecordingMetrics()
            if let startedAt = startedAt {
                recordingSeconds = min(recordingDuration, Date().timeIntervalSince(startedAt))
            }
            if recordingSeconds >= recordingDuration {
                finishRecording()
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Mirrors the tap-callback levels (published state) at most 20 Hz.
    private func refreshRecordingMetrics() {
        guard let state = captureState else { return }
        let snapshot = state.snapshot()
        if let peak = snapshot.peak {
            peakDBFS = Self.dbFS(Double(peak))
        }
        if !snapshot.rmsWindows.isEmpty {
            noiseFloorDBFS = Self.dbFS(Self.noiseFloorLinear(snapshot.rmsWindows))
        }
    }

    public func stopRecording() {
        finishRecording()
    }

    private func finishRecording() {
        guard isRecording else { return }
        isRecording = false
        meterTask?.cancel()
        meterTask = nil

        // Strict teardown order: detach the tap, stop the engine, then release the AVAudioFile.
        // After removeTap/stop no new callback can start, and CaptureState is the last owner of
        // the file, so an in-flight callback can never observe a deallocated file.
        if let engine = captureEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        captureEngine = nil

        var writeErrorMessage: String?
        var framesCaptured = 0
        if let state = captureState {
            let final = state.snapshot()
            framesCaptured = final.framesCaptured
            if let peak = final.peak {
                peakDBFS = Self.dbFS(Double(peak))
            }
            if !final.rmsWindows.isEmpty {
                noiseFloorDBFS = Self.dbFS(Self.noiseFloorLinear(final.rmsWindows))
            }
            writeErrorMessage = final.writeError
            state.close()
        }
        captureState = nil

        if let startedAt = startedAt {
            recordingSeconds = min(recordingDuration, Date().timeIntervalSince(startedAt))
        }
        startedAt = nil

        var fileSize = 0
        if let url = recordingURL,
           let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attributes[.size] as? NSNumber {
            fileSize = size.intValue
        }
        if framesCaptured > 0 && fileSize > 0 {
            hasRecording = true
            let formatText = captureSampleRate > 0
                ? "\(Int(captureSampleRate.rounded())) Hz / \(captureChannels) 声道"
                : "PCM"
            statusMessage = "录音完成（\(String(format: "%.1f", recordingSeconds)) 秒，\(formatText)），可回放"
        } else if let writeErrorMessage = writeErrorMessage {
            hasRecording = false
            errorMessage = "录音写入失败: \(writeErrorMessage)"
        } else {
            hasRecording = false
            errorMessage = errorMessage ?? "录音失败：未采集到任何音频帧（0 frames）"
        }
    }

    /// Concrete NSError details for the UI (domain, numeric code, localized description).
    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
    }

    /// Peak dBFS of the current/last take; empty meter stops at the -160 dBFS floor.
    public static func dbFS(_ linear: Double) -> Double? {
        guard linear > 0 else { return -160 }
        return max(-160, 20 * log10(linear))
    }

    /// Noise floor = mean of the quietest 30 % of linear RMS windows (→ dBFS).
    public static func noiseFloorLinear(_ samples: [Double]) -> Double {
        guard !samples.isEmpty else { return 0 }
        let sorted = samples.sorted()
        let count = max(1, Int(Double(sorted.count) * 0.3))
        let slice = sorted.prefix(count)
        return slice.reduce(0, +) / Double(slice.count)
    }

    // MARK: Recording playback

    public func playRecording() {
        guard !isRecording else { return }
        guard hasRecording, let url = recordingURL,
              FileManager.default.fileExists(atPath: url.path) else {
            errorMessage = "还没有可回放的录音"
            return
        }
        stopTone()
        stopPlayback()
        errorMessage = nil
        guard configureSession(.playAndRecord) else { return }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.prepareToPlay()
            guard player.play() else {
                errorMessage = "回放启动失败"
                return
            }
            self.player = player
            isPlayingRecording = true
            statusMessage = "正在回放录音…"
            playbackTask?.cancel()
            playbackTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let self = self, let player = self.player, player.isPlaying else { break }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                guard let self = self, !Task.isCancelled else { return }
                self.player = nil
                self.isPlayingRecording = false
                self.statusMessage = "回放完成"
            }
        } catch {
            errorMessage = "无法回放录音: \(error.localizedDescription)"
        }
    }

    public func stopPlayback() {
        playbackTask?.cancel()
        playbackTask = nil
        player?.stop()
        player = nil
        isPlayingRecording = false
    }

    // MARK: Teardown (onDisappear)

    public func stopAll() {
        stopTone()
        if isRecording { finishRecording() }
        stopPlayback()
        meterTask?.cancel()
        meterTask = nil
        statusMessage = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    // MARK: Route / orientation

    public func beginRouteUpdates() {
        refreshRoute()
        #if os(iOS)
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        #endif
    }

    public func endRouteUpdates() {
        #if os(iOS)
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
        #endif
    }

    public func refreshRoute() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        outputRoute = Self.describe(session.currentRoute.outputs)
        inputRoute = Self.describe(session.currentRoute.inputs)
        switch UIDevice.current.orientation {
        case .portrait: orientationText = "竖屏 (Portrait)"
        case .portraitUpsideDown: orientationText = "倒置竖屏 (PortraitUpsideDown)"
        case .landscapeLeft: orientationText = "横屏 (LandscapeLeft)"
        case .landscapeRight: orientationText = "横屏 (LandscapeRight)"
        case .faceUp: orientationText = "平放朝上 (FaceUp)"
        case .faceDown: orientationText = "平放朝下 (FaceDown)"
        default: orientationText = "未知"
        }
        #else
        outputRoute = "macOS 默认音频输出"
        inputRoute = "macOS 默认音频输入"
        orientationText = "macOS 无设备方向（占位）"
        #endif
    }

    #if os(iOS)
    private static func describe(_ ports: [AVAudioSessionPortDescription]) -> String {
        let names = ports.map { "\($0.portName) [\($0.portType.rawValue)]" }
        return names.isEmpty ? "—" : names.joined(separator: ", ")
    }
    #endif

    // MARK: Session

    @discardableResult
    private func configureSession(_ kind: SessionKind) -> Bool {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let category: AVAudioSession.Category
        var options: AVAudioSession.CategoryOptions = []
        switch kind {
        case .playback:
            category = .playback
        case .playAndRecord:
            category = .playAndRecord
            options = [.defaultToSpeaker]
        }
        do {
            try session.setCategory(category, mode: .default, options: options)
            try session.setActive(true)
            return true
        } catch {
            errorMessage = "AVAudioSession 配置失败: \(Self.describe(error))"
            return false
        }
        #else
        return true
        #endif
    }
}
