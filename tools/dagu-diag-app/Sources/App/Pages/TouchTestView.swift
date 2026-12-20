// DaguDiag v3 — Phase 1 touch page.
//
// iOS: custom UIView with isMultipleTouchEnabled = true -> up to 10 independent colored numbered
// dots, four-edge border + corner brackets, coordinate list, sampling-rate (Hz) statistics.
// macOS: DragGesture pointer board with the same border / trail / coordinate / Hz statistics.

import SwiftUI
import Foundation

struct TouchPoint: Identifiable, Equatable {
    let id: Int
    var location: CGPoint
}

final class TouchTracker: ObservableObject {
    @Published var points: [TouchPoint] = []
    @Published var hz: Double = 0
    @Published var sampleCount: Int = 0
    /// Bumped by the clear button; the macOS pointer board watches it to drop its trail.
    @Published var clearToken: Int = 0

    /// Non-published internals: these change on every hardware touch frame. Publishing them
    /// directly would invalidate the whole SwiftUI page 100+ times per second, whose main-thread
    /// cost throttled touch delivery down to ~10 callbacks/s on iOS.
    private var rawSampleCount: Int = 0
    private var sampleTimes: [TimeInterval] = []
    private var lastPublish: TimeInterval = 0
    private var publishedPointCount: Int = 0
    private let publishInterval: TimeInterval = 0.045

    /// Batch entry point. `timestamps` are the **deduplicated** hardware timestamps of the
    /// coalesced touches (the same hardware frame reported by several fingers / repeatedly in one
    /// event is counted once), so `hz` reflects the real report rate, not the finger count.
    /// `sampleCount`, `hz` and `points` are published together at most once per `publishInterval`
    /// (≈22 Hz), or immediately when the number of active touches changes.
    func recordSamples(timestamps: [TimeInterval], activePoints: [TouchPoint]) {
        let now = ProcessInfo.processInfo.systemUptime
        for timestamp in timestamps.sorted() {
            // Monotonic dedupe across fingers, coalesced arrays and consecutive events.
            if let last = sampleTimes.last, timestamp <= last + 0.0001 { continue }
            sampleTimes.append(timestamp)
            rawSampleCount += 1
        }
        let latest = sampleTimes.last ?? now
        let cutoff = latest - 1.0
        if let first = sampleTimes.first, first < cutoff {
            sampleTimes.removeAll { $0 < cutoff }
        }
        let elapsed = sampleTimes.first.map { latest - $0 } ?? 0
        let currentHz = elapsed > 0 ? Double(max(0, sampleTimes.count - 1)) / elapsed : 0

        let pointCountChanged = activePoints.count != publishedPointCount
        guard now - lastPublish >= publishInterval || pointCountChanged else { return }
        lastPublish = now
        publishedPointCount = activePoints.count
        hz = currentHz
        sampleCount = rawSampleCount
        points = activePoints
    }

    /// Single-event convenience (macOS pointer board, or any caller without coalesced touches).
    func report(_ newPoints: [TouchPoint]) {
        recordSamples(timestamps: [ProcessInfo.processInfo.systemUptime], activePoints: newPoints)
    }

    func clear() {
        sampleTimes = []
        rawSampleCount = 0
        sampleCount = 0
        hz = 0
        lastPublish = 0
        publishedPointCount = 0
        points = []
        clearToken += 1
    }
}

struct TouchTestView: View {
    @StateObject private var tracker = TouchTracker()

    private let palette: [Color] = [.red, .orange, .green, .teal, .blue,
                                    .indigo, .purple, .pink, .brown, .mint]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 12) {
                canvasCard
                    .frame(minWidth: 360)
                coordinatesCard
                    .frame(width: 224)
            }
            VStack(alignment: .leading, spacing: 10) {
                canvasCard
                coordinatesCard
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var canvasCard: some View {
        SectionCard("触控画板", systemImage: "hand.tap") {
            Group {
                #if os(iOS)
                MultiTouchCanvas(tracker: tracker)
                #else
                PointerCanvas(tracker: tracker)
                #endif
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .frame(minHeight: 260)
            .background(Color.primary.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.primary.opacity(0.15), lineWidth: 1))

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    statsTexts
                    Spacer(minLength: 8)
                    clearButton
                }
                VStack(alignment: .leading, spacing: 6) {
                    statsTexts
                    clearButton
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var statsTexts: some View {
        HStack(spacing: 10) {
            Text("采样率 \(Fmt.number(tracker.hz, decimals: 0)) Hz")
                .font(DiagFont.metric.monospacedDigit())
            Text("采样 \(tracker.sampleCount)")
                .font(DiagFont.metric.monospacedDigit())
            Text("触点 \(tracker.points.count)")
                .font(DiagFont.metric.monospacedDigit())
        }
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var clearButton: some View {
        Button("清空") { tracker.clear() }
            .controlSize(.small)
            .font(DiagFont.button)
    }

    private var coordinatesCard: some View {
        SectionCard("坐标", systemImage: "list.number") {
            if tracker.points.isEmpty {
                Text("按下滑动测试")
                    .font(DiagFont.body)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 174), spacing: 6, alignment: .leading)],
                              alignment: .leading, spacing: 3) {
                        ForEach(tracker.points) { point in
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(palette[point.id % palette.count])
                                    .frame(width: 8, height: 8)
                                Text("#\(point.id + 1)")
                                    .font(DiagFont.mono)
                                Spacer(minLength: 4)
                                Text("x \(Fmt.number(Double(point.location.x)))  y \(Fmt.number(Double(point.location.y)))")
                                    .font(DiagFont.mono.monospacedDigit())
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, 1.5)
                        }
                    }
                }
                .frame(maxHeight: 170)
            }
        }
    }
}

