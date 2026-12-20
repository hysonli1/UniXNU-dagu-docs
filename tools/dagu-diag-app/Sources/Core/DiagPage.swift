// DaguDiag v3 — fixed 8-page navigation contract (see ARCHITECTURE-V3.md §2).

import Foundation

public enum DiagPage: String, CaseIterable, Identifiable, Hashable {
    case overview
    case osd
    case audio
    case touch
    case gpuDisplay
    case video
    case sensors
    case network
    case nodes

    /// The enum value itself is the List selection identity (never an array index).
    public var id: Self { self }

    /// Chinese sidebar title.
    public var title: String {
        switch self {
        case .overview: return "总览"
        case .osd: return "悬浮窗"
        case .audio: return "音频测试"
        case .touch: return "触控测试"
        case .gpuDisplay: return "GPU & 屏幕"
        case .video: return "视频编解码"
        case .sensors: return "传感器"
        case .network: return "网络 / Wi-Fi"
        case .nodes: return "硬件节点"
        }
    }

    /// SF Symbol name.
    public var systemImage: String {
        switch self {
        case .overview: return "gauge"
        case .osd: return "rectangle.on.rectangle"
        case .audio: return "speaker.wave.2"
        case .touch: return "hand.tap"
        case .gpuDisplay: return "cpu"
        case .video: return "film"
        case .sensors: return "gyroscope"
        case .network: return "wifi"
        case .nodes: return "slider.horizontal.3"
        }
    }

    /// Sidebar grouping label.
    public var group: String {
        switch self {
        case .overview, .osd: return "监控"
        case .audio, .touch, .gpuDisplay, .video, .sensors, .network: return "模块测试"
        case .nodes: return "调试"
        }
    }

    /// Delivery phase; `false` for the Phase 2/3 pages.
    public var isPhaseOne: Bool {
        switch self {
        case .overview, .audio, .touch, .nodes: return true
        case .osd, .gpuDisplay, .video, .sensors, .network: return false
        }
    }
}
