// DaguDiag v3 — Phase 2 video codec engine (VideoToolbox + AVFoundation).
//
// Tab 1 "硬解播放": AVAssetReader reads compressed samples from a bundled/local movie, a
// VTDecompressionSession decodes them (hardware requested; `UsingHardwareAcceleratedVideoDecoder`
// is reported) and a manually paced loop enqueues decoded frames into an AVSampleBufferDisplayLayer.
// It reports first-frame latency, live fps, frame / drop counts and errors (OSStatus) without
// crashing.
//
// Tab 2 "硬编测试": synthetic 1080p/4K colour-bar frames -> VTCompressionSession (hardware requested)
// -> the emitted CMSampleBuffers -> VTDecompressionSession -> loopback verification. The encoded
// sample buffers are cached for playback in the second preview layer.
//
// All callback refcons use a retained context object. Sessions are always drained and invalidated
// before the callback retain is released; if a drain ever times out, the retain is intentionally
// leaked so a late VideoToolbox callback can never touch freed memory.
//
// `VideoTestEngine` is @MainActor. All blocking decode/encode work runs on dedicated serial queues.

import Foundation
import Combine
import AVFoundation
import AVFAudio
import VideoToolbox
import CoreMedia
import CoreVideo
import QuartzCore

// MARK: - Shared types

public enum VideoCodecChoice: String, CaseIterable, Identifiable, Sendable {
    case h264
    case hevc

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .h264: return "H.264 (AVC)"
        case .hevc: return "HEVC (H.265)"
        }
    }

    public var shortName: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        }
    }

    public var codecType: CMVideoCodecType {
        switch self {
        case .h264: return kCMVideoCodecType_H264
        case .hevc: return kCMVideoCodecType_HEVC
        }
    }
}

public struct VideoCodecCapability: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let codecType: CMVideoCodecType
    public let note: String
    public let hardwareDecodeSupported: Bool

    init(id: String, name: String, codecType: CMVideoCodecType, note: String, hardwareDecodeSupported: Bool) {
        self.id = id
        self.name = name
        self.codecType = codecType
        self.note = note
        self.hardwareDecodeSupported = hardwareDecodeSupported
    }
}

// MARK: - Playback library

public enum VideoSourceGroup: String, CaseIterable, Identifiable, Sendable {
    case h264
    case hevc
    case other

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        case .other: return "其他"
        }
    }
}

public enum VideoSourceStatus: String, Sendable {
    case untested
    case pass
    case fail
}

public struct VideoSource: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let group: VideoSourceGroup
    public let url: URL?
    public let isLocal: Bool

    /// True when the clip file exists locally (bundled, synced, or imported).
    public var isAvailable: Bool { url != nil }
}

/// One entry returned by `web-diag/server.py`'s `GET /api/videos`.
private struct VideoSyncItem: Decodable {
    let name: String
    let size: Int64?
    let url: String?
}

// MARK: - Encode presets

public struct VideoEncodePreset: Identifiable, Equatable, Sendable {
    public let id: String
    public let codec: VideoCodecChoice
    public let width: Int
    public let height: Int
    public let fps: Int

    public var codecTitle: String {
        switch codec {
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        }
    }

    public var resolutionTitle: String {
        switch (width, height) {
        case (3840, 2160): return "4K"
        case (1920, 1080): return "1080p"
        case (1280, 720): return "720p"
        default: return "\(width)×\(height)"
        }
    }

    public var title: String { "\(resolutionTitle) \(fps)" }
    public var fullTitle: String { "\(codecTitle) \(title)" }

    /// Mirrors web-diag's ENC_ROWS: 720p (30/60/120), 1080p (30/60/120), 4K (30/60) per codec.
    public static let all: [VideoEncodePreset] = [
        VideoEncodePreset(id: "h264_720p30", codec: .h264, width: 1280, height: 720, fps: 30),
        VideoEncodePreset(id: "h264_720p60", codec: .h264, width: 1280, height: 720, fps: 60),
        VideoEncodePreset(id: "h264_720p120", codec: .h264, width: 1280, height: 720, fps: 120),
        VideoEncodePreset(id: "h264_1080p30", codec: .h264, width: 1920, height: 1080, fps: 30),
        VideoEncodePreset(id: "h264_1080p60", codec: .h264, width: 1920, height: 1080, fps: 60),
        VideoEncodePreset(id: "h264_1080p120", codec: .h264, width: 1920, height: 1080, fps: 120),
        VideoEncodePreset(id: "h264_4k30", codec: .h264, width: 3840, height: 2160, fps: 30),
        VideoEncodePreset(id: "h264_4k60", codec: .h264, width: 3840, height: 2160, fps: 60),
        VideoEncodePreset(id: "hevc_720p30", codec: .hevc, width: 1280, height: 720, fps: 30),
        VideoEncodePreset(id: "hevc_720p60", codec: .hevc, width: 1280, height: 720, fps: 60),
        VideoEncodePreset(id: "hevc_720p120", codec: .hevc, width: 1280, height: 720, fps: 120),
        VideoEncodePreset(id: "hevc_1080p30", codec: .hevc, width: 1920, height: 1080, fps: 30),
        VideoEncodePreset(id: "hevc_1080p60", codec: .hevc, width: 1920, height: 1080, fps: 60),
        VideoEncodePreset(id: "hevc_1080p120", codec: .hevc, width: 1920, height: 1080, fps: 120),
        VideoEncodePreset(id: "hevc_4k30", codec: .hevc, width: 3840, height: 2160, fps: 30),
        VideoEncodePreset(id: "hevc_4k60", codec: .hevc, width: 3840, height: 2160, fps: 60),
    ]

    public static func preset(id: String) -> VideoEncodePreset? {
        all.first { $0.id == id }
    }

    public static func presets(for codec: VideoCodecChoice) -> [VideoEncodePreset] {
        all.filter { $0.codec == codec }
    }
}

public enum VideoEncodeMode: String, CaseIterable, Identifiable, Sendable {
    case realtime
    case quality

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .realtime: return "实时"
        case .quality: return "质量"
        }
    }
}

public struct VideoEncodeOutcome: Equatable, Sendable {
    public let presetID: String
    public let mode: VideoEncodeMode
    public let fps: Double?
    public let success: Bool
    public let errorText: String?

    public static func key(presetID: String, mode: VideoEncodeMode) -> String {
        "\(presetID)|\(mode.rawValue)"
    }
}

public struct VideoEncodeSummary: Equatable, Sendable {
    public let preset: VideoEncodePreset
    public let mode: VideoEncodeMode
    public let requestedFrames: Int
    public let encodedFrames: Int
    public let decodedFrames: Int
    public let encodeFPS: Double
    public let averageEncodeMs: Double
    public let totalElapsedMs: Double
    public let hardwareEncoder: Bool?
    public let hardwareDecoder: Bool?
    public let encodedBytes: Int
    public let errorText: String?
    public let success: Bool
    /// Codec / dimensions read back from the encoded samples' `CMFormatDescription`
    /// (what VideoToolbox actually emitted, not what was requested).
    public let actualCodecType: CMVideoCodecType?
    public let actualWidth: Int?
    public let actualHeight: Int?
    /// Frame rate computed from the PTS span of the encoded samples.
    public let measuredFPS: Double?

    /// "H.264 1280×720 @ 120 fps" computed from the verified encoder output.
    public var actualOutputText: String? {
        guard let actualCodecType = actualCodecType,
              let actualWidth = actualWidth,
              let actualHeight = actualHeight else { return nil }
        let fpsText: String
        if let measuredFPS = measuredFPS, measuredFPS > 0 {
            fpsText = String(format: "%.0f", locale: Locale(identifier: "en_US_POSIX"), measuredFPS)
        } else {
            fpsText = "—"
        }
        return "\(videoCodecLabel(for: actualCodecType)) \(actualWidth)×\(actualHeight) @ \(fpsText) fps"
    }

    /// True when the verified output matches the requested codec × resolution × fps.
    public var actualMatchesPreset: Bool {
        guard let actualCodecType = actualCodecType,
              let actualWidth = actualWidth,
              let actualHeight = actualHeight else { return false }
        guard actualCodecType == preset.codec.codecType,
              actualWidth == preset.width,
              actualHeight == preset.height else { return false }
        if let measuredFPS = measuredFPS, measuredFPS > 0 {
            return abs(measuredFPS - Double(preset.fps)) <= 1.0
        }
        return true
    }

    public var bitrateMbps: Double? {
        guard encodedBytes > 0, preset.fps > 0 else { return nil }
        let seconds = Double(encodedFrames) / Double(preset.fps)
        guard seconds > 0 else { return nil }
        return Double(encodedBytes) * 8 / seconds / 1_000_000
    }

    /// Encoded size with the binary divisor (1 MiB = 1_048_576 bytes).
    public var sizeMiB: Double {
        Double(encodedBytes) / 1_048_576
    }
}

// MARK: - Helpers

func videoOSStatusText(_ status: OSStatus) -> String {
    String(format: "OSStatus %d (0x%08X)", Int(status), UInt32(bitPattern: status))
}

private func videoCopyBoolProperty(_ session: VTSession, key: CFString) -> Bool? {
    var value: CFTypeRef?
    let status = withUnsafeMutablePointer(to: &value) { pointer -> OSStatus in
        VTSessionCopyProperty(session, key: key, allocator: kCFAllocatorDefault,
                              valueOut: UnsafeMutableRawPointer(pointer))
    }
    guard status == noErr, let value = value else { return nil }
    return (value as? NSNumber)?.boolValue
}

private func videoErrorDescription(_ error: Error?) -> String {
    guard let error = error as NSError? else { return "未知错误" }
    return "\(error.localizedDescription)（\(error.domain) \(error.code)）"
}

private func videoCodecLabel(for subType: CMVideoCodecType) -> String {
    switch subType {
    case kCMVideoCodecType_H264: return "H.264"
    case kCMVideoCodecType_HEVC: return "HEVC"
    case kCMVideoCodecType_VP9: return "VP9"
    case CMVideoCodecType(0x61763031): return "AV1"
    default: return "视频"
    }
}

/// Creates a display-ready sample buffer from a decoded image buffer, with "display immediately"
/// set so AVSampleBufferDisplayLayer shows it as soon as it is enqueued.
private func videoMakeDisplaySampleBuffer(imageBuffer: CVImageBuffer, pts: CMTime) -> CMSampleBuffer? {
    var formatDescription: CMVideoFormatDescription?
    let fdStatus = CMVideoFormatDescriptionCreateForImageBuffer(
        allocator: kCFAllocatorDefault,
        imageBuffer: imageBuffer,
        formatDescriptionOut: &formatDescription
    )
    guard fdStatus == noErr, let formatDescription = formatDescription else { return nil }
    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
    var sampleBuffer: CMSampleBuffer?
    let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
        allocator: kCFAllocatorDefault,
        imageBuffer: imageBuffer,
        formatDescription: formatDescription,
        sampleTiming: &timing,
        sampleBufferOut: &sampleBuffer
    )
    guard sbStatus == noErr, let buffer = sampleBuffer else { return nil }
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true) {
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(
            dictionary,
            Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
            Unmanaged.passUnretained(kCFBooleanTrue!).toOpaque()
        )
    }
    return buffer
}

// MARK: - Display pump (shared by file playback and cached-buffer replay)

struct VideoPumpProgress: Sendable {
    let decodedFrames: Int
    let droppedFrames: Int
    let fps: Double
    let firstFrameMs: Double?
    let totalFrames: Int
    let hardwareDecode: Bool?
}

struct VideoPumpOutcome: Sendable {
    let cancelled: Bool
    let hardwareDecode: Bool?
    let decodedFrames: Int
    let displayedFrames: Int
    let droppedFrames: Int
    let totalFrames: Int
    let firstFrameMs: Double?
    let errorText: String?
}

private final class VideoPumpFrame {
    let imageBuffer: CVImageBuffer
    let pts: CMTime

    init(imageBuffer: CVImageBuffer, pts: CMTime) {
        self.imageBuffer = imageBuffer
        self.pts = pts
    }
}

private let videoPumpDecodeCallback: VTDecompressionOutputCallback = {
    refcon, _, status, infoFlags, imageBuffer, pts, _ in
    guard let refcon = refcon else { return }
    let pump = Unmanaged<VideoDecodePump>.fromOpaque(refcon).takeUnretainedValue()
    pump.handleDecoded(status: status, infoFlags: infoFlags, imageBuffer: imageBuffer, pts: pts)
}

/// Decodes compressed samples on the calling thread and enqueues display-ready frames into an
/// AVSampleBufferVideoRenderer at the source's presentation timestamps (real-time pacing).
/// `nextSample` must return samples in decode order and is called only from `run`.
final class VideoDecodePump: @unchecked Sendable {
    private let renderer: AVSampleBufferVideoRenderer
    private let progressHandler: @Sendable (VideoPumpProgress) -> Void
    private let condition = NSCondition()

    private var cancelled = false
    private var paused = false
    private var pendingFrames: [VideoPumpFrame] = []
    private var outstandingFrames = 0
    private var decodedSuccessCount = 0
    private var callbackDropCount = 0
    private var failureText: String?

    init(renderer: AVSampleBufferVideoRenderer,
         progressHandler: @escaping @Sendable (VideoPumpProgress) -> Void) {
        self.renderer = renderer
        self.progressHandler = progressHandler
    }

    func cancel() {
        condition.lock()
        cancelled = true
        condition.broadcast()
        condition.unlock()
    }

    func setPaused(_ value: Bool) {
        condition.lock()
        paused = value
        condition.broadcast()
        condition.unlock()
    }

    private var isCancelled: Bool {
        condition.lock()
        defer { condition.unlock() }
        return cancelled
    }

    fileprivate func handleDecoded(status: OSStatus,
                                   infoFlags: VTDecodeInfoFlags,
                                   imageBuffer: CVImageBuffer?,
                                   pts: CMTime) {
        condition.lock()
        outstandingFrames = max(0, outstandingFrames - 1)
        if status != noErr {
            if failureText == nil {
                failureText = "解码回调错误：\(videoOSStatusText(status))"
            }
        } else if infoFlags.contains(.frameDropped) || imageBuffer == nil {
            callbackDropCount += 1
        } else if let imageBuffer = imageBuffer {
            decodedSuccessCount += 1
            pendingFrames.append(VideoPumpFrame(imageBuffer: imageBuffer, pts: pts))
        }
        condition.broadcast()
        condition.unlock()
    }