// MARK: - iOS multi-touch canvas

#if os(iOS)
import UIKit

struct MultiTouchCanvas: UIViewRepresentable {
    let tracker: TouchTracker

    func makeUIView(context: Context) -> TouchCanvasView {
        let view = TouchCanvasView()
        view.tracker = tracker
        return view
    }

    func updateUIView(_ uiView: TouchCanvasView, context: Context) {
        uiView.tracker = tracker
        uiView.syncClearToken()
    }
}

final class TouchCanvasView: UIView {
    weak var tracker: TouchTracker?
    private var active: [UITouch: TouchPoint] = [:]
    private var usedSlots: Set<Int> = []
    private var trails: [Int: [CGPoint]] = [:]
    private var lastClearToken: Int = 0
    private static let maxTrailPoints = 240
    private static let colors: [UIColor] = [.systemRed, .systemOrange, .systemGreen, .systemTeal,
                                            .systemBlue, .systemIndigo, .systemPurple, .systemPink,
                                            .brown, .systemMint]

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Re-stroke the four-edge border and corner brackets for the new bounds after rotation.
        setNeedsDisplay()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Drops the drawn trails when the page's clear button bumps `clearToken`.
    func syncClearToken() {
        guard let token = tracker?.clearToken, token != lastClearToken else { return }
        lastClearToken = token
        trails.removeAll()
        setNeedsDisplay()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        var timestamps: [TimeInterval] = []
        for touch in touches {
            guard active.count < 10, active[touch] == nil else { continue }
            let slot = (0..<10).first { !usedSlots.contains($0) } ?? 0
            usedSlots.insert(slot)
            let location = touch.location(in: self)
            active[touch] = TouchPoint(id: slot, location: location)
            let coalesced = event?.coalescedTouches(for: touch) ?? [touch]
            let locations = coalesced.map { $0.location(in: self) }
            trails[slot] = locations.isEmpty ? [location] : locations
            timestamps.append(contentsOf: coalesced.map(\.timestamp))
            timestamps.append(touch.timestamp)
        }
        publish(timestamps: timestamps)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        var timestamps: [TimeInterval] = []
        for touch in touches {
            guard let existing = active[touch] else { continue }
            let location = touch.location(in: self)
            active[touch] = TouchPoint(id: existing.id, location: location)
            // The event is already coalesced by UIKit; expand it so every hardware frame is drawn
            // and metered instead of collapsing a whole swipe into one sample.
            let coalesced = event?.coalescedTouches(for: touch) ?? [touch]
            let locations = coalesced.map { $0.location(in: self) }
            var trail = trails[existing.id] ?? []
            trail.append(contentsOf: locations.isEmpty ? [location] : locations)
            if trail.count > Self.maxTrailPoints {
                trail.removeFirst(trail.count - Self.maxTrailPoints)
            }
            trails[existing.id] = trail
            timestamps.append(contentsOf: coalesced.map(\.timestamp))
            timestamps.append(touch.timestamp)
        }
        publish(timestamps: timestamps)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        remove(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        remove(touches)
    }

    private func remove(_ touches: Set<UITouch>) {
        for touch in touches {
            if let point = active.removeValue(forKey: touch) {
                usedSlots.remove(point.id)
                trails.removeValue(forKey: point.id)
            }
        }
        publish(timestamps: [])
    }

    private func publish(timestamps: [TimeInterval]) {
        setNeedsDisplay()
        tracker?.recordSamples(timestamps: timestamps,
                               activePoints: active.values.sorted { $0.id < $1.id })
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let bounds = self.bounds

        // Four-edge border.
        context.setStrokeColor(UIColor.secondaryLabel.withAlphaComponent(0.5).cgColor)
        context.setLineWidth(1)
        context.stroke(bounds.insetBy(dx: 1, dy: 1))

        // Corner brackets.
        context.setStrokeColor(UIColor.systemBlue.cgColor)
        context.setLineWidth(3)
        let length: CGFloat = 18
        let corners = [CGPoint(x: 1, y: 1),
                       CGPoint(x: bounds.maxX - 1, y: 1),
                       CGPoint(x: 1, y: bounds.maxY - 1),
                       CGPoint(x: bounds.maxX - 1, y: bounds.maxY - 1)]
        for (index, corner) in corners.enumerated() {
            let dx: CGFloat = index % 2 == 0 ? 1 : -1
            let dy: CGFloat = index < 2 ? 1 : -1
            context.move(to: CGPoint(x: corner.x + dx * length, y: corner.y))
            context.addLine(to: corner)
            context.addLine(to: CGPoint(x: corner.x, y: corner.y + dy * length))
        }
        context.strokePath()

        // Edge mid ticks.
        context.setLineWidth(2)
        let tick: CGFloat = 12
        let midX = bounds.midX
        let midY = bounds.midY
        context.move(to: CGPoint(x: midX - tick / 2, y: 1))
        context.addLine(to: CGPoint(x: midX + tick / 2, y: 1))
        context.move(to: CGPoint(x: midX - tick / 2, y: bounds.maxY - 1))
        context.addLine(to: CGPoint(x: midX + tick / 2, y: bounds.maxY - 1))
        context.move(to: CGPoint(x: 1, y: midY - tick / 2))
        context.addLine(to: CGPoint(x: 1, y: midY + tick / 2))
        context.move(to: CGPoint(x: bounds.maxX - 1, y: midY - tick / 2))
        context.addLine(to: CGPoint(x: bounds.maxX - 1, y: midY + tick / 2))
        context.strokePath()

        // Coalesced-touch trails: draw every hardware frame of every finger, not just the single
        // merged UIEvent location, so fast strokes stay smooth.
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineWidth(2)
        for (slot, trail) in trails where trail.count >= 2 {
            let color = Self.colors[slot % Self.colors.count]
            context.setStrokeColor(color.withAlphaComponent(0.35).cgColor)
            context.beginPath()
            context.move(to: trail[0])
            for point in trail.dropFirst() { context.addLine(to: point) }
            context.strokePath()
        }

        // Independent colored numbered dots.
        for point in active.values.sorted(by: { $0.id < $1.id }) {
            let color = Self.colors[point.id % Self.colors.count]
            let center = point.location
            let circle = UIBezierPath(arcCenter: center, radius: 30,
                                      startAngle: 0, endAngle: .pi * 2, clockwise: true)
            color.withAlphaComponent(0.22).setFill()
            circle.fill()
            color.setStroke()
            circle.lineWidth = 2.5
            circle.stroke()
            let label = "\(point.id + 1)" as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.boldSystemFont(ofSize: 15),
                .foregroundColor: color,
            ]
            let size = label.size(withAttributes: attributes)
            label.draw(at: CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2),
                       withAttributes: attributes)
        }
    }
}
#endif

