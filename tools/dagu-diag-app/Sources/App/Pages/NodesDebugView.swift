// DaguDiag v3 — Phase 1 hardware-node browser: `/api/list` + `/api/nodes` grouped by group,
// search, group mask toggles and inline writable-node editing via POST /api/node.

import SwiftUI

struct NodesDebugView: View {
    @EnvironmentObject private var store: TelemetryStore
    @State private var searchText = ""

    private struct NodeGroup: Identifiable {
        let name: String
        let entries: [NodeCatalogEntry]
        var id: String { name }
    }

    private struct MaskBit: Identifiable {
        let id: Int
        let title: String
    }

    private static let maskBits = [MaskBit(id: 1, title: "BASIC"),
                                   MaskBit(id: 2, title: "DETAIL"),
                                   MaskBit(id: 4, title: "DEBUG")]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                header
                if allEntries.isEmpty {
                    emptyState
                } else if groups.isEmpty {
                    SectionCard("无匹配", systemImage: "magnifyingglass") {
                        Text("未找到节点")
                            .font(DiagFont.body)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    MasonryLayout(minColumnWidth: 330, spacing: 12) {
                        ForEach(groups) { group in
                            groupCard(group)
                        }
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: Header / search

    private var header: some View {
        SectionCard("节点", systemImage: "list.bullet.rectangle",
                    badge: headerBadge) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索", text: $searchText)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled(true)
                    .font(DiagFont.body)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(6)
            .background(Color.primary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            HStack(spacing: 8) {
                StatusPill(store.connection.title, color: store.connection.color)
                Text("\(allEntries.count) 节点 · \(groups.count) 组")
                    .font(DiagFont.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer(minLength: 8)
                Button {
                    Task { await store.refreshNow() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .font(DiagFont.button)
            }
            if store.mode == .systemOnly {
                Text("当前为仅系统模式，已断开内核 dagu-diagd 连接；切回「双轨」可浏览内核节点")
                    .font(DiagFont.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let message = store.lastActionMessage {
                Text(message)
                    .font(DiagFont.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if let error = store.lastError {
                Text("错误：\(error)")
                    .font(DiagFont.caption)
                    .foregroundStyle(DiagColor.warn)
                    .lineLimit(2)
            }
        }
    }

    /// 内核 badge only while kernel data is actually connected; mock keeps 模拟.
    private var headerBadge: DataSourceBadge? {
        if store.mode == .mock { return .mock }
        return store.connection == .online ? .kernel : nil
    }

    private var emptyState: some View {
        SectionCard("暂无节点", systemImage: "exclamationmark.triangle") {
            if store.mode == .systemOnly {
                Text("当前为仅系统模式，已断开内核 dagu-diagd 连接；切回「双轨」可浏览内核节点")
                    .font(DiagFont.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("未连接 dagu-diagd")
                    .font(DiagFont.body)
                    .foregroundStyle(.secondary)
                Text("确认服务在线或切换到「模拟」")
                    .font(DiagFont.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Data

    /// `/api/list` catalog union any `/api/nodes` path missing from the catalog.
    private var allEntries: [NodeCatalogEntry] {
        var entries = store.catalog
        let known = Set(entries.map { $0.path })
        let extras = store.snapshot.values.keys.filter { !known.contains($0) }.sorted().map { path in
            NodeCatalogEntry(path: path, group: "未登记",
                             unit: store.snapshot.units[path] ?? "",
                             kind: "", perms: "r")
        }
        entries.append(contentsOf: extras)
        return entries
    }

    private var groups: [NodeGroup] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = allEntries.filter { entry in
            needle.isEmpty
                || entry.path.lowercased().contains(needle)
                || entry.group.lowercased().contains(needle)
        }
        let grouped = Dictionary(grouping: filtered) { $0.group.isEmpty ? "(未分组)" : $0.group }
        return grouped.keys.sorted().map { name in
            NodeGroup(name: name, entries: (grouped[name] ?? []).sorted { $0.path < $1.path })
        }
    }

    // MARK: Group section

    private func groupCard(_ group: NodeGroup) -> some View {
        let maskable = group.name != "未登记" && group.name != "(未分组)"
        return SectionCard(group.name, systemImage: "square.stack.3d.up") {
            HStack(spacing: 6) {
                if maskable {
                    Text("mask \(store.masks[group.name] ?? 0)")
                        .font(DiagFont.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    ForEach(Self.maskBits) { item in
                        Toggle(item.title, isOn: maskBinding(group: group.name, bit: item.id))
                            .toggleStyle(.button)
                            .controlSize(.mini)
                            .disabled(!store.masksLoaded)
                            .help(item.title)
                    }
                } else {
                    Text("未登记")
                        .font(DiagFont.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 5) {
                ForEach(group.entries) { entry in
                    NodeRow(entry: entry)
                }
            }
        }
    }

    private func maskBinding(group: String, bit: Int) -> Binding<Bool> {
        Binding(
            get: { ((store.masks[group] ?? 0) & bit) != 0 },
            set: { newValue in
                Task { @MainActor in
                    await store.setMaskBit(group: group, bit: bit, enabled: newValue)
                }
            })
    }
}

/// One node row; writable entries edit inline and submit POST /api/node with success/failure text.
private struct NodeRow: View {
    let entry: NodeCatalogEntry
    @EnvironmentObject private var store: TelemetryStore
    @State private var text = ""
    @State private var feedback: String?
    @State private var failed = false
    @State private var initialised = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(entry.path)
                    .font(DiagFont.mono)
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                Text(store.text(entry.path))
                    .font(DiagFont.monoMedium)
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                if !entry.unit.isEmpty {
                    Text(entry.unit)
                        .font(DiagFont.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    metaText
                    if entry.isWritable {
                        inputControls
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    metaText
                    if entry.isWritable {
                        inputControls
                    }
                }
            }
        }
        .padding(.vertical, 1.5)
        .onAppear {
            guard !initialised else { return }
            initialised = true
            let current = store.text(entry.path)
            text = current == "—" ? "" : current
        }
    }

    private var metaText: some View {
        Text("\(entry.kind.isEmpty ? "-" : entry.kind) · \(entry.perms.isEmpty ? "-" : entry.perms) · L\(entry.level)\(entry.enabled ? "" : " · 停用")")
            .font(DiagFont.caption2)
            .foregroundStyle(.secondary)
    }

    private var inputControls: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            TextField("新值", text: $text)
                .textFieldStyle(.roundedBorder)
                .font(DiagFont.mono)
                .frame(minWidth: 64, maxWidth: 160)
                .autocorrectionDisabled(true)
                .onSubmit { submit() }
            Button("写入") { submit() }
                .controlSize(.small)
                .font(DiagFont.button)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let feedback = feedback {
                Text(feedback)
                    .font(DiagFont.caption)
                    .foregroundStyle(failed ? Color.red : Color.green)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func submit() {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        Task { @MainActor in
            let result = await store.postNode(path: entry.path, value: value)
            switch result {
            case .success:
                failed = false
                feedback = "已写入"
            case .failure(let error):
                failed = true
                feedback = "失败：\(error.localizedDescription)"
            }
        }
    }
}