    func run(expectedFrames: Int,
             formatDescription: CMVideoFormatDescription?,
             onFirstFrame: (@Sendable (CMTime) -> Void)? = nil,
             nextSample: @escaping () -> CMSampleBuffer?) -> VideoPumpOutcome {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let pumpHandle = Unmanaged.passRetained(self)
        let refcon = pumpHandle.toOpaque()
        var session: VTDecompressionSession?
        var hardwareDecode: Bool?
        var firstDisplayHost: TimeInterval?
        var firstFrameMs: Double?
        var mediaOriginSeconds: Double?
        var pausedAccumulated: TimeInterval = 0
        var pauseStartTime: TimeInterval?
        var displayTimes: [TimeInterval] = []
        var lateDrops = 0
        var displayedFrames = 0
        var endOfInput = false
        var failure: String?
        var lastProgressAt = startedAt
        let maxBuffered = 8
        let dropThreshold: TimeInterval = 0.25

        func currentFPS(now: TimeInterval) -> Double {
            guard let first = firstDisplayHost else { return 0 }
            let cutoff = now - 1.0
            let recentCount = displayTimes.reduce(0) { $0 + ($1 >= cutoff ? 1 : 0) }
            let span = max(0.05, min(1.0, now - first))
            return Double(recentCount) / span
        }

        func publish(now: TimeInterval) {
            condition.lock()
            let decoded = decodedSuccessCount
            let callbackDrops = callbackDropCount
            condition.unlock()
            // Live total = frames processed so far; it converges to the actual count at the end
            // (container durations can include a leading edit and overestimate the frame count).
            let total = decoded + callbackDrops
            progressHandler(VideoPumpProgress(decodedFrames: total,
                                              droppedFrames: callbackDrops + lateDrops,
                                              fps: currentFPS(now: now),
                                              firstFrameMs: firstFrameMs,
                                              totalFrames: total,
                                              hardwareDecode: hardwareDecode))
        }

        defer {
            var drained = true
            if let session = session {
                VTDecompressionSessionWaitForAsynchronousFrames(session)
                condition.lock()
                let deadline = Date().addingTimeInterval(2)
                while outstandingFrames > 0 && Date() < deadline {
                    _ = condition.wait(until: min(deadline, Date().addingTimeInterval(0.05)))
                }
                drained = outstandingFrames == 0
                condition.unlock()
            }
            if let session = session {
                VTDecompressionSessionInvalidate(session)
            }
            condition.lock()
            let wasCancelled = cancelled
            pendingFrames.removeAll()
            condition.unlock()
            if drained {
                pumpHandle.release()
            }
            // A vanished/stopped preview should not keep stale queued frames.
            if wasCancelled || failure != nil {
                renderer.flush()
            }
        }

        if isCancelled {
            return VideoPumpOutcome(cancelled: true, hardwareDecode: nil, decodedFrames: 0,
                                    displayedFrames: 0, droppedFrames: 0, totalFrames: 0,
                                    firstFrameMs: nil, errorText: nil)
        }

        renderer.flush()

        guard let firstSample = nextSample() else {
            condition.lock()
            failureText = failureText ?? "片源没有可解码的视频帧"
            condition.unlock()
            return VideoPumpOutcome(cancelled: false, hardwareDecode: nil, decodedFrames: 0,
                                    displayedFrames: 0, droppedFrames: 0, totalFrames: 0,
                                    firstFrameMs: nil, errorText: "片源没有可解码的视频帧")
        }
        guard let resolvedFormatDescription = formatDescription ?? CMSampleBufferGetFormatDescription(firstSample) else {
            return VideoPumpOutcome(cancelled: false, hardwareDecode: nil, decodedFrames: 0,
                                    displayedFrames: 0, droppedFrames: 0, totalFrames: 0,
                                    firstFrameMs: nil, errorText: "片源缺少 CMFormatDescription")
        }

        let decoderSpecification: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: kCFBooleanTrue!
        ]
        var callbackRecord = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: videoPumpDecodeCallback,
            decompressionOutputRefCon: refcon
        )
        var createdSession: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: resolvedFormatDescription,
            decoderSpecification: decoderSpecification as CFDictionary,
            imageBufferAttributes: nil,
            outputCallback: &callbackRecord,
            decompressionSessionOut: &createdSession
        )
        guard createStatus == noErr, let decodeSession = createdSession else {
            return VideoPumpOutcome(cancelled: false, hardwareDecode: nil, decodedFrames: 0,
                                    displayedFrames: 0, droppedFrames: 0, totalFrames: 0,
                                    firstFrameMs: nil,
                                    errorText: "VTDecompressionSessionCreate 失败：\(videoOSStatusText(createStatus))")
        }
        session = decodeSession
        hardwareDecode = videoCopyBoolProperty(decodeSession, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder)

        publish(now: ProcessInfo.processInfo.systemUptime)

        func submit(_ sample: CMSampleBuffer) -> OSStatus {
            condition.lock()
            outstandingFrames += 1
            condition.unlock()
            let status = VTDecompressionSessionDecodeFrame(
                decodeSession,
                sampleBuffer: sample,
                flags: [._EnableAsynchronousDecompression, ._EnableTemporalProcessing],
                frameRefcon: nil,
                infoFlagsOut: nil
            )
            if status != noErr {
                condition.lock()
                outstandingFrames = max(0, outstandingFrames - 1)
                condition.unlock()
            }
            return status
        }

        let firstStatus = submit(firstSample)
        if firstStatus != noErr {
            failure = "VTDecompressionSessionDecodeFrame 失败：\(videoOSStatusText(firstStatus))"
            return VideoPumpOutcome(cancelled: false, hardwareDecode: hardwareDecode, decodedFrames: 0,
                                    displayedFrames: 0, droppedFrames: 0, totalFrames: 0,
                                    firstFrameMs: nil, errorText: failure)
        }

        while true {
            let now = ProcessInfo.processInfo.systemUptime
            condition.lock()
            if cancelled {
                condition.unlock()
                break
            }
            if paused {
                if pauseStartTime == nil { pauseStartTime = now }
                condition.wait()
                condition.unlock()
                if let start = pauseStartTime {
                    if firstDisplayHost != nil {
                        pausedAccumulated += ProcessInfo.processInfo.systemUptime - start
                    }
                    pauseStartTime = nil
                }
                continue
            }
            if let stateFailure = failureText {
                condition.unlock()
                failure = stateFailure
                break
            }
            let outstandingNow = outstandingFrames
            let pendingNow = pendingFrames.count
            condition.unlock()

            if !endOfInput && (outstandingNow + pendingNow) < maxBuffered {
                if let sample = nextSample() {
                    let status = submit(sample)
                    if status != noErr {
                        failure = "VTDecompressionSessionDecodeFrame 失败：\(videoOSStatusText(status))"
                        break
                    }
                    continue
                } else {
                    endOfInput = true
                }
            }

            condition.lock()
            if pendingFrames.isEmpty {
                if endOfInput && outstandingFrames == 0 {
                    condition.unlock()
                    break
                }
                if !cancelled && !paused {
                    _ = condition.wait(until: Date().addingTimeInterval(0.02))
                }
                condition.unlock()
                continue
            }

            var minIndex = 0
            var minPTS = CMTimeGetSeconds(pendingFrames[0].pts)
            if !minPTS.isFinite { minPTS = 0 }
            if pendingFrames.count > 1 {
                for index in 1..<pendingFrames.count {
                    var value = CMTimeGetSeconds(pendingFrames[index].pts)
                    if !value.isFinite { value = 0 }
                    if value < minPTS {
                        minPTS = value
                        minIndex = index
                    }
                }
            }
            let origin: Double
            if let existingOrigin = mediaOriginSeconds {
                origin = existingOrigin
            } else {
                origin = minPTS
                mediaOriginSeconds = minPTS
            }
            let due: TimeInterval
            if let startHost = firstDisplayHost {
                due = startHost + max(0, minPTS - origin) + pausedAccumulated
            } else {
                due = now
            }
            if due > now + 0.001 {
                condition.unlock()
                let wait = min(due - now, 0.05)
                condition.lock()
                if !cancelled && !paused {
                    _ = condition.wait(until: Date().addingTimeInterval(wait))
                }
                condition.unlock()
                continue
            }
            let frame = pendingFrames.remove(at: minIndex)
            condition.unlock()

            let displayTime = ProcessInfo.processInfo.systemUptime
            if firstDisplayHost == nil {
                firstDisplayHost = displayTime
                firstFrameMs = (displayTime - startedAt) * 1000
                onFirstFrame?(CMTime(seconds: origin, preferredTimescale: 600))
            }
            if displayTime - due > dropThreshold {
                lateDrops += 1
            } else if let sampleBuffer = videoMakeDisplaySampleBuffer(imageBuffer: frame.imageBuffer, pts: frame.pts) {
                // A renderer that hit an error silently swallows new frames until it is flushed;
                // recover here so the preview keeps showing pixels instead of going black.
                if renderer.status == .failed {
                    renderer.flush()
                }
                renderer.enqueue(sampleBuffer)
                displayedFrames += 1
                displayTimes.append(displayTime)
                let cutoff = displayTime - 1.0
                if let first = displayTimes.first, first < cutoff {
                    displayTimes.removeAll { $0 < cutoff }
                }
            } else {
                lateDrops += 1
            }

            if displayTime - lastProgressAt >= 0.15 {
                lastProgressAt = displayTime
                publish(now: displayTime)
            }
        }

        condition.lock()
        let decoded = decodedSuccessCount
        let callbackDrops = callbackDropCount
        condition.unlock()
        let total = decoded + callbackDrops
        let totalDropped = callbackDrops + lateDrops
        let now = ProcessInfo.processInfo.systemUptime
        let finalFPS = currentFPS(now: now)
        let finalFirstFrame = firstFrameMs
        progressHandler(VideoPumpProgress(decodedFrames: total,
                                          droppedFrames: totalDropped,
                                          fps: finalFPS,
                                          firstFrameMs: finalFirstFrame,
                                          totalFrames: total > 0 ? total : expectedFrames,
                                          hardwareDecode: hardwareDecode))

        let wasCancelled = isCancelled
        var outcomeError = failure
        if wasCancelled {
            outcomeError = nil
        } else if outcomeError == nil, total == 0 {
            outcomeError = "未解码出任何帧"
        }
        return VideoPumpOutcome(cancelled: wasCancelled,
                                hardwareDecode: hardwareDecode,
                                decodedFrames: decoded,
                                displayedFrames: displayedFrames,
                                droppedFrames: totalDropped,
                                totalFrames: total,
                                firstFrameMs: finalFirstFrame,
                                errorText: outcomeError)
    }
}

// MARK: - File playback job

enum VideoPlaybackPreparationError: LocalizedError {
    case noVideoTrack

    var errorDescription: String? {
        switch self {
        case .noVideoTrack: return "片源没有视频轨"
        }
    }
}

struct VideoPlaybackPrepared: @unchecked Sendable {
    let url: URL
    let asset: AVURLAsset
    let track: AVAssetTrack
    let audioTrack: AVAssetTrack?
    let expectedFrames: Int
    let nominalFrameRate: Double
    let codecLabel: String
    let formatDescription: CMVideoFormatDescription?
}

/// Decodes a clip's audio track to Linear PCM and plays it through
/// `AVSampleBufferAudioRenderer` + `AVSampleBufferRenderSynchronizer`, synchronized to the
/// first displayed video frame and pause/resume/cancel lifecycle.
/// Any audio failure is isolated so video hardware-decode playback and metrics never fail.
final class VideoAudioFeeder: @unchecked Sendable {
    private let asset: AVURLAsset
    private let audioTrack: AVAssetTrack
    private let feedQueue = DispatchQueue(label: "dagudiag.video.audio", qos: .userInitiated)
    private let lock = NSLock()

    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private var audioRenderer: AVSampleBufferAudioRenderer?
    private var synchronizer: AVSampleBufferRenderSynchronizer?

    private var primed = false
    private var started = false
    private var paused = false
    private var muted: Bool
    private var stopped = false

    init(asset: AVURLAsset, audioTrack: AVAssetTrack, initiallyMuted: Bool) {
        self.asset = asset
        self.audioTrack = audioTrack
        self.muted = initiallyMuted
    }

    @discardableResult
    func prepareAndPrime() -> Bool {
        lock.lock()
        if stopped {
            lock.unlock()
            return false
        }
        let initialMuted = muted
        lock.unlock()

        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [])
        try? session.setActive(true)
        #endif

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            return false
        }
        let pcmSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: pcmSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        guard reader.startReading() else { return false }

        let audioRenderer = AVSampleBufferAudioRenderer()
        audioRenderer.isMuted = initialMuted
        let synchronizer = AVSampleBufferRenderSynchronizer()
        synchronizer.addRenderer(audioRenderer)

        lock.lock()
        if stopped {
            lock.unlock()
            synchronizer.removeRenderer(audioRenderer, at: .invalid)
            reader.cancelReading()
            return false
        }
        self.reader = reader
        self.output = output
        self.audioRenderer = audioRenderer
        self.synchronizer = synchronizer
        self.primed = true
        lock.unlock()

        audioRenderer.requestMediaDataWhenReady(on: feedQueue) { [weak self] in
            self?.drainSamples()
        }
        return true
    }

    private func drainSamples() {
        while true {
            lock.lock()
            guard !stopped, let renderer = audioRenderer, let output = output else {
                lock.unlock()
                return
            }
            let ready = renderer.isReadyForMoreMediaData
            lock.unlock()

            guard ready else { return }
            if let sample = output.copyNextSampleBuffer() {
                lock.lock()
                let stillRunning = !stopped
                let currentRenderer = audioRenderer
                lock.unlock()
                if stillRunning, let currentRenderer = currentRenderer {
                    if currentRenderer.status == .failed {
                        currentRenderer.stopRequestingMediaData()
                        return
                    }
                    currentRenderer.enqueue(sample)
                } else {
                    return
                }
            } else {
                lock.lock()
                let currentRenderer = audioRenderer
                lock.unlock()
                currentRenderer?.stopRequestingMediaData()
                return
            }
        }
    }

    func start(at mediaOrigin: CMTime) {
        lock.lock()
        guard primed, !stopped, !started, let synchronizer = synchronizer else {
            lock.unlock()
            return
        }
        started = true
        let rate: Float = paused ? 0.0 : 1.0
        lock.unlock()
        synchronizer.setRate(rate, time: mediaOrigin)
    }

    func setPaused(_ value: Bool) {
        lock.lock()
        paused = value
        let activeSync = (primed && started && !stopped) ? synchronizer : nil
        lock.unlock()
        activeSync?.rate = value ? 0.0 : 1.0
    }

    func setMuted(_ value: Bool) {
        lock.lock()
        muted = value
        let renderer = stopped ? nil : audioRenderer
        lock.unlock()
        renderer?.isMuted = value
    }

    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let renderer = audioRenderer
        let sync = synchronizer
        let rdr = reader
        audioRenderer = nil
        synchronizer = nil
        reader = nil
        output = nil
        lock.unlock()

        // Silence immediately, then serialize reader/renderer teardown on feedQueue so
        // cancelReading()/removeRenderer() never race an in-flight copyNextSampleBuffer().
        renderer?.isMuted = true
        sync?.rate = 0.0
        feedQueue.async {
            renderer?.stopRequestingMediaData()
            renderer?.flush()
            if let renderer = renderer {
                sync?.removeRenderer(renderer, at: .invalid)
            }
            rdr?.cancelReading()
        }
    }
}

