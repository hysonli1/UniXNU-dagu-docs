// DaguDiag v3 — realistic SM8250 / Adreno 650 / Iris2 VPU offline snapshot for macOS preview.
//
// Pure and deterministic for a given `t` (seconds); TelemetryStore advances `t` on every mock tick.

import Foundation

public enum MockTelemetry {
    private struct CoreSpec {
        let base: Double
        let top: Double
        let tempBase: Double
    }

    // 0..3 Little (Cortex-A55), 4..6 Big (Cortex-A77), 7 Prime (Cortex-X1).
    private static let cores: [CoreSpec] = [
        CoreSpec(base: 576, top: 1804, tempBase: 31.0),
        CoreSpec(base: 576, top: 1804, tempBase: 31.5),
        CoreSpec(base: 576, top: 1804, tempBase: 31.0),
        CoreSpec(base: 576, top: 1804, tempBase: 31.5),
        CoreSpec(base: 710, top: 2419, tempBase: 33.0),
        CoreSpec(base: 710, top: 2419, tempBase: 33.5),
        CoreSpec(base: 710, top: 2419, tempBase: 33.0),
        CoreSpec(base: 844, top: 2842, tempBase: 35.0),
    ]

    public static func snapshot(t: Double = 0) -> NodeSnapshot {
        var values: [String: String] = [:]
        var units: [String: String] = [:]

        func put(_ path: String, _ value: String, unit: String = "") {
            values[path] = value
            if !unit.isEmpty { units[path] = unit }
        }
        func int(_ value: Double) -> String { String(Int(value.rounded())) }

        // CPU 0..7: frequency, load, cluster domain and per-core TSENS (mC).
        for (index, core) in cores.enumerated() {
            let phase = t * 0.7 + Double(index) * 0.9
            let wave = 0.5 + 0.5 * sin(phase)
            let freq = core.base + (core.top - core.base) * wave
            let load = min(98, 12 + 58 * (0.5 + 0.5 * sin(phase * 1.3 + 0.6)) + Double(index % 3) * 3)
            let temp = core.tempBase + 9 * wave + (index == 7 ? 2.0 : 0)
            let domain = index < 4 ? "little" : (index < 7 ? "big" : "prime")
            put("cpu.\(index).freq_mhz", int(freq), unit: "MHz")
            put("cpu.\(index).busy_pct", int(load), unit: "%")
            put("cpu.\(index).domain", domain)
            put("sensor.tsens.cpu\(index)", int(temp * 1000), unit: "mC")
        }
        put("sensor.tsens.cpu", int((34 + 6 * (0.5 + 0.5 * sin(t * 0.4))) * 1000), unit: "mC")

        // GPU (Adreno 650): 305..587 MHz ladder.
        let gpuWave = 0.5 + 0.5 * sin(t * 0.55 + 0.3)
        put("gpu.model", "Adreno 650")
        put("gpu.freq_mhz", int(305 + (587 - 305) * gpuWave), unit: "MHz")
        put("sensor.tsens.gpu", int((35 + 12 * gpuWave) * 1000), unit: "mC")
        put("gpu.errors", int(0))

        // Video (VPU): Iris2. `vpu.*` is the real kernel registry; `video.*` is the v2 alias group.
        let vpuWave = 0.5 + 0.5 * sin(t * 0.45 + 2.0)
        let vpuFreq = int(240 + 360 * vpuWave)
        let vpuActive = vpuWave > 0.45 ? "1" : "0"
        put("vpu.model", "Iris2 VPU")
        put("vpu.freq_mhz", vpuFreq, unit: "MHz")
        put("vpu.active", vpuActive)
        put("vpu.errors", "0")
        put("video.freq_mhz", vpuFreq, unit: "MHz")
        put("video.active", vpuActive)
        put("sensor.tsens.video", int((34 + 10 * vpuWave) * 1000), unit: "mC")

        // Display (DPU): panel refresh rate, real presented FPS, frame time and retire count.
        put("disp.model", "AMOLED 2880×1920")
        put("disp.panel.hz", "120", unit: "Hz")
        let presentedFps = 90 + 28 * (0.5 + 0.5 * sin(t * 0.8 + 0.4))
        put("disp.fps", int(presentedFps), unit: "fps")
        put("disp.frame_us", int(1_000_000.0 / presentedFps), unit: "us")
        put("disp.retire_count", int(t * 120), unit: "")
        put("disp.bl.level", "1024")
        put("disp.bl.max", "2047")

        // Battery & charging: real kernel node names only (`power` group).
        let soc = 78.0
        let voltage = 4080.0 + 30 * sin(t * 0.1)
        let current = 1250.0 + 350 * sin(t * 0.3)
        let temp = 31.5 + 1.5 * sin(t * 0.12)
        put("power.battery.soc", int(soc), unit: "%")
        put("power.battery.voltage_mv", int(voltage), unit: "mV")
        put("power.battery.current_ma", int(current), unit: "mA")
        put("power.battery.temp_deci_c", int(temp * 10), unit: "0.1C")
        put("power.charging.icl_ma", "3000", unit: "mA")
        put("power.charging.fcc_ma", "3000", unit: "mA")
        put("power.pmic.usbin", "1")
        put("power.pmic.charging", "1")

        // Plain writable test nodes for the hardware-node page.
        put("test.rw", "0")
        put("test.rw.int", "42")
        put("test.rw.str", "hello")

        return NodeSnapshot(values: values, units: units, platform: "mock-sm8250")
    }

