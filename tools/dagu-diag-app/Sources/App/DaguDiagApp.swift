// DaguDiag — app entry, adaptive navigation, status bar and settings.
//
// Navigation: iPadOS (regular width) and macOS use NavigationSplitView with a sidebar; iPhone
// (compact width) uses TabView.  The status bar is always visible at the top: connection dot,
// endpoint, active config source, one-click Reload Config and the settings sheet.

import SwiftUI
import Foundation
import UniformTypeIdentifiers

@main
struct DaguDiagApp: App {
    @StateObject private var configStore = ConfigStore()
    @StateObject private var store = HwStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(configStore)
                .environmentObject(store)
        }
        #if os(macOS)
        .defaultSize(width: 1180, height: 820)
        #endif
    }
}

struct RootView: View {
    @EnvironmentObject private var configStore: ConfigStore
    @EnvironmentObject private var store: HwStore
    @State private var selectedIndex = 0
    @State private var showSettings = false

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private var usesSplitLayout: Bool { horizontalSizeClass == .regular }
    #else
    private var usesSplitLayout: Bool { true }
    #endif

    /// Configured tabs followed by one Auto-Page per `/api/list` group not claimed by the config.
    private var tabs: [TabConfig] {
        AutoPageBuilder.tabs(configuredTabs: configStore.loaded.config.tabs,
                             catalog: store.catalog)
    }

    var body: some View {
        Group {
            if usesSplitLayout {
                splitLayout
            } else {
                compactLayout
            }
        }
        .task {
            configStore.startWatching()
            store.configure(agent: configStore.loaded.config.agent)
            store.start()
            // Priority ②: only hits the network when no local CLI/push-config file parses.
            await configStore.refreshRemoteIfNeeded()
        }
        .onChange(of: configStore.loaded) { _, newValue in
            store.configure(agent: newValue.config.agent)
            clampSelection()
        }
        .onChange(of: tabs.count) { _, _ in
            clampSelection()
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
                .environmentObject(configStore)
                .environmentObject(store)
        }
    }

    // MARK: Layouts

