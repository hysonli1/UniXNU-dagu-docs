// DaguDiag v3 — small plain SwiftUI building blocks (no flashy animations).

import SwiftUI
import Foundation

// MARK: - Formatting

enum Fmt {
    static func number(_ value: Double?, decimals: Int = 0) -> String {
        guard let value = value, value.isFinite else { return "—" }
        return String(format: "%.\(decimals)f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    static func int(_ value: Double?) -> String {
        number(value, decimals: 0)
    }

    /// Signed integer for current (charge + / discharge -).
    static func signedInt(_ value: Double?) -> String {
        guard let value = value, value.isFinite else { return "—" }
        let rounded = Int(value.rounded())
        return rounded > 0 ? "+\(rounded)" : "\(rounded)"
    }

    static func percent(_ value: Double?, decimals: Int = 0) -> String {
        guard let value = value, value.isFinite else { return "—" }
        return number(value, decimals: decimals) + "%"
    }

    static func withUnit(_ value: Double?, _ unit: String, decimals: Int = 0) -> String {
        guard let value = value, value.isFinite else { return "—" }
        return number(value, decimals: decimals) + " " + unit
    }
}

// MARK: - Compact typography

/// Compact (~0.75x) type scale shared by every dense card, table, pill and sidebar row.
/// The smaller sizes plus tightened spacing keep every telemetry value fully visible on
/// iPad portrait/landscape and macOS without ellipsis truncation.
enum DiagFont {
    static let cardTitle = Font.system(size: 13, weight: .semibold)
    static let sectionTitle = Font.system(size: 11.5, weight: .semibold)
    static let body = Font.system(size: 11.5)
    static let bodyMedium = Font.system(size: 11.5, weight: .medium)
    static let metric = Font.system(size: 11.5)
    static let metricValue = Font.system(size: 11.5, weight: .medium)
    static let caption = Font.system(size: 10)
    static let captionStrong = Font.system(size: 10, weight: .semibold)
    static let caption2 = Font.system(size: 9.5)
    static let mono = Font.system(size: 10.5, design: .monospaced)
    static let monoMedium = Font.system(size: 10.5, weight: .medium, design: .monospaced)
    static let monoStrong = Font.system(size: 10.5, weight: .semibold, design: .monospaced)
    static let pill = Font.system(size: 10, weight: .semibold)
    static let tableHeader = Font.system(size: 10, weight: .medium)
    static let button = Font.system(size: 11)
}

// MARK: - Colors

enum DiagColor {
    static let little = Color.blue
    static let big = Color.orange
    static let prime = Color.red
    static let gpu = Color.cyan
    static let vpu = Color.purple
    static let ok = Color.green
    static let warn = Color.orange
    static let bad = Color.red

    static func load(_ value: Double?) -> Color {
        guard let value = value else { return .secondary }
        if value >= 85 { return bad }
        if value >= 55 { return warn }
        return ok
    }
}

extension DiagdConnectionState {
    var color: Color {
        switch self {
        case .online: return DiagColor.ok
        case .offlineFallback: return DiagColor.warn
        case .systemOnly: return Color.blue
        case .mock: return Color.purple
        case .connecting: return .secondary
        }
    }
}

// MARK: - Data source badge

/// Which side a value came from, marked on every dual-track card and row.
/// Never let kernel TCP data pass for a system API value (or the other way around).
enum DataSourceBadge: String, CaseIterable, Equatable, Identifiable {
    case system = "系统"
    case kernel = "内核"
    case mock = "模拟"

    var id: String { rawValue }
    var title: String { rawValue }

    var color: Color {
        switch self {
        case .system: return DiagColor.ok
        case .kernel: return Color.blue
        case .mock: return Color.purple
        }
    }
}

/// Compact pill used for card badges and inline metric source tags.
struct SourceTag: View {
    let badge: DataSourceBadge

    init(_ badge: DataSourceBadge) {
        self.badge = badge
    }

    var body: some View {
        Text(badge.title)
            .font(DiagFont.pill)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(badge.color.opacity(0.16)))
            .foregroundStyle(badge.color)
    }
}

// MARK: - Building blocks

struct SectionCard<Content: View>: View {
    let title: String
    let systemImage: String?
    let badge: DataSourceBadge?
    let content: Content

    init(_ title: String, systemImage: String? = nil, badge: DataSourceBadge? = nil,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self.badge = badge
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                if let systemImage = systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Text(title)
                    .font(DiagFont.cardTitle)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if let badge = badge {
                    SourceTag(badge)
                }
                Spacer(minLength: 0)
            }
            content
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .stroke(Color.primary.opacity(0.10), lineWidth: 0.5))
    }
}

struct MetricRow: View {
    let label: String
    let value: String
    var detail: String? = nil
    var color: Color = .primary
    var source: DataSourceBadge? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(DiagFont.metric)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let source = source {
                SourceTag(source)
            }
            Spacer(minLength: 6)
            Text(value)
                .font(DiagFont.metricValue)
                .monospacedDigit()
                .foregroundStyle(color)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
            if let detail = detail, !detail.isEmpty {
                Text(detail)
                    .font(DiagFont.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct StatusPill: View {
    let text: String
    let color: Color

    init(_ text: String, color: Color) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(DiagFont.pill)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.16)))
            .foregroundStyle(color)
    }
}

struct LevelBar: View {
    let value: Double?
    var color: Color
    var height: CGFloat

    init(value: Double?, color: Color = .accentColor, height: CGFloat = 5) {
        self.value = value
        self.color = color
        self.height = height
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.10))
                Capsule()
                    .fill(color)
                    .frame(width: proxy.size.width * min(1, max(0, value ?? 0)))
            }
        }
        .frame(height: height)
    }
}

// MARK: - Masonry layout