final class VideoPlaybackJob: @unchecked Sendable {
    let prepared: VideoPlaybackPrepared
    let pump: VideoDecodePump
    let audioFeeder: VideoAudioFeeder?

    init(prepared: VideoPlaybackPrepared, pump: VideoDecodePump, initiallyMuted: Bool = false) {
        self.prepared = prepared
        self.pump = pump
        if let audioTrack = prepared.audioTrack {
            self.audioFeeder = VideoAudioFeeder(asset: prepared.asset,
                                                audioTrack: audioTrack,
                                                initiallyMuted: initiallyMuted)
        } else {
            self.audioFeeder = nil
        }
    }

    static func prepare(url: URL) async throws -> VideoPlaybackPrepared {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first else { throw VideoPlaybackPreparationError.noVideoTrack }
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        let duration = try await asset.load(.duration)
        let nominal = try await track.load(.nominalFrameRate)
        let formatDescriptions = try await track.load(.formatDescriptions)
        let formatDescription = formatDescriptions.first
        let codecLabel = formatDescription
            .map { videoCodecLabel(for: CMFormatDescriptionGetMediaSubType($0)) } ?? "视频"
        let seconds = CMTimeGetSeconds(duration)
        let fps = nominal > 0 ? Double(nominal) : 30.0
        let expected = max(0, Int((seconds * fps).rounded()))
        return VideoPlaybackPrepared(url: url,
                                     asset: asset,
                                     track: track,
                                     audioTrack: audioTracks.first,
                                     expectedFrames: expected,
                                     nominalFrameRate: fps,
                                     codecLabel: codecLabel,
                                     formatDescription: formatDescription)
    }

    func cancel() {
        audioFeeder?.stop()
        pump.cancel()
    }

    func setPaused(_ value: Bool) {
        audioFeeder?.setPaused(value)
        pump.setPaused(value)
    }

    func setMuted(_ value: Bool) {
        audioFeeder?.setMuted(value)
    }

    func run() -> VideoPumpOutcome {
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: prepared.asset)
        } catch {
            return VideoPumpOutcome(cancelled: false, hardwareDecode: nil, decodedFrames: 0,
                                    displayedFrames: 0, droppedFrames: 0, totalFrames: 0,
                                    firstFrameMs: nil, errorText: "AVAssetReader 创建失败：\(videoErrorDescription(error))")
        }
        let output = AVAssetReaderTrackOutput(track: prepared.track, outputSettings: nil)
        guard reader.canAdd(output) else {
            return VideoPumpOutcome(cancelled: false, hardwareDecode: nil, decodedFrames: 0,
                                    displayedFrames: 0, droppedFrames: 0, totalFrames: 0,
                                    firstFrameMs: nil, errorText: "AVAssetReader 无法添加视频输出")
        }
        reader.add(output)
        guard reader.startReading() else {
            return VideoPumpOutcome(cancelled: false, hardwareDecode: nil, decodedFrames: 0,
                                    displayedFrames: 0, droppedFrames: 0, totalFrames: 0,
                                    firstFrameMs: nil, errorText: "AVAssetReader 启动失败：\(videoErrorDescription(reader.error))")
        }
        // AVAssetReaderTrackOutput emits a zero-sample priming buffer before the first real
        // sample; feeding that to VTDecompressionSession returns kVTVideoDecoderBadDataErr.
        func nextPlaybackSample() -> CMSampleBuffer? {
            while let sample = output.copyNextSampleBuffer() {
                if CMSampleBufferGetNumSamples(sample) > 0,
                   CMSampleBufferGetTotalSampleSize(sample) > 0 {
                    return sample
                }
            }
            return nil
        }
        defer { audioFeeder?.stop() }
        _ = audioFeeder?.prepareAndPrime()
        let feeder = audioFeeder
        let pumpOutcome = pump.run(expectedFrames: prepared.expectedFrames,
                                   formatDescription: prepared.formatDescription,
                                   onFirstFrame: { origin in
                                       feeder?.start(at: origin)
                                   }, nextSample: nextPlaybackSample)
        reader.cancelReading()

        var errorText = pumpOutcome.errorText
        if errorText == nil, reader.status == .failed {
            errorText = "读取失败：\(videoErrorDescription(reader.error))"
        }
        if errorText == nil, pumpOutcome.decodedFrames == 0, !pumpOutcome.cancelled {
            errorText = "未解码出任何帧"
        }
        if errorText == pumpOutcome.errorText {
            return pumpOutcome
        }
        return VideoPumpOutcome(cancelled: pumpOutcome.cancelled,
                                hardwareDecode: pumpOutcome.hardwareDecode,
                                decodedFrames: pumpOutcome.decodedFrames,
                                displayedFrames: pumpOutcome.displayedFrames,
                                droppedFrames: pumpOutcome.droppedFrames,
                                totalFrames: pumpOutcome.totalFrames,
                                firstFrameMs: pumpOutcome.firstFrameMs,
                                errorText: errorText)
    }
}

// MARK: - Cached-buffer replay job

final class VideoReplayJob: @unchecked Sendable {
    private let buffers: [CMSampleBuffer]
    private let pump: VideoDecodePump

    init(buffers: [CMSampleBuffer], pump: VideoDecodePump) {
        self.buffers = buffers
        self.pump = pump
    }

    func cancel() {
        pump.cancel()
    }

    func run() -> VideoPumpOutcome {
        var index = 0
        let samples = buffers
        return pump.run(expectedFrames: samples.count, formatDescription: nil) {
            guard index < samples.count else { return nil }
            let buffer = samples[index]
            index += 1
            return buffer
        }
    }
}

// MARK: - Encode test job

private let videoEncodeOutputCallback: VTCompressionOutputCallback = { refcon, _, status, infoFlags, sampleBuffer in
    guard let refcon = refcon else { return }
    let context = Unmanaged<VideoEncodeContext>.fromOpaque(refcon).takeUnretainedValue()
    context.recordEncoded(status: status, infoFlags: infoFlags, sampleBuffer: sampleBuffer)
}

private let videoEncodeDecodeCallback: VTDecompressionOutputCallback = {
    refcon, _, status, infoFlags, imageBuffer, pts, _ in
    guard let refcon = refcon else { return }
    let context = Unmanaged<VideoEncodeContext>.fromOpaque(refcon).takeUnretainedValue()
    context.recordDecoded(status: status, infoFlags: infoFlags, imageBuffer: imageBuffer, pts: pts)
}

private final class VideoEncodeContext: @unchecked Sendable {
    /// Upper bound on BGRA source frames in flight inside VideoToolbox. A single 4K BGRA frame is
    /// ~33 MiB, so 6 in flight caps encoder input at ~200 MiB instead of a 60-frame 4K60 burst
    /// (~1.85 GiB) allocated up front.
    static let maxInFlightEncodeFrames = 6

    private let lock = NSLock()
    private let encodeSemaphore = DispatchSemaphore(value: 0)
    private let decodeSemaphore = DispatchSemaphore(value: 0)
    /// P1-6: bounded input backpressure. The encode loop waits for a slot before generating and
    /// submitting the next BGRA frame; the compression output callback returns it.
    private let inputSlotSemaphore = DispatchSemaphore(value: VideoEncodeContext.maxInFlightEncodeFrames)
    private let progressHandler: @Sendable (Int, Int) -> Void

    private var encodeCallbackCount = 0
    private var decodeCallbackCount = 0
    private var encodedBuffers: [CMSampleBuffer] = []
    private var encodedByteCount = 0
    private var decodedSuccessCount = 0
    private var droppedEncodeCount = 0
    private var droppedDecodeCount = 0
    private var encodeFailureStatus: OSStatus?
    private var decodeFailureStatus: OSStatus?
    private var lastDecodedImage: CVImageBuffer?
    private var lastDecodedPTS: CMTime = .invalid
    /// P0-1: progress is coalesced to at most 10 Hz (plus the first frame and the final flush)
    /// so a per-frame callback no longer hops to the main actor and redraws the page.
    private let progressMinInterval: TimeInterval = 0.1
    private var hasEmittedProgress = false
    private var lastProgressEmitAt: TimeInterval = 0
    private var lastProgressEncoded = -1
    private var lastProgressDecoded = -1

    init(progressHandler: @escaping @Sendable (Int, Int) -> Void) {
        self.progressHandler = progressHandler
    }

    var encodedCount: Int {
        locked { encodedBuffers.count }
    }

    var decodedCount: Int {
        locked { decodedSuccessCount }
    }

    var encodedBytes: Int {
        locked { encodedByteCount }
    }

    var encodeFailure: OSStatus? {
        locked { encodeFailureStatus }
    }

    var decodeFailure: OSStatus? {
        locked { decodeFailureStatus }
    }

    var preview: (image: CVImageBuffer, pts: CMTime)? {
        locked {
            guard let image = lastDecodedImage else { return nil }
            return (image, lastDecodedPTS)
        }
    }

    func encodedBuffersSnapshot() -> [CMSampleBuffer] {
        locked { encodedBuffers }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Wait for one free in-flight encoder slot. Returns false when the job is cancelled, the
    /// encoder reported a failure, or no slot frees up within `timeout`, so a lost VideoToolbox
    /// callback can never deadlock the encode loop.
    func acquireInputSlot(isCancelled: () -> Bool, timeout: TimeInterval = 5) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            if isCancelled() { return false }
            if encodeFailure != nil { return false }
            if inputSlotSemaphore.wait(timeout: .now() + 0.05) == .success { return true }
            if ProcessInfo.processInfo.systemUptime >= deadline { return false }
        }
    }

    /// Give back a slot for a frame that was never handed to VideoToolbox.
    func releaseInputSlot() {
        inputSlotSemaphore.signal()
    }

    /// Safety release used when the encode loop exits: returns every slot so no waiter can stay
    /// blocked even if callbacks were lost on cancellation / failure.
    func releaseAllInputSlots() {
        for _ in 0..<Self.maxInFlightEncodeFrames {
            inputSlotSemaphore.signal()
        }
    }

    /// Coalesce encoded / decoded progress to at most 10 Hz. The very first update, the final
    /// flush (`force`), and any update at least 100 ms after the previous one are forwarded.
    private func emitProgress(encoded: Int, decoded: Int, force: Bool) {
        guard encoded > 0 || decoded > 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        var shouldEmit = false
        lock.lock()
        let changed = encoded != lastProgressEncoded || decoded != lastProgressDecoded
        if changed && (force || !hasEmittedProgress || now - lastProgressEmitAt >= progressMinInterval) {
            hasEmittedProgress = true
            lastProgressEmitAt = now
            lastProgressEncoded = encoded
            lastProgressDecoded = decoded
            shouldEmit = true
        }
        lock.unlock()
        if shouldEmit {
            progressHandler(encoded, decoded)
        }
    }

    /// Force the final encoded / decoded counts through the progress handler (end of the job).
    func flushProgress() {
        let counts = locked { (encodedBuffers.count, decodedSuccessCount) }
        emitProgress(encoded: counts.0, decoded: counts.1, force: true)
    }

    func recordEncoded(status: OSStatus, infoFlags: VTEncodeInfoFlags, sampleBuffer: CMSampleBuffer?) {
        let dropped = infoFlags.contains(.frameDropped)
        let isFrameCompletion = status != noErr || dropped || sampleBuffer != nil
        lock.lock()
        if isFrameCompletion { encodeCallbackCount += 1 }
        if status != noErr {
            if encodeFailureStatus == nil { encodeFailureStatus = status }
        } else if dropped {
            droppedEncodeCount += 1
        } else if let sampleBuffer = sampleBuffer {
            encodedBuffers.append(sampleBuffer)
            encodedByteCount += CMSampleBufferGetTotalSampleSize(sampleBuffer)
        }
        let encoded = encodedBuffers.count
        let decoded = decodedSuccessCount
        lock.unlock()
        encodeSemaphore.signal()
        if isFrameCompletion { inputSlotSemaphore.signal() }
        emitProgress(encoded: encoded, decoded: decoded, force: false)
    }

    func recordDecoded(status: OSStatus, infoFlags: VTDecodeInfoFlags, imageBuffer: CVImageBuffer?, pts: CMTime) {
        let dropped = infoFlags.contains(.frameDropped)
        let isFrameCompletion = status != noErr || dropped || imageBuffer != nil
        lock.lock()
        if isFrameCompletion { decodeCallbackCount += 1 }
        if status != noErr {
            if decodeFailureStatus == nil { decodeFailureStatus = status }
        } else if dropped {
            droppedDecodeCount += 1
        } else if let imageBuffer = imageBuffer {
            decodedSuccessCount += 1
            lastDecodedImage = imageBuffer
            lastDecodedPTS = pts
        }
        let encoded = encodedBuffers.count
        let decoded = decodedSuccessCount
        lock.unlock()
        decodeSemaphore.signal()
        emitProgress(encoded: encoded, decoded: decoded, force: false)
    }

    func waitForEncodeCallbacks(count: Int, timeout: TimeInterval) -> Bool {
        guard count > 0 else { return true }
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if locked({ encodeCallbackCount >= count }) { return true }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return false }
            _ = encodeSemaphore.wait(timeout: .now() + remaining)
        }
    }

    func waitForDecodeCallbacks(count: Int, timeout: TimeInterval) -> Bool {
        guard count > 0 else { return true }
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if locked({ decodeCallbackCount >= count }) { return true }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return false }
            _ = decodeSemaphore.wait(timeout: .now() + remaining)
        }
    }
}

