// DaguDiag host tests — compile with Sources/Core/*.swift, no network and no UI.
//
//   python3 build.py --test
//
// The suite covers: default-config parsing/validation, the full `dagu.app/2` schema (all widget
// types, dagu.app/1 compatibility, unknown-type degradation), config source priority including the
// optional `GET /api/ui/config` level, ConfigStore overrides, /api/nodes + /api/list metadata +
// /api/mask parsing, Auto-Page group discovery and control mapping, counter rates, unit scaling,
// missing-value "—", history ring truncation, the POST whitelist/body rules, and the legacy
// incremental kernel-log cursor/filter logic.

import Foundation

var checksPassed = 0
var checksFailed = 0

func check(_ name: String, _ condition: Bool) {
    if condition {
        checksPassed += 1
        print("PASS  \(name)")
    } else {
        checksFailed += 1
        print("FAIL  \(name)")
    }
}

func checkEqual<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
    if actual == expected {
        checksPassed += 1
        print("PASS  \(name)")
    } else {
        checksFailed += 1
        print("FAIL  \(name)\n      expected: \(expected)\n      actual:   \(actual)")
    }
}

func checkClose(_ name: String, _ actual: Double?, _ expected: Double, tolerance: Double = 1e-9) {
    if let actual = actual, abs(actual - expected) <= tolerance {
        checksPassed += 1
        print("PASS  \(name)")
    } else {
        checksFailed += 1
        print("FAIL  \(name)\n      expected: \(expected)\n      actual:   \(String(describing: actual))")
    }
}

func checkThrows(_ name: String, _ body: () throws -> Void) {
    do {
        try body()
        checksFailed += 1
        print("FAIL  \(name) (did not throw)")
    } catch {
        checksPassed += 1
        print("PASS  \(name)")
    }
}

func expectConfigError(_ name: String, _ data: Data) {
    do {
        _ = try ConfigLoader.parse(data)
        checksFailed += 1
        print("FAIL  \(name) (config was accepted)")
    } catch {
        checksPassed += 1
        print("PASS  \(name)")
    }
}

func minimalConfigData(title: String) -> Data {
    let escaped = title.replacingOccurrences(of: "\"", with: "\\\"")
    return Data("""
    {"schema":"dagu.app/1","title":"\(escaped)","agent":{"base":"http://127.0.0.1:8766","pollMs":1000,"offlineBackoffMs":15000},"tabs":[{"title":"T","widgets":[{"type":"grid"}]}]}
    """.utf8)
}

func allNodePaths(in config: AppConfig) -> Set<String> {
    var paths = Set<String>()
    for tab in config.tabs {
        for widget in tab.widgets {
            if let path = widget.path { paths.insert(path) }
            for raw in widget.metrics ?? [] {
                if let spec = MetricSpec(raw: raw) { paths.insert(spec.path) }
            }
            for spec in widget.series ?? [] { paths.insert(spec.path) }
            if let maxPath = widget.maxPath { paths.insert(maxPath) }
            if let chartPath = widget.chartPath { paths.insert(chartPath) }
            if let statusPath = widget.statusPath { paths.insert(statusPath) }
            if let shellTempPath = widget.shellTempPath { paths.insert(shellTempPath) }
            if let socPath = widget.socPath { paths.insert(socPath) }
            if let voltagePath = widget.voltagePath { paths.insert(voltagePath) }
            if let currentPath = widget.currentPath { paths.insert(currentPath) }
            if let tempPath = widget.tempPath { paths.insert(tempPath) }
            if let powerPath = widget.powerPath { paths.insert(powerPath) }
            if widget.type == .cpuCores {
                for index in 0..<widget.resolvedCoreCount {
                    paths.insert("cpu.\(index).freq_mhz")
                    paths.insert("cpu.\(index).busy_pct")
                    paths.insert("sensor.tsens.cpu\(index)")
                }
            }
        }
    }
    return paths
}

@main
struct CoreTests {
    static func main() async {
        do {
            try await runAll()
        } catch {
            checksFailed += 1
            print("FAIL  uncaught error: \(error)")
        }
        print("")
        print("CoreTests: \(checksPassed) passed, \(checksFailed) failed")
        if checksFailed > 0 { exit(1) }
    }
}