    private var splitLayout: some View {
        NavigationSplitView {
            List(selection: selectionBinding) {
                ForEach(tabs.indices, id: \.self) { index in
                    Label(tabs[index].title, systemImage: tabs[index].icon ?? "square.grid.2x2")
                        .tag(index)
                }
            }
            .listStyle(.sidebar)
            .navigationTitle(configStore.loaded.config.title)
            #if os(macOS)
            .navigationSplitViewColumnWidth(min: 180, ideal: 220)
            #endif
        } detail: {
            VStack(spacing: 0) {
                StatusBarView(showSettings: $showSettings)
                Divider()
                detailContent
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(currentTitle)
        }
    }

    #if os(iOS)
    private var compactLayout: some View {
        VStack(spacing: 0) {
            StatusBarView(showSettings: $showSettings)
            Divider()
            if tabs.isEmpty {
                emptyConfigView
            } else {
                TabView(selection: $selectedIndex) {
                    ForEach(tabs.indices, id: \.self) { index in
                        TabContentView(tab: tabs[index])
                            .tabItem {
                                Label(tabs[index].title,
                                      systemImage: tabs[index].icon ?? "square.grid.2x2")
                            }
                            .tag(index)
                    }
                }
                .id(configStore.generation)
            }
        }
    }
    #else
    private var compactLayout: some View { splitLayout }
    #endif

    private func clampSelection() {
        let count = tabs.count
        if selectedIndex >= count {
            selectedIndex = max(0, count - 1)
        }
    }

    private var selectionBinding: Binding<Int?> {
        Binding(get: { selectedIndex }, set: { newValue in
            if let value = newValue { selectedIndex = value }
        })
    }

    private var currentTitle: String {
        tabs.indices.contains(selectedIndex) ? tabs[selectedIndex].title : configStore.loaded.config.title
    }

    @ViewBuilder
    private var detailContent: some View {
        if tabs.indices.contains(selectedIndex) {
            TabContentView(tab: tabs[selectedIndex])
                .id(configStore.generation)
        } else {
            emptyConfigView
        }
    }

    private var emptyConfigView: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(Color.orange)
            Text(configStore.lastError ?? "配置中没有任何标签页")
                .font(.callout)
                .multilineTextAlignment(.center)
                .lineLimit(6)
            Text("点击顶部重载按钮重新读取配置，或打开设置检查 JSON。")
                .font(.caption)
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Top status bar

struct StatusBarView: View {
    @EnvironmentObject private var configStore: ConfigStore
    @EnvironmentObject private var store: HwStore
    @Binding var showSettings: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Circle()
                    .fill(store.connected ? Color.green : Color.red)
                    .frame(width: 9, height: 9)
                    .accessibilityLabel(store.connected ? "在线" : "离线")
                Text(store.connected ? "在线" : "离线")
                    .font(.caption.weight(.semibold))
                Text(store.endpoint)
                    .font(.caption.monospaced())
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Button {
                    Task { await configStore.reloadFromSourcesAsync() }
                } label: {
                    Label("重载配置", systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("重载配置")
                Button {
                    showSettings = true
                } label: {
                    Label("设置", systemImage: "gearshape")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("设置")
            }
            HStack(spacing: 6) {
                Text("配置: \(configStore.loaded.source)")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if configStore.isPinned {
                    Text("· 会话覆盖")
                        .font(.caption2)
                        .foregroundStyle(Color.orange)
                }
                if let error = configStore.lastError ?? store.lastError {
                    Text("· \(error)")
                        .font(.caption2)
                        .foregroundStyle(Color.red)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.gray.opacity(0.10))
    }
}

// MARK: - Tab content (widget grouping)

struct TabContentView: View {
    let tab: TabConfig

    private var groups: [WidgetGroup] { WidgetGroup.groups(for: tab.widgets) }

    var body: some View {
        ScrollView {
            if tab.widgets.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "rectangle.on.rectangle.slash")
                        .font(.largeTitle)
                        .foregroundStyle(Color.secondary)
                    Text("此标签没有组件")
                        .font(.callout)
                        .foregroundStyle(Color.secondary)
                    Text("请检查配置中的 tabs[].widgets。")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 60)
            } else {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(groups) { group in
                        switch group {
                        case .cards(let items):
                            LazyVGrid(columns: [
                                GridItem(.adaptive(minimum: 260), spacing: 12, alignment: .top),
                            ], alignment: .leading, spacing: 12) {
                                ForEach(items) { item in
                                    WidgetView(widget: item.config)
                                }
                            }
                        case .single(let item):
                            WidgetView(widget: item.config)
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.gray.opacity(0.05))
    }
}

// MARK: - Settings sheet

struct SettingsView: View {
    @EnvironmentObject private var configStore: ConfigStore
    @EnvironmentObject private var store: HwStore
    @Environment(\.dismiss) private var dismiss

    @State private var baseURL = ""
    @State private var pollText = "1000"
    @State private var backoffText = "15000"
    @State private var jsonText = ""
    @State private var previewText: String?
    @State private var previewIsError = false
    @State private var parsedConfig: AppConfig?
    @State private var message: String?
    @State private var messageIsError = false
    @State private var showImporter = false
    @State private var didLoad = false

    var body: some View {
        NavigationStack {
            Form {
                Section("连接") {
                    TextField("agent.base URL", text: $baseURL)
                        .autocorrectionDisabled(true)
                        .font(.system(.body, design: .monospaced))
                    TextField("pollMs（≥100）", text: $pollText)
                        .autocorrectionDisabled(true)
                    TextField("offlineBackoffMs（≥1000）", text: $backoffText)
                        .autocorrectionDisabled(true)
                    Button("应用连接设置（本次会话）") { applyAgent() }
                    Text("仅本次运行生效；点击顶部「重载配置」会恢复文件中的值。")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
                Section("导入 / 粘贴 JSON") {
                    Button("从文件导入…") { showImporter = true }
                    TextEditor(text: $jsonText)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minHeight: 140)
                        .autocorrectionDisabled(true)
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.gray.opacity(0.3), lineWidth: 0.5))
                    HStack(spacing: 8) {
                        Button("预览") { previewJSON() }
                        Button("应用到本次会话") { applyPasted() }
                            .disabled(parsedConfig == nil)
                        Button("保存为覆盖配置") { savePasted() }
                            .disabled(parsedConfig == nil)
                    }
                    if let previewText = previewText {
                        Text(previewText)
                            .font(.caption)
                            .foregroundStyle(previewIsError ? Color.red : Color.secondary)
                            .lineLimit(6)
                    }
                    if let message = message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(messageIsError ? Color.red : Color.secondary)
                            .lineLimit(4)
                    }
                }
                Section("当前配置") {
                    Text("来源: \(configStore.loaded.source)")
                        .font(.caption)
                        .textSelection(.enabled)
                    Text("标题: \(configStore.loaded.config.title) · 标签 \(configStore.loaded.config.tabs.count) · 组件 \(configStore.loaded.config.widgetCount)")
                        .font(.caption)
                    Text("生效地址: \(store.endpoint) · 轮询 \(store.pollMs) ms · 离线退避 \(store.offlineBackoffMs) ms")
                        .font(.caption)
                    Text("schema: \(configStore.loaded.config.schema)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(Color.secondary)
                }
            }
            .navigationTitle("设置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .onAppear { loadFieldsIfNeeded() }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.json, .plainText],
                      allowsMultipleSelection: false) { result in
            handleImport(result)
        }
    }

    private func loadFieldsIfNeeded() {
        guard !didLoad else { return }
        didLoad = true
        let agent = configStore.loaded.config.agent
        baseURL = agent.effectiveBase()
        pollText = String(agent.pollMs)
        backoffText = String(agent.offlineBackoffMs)
    }

    private func setMessage(_ text: String, error: Bool) {
        message = text
        messageIsError = error
    }

    private func applyAgent() {
        message = nil
        let base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DaguFields.isValidHTTPBase(base) else {
            setMessage("agent.base 必须是 http(s) URL", error: true)
            return
        }
        guard let poll = Int(pollText.trimmingCharacters(in: .whitespaces)), poll >= 100 else {
            setMessage("pollMs 必须是 ≥100 的整数", error: true)
            return
        }
        guard let backoff = Int(backoffText.trimmingCharacters(in: .whitespaces)), backoff >= 1000 else {
            setMessage("offlineBackoffMs 必须是 ≥1000 的整数", error: true)
            return
        }
        configStore.applyAgentOverrides(base: base, pollMs: poll, offlineBackoffMs: backoff)
        setMessage("已应用连接设置（本次会话）", error: false)
    }

    private func previewJSON() {
        let trimmed = jsonText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            parsedConfig = nil
            previewIsError = true
            previewText = "请先粘贴或导入 JSON"
            return
        }
        do {
            let config = try ConfigLoader.parse(Data(trimmed.utf8))
            parsedConfig = config
            previewIsError = false
            let counts = Dictionary(grouping: config.tabs.flatMap { $0.widgets },
                                    by: { $0.type.rawValue }).mapValues { $0.count }
            let kinds = counts.keys.sorted()
                .map { "\($0)×\(counts[$0] ?? 0)" }
                .joined(separator: " ")
            previewText = "OK · \(config.title) · \(config.tabs.count) 个标签 / \(config.widgetCount) 个组件 [\(kinds)] · agent=\(config.agent.effectiveBase())"
            message = nil
        } catch {
            parsedConfig = nil
            previewIsError = true
            previewText = "解析失败: \(error.localizedDescription)"
        }
    }

    private func applyPasted() {
        guard let config = parsedConfig else { return }
        configStore.applyInMemory(config, source: "粘贴导入（本次会话）")
        setMessage("已应用到本次会话；标签/组件已重新加载", error: false)
    }

    private func savePasted() {
        guard parsedConfig != nil else { return }
        do {
            let url = try configStore.saveOverride(Data(jsonText.utf8))
            setMessage("已保存到 \(url.path)；当前配置来源: \(configStore.loaded.source)", error: false)
        } catch {
            setMessage("保存失败: \(error.localizedDescription)", error: true)
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let data = try Data(contentsOf: url)
                guard let text = String(data: data, encoding: .utf8) else {
                    setMessage("文件不是 UTF-8 文本", error: true)
                    return
                }
                jsonText = text
                previewJSON()
            } catch {
                setMessage("读取文件失败: \(error.localizedDescription)", error: true)
            }
        case .failure(let error):
            setMessage("导入失败: \(error.localizedDescription)", error: true)
        }
    }
}