struct VideoEncodeJobResult: @unchecked Sendable {
    let preset: VideoEncodePreset
    let mode: VideoEncodeMode
    let requestedFrames: Int
    let encodedFrames: Int
    let decodedFrames: Int
    let encodeElapsedMs: Double
    let totalElapsedMs: Double
    let encodedBytes: Int
    let usedHardwareEncoder: Bool?
    let usedHardwareDecoder: Bool?
    let encodeStatus: OSStatus?
    let decodeStatus: OSStatus?
    let errorText: String?
    let cancelled: Bool
    let encodedBuffers: [CMSampleBuffer]
    let previewFrame: CMSampleBuffer?
    /// Verified from the encoded samples' `CMFormatDescription` / sample timing.
    var actualCodecType: CMVideoCodecType? = nil
    var actualWidth: Int? = nil
    var actualHeight: Int? = nil
    var measuredFPS: Double? = nil
}

/// Generates BGRA colour bars (vertical bars cached as one row) plus a moving white cross, so each
/// frame differs while the 4K path stays cheap to synthesize.
///
/// Each frame also carries a large burned-in frame number (`F001`, `F002`, ...). It is drawn with
/// direct pixel writes using a 5x7 dot-matrix font (no CGContext / CoreText), so the label is
/// visible in the source preview, the loopback replay window and the exported MP4 without
/// slowing down the 4K/120fps encode benchmark.
final class VideoColorBarGenerator {
    private let width: Int
    private let height: Int
    private let baseRow: [UInt8]
    /// Reusable BGRA frame pool. A 4K frame is ~33 MiB, so recycling buffers instead of calling
    /// `CVPixelBufferCreate` per frame keeps a 4K60 burst bounded by the in-flight window.
    private let pixelBufferPool: CVPixelBufferPool?

    /// 5x7 glyphs for `F` and `0`...`9`. Each row is a 5-bit mask, bit 4 = leftmost column.
    private static let frameLabelGlyphs: [Character: [UInt8]] = [
        "F": [31, 16, 16, 30, 16, 16, 16],
        "0": [14, 17, 17, 17, 17, 17, 14],
        "1": [4, 12, 4, 4, 4, 4, 14],
        "2": [14, 17, 1, 2, 4, 8, 31],
        "3": [30, 1, 1, 14, 1, 1, 30],
        "4": [2, 6, 10, 18, 31, 2, 2],
        "5": [31, 16, 30, 1, 1, 17, 14],
        "6": [6, 8, 16, 30, 17, 17, 14],
        "7": [31, 1, 2, 4, 8, 8, 8],
        "8": [14, 17, 17, 14, 17, 17, 14],
        "9": [14, 17, 17, 15, 1, 2, 12],
    ]

    private static let frameLabelColumns = 5
    private static let frameLabelRows = 7
    private static let frameLabelGap = 1

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        let bars: [(b: UInt8, g: UInt8, r: UInt8)] = [
            (255, 255, 255), // white
            (0, 255, 255),   // yellow
            (255, 255, 0),   // cyan
            (0, 255, 0),     // green
            (255, 0, 255),   // magenta
            (0, 0, 255),     // red
            (255, 0, 0),     // blue
            (0, 0, 0),       // black
        ]
        var row = [UInt8](repeating: 0, count: max(0, width) * 4)
        if width > 0 {
            for x in 0..<width {
                let bar = bars[min(bars.count - 1, x * bars.count / width)]
                let offset = x * 4
                row[offset] = bar.b
                row[offset + 1] = bar.g
                row[offset + 2] = bar.r
                row[offset + 3] = 255
            }
        }
        self.baseRow = row
        let poolAttributes: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 6,
        ]
        let bufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferCGImageCompatibilityKey as String: false,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: false,
        ]
        var pool: CVPixelBufferPool?
        if CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                   poolAttributes as CFDictionary,
                                   bufferAttributes as CFDictionary,
                                   &pool) == kCVReturnSuccess {
            self.pixelBufferPool = pool
        } else {
            self.pixelBufferPool = nil
        }
    }

    func makePixelBuffer(frameIndex: Int) -> CVPixelBuffer? {
        guard let pixelBuffer = makeBackingBuffer() else { return nil }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess,
              let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let pixels = baseAddress.assumingMemoryBound(to: UInt8.self)
        let rowBytes = width * 4
        guard rowBytes > 0, height > 0, bytesPerRow >= rowBytes else { return pixelBuffer }
        baseRow.withUnsafeBytes { raw in
            guard let source = raw.baseAddress else { return }
            for y in 0..<height {
                memcpy(pixels + y * bytesPerRow, source, rowBytes)
            }
        }
        drawCrossAndLabel(frameIndex: frameIndex,
                          pixels: pixels,
                          bytesPerRow: bytesPerRow)
        return pixelBuffer
    }

    /// P1-6: take a recycled buffer from the pool when possible, falling back to a one-off
    /// `CVPixelBufferCreate` only if the pool is unavailable or exhausted.
    private func makeBackingBuffer() -> CVPixelBuffer? {
        if let pool = pixelBufferPool {
            var pooled: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pooled) == kCVReturnSuccess,
               let pooled = pooled {
                return pooled
            }
        }
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferCGImageCompatibilityKey as String: false,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: false,
        ]
        var buffer: CVPixelBuffer?
        let createStatus = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                               kCVPixelFormatType_32BGRA,
                                               attributes as CFDictionary, &buffer)
        guard createStatus == kCVReturnSuccess else { return nil }
        return buffer
    }

    private func drawCrossAndLabel(frameIndex: Int,
                                   pixels: UnsafeMutablePointer<UInt8>,
                                   bytesPerRow: Int) {
        let markerHalf = max(2, width / 120)
        let markerX = (frameIndex * 37) % max(1, width)
        let markerY = (frameIndex * 23) % max(1, height)
        let horizontalStart = max(0, markerY - markerHalf)
        let horizontalEnd = min(height - 1, markerY + markerHalf)
        if horizontalStart <= horizontalEnd {
            for y in horizontalStart...horizontalEnd {
                let row = pixels + y * bytesPerRow
                for x in 0..<width {
                    let offset = x * 4
                    row[offset] = 255
                    row[offset + 1] = 255
                    row[offset + 2] = 255
                    row[offset + 3] = 255
                }
            }
        }
        let verticalStart = max(0, markerX - markerHalf)
        let verticalEnd = min(width - 1, markerX + markerHalf)
        if verticalStart <= verticalEnd {
            for y in 0..<height {
                let row = pixels + y * bytesPerRow
                for x in verticalStart...verticalEnd {
                    let offset = x * 4
                    row[offset] = 255
                    row[offset + 1] = 255
                    row[offset + 2] = 255
                    row[offset + 3] = 255
                }
            }
        }

        // Burn the 1-based frame number into the top-left corner (BGRA, drawn last so it stays
        // readable on top of the white cross).
        drawFrameNumber(frameIndex + 1, pixels: pixels, bytesPerRow: bytesPerRow)
    }

    // MARK: - Frame number label (direct BGRA pixel writes)

    /// Charcoal panel + pure white dots. Every rectangle is clipped against the frame and every
    /// row is addressed through `bytesPerRow`, so padded strides can never write out of bounds.
    private func drawFrameNumber(_ frameNumber: Int,
                                 pixels: UnsafeMutablePointer<UInt8>,
                                 bytesPerRow: Int) {
        let characters = Array("F" + String(format: "%03d", frameNumber))
        let columns = Self.frameLabelColumns
        let rows = Self.frameLabelRows
        let gap = Self.frameLabelGap
        let totalColumns = characters.count * columns + max(0, characters.count - 1) * gap
        guard totalColumns > 0 else { return }

        let margin = max(4, height / 100)
        var scale = max(1, Int((Double(height) * 0.09 / Double(rows)).rounded()))
        var pad = max(2, scale / 2)
        while scale > 1 {
            pad = max(2, scale / 2)
            let panelWidth = totalColumns * scale + pad * 2
            let panelHeight = rows * scale + pad * 2
            if panelWidth <= width - margin * 2, panelHeight <= height - margin * 2 { break }
            scale -= 1
        }
        pad = max(2, scale / 2)
        let panelWidth = max(0, min(width - margin, totalColumns * scale + pad * 2))
        let panelHeight = max(0, min(height - margin, rows * scale + pad * 2))
        guard panelWidth > 0, panelHeight > 0 else { return }

        darkenRect(x0: margin, y0: margin,
                   x1: margin + panelWidth, y1: margin + panelHeight,
                   pixels: pixels, bytesPerRow: bytesPerRow)

        let textX = margin + pad
        let textY = margin + pad
        for (index, character) in characters.enumerated() {
            guard let glyph = Self.frameLabelGlyphs[character] else { continue }
            let originX = textX + index * (columns + gap) * scale
            for row in 0..<rows {
                let bits = glyph[row]
                guard bits != 0 else { continue }
                for column in 0..<columns {
                    guard (bits & (1 << (columns - 1 - column))) != 0 else { continue }
                    fillWhiteRect(x0: originX + column * scale,
                                  y0: textY + row * scale,
                                  x1: originX + (column + 1) * scale,
                                  y1: textY + (row + 1) * scale,
                                  pixels: pixels, bytesPerRow: bytesPerRow)
                }
            }
        }
    }

    /// Semi-transparent black panel over BGRA pixels: scales B/G/R to ~35%, keeps alpha opaque.
    private func darkenRect(x0: Int, y0: Int, x1: Int, y1: Int,
                            pixels: UnsafeMutablePointer<UInt8>, bytesPerRow: Int) {
        let left = max(0, x0)
        let right = min(width, x1)
        let top = max(0, y0)
        let bottom = min(height, y1)
        guard left < right, top < bottom else { return }
        for y in top..<bottom {
            let row = pixels + y * bytesPerRow
            for x in left..<right {
                let offset = x * 4
                row[offset] = UInt8((Int(row[offset]) * 90) >> 8)
                row[offset + 1] = UInt8((Int(row[offset + 1]) * 90) >> 8)
                row[offset + 2] = UInt8((Int(row[offset + 2]) * 90) >> 8)
                row[offset + 3] = 255
            }
        }
    }

    /// Pure white rectangle over BGRA pixels, clipped to the frame.
    private func fillWhiteRect(x0: Int, y0: Int, x1: Int, y1: Int,
                               pixels: UnsafeMutablePointer<UInt8>, bytesPerRow: Int) {
        let left = max(0, x0)
        let right = min(width, x1)
        let top = max(0, y0)
        let bottom = min(height, y1)
        guard left < right, top < bottom else { return }
        for y in top..<bottom {
            let row = pixels + y * bytesPerRow
            for x in left..<right {
                let offset = x * 4
                row[offset] = 255
                row[offset + 1] = 255
                row[offset + 2] = 255
                row[offset + 3] = 255
            }
        }
    }
}

final class VideoEncodeJob: @unchecked Sendable {
    let preset: VideoEncodePreset
    let mode: VideoEncodeMode
    let frameCount: Int

    private let progressHandler: @Sendable (Int, Int) -> Void
    private let sourceRenderer: AVSampleBufferVideoRenderer?
    private let lock = NSLock()
    private var cancelled = false

    // Coalescing real-time preview for the "源画面" window: the encode loop stores only the
    // newest generated frame and schedules at most one main-thread drain, so the preview tracks
    // the generator frame by frame and never builds up a 60-frame media-time queue.
    private let sourceLock = NSLock()
    private var pendingSourceFrame: CMSampleBuffer?
    private var sourceDrainScheduled = false

    init(preset: VideoEncodePreset,
         mode: VideoEncodeMode,
         frameCount: Int,
         sourceRenderer: AVSampleBufferVideoRenderer? = nil,
         progressHandler: @escaping @Sendable (Int, Int) -> Void) {
        self.preset = preset
        self.mode = mode
        self.frameCount = frameCount
        self.sourceRenderer = sourceRenderer
        self.progressHandler = progressHandler
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// Non-blocking offer from the background encode loop. Only the newest frame survives; if a
    /// main-thread drain is already scheduled, this call just replaces the pending frame.
    private func offerSourceFrameForDisplay(_ sampleBuffer: CMSampleBuffer) {
        sourceLock.lock()
        pendingSourceFrame = sampleBuffer
        let shouldScheduleDrain = !sourceDrainScheduled
        if shouldScheduleDrain { sourceDrainScheduled = true }
        sourceLock.unlock()
        guard shouldScheduleDrain else { return }
        // Keep `self` alive until the drain runs so the very last frame (F060) is still shown
        // even when the encode job finishes and the engine drops its reference.
        DispatchQueue.main.async {
            self.drainPendingSourceFrame()
        }
    }

    /// Runs on the main thread. Takes at most one frame — the newest one — so a slow main thread
    /// can never fall behind the generator: frames that were replaced in the meantime are simply
    /// skipped instead of being replayed in sequence.
    private func drainPendingSourceFrame() {
        sourceLock.lock()
        let latest = pendingSourceFrame
        pendingSourceFrame = nil
        sourceDrainScheduled = false
        sourceLock.unlock()
        guard let renderer = sourceRenderer, let latest = latest else { return }
        // flush() drops anything still queued so the layer shows the newest frame right now;
        // the sample carries pts = .zero + DisplayImmediately. CATransaction.flush() commits the
        // layer update immediately on the main thread.
        renderer.flush()
        renderer.enqueue(latest)
        CATransaction.flush()
    }

    func run() -> VideoEncodeJobResult {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let context = VideoEncodeContext(progressHandler: progressHandler)
        let contextHandle = Unmanaged.passRetained(context)
        let refcon = contextHandle.toOpaque()

        var compressionSession: VTCompressionSession?
        var decompressionSession: VTDecompressionSession?
        var hardwareEncoder: Bool?
        var hardwareDecoder: Bool?
        var callbacksDrained = true

        defer {
            // P0-1: push the final encoded / decoded counts once at the end of the job.
            context.flushProgress()
            // P1-6: return every input credit still held so a cancelled / failed run can never
            // leave a blocked waiter behind.
            context.releaseAllInputSlots()
            if let compressionSession = compressionSession {
                VTCompressionSessionInvalidate(compressionSession)
            }
            if let decompressionSession = decompressionSession {
                VTDecompressionSessionInvalidate(decompressionSession)
            }
            if callbacksDrained {
                contextHandle.release()
            }
            _ = context
        }

        func elapsedMs() -> Double {
            (ProcessInfo.processInfo.systemUptime - startedAt) * 1000
        }

        func failureResult(_ message: String,
                           encodedFrames: Int = 0,
                           decodeStatus: OSStatus? = nil,
                           encodeStatus: OSStatus? = nil,
                           encodeElapsedMs: Double = 0,
                           actualCodecType: CMVideoCodecType? = nil,
                           actualWidth: Int? = nil,
                           actualHeight: Int? = nil,
                           measuredFPS: Double? = nil) -> VideoEncodeJobResult {
            VideoEncodeJobResult(preset: preset,
                                 mode: mode,
                                 requestedFrames: frameCount,
                                 encodedFrames: encodedFrames,
                                 decodedFrames: context.decodedCount,
                                 encodeElapsedMs: encodeElapsedMs,
                                 totalElapsedMs: elapsedMs(),
                                 encodedBytes: context.encodedBytes,
                                 usedHardwareEncoder: hardwareEncoder,
                                 usedHardwareDecoder: hardwareDecoder,
                                 encodeStatus: encodeStatus,
                                 decodeStatus: decodeStatus,
                                 errorText: message,
                                 cancelled: false,
                                 encodedBuffers: [],
                                 previewFrame: nil,
                                 actualCodecType: actualCodecType,
                                 actualWidth: actualWidth,
                                 actualHeight: actualHeight,
                                 measuredFPS: measuredFPS)
        }

        var encoderSpecification: [CFString: Any] = [:]
        if #available(iOS 17.4, macOS 10.9, *) {
            encoderSpecification[kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder] = kCFBooleanTrue!
        }
        let encoderSpecDict: CFDictionary? = encoderSpecification.isEmpty ? nil : (encoderSpecification as CFDictionary)
        let sourceAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: preset.width,
            kCVPixelBufferHeightKey as String: preset.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]

