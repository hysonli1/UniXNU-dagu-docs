// DaguDiag v3 — Phase 1 audio page: route/orientation, 4 tone modes, 5 s recording + dBFS.

import SwiftUI

struct AudioTestView: View {
    @StateObject private var engine = AudioTestEngine()

    var body: some View {
        ScrollView {
            MasonryLayout(minColumnWidth: 330, spacing: 12) {
                routeCard
                toneCard
                recordCard
                if let message = engine.errorMessage {
                    Text(message)
                        .font(DiagFont.body)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 4)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { @MainActor in
            engine.beginRouteUpdates()
            while !Task.isCancelled {
                engine.refreshRoute()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        .onDisappear {
            engine.endRouteUpdates()
            engine.stopAll()
        }
    }

    // MARK: Route / orientation

    private var routeCard: some View {
        SectionCard("方向与路由", systemImage: "waveform") {
            MetricRow(label: "方向", value: engine.orientationText)
            MetricRow(label: "输出", value: engine.outputRoute)
            MetricRow(label: "输入", value: engine.inputRoute)
        }
    }

    // MARK: Tones

    private var toneCard: some View {
        SectionCard("声道与频率", systemImage: "speaker.wave.2") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 6)],
                      alignment: .leading, spacing: 6) {
                ForEach(AudioToneMode.allCases) { mode in
                    let active = engine.isPlaying && engine.activeMode == mode
                    Button {
                        engine.toggle(mode: mode)
                    } label: {
                        Label(mode.title, systemImage: active ? "stop.circle.fill" : "play.circle")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(DiagFont.body)
                    .tint(active ? .red : .accentColor)
                }
            }
            HStack(spacing: 8) {
                Button("停止") { engine.stopAll() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(DiagFont.button)
                    .disabled(!engine.isPlaying && !engine.isRecording && !engine.isPlayingRecording)
                if let status = engine.statusMessage {
                    Text(status)
                        .font(DiagFont.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: Recording / metering

    private var recordCard: some View {
        let peakNormalized: Double? = engine.peakDBFS.map { min(1, max(0, ($0 + 160) / 160)) }
        return SectionCard("录音与电平", systemImage: "mic") {
            HStack(spacing: 8) {
                Button(engine.isRecording ? "停止" : "录音") {
                    engine.startRecording()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .font(DiagFont.button)
                Button("回放") {
                    engine.playRecording()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .font(DiagFont.button)
                .disabled(!engine.hasRecording || engine.isRecording)
                Spacer(minLength: 8)
                Text("\(Fmt.number(engine.recordingSeconds, decimals: 1)) / 5.0 s")
                    .font(DiagFont.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            MetricRow(label: "峰值", value: Fmt.withUnit(engine.peakDBFS, "dBFS", decimals: 1))
            LevelBar(value: peakNormalized, color: .green, height: 6)
            MetricRow(label: "底噪", value: Fmt.withUnit(engine.noiseFloorDBFS, "dBFS", decimals: 1))
        }
    }
}