@MainActor
func runAll() async throws {
    let appRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let defaultConfigURL = appRoot.appendingPathComponent("Resources/default-config.json")
    let defaultData = try Data(contentsOf: defaultConfigURL)

    // ------------------------------------------------------------------ default-config.json
    print("== default-config.json ==")
    let defaultConfig = try ConfigLoader.parse(defaultData)
    checkEqual("default schema", defaultConfig.schema, "dagu.app/2")
    checkEqual("default title", defaultConfig.title, "DaguDiag")
    checkEqual("default tab titles", defaultConfig.tabs.map { $0.title },
               ["总览", "控制", "全部节点"])
    checkEqual("default agent base", defaultConfig.agent.base, "http://127.0.0.1:8766")
    checkEqual("default agent pollMs", defaultConfig.agent.pollMs, 1000)
    checkEqual("default agent offlineBackoffMs", defaultConfig.agent.offlineBackoffMs, 15000)

    let defaultKinds = Set(defaultConfig.tabs.flatMap { $0.widgets }.map { $0.type.rawValue })
    check("default config uses cpu_cores/spark_card/power_brief/slider/segmented/action/grid",
          defaultKinds == Set(["cpu_cores", "spark_card", "power_brief", "slider", "segmented", "action", "grid"]))
    check("default config has no log widget/page",
          !defaultKinds.contains("log")
            && !defaultConfig.tabs.contains { $0.title.contains("日志") || $0.id == "klog" })

    var requiredPaths: Set<String> = [
        "gpu.freq_mhz", "sensor.tsens.gpu",
        "video.freq_mhz", "sensor.tsens.video", "video.active",
        "perf.vskin_mc",
        "power.battery.soc", "power.battery.voltage_mv", "power.battery.current_ma",
        "power.battery.temp_deci_c",
        "disp.bl.level", "disp.bl.max",
    ]
    for index in 0..<8 {
        requiredPaths.insert("cpu.\(index).freq_mhz")
        requiredPaths.insert("cpu.\(index).busy_pct")
        requiredPaths.insert("sensor.tsens.cpu\(index)")
    }
    let missingPaths = requiredPaths.subtracting(allNodePaths(in: defaultConfig))
    check("default config covers all required dagu nodes (missing: \(missingPaths.sorted()))",
          missingPaths.isEmpty)

    let overviewWidgets = defaultConfig.tabs[0].widgets
    checkEqual("overview has four compact widgets", overviewWidgets.count, 4)

    let cpuWidget = overviewWidgets.first { $0.type == .cpuCores }
    check("cpu_cores widget exists with 8 cores", cpuWidget?.cores == 8)
    checkEqual("cpu_cores shell temp path", cpuWidget?.resolvedShellTempPath ?? "", "perf.vskin_mc")
    check("cpu_cores shell temp scale 0.001", cpuWidget?.resolvedShellTempScale == 0.001)
    check("cpu_cores shell thresholds", cpuWidget?.warnAbove == 40 && cpuWidget?.critAbove == 45)

    let gpuCard = overviewWidgets.first { $0.type == .sparkCard && $0.path == "gpu.freq_mhz" }
    check("GPU spark card exists", gpuCard != nil)
    checkEqual("GPU spark card unit", gpuCard?.unit ?? "", "MHz")
    check("GPU card plots gpu.freq_mhz",
          gpuCard?.resolvedSparkChartPath == "gpu.freq_mhz" && gpuCard?.window == 60)
    check("GPU temp metric converts 0.001 mC -> °C",
          gpuCard?.resolvedCardMetrics.contains { $0.path == "sensor.tsens.gpu" && $0.scale == 0.001 && $0.unit == "°C" } ?? false)

    let videoCard = overviewWidgets.first { $0.type == .sparkCard && $0.path == "video.freq_mhz" }
    check("Video spark card exists", videoCard != nil)
    checkEqual("Video card unit", videoCard?.unit ?? "", "MHz")
    check("Video temp metric converts 0.001 mC -> °C",
          videoCard?.resolvedCardMetrics.contains { $0.path == "sensor.tsens.video" && $0.scale == 0.001 && $0.unit == "°C" } ?? false)
    checkEqual("Video status path", videoCard?.statusPath ?? "", "video.active")

    let powerWidget = overviewWidgets.first { $0.type == .powerBrief }
    check("power_brief exists", powerWidget != nil)
    checkEqual("power_brief soc path", powerWidget?.resolvedSocPath ?? "", "power.battery.soc")
    checkEqual("power_brief voltage path", powerWidget?.resolvedVoltagePath ?? "", "power.battery.voltage_mv")
    checkEqual("power_brief current path", powerWidget?.resolvedCurrentPath ?? "", "power.battery.current_ma")
    checkEqual("power_brief temp path", powerWidget?.resolvedTempPath ?? "", "power.battery.temp_deci_c")
    check("power_brief battery temp scale 0.1", powerWidget?.resolvedTempScale == 0.1)

    let controlWidgets = defaultConfig.tabs[1].widgets
    let backlight = controlWidgets.first { $0.type == .slider }
    checkEqual("slider path", backlight?.path ?? "", "disp.bl.level")
    checkEqual("slider maxPath", backlight?.maxPath ?? "", "disp.bl.max")
    checkEqual("slider max fallback", backlight?.max ?? 0, 2047)
    check("slider debounce configured", (backlight?.debounceMs ?? 0) > 0)

    let maskGroups = controlWidgets.compactMap { widget -> String? in
        widget.type == .segmented ? widget.group : nil
    }
    check("control tab has sensor/gpu/perf/cpu masks",
          Set(maskGroups).isSuperset(of: ["sensor", "gpu", "perf", "cpu"]))
    let detailOptions = controlWidgets.first { $0.type == .segmented && $0.group == "sensor" }?.options ?? []
    check("sensor mask includes BASIC/DETAIL/DEBUG bits 1/2/4",
          detailOptions.map { $0.bit ?? 0 } == [1, 2, 4])
    let stopAction = controlWidgets.first { $0.type == .action && $0.path == "/api/stop" }
    check("stop action requires confirmation", stopAction?.confirm == true)
    check("only whitelisted action paths in default config",
          controlWidgets.filter { $0.type == .action }.allSatisfy { DaguPostPolicy.isAllowed($0.path ?? "") })

    check("default grid tab", defaultConfig.tabs[2].widgets.contains { $0.type == .grid })
    checkEqual("default config has no log widget",
               defaultConfig.tabs.flatMap { $0.widgets }.filter { $0.type == .log }.count, 0)
    check("default config contains no klog/crash source",
          !defaultConfig.tabs.flatMap { $0.widgets }.contains { $0.type == .log || ($0.source ?? "").contains("klog") })

    // ------------------------------------------------------------------ schema / decoding
    print("== schema ==")
    let fullConfigJSON = """
    {
      "schema": "dagu.app/2",
      "title": "Full Schema",
      "agent": {"base": "http://127.0.0.1:8766", "macBase": "http://127.0.0.1:8766", "pollMs": 500, "offlineBackoffMs": 2000},
      "tabs": [{
        "id": "t",
        "title": "T",
        "icon": "gauge",
        "widgets": [
          {"type": "card", "title": "C", "path": "gpu.freq_mhz", "unit": "MHz",
           "metrics": ["gpu.freq_mhz|MHz", "perf.vskin_mc|0.001|°C"], "warnAbove": 80, "critAbove": 90},
          {"type": "chart", "title": "Ch", "window": 30, "unit": "MHz",
           "series": [{"path": "cpu.0.freq_mhz", "label": "cpu0", "color": "#ff0000"}]},
          {"type": "segmented", "title": "M", "target": "mask", "group": "sensor",
           "options": [{"label": "DETAIL", "bit": 2}, {"label": "BASIC", "value": 1}]},
          {"type": "segmented", "title": "N", "target": "node", "path": "disp.bl.level",
           "options": [{"label": "低", "value": "100"}, {"label": "高", "value": 2000}]},
          {"type": "slider", "title": "S", "path": "disp.bl.level", "min": 0, "max": 2047,
           "maxPath": "disp.bl.max", "step": 1, "debounceMs": 150},
          {"type": "toggle", "title": "Tg", "path": "disp.detail.rw"},
          {"type": "action", "title": "A", "label": "Go", "path": "/api/node",
           "body": {"path": "disp.detail.rw", "value": "1"}, "confirm": true},
          {"type": "action", "title": "Stop", "path": "/api/stop", "confirm": true},
          {"type": "log", "title": "L", "source": "klog", "max": 4096, "pollMs": 500, "maxLines": 100, "height": 200},
          {"type": "grid", "title": "G"},
          {"type": "cpu_cores", "title": "CPU", "cores": 8, "shellTempPath": "perf.vskin_mc",
           "shellTempScale": 0.001, "warnAbove": 40, "critAbove": 45},
          {"type": "spark_card", "title": "GPU", "path": "gpu.freq_mhz", "unit": "MHz",
           "chartPath": "gpu.freq_mhz", "statusPath": "video.active", "window": 30,
           "metrics": ["sensor.tsens.gpu|0.001|°C"], "color": "#4CC2FF"},
          {"type": "power_brief", "title": "电源", "socPath": "power.battery.soc",
           "voltagePath": "power.battery.voltage_mv", "currentPath": "power.battery.current_ma",
           "tempPath": "power.battery.temp_deci_c", "tempScale": 0.1},
          {"type": "auto_group", "title": "Touch", "group": "touch"}
        ]
      }]
    }
    """
    let fullConfig = try ConfigLoader.parse(Data(fullConfigJSON.utf8))
    checkEqual("full config tab count", fullConfig.tabs.count, 1)
    checkEqual("full config widget count", fullConfig.widgetCount, 14)
    let fullWidgets = fullConfig.tabs[0].widgets
    checkEqual("full config has all known widget types",
               Set(fullWidgets.map { $0.type.rawValue }),
               Set(WidgetKind.allCases.map { $0.rawValue }))
    checkEqual("full config schema dagu.app/2", fullConfig.schema, "dagu.app/2")
    checkEqual("full config agent pollMs", fullConfig.agent.pollMs, 500)
    checkEqual("full config card metric units", fullWidgets[0].resolvedCardMetrics.map { $0.unit ?? "" },
               ["MHz", "°C"])
    let chartWidget = fullWidgets.first { $0.type == .chart }
    checkEqual("full config chart window", chartWidget?.window ?? 0, 30)
    let maskOptions = fullWidgets.first { $0.type == .segmented && $0.target == "mask" }?.options ?? []
    checkEqual("segment mask bit", maskOptions[0].maskBit ?? 0, 2)
    checkEqual("segment mask value fallback", maskOptions[1].maskBit ?? 0, 1)
    let nodeOptions = fullWidgets.first { $0.type == .segmented && $0.target == "node" }?.options ?? []
    checkEqual("segment node value string", nodeOptions[0].nodeValue ?? "", "100")
    checkEqual("segment node value number", nodeOptions[1].nodeValue ?? "", "2000")
    let toggleConfig = fullWidgets.first { $0.type == .toggle }
    checkEqual("toggle path", toggleConfig?.path ?? "", "disp.detail.rw")
    let actionConfig = fullWidgets.first { $0.type == .action && $0.path == "/api/node" }
    checkEqual("action body path", actionConfig?.body?.objectValue?["path"]?.stringValue ?? "", "disp.detail.rw")
    checkEqual("action body value", actionConfig?.body?.objectValue?["value"]?.scalarString ?? "", "1")
    let cpuConfig = fullWidgets.first { $0.type == .cpuCores }
    check("cpu_cores parsed cores/shell path/scale",
          cpuConfig?.cores == 8 && cpuConfig?.shellTempPath == "perf.vskin_mc" && cpuConfig?.shellTempScale == 0.001)
    let sparkConfig = fullWidgets.first { $0.type == .sparkCard }
    check("spark_card parsed chart/status/color/window",
          sparkConfig?.chartPath == "gpu.freq_mhz" && sparkConfig?.statusPath == "video.active"
            && sparkConfig?.color == "#4CC2FF" && sparkConfig?.window == 30)
    let powerConfig = fullWidgets.first { $0.type == .powerBrief }
    check("power_brief parsed paths/scale",
          powerConfig?.socPath == "power.battery.soc"
            && powerConfig?.voltagePath == "power.battery.voltage_mv"
            && powerConfig?.currentPath == "power.battery.current_ma"
            && powerConfig?.tempPath == "power.battery.temp_deci_c"
            && powerConfig?.tempScale == 0.1)
    let autoGroupConfig = fullWidgets.first { $0.type == .autoGroup }
    check("auto_group parsed group", autoGroupConfig?.group == "touch" && autoGroupConfig?.title == "Touch")
    let fullEncoded = try JSONEncoder().encode(fullConfig)
    let fullRoundTrip = try ConfigLoader.parse(fullEncoded)
    check("full config encodes/decodes round-trip", fullRoundTrip == fullConfig)

    // Agent defaults when fields are omitted.
    let defaultAgentData = Data("""
    {"schema":"dagu.app/1","title":"Defaults","agent":{"base":"http://127.0.0.1:8766"},"tabs":[{"title":"T","widgets":[{"type":"grid"}]}]}
    """.utf8)
    let defaults = try ConfigLoader.parse(defaultAgentData)
    checkEqual("agent pollMs default", defaults.agent.pollMs, 1000)
    checkEqual("agent offlineBackoffMs default", defaults.agent.offlineBackoffMs, 15000)
    check("agent macBase default nil", defaults.agent.macBase == nil)

    // MetricSpec parsing: "path|unit" and "path|scale|unit".
    let metricUnit = MetricSpec(raw: "gpu.freq_mhz|MHz")
    check("metric path|unit parses", metricUnit?.path == "gpu.freq_mhz" && metricUnit?.unit == "MHz" && metricUnit?.scale == nil)
    let metricScale = MetricSpec(raw: "perf.vskin_mc|0.001|°C")
    check("metric path|scale|unit parses", metricScale?.path == "perf.vskin_mc" && metricScale?.scale == 0.001 && metricScale?.unit == "°C")
    check("metric bare path parses", MetricSpec(raw: "sensor.adc.skin")?.path == "sensor.adc.skin")
    check("metric rejects bad scale", MetricSpec(raw: "x|abc|°C") == nil)
    check("metric rejects zero scale", MetricSpec(raw: "x|0|°C") == nil)
    check("metric rejects too many parts", MetricSpec(raw: "x|0.001|°C|extra") == nil)
    check("metric rejects empty path", MetricSpec(raw: "|MHz") == nil)

    var badSchemaObject = try JSONSerialization.jsonObject(with: defaultData) as! [String: Any]
    badSchemaObject["schema"] = "dagu.app/3"
    expectConfigError("reject unsupported schema", try JSONSerialization.data(withJSONObject: badSchemaObject))

    var v1SchemaObject = try JSONSerialization.jsonObject(with: defaultData) as! [String: Any]
    v1SchemaObject["schema"] = "dagu.app/1"
    let v1Parsed = try ConfigLoader.parse(try JSONSerialization.data(withJSONObject: v1SchemaObject))
    checkEqual("dagu.app/1 config still accepted", v1Parsed.schema, "dagu.app/1")
    var v2SchemaObject = try JSONSerialization.jsonObject(with: defaultData) as! [String: Any]
    v2SchemaObject["schema"] = "dagu.app/2"
    let v2Parsed = try ConfigLoader.parse(try JSONSerialization.data(withJSONObject: v2SchemaObject))
    checkEqual("dagu.app/2 config accepted", v2Parsed.schema, "dagu.app/2")

    expectConfigError("reject non-whitelisted action path", Data("""
    {"schema":"dagu.app/1","title":"Bad","agent":{"base":"http://127.0.0.1:8766"},"tabs":[{"title":"T","widgets":[{"type":"action","title":"X","path":"/api/health"}]}]}
    """.utf8))

    // Component-level fault tolerance: an unknown widget type must not reject the rest of the config.
    let unknownConfig = try ConfigLoader.parse(Data("""
    {"schema":"dagu.app/2","title":"Future","agent":{"base":"http://127.0.0.1:8766"},"tabs":[{"title":"T","widgets":[{"type":"sparkles","title":"未来组件"},{"type":"grid","title":"G"}]}]}
    """.utf8))
    checkEqual("unknown widget type degrades without failing config", unknownConfig.tabs[0].widgets.first?.type, .unknown("sparkles"))
    checkEqual("unknown widget title preserved", unknownConfig.tabs[0].widgets.first?.title ?? "", "未来组件")
    checkEqual("unknown widget raw type preserved", unknownConfig.tabs[0].widgets.first?.type.rawValue ?? "", "sparkles")
    checkEqual("unknown widget keeps sibling widgets", unknownConfig.tabs[0].widgets.count, 2)
    let unknownRoundTrip = try ConfigLoader.parse(try JSONEncoder().encode(unknownConfig))
    check("unknown widget round-trips", unknownRoundTrip == unknownConfig)

    let aliasConfig = try ConfigLoader.parse(Data("""
    {"schema":"dagu.app/1","title":"Alias","agent":{"base":"http://127.0.0.1:8766"},"tabs":[{"title":"T","widgets":[{"type":"core_grid","title":"CPU"}]}]}
    """.utf8))
    check("core_grid alias decodes as cpu_cores", aliasConfig.tabs[0].widgets.first?.type == .cpuCores)
    expectConfigError("reject cpu_cores cores outside 1..32", Data("""
    {"schema":"dagu.app/2","title":"Bad","agent":{"base":"http://127.0.0.1:8766"},"tabs":[{"title":"T","widgets":[{"type":"cpu_cores","cores":0}]}]}
    """.utf8))
    expectConfigError("reject cpu_cores invalid shellTempPath", Data("""
    {"schema":"dagu.app/2","title":"Bad","agent":{"base":"http://127.0.0.1:8766"},"tabs":[{"title":"T","widgets":[{"type":"cpu_cores","shellTempPath":"bad path"}]}]}
    """.utf8))
    expectConfigError("reject auto_group without group", Data("""
    {"schema":"dagu.app/2","title":"Bad","agent":{"base":"http://127.0.0.1:8766"},"tabs":[{"title":"T","widgets":[{"type":"auto_group","title":"X"}]}]}
    """.utf8))
    expectConfigError("reject power_brief invalid powerPath", Data("""
    {"schema":"dagu.app/2","title":"Bad","agent":{"base":"http://127.0.0.1:8766"},"tabs":[{"title":"T","widgets":[{"type":"power_brief","powerPath":"bad path"}]}]}
    """.utf8))

    // Overview pure helpers.
    checkEqual("CPU 0 is Silver (S)", CpuCoreInfo.clusterLabel(for: 0), "S")
    checkEqual("CPU 3 is Silver (S)", CpuCoreInfo.clusterLabel(for: 3), "S")
    checkEqual("CPU 4 is Gold (G)", CpuCoreInfo.clusterLabel(for: 4), "G")
    checkEqual("CPU 6 is Gold (G)", CpuCoreInfo.clusterLabel(for: 6), "G")
    checkEqual("CPU 7 is Prime (P)", CpuCoreInfo.clusterLabel(for: 7), "P")
    checkEqual("CPU frequency GHz", CpuCoreInfo.frequencyText(mhz: 1800), "1.80 GHz")
    checkEqual("CPU frequency MHz", CpuCoreInfo.frequencyText(mhz: 670), "670 MHz")
    checkEqual("CPU frequency missing", CpuCoreInfo.frequencyText(mhz: nil), "—")
    checkEqual("CPU percent formatting", CpuCoreInfo.percentText(22.4), "22%")
    checkEqual("CPU percent missing", CpuCoreInfo.percentText(nil), "—")
    checkEqual("CPU temperature from mC", CpuCoreInfo.temperatureText(millidegrees: 48200), "48.2°C")
    checkEqual("CPU temperature missing", CpuCoreInfo.temperatureText(millidegrees: nil), "—")
    checkClose("power watts from mV/mA", PowerMath.watts(voltageMillivolts: 4000, currentMilliamps: -1050), -4.2, tolerance: 1e-9)
    check("power watts missing input is nil", PowerMath.watts(voltageMillivolts: nil, currentMilliamps: 100) == nil)
    expectConfigError("reject pollMs below 100", Data("""
    {"schema":"dagu.app/1","title":"Bad","agent":{"base":"http://127.0.0.1:8766","pollMs":0},"tabs":[{"title":"T","widgets":[{"type":"grid"}]}]}
    """.utf8))
    expectConfigError("reject mask action body with mask > 255", Data("""
    {"schema":"dagu.app/1","title":"Bad","agent":{"base":"http://127.0.0.1:8766"},"tabs":[{"title":"T","widgets":[{"type":"action","path":"/api/mask","body":{"group":"sensor","mask":300}}]}]}
    """.utf8))
    expectConfigError("reject card with bad metric", Data("""
    {"schema":"dagu.app/1","title":"Bad","agent":{"base":"http://127.0.0.1:8766"},"tabs":[{"title":"T","widgets":[{"type":"card","path":"gpu.model","metrics":["gpu.freq_mhz|notanumber|MHz"]}]}]}
    """.utf8))

    // ------------------------------------------------------------------ config source priority
    print("== config loader priority ==")
    let fileManager = FileManager.default
    let temp = fileManager.temporaryDirectory
        .appendingPathComponent("dagu-diag-tests-\(UUID().uuidString)", isDirectory: true)
    try fileManager.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? fileManager.removeItem(at: temp) }

    let bundleURL = temp.appendingPathComponent("default-config.json")
    let overrideURL = temp.appendingPathComponent("override.json")
    let cliURL = temp.appendingPathComponent("cli.json")
    let badCLIURL = temp.appendingPathComponent("bad-cli.json")
    try minimalConfigData(title: "Bundle").write(to: bundleURL)
    try minimalConfigData(title: "Override").write(to: overrideURL)
    try minimalConfigData(title: "CLI").write(to: cliURL)
    try Data("{not valid json".utf8).write(to: badCLIURL)

    let loaderAll = ConfigLoader(cliConfigPath: cliURL.path,
                                 overridePaths: [overrideURL],
                                 bundleDefaultURL: bundleURL)
    let resultAll = try loaderAll.resolve()
    checkEqual("priority: CLI beats override and bundle", resultAll.loaded.config.title, "CLI")
    check("priority: CLI source label", resultAll.loaded.source.contains("--config"))

    let loaderNoCLI = ConfigLoader(cliConfigPath: nil,
                                   overridePaths: [overrideURL],
                                   bundleDefaultURL: bundleURL)
    let resultNoCLI = try loaderNoCLI.resolve()
    checkEqual("priority: override beats bundle", resultNoCLI.loaded.config.title, "Override")
    check("priority: override source label", resultNoCLI.loaded.source.contains("外部覆盖"))

    let loaderBundleOnly = ConfigLoader(cliConfigPath: nil,
                                        overridePaths: [],
                                        bundleDefaultURL: bundleURL)
    let resultBundle = try loaderBundleOnly.resolve()
    checkEqual("priority: bundle fallback", resultBundle.loaded.config.title, "Bundle")
    check("priority: bundle source label", resultBundle.loaded.source.contains("内置默认"))

    let loaderBadCLI = ConfigLoader(cliConfigPath: badCLIURL.path,
                                    overridePaths: [overrideURL],
                                    bundleDefaultURL: bundleURL)
    let resultBadCLI = try loaderBadCLI.resolve()
    checkEqual("broken CLI falls back to override", resultBadCLI.loaded.config.title, "Override")
    check("broken CLI warning recorded", resultBadCLI.warnings.contains { $0.contains("跳过") })

    let loaderMissingCLI = ConfigLoader(cliConfigPath: temp.appendingPathComponent("nope.json").path,
                                        overridePaths: [],
                                        bundleDefaultURL: bundleURL)
    let resultMissingCLI = try loaderMissingCLI.resolve()
    checkEqual("missing CLI path falls back to bundle", resultMissingCLI.loaded.config.title, "Bundle")
    check("missing CLI path warning recorded", resultMissingCLI.warnings.contains { $0.contains("不存在") })

    let loaderAbsentOverride = ConfigLoader(cliConfigPath: nil,
                                            overridePaths: [temp.appendingPathComponent("absent.json")],
                                            bundleDefaultURL: bundleURL)
    checkEqual("absent override skipped", try loaderAbsentOverride.resolve().loaded.config.title, "Bundle")

    let loaderNone = ConfigLoader(cliConfigPath: nil, overridePaths: [], bundleDefaultURL: nil)
    checkThrows("no config sources throws") { _ = try loaderNone.resolve() }

    try fileManager.removeItem(at: overrideURL)
    let resultAfterRemove = try loaderNoCLI.resolve()
    checkEqual("removing override falls back to bundle", resultAfterRemove.loaded.config.title, "Bundle")

    // ConfigStore: in-memory overrides, agent overrides, reload.
    let configStore = ConfigStore(loader: loaderBundleOnly)
    checkEqual("config store initial source", configStore.loaded.config.title, "Bundle")
    let initialGeneration = configStore.generation
    configStore.applyInMemory(fullConfig, source: "粘贴导入（测试）")
    checkEqual("config store applyInMemory source", configStore.loaded.source, "粘贴导入（测试）")
    check("config store pins in-memory override", configStore.isPinned)
    check("config store bumps generation for new config", configStore.generation > initialGeneration)
    configStore.applyAgentOverrides(base: "http://192.168.1.50:8766", pollMs: 500, offlineBackoffMs: 3000)
    checkEqual("config store agent base", configStore.loaded.config.agent.base, "http://192.168.1.50:8766")
    #if os(macOS)
    checkEqual("config store macBase follows edited base",
               configStore.loaded.config.agent.macBase ?? "", "http://192.168.1.50:8766")
    #endif
    checkEqual("config store effective base", configStore.loaded.config.agent.effectiveBase(),
               "http://192.168.1.50:8766")
    checkEqual("config store pollMs", configStore.loaded.config.agent.pollMs, 500)
    checkEqual("config store offlineBackoffMs", configStore.loaded.config.agent.offlineBackoffMs, 3000)
    do {
        try configStore.applyPasted(Data("{bad".utf8))
        check("config store rejects invalid pasted JSON", false)
    } catch {
        check("config store rejects invalid pasted JSON", true)
    }
    configStore.reloadFromSources()
    checkEqual("config store reload returns to file", configStore.loaded.config.title, "Bundle")
    check("config store reload clears pin", !configStore.isPinned)

    // Remote level ②: GET <base>/api/ui/config is silent on 404/unreachable/invalid payloads.
    print("== remote /api/ui/config ==")
    checkEqual("remote config URL",
               try ConfigLoader.remoteConfigURL(base: "http://127.0.0.1:8766/prefix/").absoluteString,
               "http://127.0.0.1:8766/prefix/api/ui/config")
    let remoteData = minimalConfigData(title: "Remote")
    var remoteFetchCount = 0
    let remoteStore = ConfigStore(loader: loaderBundleOnly) { _ in
        remoteFetchCount += 1
        return remoteData
    }
    checkEqual("remote store starts from bundle", remoteStore.loaded.config.title, "Bundle")
    await remoteStore.refreshRemoteIfNeeded()
    checkEqual("remote config beats bundle", remoteStore.loaded.config.title, "Remote")
    check("remote source label names /api/ui/config", remoteStore.loaded.source.contains("/api/ui/config"))
    checkEqual("remote fetch happened once", remoteFetchCount, 1)
    check("remote success leaves no error", remoteStore.lastError == nil)

    let fallbackStore = ConfigStore(loader: loaderBundleOnly) { _ in
        throw DaguAPIError.network("HTTP 404")
    }
    await fallbackStore.refreshRemoteIfNeeded()
    checkEqual("remote 404 silently keeps bundle", fallbackStore.loaded.config.title, "Bundle")
    check("remote 404 is silent (no lastError)", fallbackStore.lastError == nil)

    let invalidRemoteStore = ConfigStore(loader: loaderBundleOnly) { _ in
        Data("{bad".utf8)
    }
    await invalidRemoteStore.refreshRemoteIfNeeded()
    checkEqual("invalid remote config keeps bundle", invalidRemoteStore.loaded.config.title, "Bundle")
    check("invalid remote config is silent", invalidRemoteStore.lastError == nil)

    let pushURL = temp.appendingPathComponent("push-config.json")
    try minimalConfigData(title: "Push").write(to: pushURL)
    var pushFetchCount = 0
    let pushLoader = ConfigLoader(cliConfigPath: nil,
                                  overridePaths: [pushURL],
                                  bundleDefaultURL: bundleURL)
    let pushStore = ConfigStore(loader: pushLoader) { _ in
        pushFetchCount += 1
        return remoteData
    }
    await pushStore.refreshRemoteIfNeeded()
    checkEqual("push-config local override beats remote", pushStore.loaded.config.title, "Push")
    checkEqual("remote not fetched when local override parses", pushFetchCount, 0)

    let brokenPushURL = temp.appendingPathComponent("broken-push.json")
    try Data("{bad".utf8).write(to: brokenPushURL)
    let brokenPushLoader = ConfigLoader(cliConfigPath: nil,
                                        overridePaths: [brokenPushURL],
                                        bundleDefaultURL: bundleURL)
    let brokenPushStore = ConfigStore(loader: brokenPushLoader) { _ in remoteData }
    await brokenPushStore.refreshRemoteIfNeeded()
    checkEqual("broken local override falls through to remote", brokenPushStore.loaded.config.title, "Remote")

    // ------------------------------------------------------------------ HwStore: /api/nodes
    print("== HwStore: nodes/list/mask ==")
    let nodesJSON = """
    {"ok":true,"ts":1720000000,"platform":"dagu","nodes":[
      {"path":"gpu.model","group":"gpu","unit":"","value":"Adreno 650"},
      {"path":"gpu.freq_mhz","group":"gpu","unit":"MHz","value":"670","num":670},
      {"path":"perf.vskin_mc","group":"perf","unit":"mC","value":"37986","num":37986},
      {"path":"power.battery.temp_deci_c","group":"power","unit":"0.1C","value":"380","num":380},
      {"path":"power.battery.soc","group":"power","unit":"%","value":"78","num":78},
      {"path":"disp.bl.level","group":"disp","unit":"","value":"1024","num":1024},
      {"path":"disp.bl.max","group":"disp","unit":"","value":"2047","num":2047},
      {"path":"cpu.0.freq_mhz","group":"cpu","unit":"MHz","value":"1517","num":1517}
    ],"map":{"gpu.model":"Adreno 650","gpu.freq_mhz":670,"perf.vskin_mc":37986,
             "power.battery.temp_deci_c":380,"power.battery.soc":78,"disp.bl.level":1024,
             "disp.bl.max":2047,"cpu.0.freq_mhz":1517}}
    """
    let store = HwStore()
    store.historyLimit = 3
    check("applyNodesData parses", store.applyNodesData(Data(nodesJSON.utf8)))
    checkEqual("gpu.model value", store.rawValue("gpu.model") ?? "-", "Adreno 650")
    checkEqual("gpu.freq_mhz value", store.rawValue("gpu.freq_mhz") ?? "-", "670")
    checkEqual("unit from nodes snapshot", store.unitFor("gpu.freq_mhz"), "MHz")
    checkEqual("formatted unscaled value", store.formattedValue("gpu.freq_mhz"), "670 MHz")
    checkEqual("formatted model without unit", store.formattedValue("gpu.model"), "Adreno 650")
    checkEqual("vskin mC -> °C (0.001)", store.formattedValue("perf.vskin_mc", scale: 0.001, unit: "°C"),
               "37.99 °C")
    checkEqual("battery 0.1C -> °C", store.formattedValue("power.battery.temp_deci_c", scale: 0.1, unit: "°C"),
               "38 °C")
    checkClose("scaled number vskin", store.scaledNumber("perf.vskin_mc", scale: 0.001), 37.986)
    checkEqual("missing node shows em dash", store.formattedValue("does.not.exist"), "—")
    checkEqual("missing scaled node still em dash",
               store.formattedValue("sensor.adc.skin", scale: 0.001, unit: "°C"), "—")
    check("rawValue nil for missing node", store.rawValue("sensor.adc.skin") == nil)
    checkEqual("formatNumber trims zeros", HwStore.formatNumber(42.5), "42.5")
    checkEqual("formatNumber rounds to 2 decimals", HwStore.formatNumber(37.986), "37.99")
    checkEqual("formatNumber integral", HwStore.formatNumber(38.0), "38")

    let listJSON = """
    {"ok":true,"nodes":[
      {"path":"gpu.freq_mhz","group":"gpu","unit":"MHz","kind":"pull","perms":"r","level":1,"enabled":true},
      {"path":"disp.bl.level","group":"disp","unit":"","kind":"pull","perms":"rw","level":1,"enabled":true},
      {"path":"sensor.adc.skin","group":"sensor","unit":"mC","kind":"i64","perms":"r","level":2,"enabled":true},
      {"path":"sensor.adc.wifi","group":"sensor","unit":"mC","kind":"i64","perms":"r","level":2,"enabled":false},
      {"path":"touch.calib","group":"touch","unit":"","kind":"i64","perms":"rw","level":1,"enabled":true,"semantic":"bool"},
      {"path":"bt.rssi","group":"bt","unit":"dBm","kind":"i64","perms":"r","level":1,"enabled":true,"semantic":"gauge","min":-100,"max":0,"step":1},
      {"path":"audio.vol","group":"audio","unit":"%","kind":"i64","perms":"rw","level":1,"enabled":true,"semantic":"range","min":"0","max":100,"step":5},
      {"path":"wifi.mode","group":"wifi","unit":"","kind":"i64","perms":"rw","level":1,"enabled":true,"semantic":"enum","choices":[{"label":"省电","value":0},{"label":"性能","value":1}]},
      {"path":"net.rx_bytes","group":"net","unit":"B","kind":"u64","perms":"r","level":1,"enabled":true,"semantic":"counter"},
      {"path":"touch.raw","group":"touch","unit":"","kind":"u64","perms":"rw","level":2,"enabled":true,"semantic":"mystery"},
      {"path":"perf.vskin_mc","group":"perf","unit":"mC","kind":"i64","perms":"r","level":1,"enabled":true,"semantic":"gauge"},
      {"path":"power.battery.soc","group":"power","unit":"%","kind":"i64","perms":"r","level":1,"enabled":true,"semantic":"gauge"}
    ]}
    """
    check("applyListData parses", store.applyListData(Data(listJSON.utf8)))
    checkEqual("catalog entry count", store.catalog.count, 12)
    checkEqual("catalog perms", store.catalog["disp.bl.level"]?.perms ?? "", "rw")
    checkEqual("catalog level", store.catalog["sensor.adc.skin"]?.level ?? -1, 2)
    checkEqual("catalog enabled false", store.catalog["sensor.adc.wifi"]?.enabled ?? true, false)
    check("isWritable checks perms", store.isWritable("disp.bl.level") && !store.isWritable("gpu.freq_mhz"))
    checkEqual("unit falls back to catalog", store.unitFor("sensor.adc.skin"), "mC")
    checkEqual("group from catalog", store.groupFor("sensor.adc.skin"), "sensor")

    // Optional /api/list metadata (dagu.app/2).
    checkEqual("catalog semantic gauge", store.catalog["bt.rssi"]?.semantic, .gauge)
    checkEqual("catalog semantic bool", store.catalog["touch.calib"]?.semantic, .bool)
    checkEqual("catalog semantic range", store.catalog["audio.vol"]?.semantic, .range)
    checkEqual("catalog semantic enum", store.catalog["wifi.mode"]?.semantic, .enumeration)
    checkEqual("catalog semantic counter", store.catalog["net.rx_bytes"]?.semantic, .counter)
    checkEqual("catalog unknown semantic degrades to .unknown", store.catalog["touch.raw"]?.semantic, .unknown)
    check("catalog without semantic is nil", store.catalog["gpu.freq_mhz"]?.semantic == nil)
    checkClose("catalog min parses numeric string", store.catalog["audio.vol"]?.min, 0)
    checkClose("catalog max", store.catalog["audio.vol"]?.max, 100)
    checkClose("catalog step", store.catalog["audio.vol"]?.step, 5)
    checkClose("catalog gauge min", store.catalog["bt.rssi"]?.min, -100)
    checkEqual("catalog choices count", store.catalog["wifi.mode"]?.choices.count ?? 0, 2)
    checkEqual("catalog choice label", store.catalog["wifi.mode"]?.choices.first?.label ?? "", "省电")
    checkEqual("catalog choice value", store.catalog["wifi.mode"]?.choices.first?.value ?? "", "0")
    check("catalog entry exposes isWritable", store.catalog["touch.calib"]?.isWritable == true && store.catalog["bt.rssi"]?.isWritable == false)

    let maskJSON = "{\"ok\":true,\"masks\":{\"sensor\":3,\"gpu\":1,\"perf\":1,\"cpu\":1,\"*\":0}}"
    check("applyMaskData parses", store.applyMaskData(Data(maskJSON.utf8)))
    checkEqual("mask sensor", store.maskValue(for: "sensor") ?? -1, 3)
    checkEqual("mask toggle clears one bit", HwStore.toggledMask(current: 3, bit: 2), 1)
    checkEqual("mask toggle sets one bit", HwStore.toggledMask(current: 1, bit: 2), 3)
    checkEqual("mask toggle keeps other bits", HwStore.toggledMask(current: 5, bit: 2), 7)

    // History ring truncation and missing-value behavior on fresh snapshots.
    func freqSnapshot(_ value: String) -> Data {
        Data("{\"ok\":true,\"nodes\":[{\"path\":\"cpu.0.freq_mhz\",\"group\":\"cpu\",\"unit\":\"MHz\",\"value\":\"\(value)\"}]}".utf8)
    }
    let histStore = HwStore()
    histStore.historyLimit = 3
    for value in ["1", "2", "3", "4", "5"] {
        _ = histStore.applyNodesData(freqSnapshot(value))
    }
    checkEqual("history truncated to historyLimit", histStore.history(for: "cpu.0.freq_mhz"),
               [3.0, 4.0, 5.0])
    checkEqual("history window suffix", histStore.history(for: "cpu.0.freq_mhz", window: 2),
               [4.0, 5.0])
    _ = histStore.applyNodesData(Data("{\"ok\":true,\"nodes\":[]}".utf8))
    checkEqual("empty snapshot shows missing value", histStore.formattedValue("cpu.0.freq_mhz"), "—")
    checkEqual("history retained when node disappears", histStore.history(for: "cpu.0.freq_mhz"),
               [3.0, 4.0, 5.0])

    // Counter rate (/s) from consecutive samples.
    print("== counter rate ==")
    checkClose("counter rate static",
               HwStore.counterRate(previousValue: 100, previousTime: 10, currentValue: 130, currentTime: 12), 15)
    check("counter rate zero interval is nil",
          HwStore.counterRate(previousValue: 1, previousTime: 5, currentValue: 2, currentTime: 5) == nil)
    check("counter rate reset is nil",
          HwStore.counterRate(previousValue: 10, previousTime: 1, currentValue: 2, currentTime: 3) == nil)
    let rateStore = HwStore()
    rateStore.appendHistory(path: "net.rx_bytes", value: 1000, at: 100)
    rateStore.appendHistory(path: "net.rx_bytes", value: 1300, at: 102)
    checkClose("counter rate from history", rateStore.counterRate(for: "net.rx_bytes"), 150)
    check("counter rate needs two samples", rateStore.counterRate(for: "missing.node") == nil)
    checkEqual("counter rate label with unit", AutoPageBuilder.rateText(rate: 150, unit: "B"), "150 B/s")
    checkEqual("counter rate label without unit", AutoPageBuilder.rateText(rate: 150, unit: ""), "150/s")
    checkEqual("counter rate label missing rate", AutoPageBuilder.rateText(rate: nil, unit: "B"), "—")

    // Dual-track Auto-Page: groups discovered from /api/list + metadata mapping.
    print("== Auto-Page ==")
    let expectedAutoGroups = Set(["audio", "bt", "disp", "gpu", "net", "perf", "power", "sensor", "touch", "wifi"])
    checkEqual("auto groups cover every undeclared /api/list group",
               Set(AutoPageBuilder.autoGroups(in: store.catalog, configuredTabs: defaultConfig.tabs)),
               expectedAutoGroups)
    let autoTabs = AutoPageBuilder.tabs(configuredTabs: defaultConfig.tabs, catalog: store.catalog)
    checkEqual("configured tabs come first", Array(autoTabs.prefix(defaultConfig.tabs.count)).map { $0.title },
               defaultConfig.tabs.map { $0.title })
    checkEqual("one auto tab per undeclared group", autoTabs.count - defaultConfig.tabs.count,
               expectedAutoGroups.count)
    let touchTab = autoTabs.first { $0.group == "touch" }
    check("touch auto page title/id/icon/auto",
          touchTab?.title == "扩展: Touch" && touchTab?.id == "auto-touch"
            && touchTab?.icon == "hand.tap" && touchTab?.auto == true)
    check("auto page carries auto_group widget",
          touchTab?.widgets.first?.type == .autoGroup && touchTab?.widgets.first?.group == "touch")
    check("auto pages generated for perf/power/wifi/audio/bt",
          Set(autoTabs.compactMap { $0.group }).isSuperset(of: ["perf", "power", "wifi", "audio", "bt"]))

    let declaredAudio = TabConfig(title: "Audio", icon: "speaker.wave.2", widgets: [], group: "audio")
    let declaredBTByID = TabConfig(id: "bt", title: "BT", icon: "wave.3.right", widgets: [])
    let declaredWiFi = TabConfig(title: "WiFi", icon: "wifi", widgets: [], groups: ["wifi"])
    let curatedTabs = AutoPageBuilder.tabs(configuredTabs: [declaredAudio, declaredBTByID, declaredWiFi],
                                           catalog: store.catalog)
    let curatedGroups = Set(curatedTabs.compactMap { $0.group })
    check("explicit group tab suppresses auto page",
          !curatedTabs.contains { $0.auto == true && $0.group == "audio" })
    check("tab id matching a group suppresses auto page",
          !curatedTabs.contains { $0.auto == true && $0.group == "bt" })
    check("groups[] declaration suppresses auto page",
          !curatedTabs.contains { $0.auto == true && $0.group == "wifi" })
    check("undeclared groups still get auto pages",
          curatedGroups.isSuperset(of: ["touch", "power", "perf", "gpu"]))
    let declaredDefaultGroups = AutoPageBuilder.declaredGroups(in: defaultConfig.tabs)
    check("mask-only group reference does not claim a page",
          !declaredDefaultGroups.contains("sensor") && !declaredDefaultGroups.contains("gpu")
            && !declaredDefaultGroups.contains("perf") && !declaredDefaultGroups.contains("cpu"))

    checkEqual("mapping: readonly gauge",
               store.catalog["bt.rssi"].map { AutoPageBuilder.controlKind(for: $0) }, .gauge)
    checkEqual("mapping: readonly default numeric (nil semantic)",
               store.catalog["gpu.freq_mhz"].map { AutoPageBuilder.controlKind(for: $0) }, .gauge)
    checkEqual("mapping: readonly counter",
               store.catalog["net.rx_bytes"].map { AutoPageBuilder.controlKind(for: $0) }, .counter)
    checkEqual("mapping: writable bool -> toggle",
               store.catalog["touch.calib"].map { AutoPageBuilder.controlKind(for: $0) }, .toggle)
    checkEqual("mapping: writable range -> slider",
               store.catalog["audio.vol"].map { AutoPageBuilder.controlKind(for: $0) },
               .slider(min: 0, max: 100, step: 5))
    checkEqual("mapping: writable enum -> segmented",
               store.catalog["wifi.mode"].map { AutoPageBuilder.controlKind(for: $0) },
               .segmented(choices: [NodeChoice(label: "省电", value: "0"), NodeChoice(label: "性能", value: "1")]))
    checkEqual("mapping: writable without metadata -> editor",
               store.catalog["disp.bl.level"].map { AutoPageBuilder.controlKind(for: $0) }, .editor)
    checkEqual("mapping: writable unknown semantic -> editor",
               store.catalog["touch.raw"].map { AutoPageBuilder.controlKind(for: $0) }, .editor)
    let missingRangeMax = NodeCatalogEntry(path: "x.range", group: "x", perms: "rw",
                                           semantic: .range, min: 0, max: nil, step: 1)
    checkEqual("mapping: range without max falls back to editor",
               AutoPageBuilder.controlKind(for: missingRangeMax), .editor)
    let readonlyEnum = NodeCatalogEntry(path: "x.mode", group: "x", perms: "r",
                                        semantic: .enumeration,
                                        choices: [NodeChoice(label: "A", value: "a")])
    checkEqual("mapping: readonly enum renders as gauge",
               AutoPageBuilder.controlKind(for: readonlyEnum), .gauge)
    let touchControls = AutoPageBuilder.controls(in: "touch", catalog: store.catalog)
    checkEqual("touch controls sorted by path", touchControls.map { $0.path }, ["touch.calib", "touch.raw"])
    checkEqual("touch control kinds", touchControls.map { $0.kind }, [.toggle, .editor])
    checkEqual("auto control labels use short path", touchControls.first?.label ?? "", "touch.calib")

    let mapStore = HwStore()
    _ = mapStore.applyNodesData(Data("{\"ok\":true,\"map\":{\"x.1\":42,\"x.2\":\"abc\"}}".utf8))
    checkEqual("map fallback formats number", mapStore.rawValue("x.1") ?? "", "42")
    checkEqual("map fallback keeps string", mapStore.rawValue("x.2") ?? "", "abc")

    let errorStore = HwStore()
    _ = errorStore.applyNodesData(Data(nodesJSON.utf8))
    check("nodes ok=false returns false", errorStore.applyNodesData(
        Data("{\"ok\":false,\"error\":\"sysctl failed\",\"nodes\":[],\"map\":{}}".utf8)) == false)
    checkEqual("nodes ok=false clears current values", errorStore.values.count, 0)
    check("nodes ok=false records error", (errorStore.lastError ?? "").contains("sysctl failed"))

    let offlineStore = HwStore()
    _ = offlineStore.applyNodesData(Data(nodesJSON.utf8))
    offlineStore.markOffline("connection refused")
    checkEqual("offline clears values", offlineStore.values.count, 0)
    check("offline state false", offlineStore.connected == false)
    checkEqual("offline shows em dash", offlineStore.formattedValue("gpu.freq_mhz"), "—")

    // ------------------------------------------------------------------ POST whitelist and bodies
    print("== POST whitelist ==")
    for path in ["/api/node", "/api/mask", "/api/stop"] {
        check("whitelist allows \(path)", DaguAPI.isAllowedPOST(path))
    }
    let rejectedPaths = ["/api/health", "/api/nodes", "/api/logs/kernel", "/api/node/../stop",
                         "/api/NODE", "/api/stop/", "http://127.0.0.1:8766/api/stop", ""]
    for path in rejectedPaths {
        check("whitelist rejects \(path.isEmpty ? "<empty>" : path)", !DaguAPI.isAllowedPOST(path))
    }

    let nodePayload = try DaguAPI.validatePOST(
        path: "/api/node",
        body: .object(["path": .string("disp.bl.level"), "value": .string("1024")]))
    let nodeObject = try JSONSerialization.jsonObject(with: nodePayload) as? [String: Any]
    checkEqual("POST /api/node body path", nodeObject?["path"] as? String ?? "", "disp.bl.level")
    checkEqual("POST /api/node body value", nodeObject?["value"] as? String ?? "", "1024")
    checkThrows("POST /api/node rejects whitespace path") {
        _ = try DaguAPI.validatePOST(path: "/api/node",
                                     body: .object(["path": .string("bad path"), "value": .string("1")]))
    }
    checkThrows("POST /api/node rejects whitespace value") {
        _ = try DaguAPI.validatePOST(path: "/api/node",
                                     body: .object(["path": .string("disp.bl.level"), "value": .string("1 0")]))
    }
    checkThrows("POST /api/node rejects bool value") {
        _ = try DaguAPI.validatePOST(path: "/api/node",
                                     body: .object(["path": .string("disp.bl.level"), "value": .bool(true)]))
    }
    checkThrows("POST /api/node rejects non-object body") {
        _ = try DaguAPI.validatePOST(path: "/api/node", body: .string("nope"))
    }
    let numericNodePayload = try DaguAPI.validatePOST(
        path: "/api/node", body: .object(["path": .string("x.y"), "value": .number(1024)]))
    let numericNodeObject = try JSONSerialization.jsonObject(with: numericNodePayload) as? [String: Any]
    checkEqual("POST /api/node numeric value stringified", numericNodeObject?["value"] as? String ?? "", "1024")

    let maskPayload = try DaguAPI.maskBody(group: "sensor", mask: 3)
    let maskObject = try JSONSerialization.jsonObject(with: maskPayload) as? [String: Any]
    checkEqual("POST /api/mask body group", maskObject?["group"] as? String ?? "", "sensor")
    checkEqual("POST /api/mask body mask", (maskObject?["mask"] as? NSNumber)?.intValue ?? -1, 3)
    checkThrows("POST /api/mask rejects 256") { _ = try DaguAPI.maskBody(group: "sensor", mask: 256) }
    checkThrows("POST /api/mask rejects fractional mask") {
        _ = try DaguAPI.validatePOST(path: "/api/mask",
                                     body: .object(["group": .string("sensor"), "mask": .number(2.5)]))
    }
    checkThrows("POST /api/mask rejects whitespace group") { _ = try DaguAPI.maskBody(group: "sen sor", mask: 1) }
    check("POST /api/mask accepts group 'all'", (try? DaguAPI.maskBody(group: "all", mask: 1)) != nil)

    _ = try DaguAPI.validatePOST(path: "/api/stop", body: nil)
    let stopRequest = try DaguAPI.makePOSTRequest(baseURLString: "http://127.0.0.1:8766",
                                                  path: "/api/stop", body: Data("{}".utf8))
    checkEqual("POST /api/stop request method", stopRequest.httpMethod ?? "", "POST")
    checkEqual("POST /api/stop request URL", stopRequest.url?.absoluteString ?? "",
               "http://127.0.0.1:8766/api/stop")
    checkEqual("POST request content type", stopRequest.value(forHTTPHeaderField: "Content-Type") ?? "",
               "application/json")
    checkThrows("makePOSTRequest rejects non-whitelisted path") {
        _ = try DaguAPI.makePOSTRequest(baseURLString: "http://127.0.0.1:8766",
                                        path: "/api/health", body: Data())
    }
    checkThrows("endpointURL rejects non-http base") {
        _ = try DaguAPI.endpointURL(base: "ftp://127.0.0.1", path: "/api/nodes")
    }
    checkEqual("endpointURL prefixes base path",
               try DaguAPI.endpointURL(base: "http://127.0.0.1:8766/prefix/", path: "/api/nodes").absoluteString,
               "http://127.0.0.1:8766/prefix/api/nodes")
    checkEqual("endpointURL adds log query",
               try DaguAPI.endpointURL(base: "http://127.0.0.1:8766/", path: "/api/logs/kernel",
                                       query: [URLQueryItem(name: "source", value: "klog"),
                                               URLQueryItem(name: "cursor", value: "tail"),
                                               URLQueryItem(name: "max", value: "16384")]).absoluteString,
               "http://127.0.0.1:8766/api/logs/kernel?source=klog&cursor=tail&max=16384")

    // Store-level interception happens before any network I/O.
    if case .failure(let error) = await store.performAction(path: "/api/health") {
        if case .invalidPOSTPath = error {
            check("performAction rejects non-whitelisted path before network", true)
        } else {
            check("performAction rejects non-whitelisted path before network", false)
        }
    } else {
        check("performAction rejects non-whitelisted path before network", false)
    }
    let badNodeResult = await store.postNode(path: "disp.bl.level", value: "10 24")
    if case .failure(.invalidBody) = badNodeResult {
        check("postNode rejects invalid value before network", true)
    } else {
        check("postNode rejects invalid value before network", false)
    }

    // ------------------------------------------------------------------ kernel log state
    print("== kernel log ==")
    var logState = KernelLogState(maxLines: 3)
    logState.consume(KernelLogChunk(ok: true, source: "klog", next: 10, lost: 0, len: 8, text: "a\nb\nc\n"))
    checkEqual("log cursor from tail to next", logState.cursor, "10")
    checkEqual("log first chunk lines", logState.lines, ["a", "b", "c"])
    logState.consume(KernelLogChunk(ok: true, source: "klog", next: 12, lost: 0, len: 6, text: "d\ne\n"))
    checkEqual("log ring truncates to maxLines", logState.lines, ["c", "d", "e"])
    checkEqual("log cursor advances", logState.cursor, "12")
    checkEqual("log filter is case-insensitive", logState.text(filter: "D"), "d")
    logState.consume(KernelLogChunk(ok: true, source: "klog", next: 15, lost: 5, len: 7, text: "partial"))
    checkEqual("log partial line included", logState.text(), "c\nd\ne\npartial")
    checkEqual("log lost bytes accumulate", logState.lost, 5)
    logState.clear()
    checkEqual("log clear empties text", logState.text(), "")
    checkEqual("log clear keeps cursor", logState.cursor, "15")
    logState.consume(KernelLogChunk(ok: false, error: "backend unavailable"))
    check("log failure records lastError", logState.lastError == "backend unavailable")

    let decodedLog = try DaguAPI.decodeLogChunk(
        Data("{\"ok\":true,\"source\":\"klog\",\"next\":99,\"lost\":2,\"len\":4,\"text\":\"hi\\n\"}".utf8))
    checkEqual("log response decode next", decodedLog.next ?? 0, 99)
    checkEqual("log response decode text", decodedLog.text ?? "", "hi\n")
    checkThrows("log response decode rejects missing ok") {
        _ = try DaguAPI.decodeLogChunk(Data("{\"nope\":1}".utf8))
    }

    print("")
    print("All check groups finished.")
}