        var createdCompression: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(preset.width),
            height: Int32(preset.height),
            codecType: preset.codec.codecType,
            encoderSpecification: encoderSpecDict,
            imageBufferAttributes: sourceAttributes as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: videoEncodeOutputCallback,
            refcon: refcon,
            compressionSessionOut: &createdCompression
        )
        guard createStatus == noErr, let session = createdCompression else {
            return failureResult("VTCompressionSessionCreate 失败：\(videoOSStatusText(createStatus))",
                                 encodeStatus: createStatus)
        }
        compressionSession = session

        let realTime = mode == .realtime
        // Target bitrate scales with pixel count × fps. 1080p30 realtime = 6 Mbps, so
        // 720p120 ≈ 8 Mbps, 1080p120 ≈ 24 Mbps and 4K60 ≈ 48 Mbps; quality mode adds 2.5x.
        // The previous flat 6 Mbps for every non-4K preset ignored 120 fps entirely, and the
        // 4K30 (10 Mbps) / 4K60 (20 Mbps) pair did not scale linearly with frame rate.
        let resolutionScale = Double(preset.width * preset.height) / (1920.0 * 1080.0)
        let frameRateScale = Double(preset.fps) / 30.0
        let baseMbps = 6.0 * resolutionScale * frameRateScale
        let bitrate = Int(baseMbps * (realTime ? 1.0 : 2.5) * 1_000_000)
        // Never hard-code a fixed H.264/HEVC level: 720p120, 1080p120 and 4K60 all exceed the
        // common 4.1 / 4.2 levels. A pinned level makes PrepareToEncodeFrames fail or forces the
        // encoder to downgrade; AutoLevel lets VideoToolbox choose the lowest level the preset needs.
        let profileLevel: CFString
        switch preset.codec {
        case .h264: profileLevel = kVTProfileLevel_H264_High_AutoLevel
        case .hevc: profileLevel = kVTProfileLevel_HEVC_Main_AutoLevel
        }
        var propertyErrors: [String] = []
        func setProperty(_ key: CFString, _ value: CFTypeRef, _ name: String) {
            let status = VTSessionSetProperty(session, key: key, value: value)
            if status != noErr {
                propertyErrors.append("\(name)（\(videoOSStatusText(status))）")
            }
        }
        setProperty(kVTCompressionPropertyKey_RealTime,
                    realTime ? kCFBooleanTrue : kCFBooleanFalse, "RealTime")
        setProperty(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse, "AllowFrameReordering")
        setProperty(kVTCompressionPropertyKey_ProfileLevel, profileLevel, "ProfileLevel")
        setProperty(kVTCompressionPropertyKey_ExpectedFrameRate,
                    NSNumber(value: preset.fps), "ExpectedFrameRate")
        setProperty(kVTCompressionPropertyKey_MaxKeyFrameInterval,
                    NSNumber(value: preset.fps * (realTime ? 1 : 2)), "MaxKeyFrameInterval")
        setProperty(kVTCompressionPropertyKey_AverageBitRate,
                    NSNumber(value: bitrate), "AverageBitRate")
        if !propertyErrors.isEmpty {
            return failureResult("编码器不接受必要参数：\(propertyErrors.joined(separator: "，"))，无法保证按 \(preset.fullTitle) 目标编码",
                                 encodeStatus: context.encodeFailure)
        }

        let prepareStatus = VTCompressionSessionPrepareToEncodeFrames(session)
        if prepareStatus != noErr {
            return failureResult("VTCompressionSessionPrepareToEncodeFrames 失败：\(videoOSStatusText(prepareStatus))",
                                 encodeStatus: prepareStatus)
        }
        if #available(iOS 17.4, macOS 10.9, *) {
            hardwareEncoder = videoCopyBoolProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder)
        }

        // MARK: Encode synthetic frames

        let encodeStart = ProcessInfo.processInfo.systemUptime
        let generator = VideoColorBarGenerator(width: preset.width, height: preset.height)
        sourceRenderer?.flush()
        var submitted = 0
        var cancelledRun = false
        var errorText: String?
        var encodeStatusReported: OSStatus?
        let timescale = CMTimeScale(max(1, preset.fps))
        let frameDuration = CMTime(value: 1, timescale: timescale)

        for index in 0..<frameCount {
            if isCancelled {
                cancelledRun = true
                break
            }
            // P1-6: wait for one free encoder input slot before generating the next BGRA frame,
            // so at most 6 frames (~200 MiB at 4K) are in flight inside VideoToolbox instead of
            // a whole 60-frame burst (~1.85 GiB at 4K60).
            guard context.acquireInputSlot(isCancelled: { self.isCancelled }) else {
                if isCancelled {
                    cancelledRun = true
                } else if let failure = context.encodeFailure {
                    encodeStatusReported = failure
                    errorText = "编码器回调返回错误：\(videoOSStatusText(failure))"
                } else {
                    errorText = "等待编码器输入背压超时（已提交 \(submitted) 帧）"
                }
                break
            }
            guard let pixelBuffer = generator.makePixelBuffer(frameIndex: index) else {
                // This frame was never handed to VideoToolbox, so return its slot before stopping.
                context.releaseInputSlot()
                errorText = "无法创建第 \(index) 帧的 BGRA CVPixelBuffer"
                break
            }
            // Show the synthetic frame in the "源画面" window the instant it is generated,
            // BEFORE handing it to the encoder. pts = .zero + DisplayImmediately makes the layer
            // present it now instead of queueing it on the media timeline; the coalescing helper
            // flushes/commits on the main thread without ever blocking this encode loop.
            if sourceRenderer != nil,
               let sourceSample = videoMakeDisplaySampleBuffer(imageBuffer: pixelBuffer, pts: .zero) {
                offerSourceFrameForDisplay(sourceSample)
            }
            let pts = CMTime(value: CMTimeValue(index), timescale: timescale)
            let status = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: pts,
                duration: frameDuration,
                frameProperties: nil,
                sourceFrameRefcon: nil,
                infoFlagsOut: nil
            )
            if status != noErr {
                // A rejected frame gets no output callback, so release its slot immediately.
                context.releaseInputSlot()
                encodeStatusReported = status
                errorText = "VTCompressionSessionEncodeFrame 失败：\(videoOSStatusText(status))"
                break
            }
            submitted += 1
        }

        let completeStatus = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        if completeStatus != noErr {
            encodeStatusReported = encodeStatusReported ?? completeStatus
            errorText = errorText ?? "VTCompressionSessionCompleteFrames 失败：\(videoOSStatusText(completeStatus))"
        }
        let encodeDrained = context.waitForEncodeCallbacks(count: submitted, timeout: 5)
        if !encodeDrained {
            callbacksDrained = false
            errorText = errorText ?? "等待编码输出回调超时（已提交 \(submitted) 帧）"
        }
        let encodeElapsed = ProcessInfo.processInfo.systemUptime - encodeStart

        if cancelledRun || isCancelled {
            return VideoEncodeJobResult(preset: preset,
                                        mode: mode,
                                        requestedFrames: frameCount,
                                        encodedFrames: context.encodedCount,
                                        decodedFrames: 0,
                                        encodeElapsedMs: encodeElapsed * 1000,
                                        totalElapsedMs: elapsedMs(),
                                        encodedBytes: context.encodedBytes,
                                        usedHardwareEncoder: hardwareEncoder,
                                        usedHardwareDecoder: nil,
                                        encodeStatus: encodeStatusReported,
                                        decodeStatus: nil,
                                        errorText: nil,
                                        cancelled: true,
                                        encodedBuffers: [],
                                        previewFrame: nil)
        }

        let encodedBuffers = context.encodedBuffersSnapshot()
        if errorText == nil, let callbackFailure = context.encodeFailure {
            encodeStatusReported = encodeStatusReported ?? callbackFailure
            errorText = "编码器回调返回错误：\(videoOSStatusText(callbackFailure))"
        }
        if errorText == nil, encodedBuffers.isEmpty {
            errorText = "编码器未输出任何帧"
        }
        if let errorText = errorText {
            return failureResult(errorText,
                                 encodedFrames: context.encodedCount,
                                 encodeStatus: encodeStatusReported ?? context.encodeFailure,
                                 encodeElapsedMs: encodeElapsed * 1000)
        }

        guard let firstBuffer = encodedBuffers.first,
              let formatDescription = CMSampleBufferGetFormatDescription(firstBuffer) else {
            return failureResult("编码输出缺少 CMFormatDescription",
                                 encodedFrames: context.encodedCount,
                                 encodeStatus: encodeStatusReported,
                                 encodeElapsedMs: encodeElapsed * 1000)
        }

        // MARK: Verify what VideoToolbox actually emitted

        // VTCompressionSessionCreate receives the requested codec / width / height, but the only
        // proof that the encoder honored them is the format description on the emitted samples.
        // Read it back, plus the real frame rate from the sample PTS span, and fail the job if the
        // output was scaled, downgraded to another codec, or retimed.
        let actualCodecType = CMFormatDescriptionGetMediaSubType(formatDescription)
        let actualDimensions = CMVideoFormatDescriptionGetDimensions(formatDescription)
        let actualWidth = Int(actualDimensions.width)
        let actualHeight = Int(actualDimensions.height)
        let measuredFPS = Self.measuredFrameRate(of: encodedBuffers)
        let fpsMatches = measuredFPS.map { abs($0 - Double(preset.fps)) <= 1.0 } ?? false
        if actualCodecType != preset.codec.codecType
            || actualWidth != preset.width
            || actualHeight != preset.height
            || !fpsMatches {
            let measuredText = measuredFPS.map {
                String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), $0)
            } ?? "未知"
            return failureResult("编码输出与目标不符：目标 \(preset.fullTitle) \(preset.width)×\(preset.height)@\(preset.fps)fps，实测 \(videoCodecLabel(for: actualCodecType)) \(actualWidth)×\(actualHeight)@\(measuredText)fps",
                                 encodedFrames: context.encodedCount,
                                 encodeStatus: encodeStatusReported ?? context.encodeFailure,
                                 encodeElapsedMs: encodeElapsed * 1000,
                                 actualCodecType: actualCodecType,
                                 actualWidth: actualWidth,
                                 actualHeight: actualHeight,
                                 measuredFPS: measuredFPS)
        }

        // MARK: Decompression (loopback verification)

        let decoderSpecification: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: kCFBooleanTrue!
        ]
        var callbackRecord = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: videoEncodeDecodeCallback,
            decompressionOutputRefCon: refcon
        )
        var createdDecompression: VTDecompressionSession?
        let decodeCreateStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: decoderSpecification as CFDictionary,
            imageBufferAttributes: nil,
            outputCallback: &callbackRecord,
            decompressionSessionOut: &createdDecompression
        )
        guard decodeCreateStatus == noErr, let decodeSession = createdDecompression else {
            return failureResult("VTDecompressionSessionCreate 失败：\(videoOSStatusText(decodeCreateStatus))",
                                 encodedFrames: context.encodedCount,
                                 decodeStatus: decodeCreateStatus,
                                 encodeStatus: encodeStatusReported ?? context.encodeFailure,
                                 encodeElapsedMs: encodeElapsed * 1000)
        }
        decompressionSession = decodeSession
        hardwareDecoder = videoCopyBoolProperty(decodeSession, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder)

        let decodeStart = ProcessInfo.processInfo.systemUptime
        var submittedDecode = 0
        var decodeErrorText: String?
        var decodeStatusReported: OSStatus?
        for buffer in encodedBuffers {
            if isCancelled {
                cancelledRun = true
                break
            }
            let status = VTDecompressionSessionDecodeFrame(
                decodeSession,
                sampleBuffer: buffer,
                flags: [._EnableAsynchronousDecompression],
                frameRefcon: nil,
                infoFlagsOut: nil
            )
            if status != noErr {
                decodeStatusReported = status
                decodeErrorText = "VTDecompressionSessionDecodeFrame 失败：\(videoOSStatusText(status))"
                break
            }
            submittedDecode += 1
        }
        if submittedDecode > 0 {
            _ = VTDecompressionSessionWaitForAsynchronousFrames(decodeSession)
        }
        let decodeDrained = context.waitForDecodeCallbacks(count: submittedDecode, timeout: 5)
        if !decodeDrained {
            callbacksDrained = false
            decodeErrorText = decodeErrorText ?? "等待解码输出回调超时（已提交 \(submittedDecode) 帧）"
        }
        if decodeErrorText == nil, let callbackFailure = context.decodeFailure {
            decodeStatusReported = decodeStatusReported ?? callbackFailure
            decodeErrorText = "解码器回调返回错误：\(videoOSStatusText(callbackFailure))"
        }
        let decodeElapsed = ProcessInfo.processInfo.systemUptime - decodeStart
        _ = decodeElapsed

        let decodedFrames = context.decodedCount
        var finalError = decodeErrorText
        if finalError == nil, !(cancelledRun || isCancelled), decodedFrames == 0 {
            finalError = "解码器未输出任何帧"
        }
        var previewFrame: CMSampleBuffer?
        if let preview = context.preview {
            previewFrame = videoMakeDisplaySampleBuffer(imageBuffer: preview.image, pts: preview.pts)
        }

        var result = VideoEncodeJobResult(preset: preset,
                                          mode: mode,
                                          requestedFrames: frameCount,
                                          encodedFrames: context.encodedCount,
                                          decodedFrames: decodedFrames,
                                          encodeElapsedMs: encodeElapsed * 1000,
                                          totalElapsedMs: elapsedMs(),
                                          encodedBytes: context.encodedBytes,
                                          usedHardwareEncoder: hardwareEncoder,
                                          usedHardwareDecoder: hardwareDecoder,
                                          encodeStatus: encodeStatusReported ?? context.encodeFailure,
                                          decodeStatus: decodeStatusReported ?? context.decodeFailure,
                                          errorText: finalError,
                                          cancelled: cancelledRun || isCancelled,
                                          encodedBuffers: encodedBuffers,
                                          previewFrame: previewFrame)
        result.actualCodecType = actualCodecType
        result.actualWidth = actualWidth
        result.actualHeight = actualHeight
        result.measuredFPS = measuredFPS
        return result
    }

    /// Frame rate from the PTS span of the emitted samples: (n - 1) / (lastPTS - firstPTS).
    /// Works regardless of callback order or the timescale the encoder chose for its output.
    private static func measuredFrameRate(of buffers: [CMSampleBuffer]) -> Double? {
        guard buffers.count >= 2 else { return nil }
        var times: [Double] = []
        times.reserveCapacity(buffers.count)
        for buffer in buffers {
            let seconds = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(buffer))
            guard seconds.isFinite else { return nil }
            times.append(seconds)
        }
        guard let first = times.min(), let last = times.max(), last > first else { return nil }
        return Double(times.count - 1) / (last - first)
    }
}