    public static func system(t: Double = 0) -> SystemProbe.Snapshot {
        var loads: [Double] = []
        for index in 0..<8 {
            let phase = t * 0.7 + Double(index) * 0.9
            let load = 12 + 58 * (0.5 + 0.5 * sin(phase * 1.3 + 0.6))
            loads.append(min(98, max(0, load)))
        }
        let total: UInt64 = 8 * 1024 * 1024 * 1024
        let used: UInt64 = 4_500_000_000 + UInt64(120_000_000 * (0.5 + 0.5 * sin(t * 0.2)))
        return SystemProbe.Snapshot(cpuLoads: loads,
                                    memoryUsedBytes: used,
                                    memoryTotalBytes: total,
                                    thermalState: "正常",
                                    batteryPercent: 78,
                                    batteryState: "充电中")
    }

    public static let catalog: [NodeCatalogEntry] = buildCatalog()

    private static func buildCatalog() -> [NodeCatalogEntry] {
        var entries: [NodeCatalogEntry] = []
        func add(_ path: String, _ group: String, _ unit: String, _ kind: String,
                 _ perms: String, _ level: Int) {
            entries.append(NodeCatalogEntry(path: path, group: group, unit: unit, kind: kind,
                                            perms: perms, level: level, enabled: true))
        }
        for index in 0..<8 {
            add("cpu.\(index).freq_mhz", "cpu", "MHz", "u64", "r", 1)
            add("cpu.\(index).busy_pct", "cpu", "%", "u64", "r", 2)
            add("cpu.\(index).domain", "cpu", "", "str", "r", 2)
            add("sensor.tsens.cpu\(index)", "sensor", "mC", "i64", "r", 2)
        }
        add("gpu.model", "gpu", "", "str", "r", 1)
        add("gpu.freq_mhz", "gpu", "MHz", "u64", "r", 1)
        add("gpu.errors", "gpu", "", "u64", "r", 1)
        add("vpu.model", "vpu", "", "str", "r", 1)
        add("vpu.freq_mhz", "vpu", "MHz", "u64", "r", 1)
        add("vpu.active", "vpu", "", "u64", "r", 1)
        add("vpu.errors", "vpu", "", "u64", "r", 1)
        add("video.freq_mhz", "video", "MHz", "u64", "r", 1)
        add("video.active", "video", "", "u64", "r", 1)
        add("disp.model", "disp", "", "str", "r", 1)
        add("disp.panel.hz", "disp", "Hz", "u64", "r", 1)
        add("disp.fps", "disp", "fps", "u64", "r", 1)
        add("disp.frame_us", "disp", "us", "u64", "r", 1)
        add("disp.retire_count", "disp", "", "u64", "r", 2)
        add("disp.bl.level", "disp", "", "u64", "rw", 1)
        add("disp.bl.max", "disp", "", "u64", "r", 1)
        add("sensor.tsens.cpu", "sensor", "mC", "i64", "r", 2)
        add("sensor.tsens.gpu", "sensor", "mC", "i64", "r", 2)
        add("sensor.tsens.video", "sensor", "mC", "i64", "r", 2)
        add("power.battery.soc", "power", "%", "u64", "r", 1)
        add("power.battery.voltage_mv", "power", "mV", "u64", "r", 1)
        add("power.battery.current_ma", "power", "mA", "i64", "r", 1)
        add("power.battery.temp_deci_c", "power", "0.1C", "i64", "r", 1)
        add("power.charging.icl_ma", "power", "mA", "u64", "r", 1)
        add("power.charging.fcc_ma", "power", "mA", "u64", "r", 1)
        add("power.pmic.usbin", "power", "", "u64", "r", 1)
        add("power.pmic.charging", "power", "", "u64", "r", 1)
        add("test.rw", "test", "", "u64", "rw", 1)
        add("test.rw.int", "test", "", "u64", "rw", 1)
        add("test.rw.str", "test", "", "str", "rw", 1)
        return entries.sorted { $0.path < $1.path }
    }
}
