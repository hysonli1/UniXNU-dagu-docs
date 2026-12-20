// DaguDiag v3 — app entry and custom, touch-reliable split container.
//
// iPadOS 17's system NavigationSplitView ignores taps on a bare `Label` inside
// List(selection:) and gives the sidebar a 320 pt column that squeezes the detail area.
// This container uses a compact 176 pt sidebar on wide layouts and a 200 pt overlay drawer
// on narrow layouts, with every row a real Button so selection never fails.

import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

@main
struct DaguDiagApp: App {
    @StateObject private var store = TelemetryStore(persistRefreshRate: true)
    @StateObject private var osdEngine = OsdEngine()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(osdEngine)
        }
        #if os(macOS)
        .defaultSize(width: 1040, height: 680)
        #endif
    }
}

struct RootView: View {
    @EnvironmentObject private var store: TelemetryStore
    @EnvironmentObject private var osdEngine: OsdEngine
    /// Selection is a DiagPage enum value (its own Hashable id), never an array index.
    @State private var selectedPage: DiagPage = .overview
    /// `nil` follows the layout default: open on wide layouts, closed on narrow ones.
    /// Any explicit toggle stores a concrete value until the next width-class change.
    @State private var showSidebar: Bool?

    private let wideBreakpoint: CGFloat = 820
    private let wideSidebarWidth: CGFloat = 176
    private let drawerWidth: CGFloat = 200

    var body: some View {
        GeometryReader { proxy in
            let isWide = proxy.size.width >= wideBreakpoint
            let sidebarVisible = showSidebar ?? isWide

            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    if isWide && sidebarVisible {
                        sidebar(isWide: true)
                            .frame(width: wideSidebarWidth)
                            .frame(maxHeight: .infinity)
                            .transition(.move(edge: .leading))
                        Rectangle()
                            .fill(Color.primary.opacity(0.12))
                            .frame(width: 0.5)
                            .frame(maxHeight: .infinity)
                    }

                    VStack(spacing: 0) {
                        topBar(sidebarVisible: sidebarVisible)
                        Rectangle()
                            .fill(Color.primary.opacity(0.12))
                            .frame(height: 0.5)
                        detailView
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(mainBackground)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                if !isWide && sidebarVisible {
                    Color.black.opacity(0.28)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { setSidebar(false) }
                        .transition(.opacity)
                        .zIndex(1)

                    sidebar(isWide: false)
                        .frame(width: drawerWidth)
                        .frame(maxHeight: .infinity)
                        .shadow(color: Color.black.opacity(0.18), radius: 16, x: 4, y: 0)
                        .transition(.move(edge: .leading))
                        .zIndex(2)
                }
            }
            .onChange(of: isWide) { _, _ in
                // Rotating or resizing across the breakpoint returns to that layout's default.
                showSidebar = nil
            }
        }
        .background(mainBackground.ignoresSafeArea())
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 540)
        #endif
        .task {
            store.start()
            osdEngine.bind(store: store)
            if osdEngine.hasPendingOpenControlPage() {
                selectedPage = .osd
                osdEngine.acknowledgeOpenControlPage()
            }
        }
        .onDisappear {
            // Keep telemetry alive for the macOS floating panel after the main window closes.
            if !osdEngine.config.enabled { store.stop() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .osdOpenControlPage)) { _ in
            selectedPage = .osd
            osdEngine.acknowledgeOpenControlPage()
        }
    }

    // MARK: Header

    private func topBar(sidebarVisible: Bool) -> some View {
        HStack(spacing: 8) {
            Button {
                setSidebar(!sidebarVisible)
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(sidebarVisible ? "收起侧栏" : "展开侧栏")
            .help("侧栏")

            Text(selectedPage.title)
                .font(DiagFont.cardTitle)
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            Spacer(minLength: 6)

            StatusPill(store.connection.title, color: store.connection.color)
                .fixedSize()

            Button {
                osdEngine.toggleEnabled()
            } label: {
                Image(systemName: osdEngine.config.enabled ? "rectangle.on.rectangle.fill" : "rectangle.on.rectangle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(osdEngine.config.enabled ? Color.accentColor : Color.primary)
                    .frame(width: 30, height: 24)
                    .background(
                        Capsule().fill(osdEngine.config.enabled ? Color.accentColor.opacity(0.18) : Color.clear)
                    )
                    .overlay(
                        Capsule().stroke(osdEngine.config.enabled ? Color.accentColor.opacity(0.55) : Color.clear,
                                         lineWidth: 0.8)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(osdEngine.config.enabled ? "关闭悬浮窗" : "开启悬浮窗")
            .accessibilityLabel(osdEngine.config.enabled ? "关闭悬浮窗" : "开启悬浮窗")

            Picker("", selection: $store.mode) {
                ForEach(TelemetryMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .labelsHidden()
            .fixedSize()
            .help("数据模式：双轨（系统 API + 内核 TCP）/ 仅系统 / 模拟")

            Menu {
                ForEach(TelemetryRefreshRate.allCases) { rate in
                    Button {
                        store.refreshRate = rate
                    } label: {
                        if rate == store.refreshRate {
                            Label(rate.menuLabel, systemImage: "checkmark")
                        } else {
                            Text(rate.menuLabel)
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "timer")
                    Text(store.refreshRate.shortLabel)
                        .monospacedDigit()
                }
                .font(.system(size: 11, weight: .medium))
                .fixedSize()
                .contentShape(Rectangle())
            }
            .fixedSize()
            .help("采样率：\(store.refreshRate.menuLabel)")
            .accessibilityLabel("采样率 \(store.refreshRate.menuLabel)")

            Button {
                Task { await store.refreshNow() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("刷新")
            .accessibilityLabel("刷新")
        }
        .padding(.horizontal, 10)
        .frame(height: 42)
        .background(mainBackground)
    }

    // MARK: Sidebar

    private func sidebar(isWide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("DaguDiag")
                    .font(DiagFont.cardTitle)
                Spacer(minLength: 0)
                if !isWide {
                    Button {
                        setSidebar(false)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭侧栏")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 42)

            Rectangle()
                .fill(Color.primary.opacity(0.10))
                .frame(height: 0.5)

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(DiagPage.allCases) { page in
                        sidebarButton(page, isWide: isWide)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.top, 6)
                .padding(.bottom, 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(sidebarBackground.ignoresSafeArea(edges: .vertical))
    }

    private func sidebarButton(_ page: DiagPage, isWide: Bool) -> some View {
        let selected = page == selectedPage
        return Button {
            selectedPage = page
            if !isWide { setSidebar(false) }
        } label: {
            Label(page.title, systemImage: page.systemImage)
                .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 6.5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(selected ? Color.accentColor : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func setSidebar(_ visible: Bool) {
        withAnimation(.easeInOut(duration: 0.2)) {
            showSidebar = visible
        }
    }

    // MARK: Content

    @ViewBuilder
    private var detailView: some View {
        switch selectedPage {
        case .overview:
            OverviewView()
        case .osd:
            OsdControlView()
        case .audio:
            AudioTestView()
        case .touch:
            TouchTestView()
        case .gpuDisplay:
            GpuDisplayTestView()
        case .video:
            VideoTestView()
        case .sensors:
            SensorTestView()
        case .network:
            NetworkTestView()
        case .nodes:
            NodesDebugView()
        }
    }

    // MARK: Palette

    private var sidebarBackground: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    private var mainBackground: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }
}