// MARK: - Encoded video export (lossless passthrough to MP4)

public enum VideoExportError: LocalizedError, Sendable {
    case noEncodedBuffers
    case missingFormatDescription
    case cannotAddInput
    case writerFailed(String)
    case timingFailed(OSStatus)
    case appendFailed(Int)

    public var errorDescription: String? {
        switch self {
        case .noEncodedBuffers: return "没有可导出的编码帧"
        case .missingFormatDescription: return "编码输出缺少格式描述"
        case .cannotAddInput: return "AVAssetWriter 不接受该视频轨"
        case .writerFailed(let stage): return "AVAssetWriter \(stage) 失败"
        case .timingFailed(let status): return "重排时间戳失败：\(videoOSStatusText(status))"
        case .appendFailed(let index): return "写入第 \(index) 帧失败"
        }
    }
}

/// Writes cached encoder output CMSampleBuffers into a temporary `.mp4` with AVAssetWriter in
/// passthrough mode (no re-encode, no pixel copy). Runs synchronously on the caller's queue; the
/// timestamps are rebuilt as a regular 0, 1/fps, 2/fps ... sequence so the file is always playable
/// even if the VideoToolbox timestamps were irregular.
final class VideoEncodedExportJob: @unchecked Sendable {
    private let buffers: [CMSampleBuffer]
    private let fps: Int
    private let outputURL: URL

    init(buffers: [CMSampleBuffer], fps: Int, outputURL: URL) {
        self.buffers = buffers
        self.fps = fps
        self.outputURL = outputURL
    }

    func run() throws -> URL {
        guard !buffers.isEmpty else { throw VideoExportError.noEncodedBuffers }
        guard let first = buffers.first,
              let formatDescription = CMSampleBufferGetFormatDescription(first) else {
            throw VideoExportError.missingFormatDescription
        }
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        } catch {
            throw VideoExportError.writerFailed("创建：\(error.localizedDescription)")
        }
        let input = AVAssetWriterInput(mediaType: .video,
                                       outputSettings: nil,
                                       sourceFormatHint: formatDescription)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw VideoExportError.cannotAddInput }
        writer.add(input)
        guard writer.startWriting() else {
            throw VideoExportError.writerFailed("开始：\(errorText(writer.error))")
        }
        writer.startSession(atSourceTime: .zero)

        let timescale = CMTimeScale(max(1, fps))
        let frameDuration = CMTime(value: 1, timescale: timescale)
        for (index, buffer) in buffers.enumerated() {
            var timing = CMSampleTimingInfo(
                duration: frameDuration,
                presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: timescale),
                decodeTimeStamp: .invalid
            )
            var retimed: CMSampleBuffer?
            let status = CMSampleBufferCreateCopyWithNewTiming(
                allocator: kCFAllocatorDefault,
                sampleBuffer: buffer,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleBufferOut: &retimed
            )
            guard status == noErr, let sample = retimed else {
                throw VideoExportError.timingFailed(status)
            }
            while !input.isReadyForMoreMediaData {
                if writer.status == .failed || writer.status == .cancelled {
                    throw VideoExportError.writerFailed("写入：\(errorText(writer.error))")
                }
                Thread.sleep(forTimeInterval: 0.002)
            }
            if !input.append(sample) {
                throw VideoExportError.appendFailed(index)
            }
        }
        input.markAsFinished()

        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else {
            throw VideoExportError.writerFailed("收尾：\(errorText(writer.error))")
        }
        return outputURL
    }

    private func errorText(_ error: Error?) -> String {
        guard let error = error else { return "未知错误" }
        return "\(error.localizedDescription)（\((error as NSError).domain) \((error as NSError).code)）"
    }
}

// MARK: - Engine

@MainActor
public final class VideoTestEngine: ObservableObject {
    // MARK: Capabilities & layer hosts

    public let codecCapabilities: [VideoCodecCapability]
    public let playbackLayer = AVSampleBufferDisplayLayer()
    public let encodeSourceLayer = AVSampleBufferDisplayLayer()
    public let encodeReplayLayer = AVSampleBufferDisplayLayer()
    public let encodeFrameCount = 60

    // MARK: Playback state

    @Published public private(set) var sources: [VideoSource] = []
    @Published public private(set) var sourceStatuses: [String: VideoSourceStatus] = [:]
    @Published public private(set) var selectedSourceID: String?
    @Published public private(set) var isPlaybackLoading = false
    @Published public private(set) var isPlaybackRunning = false
    @Published public private(set) var isPlaybackPaused = false
    @Published public private(set) var isPlaybackMuted = false
    @Published public private(set) var playbackHasAudio = false
    @Published public private(set) var currentSourceTitle = "—"
    @Published public private(set) var hardwareDecode: Bool?
    @Published public private(set) var playbackFPS: Double?
    @Published public private(set) var playbackFirstFrameMs: Double?
    @Published public private(set) var playbackTotalFrames = 0
    @Published public private(set) var playbackDroppedFrames = 0
    @Published public private(set) var playbackError: String?
    @Published public private(set) var localImportError: String?

    // MARK: Wi-Fi video sync state (Tab 1 "同步片源")

    @Published public private(set) var isSyncing = false
    @Published public private(set) var syncTotal = 0
    @Published public private(set) var syncCompleted = 0
    @Published public private(set) var syncCurrentFile = ""
    @Published public private(set) var syncFraction = 0.0
    @Published public private(set) var syncError: String?
    @Published public private(set) var syncSummary: String?
    private var syncTask: Task<Void, Never>?
    /// Monotonic run id so a cancelled sync can never overwrite state owned by a newer run.
    private var syncRunID = 0

    // MARK: Encode state

    @Published public private(set) var isEncodeRunning = false
    @Published public private(set) var isReplayRunning = false
    @Published public private(set) var liveEncodedFrames = 0
    @Published public private(set) var liveDecodedFrames = 0
    @Published public private(set) var encodeOutcomes: [String: VideoEncodeOutcome] = [:]
    @Published public private(set) var currentEncodeSummary: VideoEncodeSummary?
    @Published public private(set) var selectedEncodePresetID: String?
    @Published public private(set) var encodeError: String?
    @Published public private(set) var encodePreviewPlaceholder: String? = "未测"
    @Published public private(set) var encodeSourcePlaceholder: String? = "未测"

    // MARK: Private state

    private var playbackJob: VideoPlaybackJob?
    private var playbackToken: UUID?
    private var playbackAllQueue: [String] = []
    private let playbackQueue = DispatchQueue(label: "dagudiag.video.playback", qos: .userInitiated)

    private var encodeJob: VideoEncodeJob?
    private var encodeToken: UUID?
    private var encodeAllQueue: [String] = []
    private var replayJob: VideoReplayJob?
    private var replayToken: UUID?
    private let encodeQueue = DispatchQueue(label: "dagudiag.video.encode", qos: .userInitiated)

    private var cachedEncodedBuffers: [CMSampleBuffer] = []
    private var cachedEncodedPreset: VideoEncodePreset?
    private let exportQueue = DispatchQueue(label: "dagudiag.video.export", qos: .userInitiated)

    public var canReplayEncoded: Bool {
        !cachedEncodedBuffers.isEmpty
    }

    /// The encoded preset the current cached buffers came from (drives export naming/rate).
    public var exportableEncodedPreset: VideoEncodePreset? {
        cachedEncodedPreset
    }

    /// True when a finished encode left buffers that can be saved as an MP4.
    public var canExportEncodedVideo: Bool {
        !cachedEncodedBuffers.isEmpty && !isEncodeRunning
    }

    /// Default file name for the "保存" panel, e.g. `dagu_h264_1080p60.mp4`.
    public var encodedExportFilename: String {
        if let preset = cachedEncodedPreset {
            return "dagu_\(preset.id).mp4"
        }
        return "dagu_encoded.mp4"
    }

    /// URL of the currently selected playback clip (nil before a source is selected).
    public var selectedSourceURL: URL? {
        guard let id = selectedSourceID else { return nil }
        return sources.first(where: { $0.id == id })?.url
    }

    /// Losslessly passthrough-write the cached encoded frames to a temporary MP4 and return its URL.
    /// The writer runs on a background queue; callers present `.fileExporter` with the result.
    public func exportEncodedMP4() async throws -> URL {
        let buffers = cachedEncodedBuffers
        guard !buffers.isEmpty else { throw VideoExportError.noEncodedBuffers }
        let fps = cachedEncodedPreset?.fps ?? currentEncodeSummary?.preset.fps ?? 60
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dagudiag-export-\(UUID().uuidString).mp4")
        let job = VideoEncodedExportJob(buffers: buffers, fps: fps, outputURL: outputURL)
        let queue = exportQueue
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try job.run())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public init() {
        let h264 = kCMVideoCodecType_H264
        let hevc = kCMVideoCodecType_HEVC
        let vp9 = CMVideoCodecType(kCMVideoCodecType_VP9)
        let av1 = CMVideoCodecType(0x61763031)
        self.codecCapabilities = [
            VideoCodecCapability(id: "h264", name: "H264", codecType: h264, note: "avc1",
                                 hardwareDecodeSupported: VTIsHardwareDecodeSupported(h264)),
            VideoCodecCapability(id: "hevc", name: "HEVC", codecType: hevc, note: "hvc1",
                                 hardwareDecodeSupported: VTIsHardwareDecodeSupported(hevc)),
            VideoCodecCapability(id: "vp9", name: "VP9", codecType: vp9, note: "vp09",
                                 hardwareDecodeSupported: VTIsHardwareDecodeSupported(vp9)),
            VideoCodecCapability(id: "av1", name: "AV1", codecType: av1, note: "av01",
                                 hardwareDecodeSupported: VTIsHardwareDecodeSupported(av1)),
        ]
        self.refreshSources()
        let background = CGColor(red: 0.02, green: 0.02, blue: 0.03, alpha: 1)
        for layer in [playbackLayer, encodeSourceLayer, encodeReplayLayer] {
            layer.videoGravity = .resizeAspect
            layer.backgroundColor = background
        }
    }

    // MARK: - Video source discovery (bundle + persistent directories)

    private struct StandardVideoEntry: Sendable {
        let name: String
        let title: String
        let group: VideoSourceGroup
    }

    /// The 15 reference clips. Order is preserved in the UI.
    /// 1080p 240 fps is excluded: the target hardware cannot decode it and playback crashes.
    private static let standardEntries: [StandardVideoEntry] = [
        StandardVideoEntry(name: "v4k_720p_60_h264_nob", title: "720p 60", group: .h264),
        StandardVideoEntry(name: "v4k_1080p_60_h264_nob", title: "1080p 60", group: .h264),
        StandardVideoEntry(name: "v4k_1080p_60_h264_bframe", title: "1080p 60 B帧", group: .h264),
        StandardVideoEntry(name: "v4k_4k_30_h264_nob", title: "4K 30", group: .h264),
        StandardVideoEntry(name: "v4k_4k_50_h264_orig", title: "4K 50 原片", group: .h264),
        StandardVideoEntry(name: "v4k_4k_60_h264_nob", title: "4K 60", group: .h264),
        StandardVideoEntry(name: "v4k_1080p_60_hevc_nob", title: "1080p 60", group: .hevc),
        StandardVideoEntry(name: "v4k_1080p_60_hevc_bframe", title: "1080p 60 B帧", group: .hevc),
        StandardVideoEntry(name: "v4k_1080p_120_hevc_nob", title: "1080p 120", group: .hevc),
        StandardVideoEntry(name: "v4k_4k_30_hevc_nob", title: "4K 30", group: .hevc),
        StandardVideoEntry(name: "v4k_4kdci_30_hevc_nob", title: "4K DCI 30", group: .hevc),
        StandardVideoEntry(name: "v4k_4k_60_hevc_nob", title: "4K 60", group: .hevc),
        StandardVideoEntry(name: "v4k_4k_120_hevc_nob", title: "4K 120", group: .hevc),
        StandardVideoEntry(name: "v4k_4k_30_hevc10_nob", title: "4K 30 10bit", group: .hevc),
        StandardVideoEntry(name: "v4k_8k_30_hevc_nob", title: "8K 30", group: .hevc),
    ]