/// Native SwiftUI masonry (shortest-column) layout.
///
/// Unlike `LazyVGrid`, cards sharing a row are never forced to an equal height, so a short
/// card does not leave a cross-shaped hole beneath it. The column count follows the proposed
/// width: narrow/portrait → 1 column, wide/landscape → up to `maxColumns` columns.
struct MasonryLayout: Layout {
    var minColumnWidth: CGFloat = 350
    var maxColumns: Int = 2
    var spacing: CGFloat = 12

    /// P1-4: memoizes the measured card heights and placement frames for the last proposal, so
    /// `placeSubviews` reuses the work done by `sizeThatFits` (2N subview measurements -> N per
    /// layout pass). Any change of width, column geometry, spacing or subview count recomputes.
    struct Cache {
        var proposalWidth: CGFloat?
        var columns: Int = 1
        var columnWidth: CGFloat?
        var spacing: CGFloat = 0
        var subviewCount: Int = -1
        var frames: [CGRect] = []
        var contentWidth: CGFloat = 0
        var totalHeight: CGFloat = 0
        var valid = false
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(subviewCount: subviews.count)
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        // Subview identities / content may have changed, so the cached measurements may be
        // stale. Width and count are re-validated again in `ensureArrangement`.
        cache.valid = false
        cache.subviewCount = subviews.count
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let proposalWidth = validWidth(proposal.width)
        let columns = columnCount(for: proposalWidth)
        let width = columnWidth(for: proposalWidth, columns: columns)
        ensureArrangement(proposalWidth: proposalWidth,
                          columns: columns,
                          columnWidth: width,
                          subviews: subviews,
                          cache: &cache)
        return CGSize(width: proposalWidth ?? cache.contentWidth,
                      height: cache.totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        // A nil/non-positive proposed width always falls back to a single column; the bounds
        // width only supplies a usable card width so that column can still fill the area.
        let proposalWidth = validWidth(proposal.width)
        let columns = columnCount(for: proposalWidth)
        let sizingWidth = proposalWidth ?? validWidth(bounds.width)
        let width = columnWidth(for: sizingWidth, columns: columns)
        ensureArrangement(proposalWidth: sizingWidth,
                          columns: columns,
                          columnWidth: width,
                          subviews: subviews,
                          cache: &cache)
        for (index, subview) in subviews.enumerated() where index < cache.frames.count {
            let frame = cache.frames[index]
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: frame.width, height: frame.height)
            )
        }
    }

    // MARK: Cache

    /// Recompute the arrangement only when the effective width, column geometry, spacing or
    /// subview count changed; otherwise the frames measured by `sizeThatFits` are reused.
    private func ensureArrangement(proposalWidth: CGFloat?,
                                   columns: Int,
                                   columnWidth: CGFloat?,
                                   subviews: Subviews,
                                   cache: inout Cache) {
        if cache.valid,
           cache.proposalWidth == proposalWidth,
           cache.columns == columns,
           cache.columnWidth == columnWidth,
           cache.spacing == spacing,
           cache.subviewCount == subviews.count {
            return
        }
        let arrangement = arrange(subviews: subviews, columns: columns, columnWidth: columnWidth)
        cache.proposalWidth = proposalWidth
        cache.columns = columns
        cache.columnWidth = columnWidth
        cache.spacing = spacing
        cache.subviewCount = subviews.count
        cache.frames = arrangement.frames
        cache.contentWidth = arrangement.contentWidth
        cache.totalHeight = arrangement.totalHeight
        cache.valid = true
    }

    // MARK: Geometry

    private struct Arrangement {
        var frames: [CGRect]
        var contentWidth: CGFloat
        var totalHeight: CGFloat
    }

    /// `nil` (or a non-positive/non-finite) width is invalid and triggers the single-column fallback.
    private func validWidth(_ width: CGFloat?) -> CGFloat? {
        guard let width, width.isFinite, width > 0 else { return nil }
        return width
    }

    private func columnCount(for width: CGFloat?) -> Int {
        guard let width else { return 1 }
        let unit = minColumnWidth + spacing
        guard unit > 0 else { return 1 }
        let fit = Int((width + spacing) / unit)
        return max(1, min(maxColumns, fit))
    }

    private func columnWidth(for width: CGFloat?, columns: Int) -> CGFloat? {
        guard let width else { return nil }
        let count = max(1, columns)
        let gutters = spacing * CGFloat(count - 1)
        return max(0, (width - gutters) / CGFloat(count))
    }

    /// Greedy shortest-column placement shared by `sizeThatFits` and `placeSubviews`.
    private func arrange(subviews: Subviews, columns: Int, columnWidth: CGFloat?) -> Arrangement {
        let count = max(1, columns)
        var columnHeights = Array(repeating: CGFloat(0), count: count)
        var frames: [CGRect] = []
        frames.reserveCapacity(subviews.count)
        var contentWidth: CGFloat = 0

        for subview in subviews {
            let measured = subview.sizeThatFits(ProposedViewSize(width: columnWidth, height: nil))
            let width = columnWidth ?? max(0, measured.width)
            let height = max(0, measured.height)

            var column = 0
            for candidate in 1..<count where columnHeights[candidate] < columnHeights[column] {
                column = candidate
            }

            let x: CGFloat
            if let columnWidth {
                x = CGFloat(column) * (columnWidth + spacing)
            } else {
                x = 0
            }
            let y = columnHeights[column]

            frames.append(CGRect(x: x, y: y, width: width, height: height))
            columnHeights[column] = y + height + spacing
            contentWidth = max(contentWidth, x + width)
        }

        let maxHeight = columnHeights.max() ?? 0
        return Arrangement(frames: frames,
                           contentWidth: contentWidth,
                           totalHeight: max(0, maxHeight - spacing))
    }
}