// MARK: - macOS pointer board

#if os(macOS)
struct PointerCanvas: View {
    @ObservedObject var tracker: TouchTracker
    @State private var trail: [CGPoint] = []
    @State private var current: CGPoint?

    var body: some View {
        GeometryReader { geometry in
            Canvas { context, size in
                let border = Path(CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1))
                context.stroke(border, with: .color(.secondary.opacity(0.5)), lineWidth: 1)

                var corners = Path()
                let length: CGFloat = 18
                corners.move(to: CGPoint(x: 1 + length, y: 1))
                corners.addLine(to: CGPoint(x: 1, y: 1))
                corners.addLine(to: CGPoint(x: 1, y: 1 + length))
                corners.move(to: CGPoint(x: size.width - 1 - length, y: 1))
                corners.addLine(to: CGPoint(x: size.width - 1, y: 1))
                corners.addLine(to: CGPoint(x: size.width - 1, y: 1 + length))
                corners.move(to: CGPoint(x: 1 + length, y: size.height - 1))
                corners.addLine(to: CGPoint(x: 1, y: size.height - 1))
                corners.addLine(to: CGPoint(x: 1, y: size.height - 1 - length))
                corners.move(to: CGPoint(x: size.width - 1 - length, y: size.height - 1))
                corners.addLine(to: CGPoint(x: size.width - 1, y: size.height - 1))
                corners.addLine(to: CGPoint(x: size.width - 1, y: size.height - 1 - length))
                context.stroke(corners, with: .color(.blue), lineWidth: 3)

                if trail.count >= 2 {
                    var path = Path()
                    path.move(to: trail[0])
                    for point in trail.dropFirst() { path.addLine(to: point) }
                    context.stroke(path, with: .color(.blue.opacity(0.35)), lineWidth: 2)
                }
                if let current = current {
                    let rect = CGRect(x: current.x - 26, y: current.y - 26, width: 52, height: 52)
                    context.fill(Path(ellipseIn: rect), with: .color(.blue.opacity(0.18)))
                    context.stroke(Path(ellipseIn: rect), with: .color(.blue), lineWidth: 2.5)
                    context.draw(Text("1").font(.headline).foregroundColor(.blue), at: current)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        current = value.location
                        trail.append(value.location)
                        if trail.count > 500 { trail.removeFirst(trail.count - 500) }
                        tracker.report([TouchPoint(id: 0, location: value.location)])
                    }
                    .onEnded { _ in
                        current = nil
                        tracker.report([])
                    }
            )
            .onChange(of: tracker.clearToken) { _, _ in
                trail = []
                current = nil
            }
            .onAppear { _ = geometry.size }
        }
    }
}
#endif