    /// Files never listed in "其他" and never downloaded by Wi-Fi sync. Stale copies synced
    /// onto a device before this filter must stay hidden too.
    private static let excludedVideoNames: Set<String> = ["v4k_1080p_240_hevc_nob.mp4"]
    /// Persistent directory first, Documents fallback second. On iOS the first path lives outside
    /// the app container (`no-sandbox`), so synced clips survive reinstall. macOS has no such
    /// location; Application Support plays that role.
    private static var videoStorageDirectories: [URL] {
        #if os(iOS)
        let persistent = URL(fileURLWithPath: "/var/mobile/Media/diag/videos", isDirectory: true)
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
        return [persistent, documents.appendingPathComponent("Videos", isDirectory: true)]
        #else
        let manager = FileManager.default
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let applicationSupport = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? home.appendingPathComponent("Library/Application Support", isDirectory: true)
        let documents = manager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? home.appendingPathComponent("Documents", isDirectory: true)
        return [applicationSupport.appendingPathComponent("DaguDiag/Videos", isDirectory: true),
                documents.appendingPathComponent("DaguDiag/Videos", isDirectory: true)]
        #endif
    }

    private static func firstExistingVideoURL(filename: String) -> URL? {
        for directory in videoStorageDirectories {
            let candidate = directory.appendingPathComponent(filename)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    /// First storage directory we can actually create and write a probe file into.
    private static func writableVideoDirectory() -> URL? {
        let manager = FileManager.default
        for directory in videoStorageDirectories {
            do {
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                let probe = directory.appendingPathComponent(".dagu-write-probe-\(UUID().uuidString)")
                try Data().write(to: probe, options: .atomic)
                try? manager.removeItem(at: probe)
                return directory
            } catch {
                continue
            }
        }
        return nil
    }

    private static func fileSize(at url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return nil }
        return size.int64Value
    }

    private static func makeBundledSources() -> [VideoSource] {
        standardEntries.map { entry in
            // 1. bundle (macOS always hits), 2. persistent directory, 3. Documents fallback.
            let url = Bundle.main.url(forResource: entry.name, withExtension: "mp4", subdirectory: "Videos")
                ?? firstExistingVideoURL(filename: entry.name + ".mp4")
            return VideoSource(id: entry.name, title: entry.title, group: entry.group, url: url, isLocal: false)
        }
    }

    /// Extra `.mp4`/`.mov` files placed in the persistent directories by the user or a sync.
    private static func makeExtraPersistentSources() -> [VideoSource] {
        let standardFilenames = Set(standardEntries.map { $0.name + ".mp4" })
        let allowedExtensions: Set<String> = ["mp4", "mov"]
        let manager = FileManager.default
        var seen = Set<String>()
        var extras: [VideoSource] = []
        for directory in videoStorageDirectories {
            guard let urls = try? manager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            let sorted = urls.sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
            for url in sorted {
                let filename = url.lastPathComponent
                let ext = url.pathExtension.lowercased()
                guard allowedExtensions.contains(ext),
                      !standardFilenames.contains(filename),
                      !Self.excludedVideoNames.contains(filename),
                      !seen.contains(filename) else { continue }
                let isRegular = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
                guard isRegular else { continue }
                seen.insert(filename)
                let raw = url.deletingPathExtension().lastPathComponent
                let truncated = raw.count > 24 ? String(raw.prefix(24)) + "…" : raw
                let baseTitle = truncated.isEmpty ? filename : truncated
                let title = ext == "mp4" ? baseTitle : "\(baseTitle) · \(ext)"
                extras.append(VideoSource(id: "extra-\(filename)", title: title, group: .other,
                                          url: url, isLocal: false))
            }
        }
        return extras
    }

    /// Re-scan bundle + persistent directories. Imported temp files are kept.
    public func refreshSources() {
        let imported = sources.filter { $0.isLocal }
        sources = Self.makeBundledSources() + Self.makeExtraPersistentSources() + imported
    }

    public var standardSourceCount: Int { Self.standardEntries.count }

    /// Number of the 15 reference clips currently present locally.
    public var availableStandardSourceCount: Int {
        let standardNames = Set(Self.standardEntries.map { $0.name })
        return sources.reduce(0) { count, source in
            count + ((standardNames.contains(source.id) && source.isAvailable) ? 1 : 0)
        }
    }

    // MARK: - Tab 1: playback commands

    public func play(sourceID: String) {
        guard let source = sources.first(where: { $0.id == sourceID }) else { return }
        play(source: source, continuingAllTest: false)
    }

    private func play(source: VideoSource, continuingAllTest: Bool) {
        cancelPlaybackJob()
        if !continuingAllTest { playbackAllQueue = [] }
        selectedSourceID = source.id
        currentSourceTitle = source.title
        hardwareDecode = nil
        playbackFPS = nil
        playbackFirstFrameMs = nil
        playbackTotalFrames = 0
        playbackDroppedFrames = 0
        playbackError = nil
        playbackHasAudio = false
        isPlaybackPaused = false
        isPlaybackRunning = false
        isPlaybackLoading = true
        let token = UUID()
        playbackToken = token
        guard let url = source.url else {
            isPlaybackLoading = false
            playbackError = "片源未下载：请点右上角「同步片源」"
            if continuingAllTest { finishPlaybackStep() }
            return
        }
        Task { [weak self] in
            do {
                let prepared = try await VideoPlaybackJob.prepare(url: url)
                guard let self = self, self.playbackToken == token else { return }
                self.beginPlayback(prepared: prepared, token: token, sourceID: source.id)
            } catch {
                guard let self = self, self.playbackToken == token else { return }
                self.isPlaybackLoading = false
                self.isPlaybackRunning = false
                self.playbackError = "片源读取失败：\(videoErrorDescription(error))"
                self.sourceStatuses[source.id] = .fail
                self.finishPlaybackStep()
            }
        }
    }

    private func beginPlayback(prepared: VideoPlaybackPrepared, token: UUID, sourceID: String) {
        guard playbackToken == token else { return }
        isPlaybackLoading = false
        isPlaybackRunning = true
        isPlaybackPaused = false
        playbackHasAudio = prepared.audioTrack != nil
        let pump = VideoDecodePump(renderer: playbackLayer.sampleBufferRenderer) { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self = self, self.playbackToken == token else { return }
                self.applyPlaybackProgress(progress)
            }
        }
        let job = VideoPlaybackJob(prepared: prepared, pump: pump, initiallyMuted: isPlaybackMuted)
        playbackJob = job
        playbackQueue.async {
            let outcome = job.run()
            Task { @MainActor [weak self] in
                self?.finishPlayback(outcome, token: token, sourceID: sourceID)
            }
        }
    }

    private func applyPlaybackProgress(_ progress: VideoPumpProgress) {
        playbackFPS = progress.fps
        if let first = progress.firstFrameMs { playbackFirstFrameMs = first }
        if progress.totalFrames > 0 { playbackTotalFrames = progress.totalFrames }
        playbackDroppedFrames = progress.droppedFrames
        if let hardware = progress.hardwareDecode { hardwareDecode = hardware }
    }

    private func finishPlayback(_ outcome: VideoPumpOutcome, token: UUID, sourceID: String) {
        guard playbackToken == token else { return }
        playbackToken = nil
        playbackJob = nil
        isPlaybackRunning = false
        isPlaybackLoading = false
        isPlaybackPaused = false
        if let hardware = outcome.hardwareDecode { hardwareDecode = hardware }
        if let first = outcome.firstFrameMs { playbackFirstFrameMs = first }
        if outcome.totalFrames > 0 { playbackTotalFrames = outcome.totalFrames }
        playbackDroppedFrames = outcome.droppedFrames

        if outcome.cancelled {
            return
        }
        if let error = outcome.errorText {
            playbackError = error
            sourceStatuses[sourceID] = .fail
        } else if outcome.displayedFrames == 0 {
            playbackError = "未解码出任何帧"
            sourceStatuses[sourceID] = .fail
        } else {
            playbackError = nil
            sourceStatuses[sourceID] = .pass
        }
        finishPlaybackStep()
    }

    private func finishPlaybackStep() {
        guard !playbackAllQueue.isEmpty else { return }
        let nextID = playbackAllQueue.removeFirst()
        guard let next = sources.first(where: { $0.id == nextID && $0.isAvailable }) else {
            finishPlaybackStep()
            return
        }
        play(source: next, continuingAllTest: true)
    }

    public func togglePlayback() {
        guard !isPlaybackLoading else { return }
        if isPlaybackRunning {
            if isPlaybackPaused {
                isPlaybackPaused = false
                playbackJob?.setPaused(false)
            } else {
                isPlaybackPaused = true
                playbackFPS = 0
                playbackJob?.setPaused(true)
            }
            return
        }
        if let selected = selectedSourceID,
           let source = sources.first(where: { $0.id == selected && $0.isAvailable }) {
            play(source: source, continuingAllTest: false)
        } else if let first = sources.first(where: { $0.isAvailable }) {
            play(source: first, continuingAllTest: false)
        } else {
            playbackError = "没有可播放的片源，请点右上角「同步片源」"
        }
    }

    public func togglePlaybackMute() {
        isPlaybackMuted.toggle()
        playbackJob?.setMuted(isPlaybackMuted)
    }

    public func nextSource() {
        playbackAllQueue = []
        guard !sources.isEmpty else { return }
        let start = sources.firstIndex { $0.id == selectedSourceID } ?? -1
        for offset in 1...sources.count {
            let candidate = sources[(start + offset) % sources.count]
            if candidate.isAvailable {
                play(source: candidate, continuingAllTest: false)
                return
            }
        }
        playbackError = "没有可播放的片源，请点右上角「同步片源」"
    }

    public func playAllSources() {
        playbackAllQueue = sources.filter { $0.isAvailable }.map { $0.id }
        guard !playbackAllQueue.isEmpty else {
            playbackError = "没有可播放的片源，请点右上角「同步片源」"
            return
        }
        let firstID = playbackAllQueue.removeFirst()
        guard let first = sources.first(where: { $0.id == firstID }) else {
            finishPlaybackStep()
            return
        }
        play(source: first, continuingAllTest: true)
    }

    public func stopPlayback() {
        playbackAllQueue = []
        cancelPlaybackJob()
    }

    private func cancelPlaybackJob() {
        playbackJob?.cancel()
        playbackJob = nil
        playbackToken = nil
        isPlaybackLoading = false
        isPlaybackRunning = false
        isPlaybackPaused = false
        playbackHasAudio = false
    }

    // MARK: - Local files

    public func importLocalFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        localImportError = nil
        // Directories still backing a listed local source must survive; every other
        // `dagudiag-local-*` folder is a stale copy from an earlier import batch.
        let activeImportDirectories = Set(sources.compactMap { source -> URL? in
            guard source.isLocal, let url = source.url else { return nil }
            return url.deletingLastPathComponent().standardizedFileURL
        })
        Task.detached(priority: .userInitiated) {
            Self.removeStaleLocalImports(keeping: activeImportDirectories)
            var added: [VideoSource] = []
            var errors: [String] = []
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer {
                    if scoped { url.stopAccessingSecurityScopedResource() }
                }
                let folder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("dagudiag-local-\(UUID().uuidString)", isDirectory: true)
                let destination = folder.appendingPathComponent(url.lastPathComponent)
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: url, to: destination)
                    let rawName = url.deletingPathExtension().lastPathComponent
                    let title = rawName.count > 24 ? String(rawName.prefix(24)) + "…" : rawName
                    added.append(VideoSource(id: "local-\(UUID().uuidString)",
                                             title: title.isEmpty ? "本地文件" : title,
                                             group: .other,
                                             url: destination,
                                             isLocal: true))
                } catch {
                    errors.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            let finalAdded = added
            let finalErrors = errors
            await MainActor.run {
                self.sources.append(contentsOf: finalAdded)
                if !finalErrors.isEmpty {
                    self.localImportError = "文件导入失败：\(finalErrors.joined(separator: "；"))"
                }
            }
        }
    }

    /// P1-7: remove leftover `dagudiag-local-*` temporary import directories before copying a
    /// new import batch so temporary storage can never grow without bound. Directories still
    /// referenced by a listed local source are kept.
    nonisolated private static func removeStaleLocalImports(keeping keep: Set<URL>) {
        let manager = FileManager.default
        let temp = manager.temporaryDirectory
        guard let entries = try? manager.contentsOfDirectory(
            at: temp,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for entry in entries where entry.lastPathComponent.hasPrefix("dagudiag-local-") {
            let directory = entry.standardizedFileURL
            guard !keep.contains(directory) else { continue }
            try? manager.removeItem(at: entry)
        }
    }

    // MARK: - Wi-Fi video sync (Tab 1 "同步片源")

    /// Default address of the `web-diag` service on the user's Mac. The sync sheet pre-fills this
    /// value (and persists any edit the user makes to it).
    nonisolated public static let defaultSyncBaseURL = "http://192.168.8.47:8765"

    /// Normalize user input: `192.168.1.8:8765` -> `http://192.168.1.8:8765`.
    private static func normalizedBaseURL(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "http://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }

    private static func safeFilename(_ raw: String) -> String? {
        let name = (raw as NSString).lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.hasPrefix(".") else { return nil }
        return name
    }

    private static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    /// Short, actionable message for "Mac unreachable" failures. Returns nil for other errors
    /// (HTTP status, decoding, ...) that are better described by their own details.
    private static func syncConnectionMessage(for error: Error, baseURL: String) -> String? {
        guard let urlError = error as? URLError else { return nil }
        switch urlError.code {
        case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .timedOut,
             .networkConnectionLost, .notConnectedToInternet:
            return "无法连接 \(baseURL)，请确认 Mac 已启动 web-diag 服务"
        default:
            return nil
        }
    }

    /// Message shown when GET /api/videos fails: unmistakable when the server is unreachable.
    private static func syncListFailureMessage(for error: Error, baseURL: String) -> String {
        if let connection = syncConnectionMessage(for: error, baseURL: baseURL) { return connection }
        let nsError = error as NSError
        if nsError.domain == "DaguDiag.VideoSync" {
            return "无法获取片源列表：\(baseURL) 返回 HTTP \(nsError.code)，请确认 Mac 已启动 web-diag 服务"
        }
        if error is DecodingError {
            return "无法获取片源列表：\(baseURL) 返回的数据不是有效的 web-diag 片源列表"
        }
        return "获取片源列表失败：\(videoErrorDescription(error))"
    }

    private static func validateHTTPResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "DaguDiag.VideoSync", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
        }
    }

    private static func resolveDownloadURL(item: VideoSyncItem,
                                           filename: String,
                                           baseURL: URL) throws -> URL {
        let encoded = filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? filename
        let path = item.url ?? ("/videos/" + encoded)
        if let absolute = URL(string: path),
           let scheme = absolute.scheme?.lowercased(),
           scheme == "http" || scheme == "https",
           absolute.host != nil {
            return absolute
        }
        let baseText = baseURL.absoluteString.hasSuffix("/") ? baseURL.absoluteString : baseURL.absoluteString + "/"
        guard let base = URL(string: baseText),
              let resolved = URL(string: path, relativeTo: base)?.absoluteURL else {
            throw URLError(.badURL)
        }
        return resolved
    }

    private static func downloadVideoFile(from url: URL, to destination: URL) async throws {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        let (temporaryURL, response) = try await URLSession.shared.download(for: request)
        try validateHTTPResponse(response)
        let manager = FileManager.default
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if manager.fileExists(atPath: destination.path) {
            try manager.removeItem(at: destination)
        }
        do {
            try manager.moveItem(at: temporaryURL, to: destination)
        } catch {
            // A cross-volume move can fail: copy the file and drop the temporary download.
            try? manager.removeItem(at: destination)
            try manager.copyItem(at: temporaryURL, to: destination)
            try? manager.removeItem(at: temporaryURL)
        }
    }

    /// Download every clip listed by `GET <base>/api/videos` into the persistent directory.
    /// Files already present with the same byte size are skipped (re-run friendly).
    public func startSync(baseURLString: String) {
        guard !isSyncing else { return }
        let trimmed = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        syncError = nil
        syncSummary = nil
        guard !trimmed.isEmpty else {
            syncError = "请输入地址，例如 \(Self.defaultSyncBaseURL)"
            return
        }
        syncTotal = 0
        syncCompleted = 0
        syncCurrentFile = ""
        syncFraction = 0
        isSyncing = true
        syncRunID &+= 1
        let runID = syncRunID
        syncTask = Task { [weak self] in
            guard let self = self else { return }
            await self.runSync(baseURLString: trimmed, runID: runID)
        }
    }

    public func cancelSync() {
        syncTask?.cancel()
    }

    private func finishSync(error: String?, summary: String?, runID: Int) {
        guard syncRunID == runID else { return }
        isSyncing = false
        syncCurrentFile = ""
        syncError = error
        syncSummary = summary
        syncTask = nil
        refreshSources()
    }

    private func runSync(baseURLString: String, runID: Int) async {
        guard syncRunID == runID else { return }
        let normalized = Self.normalizedBaseURL(baseURLString)
        guard let baseURL = URL(string: normalized),
              let scheme = baseURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              baseURL.host != nil else {
            finishSync(error: "地址无效：请输入形如 \(Self.defaultSyncBaseURL) 的地址",
                       summary: nil, runID: runID)
            return
        }
        guard let directory = Self.writableVideoDirectory() else {
            finishSync(error: "无法写入片源目录（/var/mobile/Media/diag/videos 与 Documents/Videos 均不可写）",
                       summary: nil, runID: runID)
            return
        }

        // 1. Fetch the list from web-diag/server.py: [{"name","size","url"}].
        let listURL = baseURL.appendingPathComponent("api").appendingPathComponent("videos")
        var listRequest = URLRequest(url: listURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        listRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        let items: [VideoSyncItem]
        do {
            let (data, response) = try await URLSession.shared.data(for: listRequest)
            try Self.validateHTTPResponse(response)
            items = try JSONDecoder().decode([VideoSyncItem].self, from: data)
        } catch {
            guard syncRunID == runID else { return }
            if Self.isCancellationError(error) {
                finishSync(error: "已取消同步", summary: nil, runID: runID)
            } else {
                finishSync(error: Self.syncListFailureMessage(for: error, baseURL: baseURL.absoluteString),
                           summary: nil, runID: runID)
            }
            return
        }
        guard syncRunID == runID else { return }

        // 2. Download each clip (skip files whose local size already matches).
        let candidates = items.compactMap { item -> (item: VideoSyncItem, filename: String)? in
            guard let filename = Self.safeFilename(item.name),
                  !Self.excludedVideoNames.contains(filename) else { return nil }
            return (item, filename)
        }
        syncTotal = candidates.count
        guard !candidates.isEmpty else {
            finishSync(error: nil, summary: "服务器没有返回可同步的片源（/api/videos 为空）",
                       runID: runID)
            return
        }
        var downloaded = 0
        var skipped = 0
        var failures: [String] = []
        var cancelled = false
        for (index, candidate) in candidates.enumerated() {
            guard syncRunID == runID else { return }
            if Task.isCancelled {
                cancelled = true
                break
            }
            syncCurrentFile = candidate.filename
            syncFraction = Double(index) / Double(candidates.count)
            let destination = directory.appendingPathComponent(candidate.filename)
            do {
                if let expectedSize = candidate.item.size,
                   let localSize = Self.fileSize(at: destination),
                   localSize == expectedSize {
                    skipped += 1
                } else {
                    let sourceURL = try Self.resolveDownloadURL(item: candidate.item,
                                                                filename: candidate.filename,
                                                                baseURL: baseURL)
                    try await Self.downloadVideoFile(from: sourceURL, to: destination)
                    downloaded += 1
                }
            } catch {
                guard syncRunID == runID else { return }
                if Self.isCancellationError(error) || Task.isCancelled {
                    cancelled = true
                    break
                }
                let reason = Self.syncConnectionMessage(for: error, baseURL: baseURL.absoluteString)
                    ?? videoErrorDescription(error)
                failures.append("\(candidate.filename)（\(reason)）")
            }
            guard syncRunID == runID else { return }
            syncCompleted = index + 1
            syncFraction = Double(syncCompleted) / Double(candidates.count)
        }
        guard syncRunID == runID else { return }
        if cancelled {
            finishSync(error: "已取消同步（已完成 \(syncCompleted)/\(syncTotal)）",
                       summary: nil, runID: runID)
            return
        }
        let summary = "同步完成：下载 \(downloaded) 个 · 跳过 \(skipped) 个"
        if failures.isEmpty {
            finishSync(error: nil, summary: summary, runID: runID)
        } else {
            let detail = failures.prefix(3).joined(separator: "；")
            finishSync(error: "有 \(failures.count) 个文件同步失败：\(detail)",
                       summary: summary, runID: runID)
        }
    }

    // MARK: - Tab 2: encode commands

    public func encodeOutcome(presetID: String, mode: VideoEncodeMode) -> VideoEncodeOutcome? {
        encodeOutcomes[VideoEncodeOutcome.key(presetID: presetID, mode: mode)]
    }

    public func startEncodeTest(preset: VideoEncodePreset, mode: VideoEncodeMode) {
        encodeAllQueue = []
        beginEncodeTest(preset: preset, mode: mode)
    }

    public func startEncodeAll(mode: VideoEncodeMode) {
        encodeAllQueue = VideoEncodePreset.all.map(\.id)
        guard !encodeAllQueue.isEmpty else { return }
        let firstID = encodeAllQueue.removeFirst()
        guard let first = VideoEncodePreset.preset(id: firstID) else {
            finishEncodeStep(mode: mode)
            return
        }
        beginEncodeTest(preset: first, mode: mode)
    }

    private func beginEncodeTest(preset: VideoEncodePreset, mode: VideoEncodeMode) {
        encodeJob?.cancel()
        encodeJob = nil
        encodeToken = nil
        replayJob?.cancel()
        replayJob = nil
        replayToken = nil
        isReplayRunning = false

        selectedEncodePresetID = preset.id
        encodeError = nil
        currentEncodeSummary = nil
        liveEncodedFrames = 0
        liveDecodedFrames = 0
        encodePreviewPlaceholder = "测试中"
        encodeSourcePlaceholder = nil
        isEncodeRunning = true

        let token = UUID()
        encodeToken = token
        let job = VideoEncodeJob(preset: preset,
                                 mode: mode,
                                 frameCount: encodeFrameCount,
                                 sourceRenderer: encodeSourceLayer.sampleBufferRenderer) { [weak self] encoded, decoded in
            Task { @MainActor [weak self] in
                guard let self = self, self.encodeToken == token else { return }
                self.liveEncodedFrames = encoded
                self.liveDecodedFrames = decoded
            }
        }
        encodeJob = job
        encodeQueue.async {
            let result = job.run()
            Task { @MainActor [weak self] in
                self?.finishEncodeTest(result, token: token)
            }
        }
    }

    private func finishEncodeTest(_ result: VideoEncodeJobResult, token: UUID) {
        guard encodeToken == token else { return }
        encodeToken = nil
        encodeJob = nil
        isEncodeRunning = false
        liveEncodedFrames = result.encodedFrames
        liveDecodedFrames = result.decodedFrames

        if result.cancelled {
            encodeAllQueue = []
            if cachedEncodedBuffers.isEmpty {
                encodePreviewPlaceholder = "未测"
            } else {
                encodePreviewPlaceholder = nil
            }
            return
        }

        let success = result.errorText == nil
            && result.encodedFrames >= result.requestedFrames
            && result.decodedFrames >= result.requestedFrames
        let encodeFPS = result.encodeElapsedMs > 0
            ? Double(result.encodedFrames) * 1000 / result.encodeElapsedMs
            : 0
        let averageEncodeMs = result.encodedFrames > 0
            ? result.encodeElapsedMs / Double(result.encodedFrames)
            : 0
        let summary = VideoEncodeSummary(preset: result.preset,
                                         mode: result.mode,
                                         requestedFrames: result.requestedFrames,
                                         encodedFrames: result.encodedFrames,
                                         decodedFrames: result.decodedFrames,
                                         encodeFPS: encodeFPS,
                                         averageEncodeMs: averageEncodeMs,
                                         totalElapsedMs: result.totalElapsedMs,
                                         hardwareEncoder: result.usedHardwareEncoder,
                                         hardwareDecoder: result.usedHardwareDecoder,
                                         encodedBytes: result.encodedBytes,
                                         errorText: result.errorText,
                                         success: success,
                                         actualCodecType: result.actualCodecType,
                                         actualWidth: result.actualWidth,
                                         actualHeight: result.actualHeight,
                                         measuredFPS: result.measuredFPS)
        currentEncodeSummary = summary
        encodeOutcomes[VideoEncodeOutcome.key(presetID: result.preset.id, mode: result.mode)] = VideoEncodeOutcome(
            presetID: result.preset.id,
            mode: result.mode,
            fps: encodeFPS > 0 ? encodeFPS : nil,
            success: success,
            errorText: result.errorText
        )
        encodeError = result.errorText

        if success {
            cachedEncodedBuffers = result.encodedBuffers
            cachedEncodedPreset = result.preset
            if let preview = result.previewFrame {
                encodeReplayLayer.sampleBufferRenderer.enqueue(preview)
                encodePreviewPlaceholder = nil
            } else {
                encodePreviewPlaceholder = "无预览"
            }
            // Immediately replay the cached encoded buffers through the loopback decoder into the
            // "回放" window so source and decoded frames can be compared side by side.
            replayEncoded()
        } else {
            encodePreviewPlaceholder = "失败"
        }

        if !encodeAllQueue.isEmpty {
            let nextID = encodeAllQueue.removeFirst()
            if let next = VideoEncodePreset.preset(id: nextID) {
                beginEncodeTest(preset: next, mode: result.mode)
            } else {
                finishEncodeStep(mode: result.mode)
            }
        }
    }

    private func finishEncodeStep(mode: VideoEncodeMode) {
        guard !encodeAllQueue.isEmpty else { return }
        let nextID = encodeAllQueue.removeFirst()
        guard let next = VideoEncodePreset.preset(id: nextID) else {
            finishEncodeStep(mode: mode)
            return
        }
        beginEncodeTest(preset: next, mode: mode)
    }

    public func replayEncoded() {
        guard !isEncodeRunning else { return }
        guard !cachedEncodedBuffers.isEmpty else { return }
        replayJob?.cancel()
        replayJob = nil
        replayToken = nil
        isReplayRunning = false
        encodeError = nil
        encodePreviewPlaceholder = nil
        let token = UUID()
        replayToken = token
        isReplayRunning = true
        let pump = VideoDecodePump(renderer: encodeReplayLayer.sampleBufferRenderer) { _ in }
        let job = VideoReplayJob(buffers: cachedEncodedBuffers, pump: pump)
        replayJob = job
        encodeQueue.async {
            let outcome = job.run()
            Task { @MainActor [weak self] in
                self?.finishReplay(outcome, token: token)
            }
        }
    }

    private func finishReplay(_ outcome: VideoPumpOutcome, token: UUID) {
        guard replayToken == token else { return }
        replayToken = nil
        replayJob = nil
        isReplayRunning = false
        if let error = outcome.errorText, !outcome.cancelled {
            encodeError = "回放失败：\(error)"
        }
    }

    public func stopEncode() {
        encodeAllQueue = []
        encodeJob?.cancel()
        encodeJob = nil
        encodeToken = nil
        replayJob?.cancel()
        replayJob = nil
        replayToken = nil
        isEncodeRunning = false
        isReplayRunning = false
        liveEncodedFrames = 0
        liveDecodedFrames = 0
        encodePreviewPlaceholder = cachedEncodedBuffers.isEmpty ? "未测" : nil
    }

    /// Stops every active playback / encode / replay job; used on tab switch and onDisappear.
    public func stopAll() {
        stopPlayback()
        stopEncode()
        cancelSyncForTeardown()
    }

    /// P1-7: cancel an in-flight Wi-Fi sync when leaving the page and reset its transient state.
    /// Bumping `syncRunID` makes any late completion from the cancelled task a no-op, so a new
    /// sync started afterwards cannot be clobbered; cancelling the parent Task cancels the
    /// underlying URLSession downloads too.
    private func cancelSyncForTeardown() {
        guard syncTask != nil || isSyncing else { return }
        syncRunID &+= 1
        syncTask?.cancel()
        syncTask = nil
        isSyncing = false
        syncCurrentFile = ""
        syncError = "已取消同步"
        syncSummary = nil
    }
}
