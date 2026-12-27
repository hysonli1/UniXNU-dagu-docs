// DaguDiag v3 host tests — compile with Sources/Core/**/*.swift, no network and no UI.
//
//   python3 build.py --test
//
// Covers: DiagPage (8 unique pages), DiagdClient decoding + POST whitelist, SystemProbe
// (Mach CPU/memory, no crash, core count > 0), MockTelemetry (8 CPU cores complete) and
// TelemetryStore (online / offline fallback / mock switch / three-state TelemetryMode).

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

final class FakeTransport: DiagdTransport {
    var nodesData: Data
    var listData: Data
    var maskData: Data
    var fail = false
    /// Fail only `GET /api/mask` while `/api/nodes` and `/api/list` still succeed.
    var failMaskFetch = false
    var posts: [(path: String, body: Data)] = []
    /// Every call attempt, including ones that fail, so tests can prove "no request at all".
    var fetchCalls = 0
    /// Per-path GET attempts, used to prove `/api/mask` stays throttled at high tick rates.
    var pathCalls: [String: Int] = [:]
    var postAttempts = 0

    init(nodes: String, list: String, mask: String) {
        nodesData = Data(nodes.utf8)
        listData = Data(list.utf8)
        maskData = Data(mask.utf8)
    }

    func fetch(path: String) async throws -> Data {
        fetchCalls += 1
        pathCalls[path, default: 0] += 1
        if fail { throw DaguAPIError.network("connection refused") }
        switch path {
        case "/api/nodes": return nodesData
        case "/api/list": return listData
        case "/api/mask":
            if failMaskFetch { throw DaguAPIError.network("mask unavailable") }
            return maskData
        default: throw DaguAPIError.network("unexpected fetch \(path)")
        }
    }

    func post(path: String, body: Data) async throws -> Data {
        postAttempts += 1
        if fail { throw DaguAPIError.network("connection refused") }
        posts.append((path, body))
        if path == "/api/mask" {
            return Data("{\"ok\":true,\"masks\":{\"cpu\":3,\"gpu\":1}}".utf8)
        }
        return Data("{\"ok\":true}".utf8)
    }
}

let nodesJSON = """
{"ok":true,"ts":1720000000,"platform":"dagu","nodes":[
  {"path":"gpu.model","group":"gpu","unit":"","value":"Adreno 650"},
  {"path":"gpu.freq_mhz","group":"gpu","unit":"MHz","value":"670","num":670},
  {"path":"cpu.0.freq_mhz","group":"cpu","unit":"MHz","value":"1517","num":1517},
  {"path":"sensor.tsens.gpu","group":"sensor","unit":"mC","value":"36000","num":36000}
],"map":{"gpu.model":"Adreno 650","cpu.1.freq_mhz":1804,"disp.bl.level":1024}}
"""

let listJSON = """
{"ok":true,"nodes":[
  {"path":"gpu.freq_mhz","group":"gpu","unit":"MHz","kind":"pull","perms":"r","level":1,"enabled":true},
  {"path":"disp.bl.level","group":"disp","unit":"","kind":"pull","perms":"rw","level":1,"enabled":true},
  {"path":"sensor.adc.wifi","group":"sensor","unit":"mC","kind":"i64","perms":"r","level":2,"enabled":false}
]}
"""

let maskJSON = "{\"ok\":true,\"masks\":{\"sensor\":3,\"gpu\":1,\"perf\":1,\"cpu\":3,\"*\":0}}"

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
    // ------------------------------------------------------------------ TelemetryMode
    print("== TelemetryMode ==")
    checkEqual("modes count", TelemetryMode.allCases.count, 3)
    checkEqual("mode raw values", TelemetryMode.allCases.map { $0.rawValue },
               ["dual", "systemOnly", "mock"])
    checkEqual("mode titles", TelemetryMode.allCases.map { $0.title },
               ["双轨", "仅系统", "模拟"])
    checkEqual("mode ids unique", Set(TelemetryMode.allCases.map { $0.id }).count, 3)
    checkEqual("systemOnly connection title", DiagdConnectionState.systemOnly.title, "仅系统")

    // ------------------------------------------------------------------ DiagPage
    print("== DiagPage ==")
    checkEqual("nine pages", DiagPage.allCases.count, 9)
    checkEqual("page ids unique", Set(DiagPage.allCases.map { $0.id }).count, 9)
    checkEqual("page raw values", DiagPage.allCases.map { $0.rawValue },
               ["overview", "osd", "audio", "touch", "gpuDisplay", "video", "sensors", "network", "nodes"])
    checkEqual("page titles", DiagPage.allCases.map { $0.title },
               ["总览", "悬浮窗", "音频测试", "触控测试", "GPU & 屏幕", "视频编解码", "传感器", "网络 / Wi-Fi", "硬件节点"])
    check("page titles and SF Symbols non-empty",
          DiagPage.allCases.allSatisfy { !$0.title.isEmpty && !$0.systemImage.isEmpty })
    check("page groups", DiagPage.overview.group == "监控" && DiagPage.osd.group == "监控"
            && DiagPage.audio.group == "模块测试" && DiagPage.nodes.group == "调试")
    checkEqual("phase 1 pages", DiagPage.allCases.filter { $0.isPhaseOne }.map { $0.rawValue },
               ["overview", "audio", "touch", "nodes"])
    checkEqual("later-phase pages",
               DiagPage.allCases.filter { !$0.isPhaseOne }.map { $0.rawValue },
               ["osd", "gpuDisplay", "video", "sensors", "network"])
    checkEqual("osd page icon", DiagPage.osd.systemImage, "rectangle.on.rectangle")

    // ------------------------------------------------------------------ DiagdClient decoding
    print("== DiagdClient: nodes/list/mask ==")
    let snapshot = try DiagdDecoder.decodeNodes(Data(nodesJSON.utf8))
    checkEqual("nodes: gpu.model", snapshot.raw("gpu.model") ?? "-", "Adreno 650")
    checkEqual("nodes: gpu.freq_mhz", snapshot.raw("gpu.freq_mhz") ?? "-", "670")
    checkEqual("nodes: cpu.0.freq_mhz", snapshot.raw("cpu.0.freq_mhz") ?? "-", "1517")
    checkEqual("nodes: unit carried", snapshot.units["gpu.freq_mhz"] ?? "", "MHz")
    checkEqual("nodes: platform", snapshot.platform ?? "", "dagu")
    checkEqual("nodes: map fallback number", snapshot.raw("cpu.1.freq_mhz") ?? "-", "1804")
    checkEqual("nodes: map fallback", snapshot.raw("disp.bl.level") ?? "-", "1024")
    checkEqual("nodes: number helper", snapshot.number("gpu.freq_mhz") ?? -1, 670)
    check("nodes: missing node is nil", snapshot.raw("does.not.exist") == nil
            && snapshot.number("does.not.exist") == nil)
    checkThrows("nodes: ok=false throws") {
        _ = try DiagdDecoder.decodeNodes(Data("{\"ok\":false,\"error\":\"sysctl failed\",\"nodes\":[]}".utf8))
    }
    checkThrows("nodes: malformed body throws") {
        _ = try DiagdDecoder.decodeNodes(Data("not json".utf8))
    }
    let mapOnly = try DiagdDecoder.decodeNodes(Data("{\"ok\":true,\"map\":{\"x.1\":42,\"x.2\":\"abc\"}}".utf8))
    checkEqual("nodes: map-only number", mapOnly.raw("x.1") ?? "", "42")
    checkEqual("nodes: map-only string", mapOnly.raw("x.2") ?? "", "abc")

    let catalog = try DiagdDecoder.decodeCatalog(Data(listJSON.utf8))
    checkEqual("list: catalog count", catalog.count, 3)
    checkEqual("list: sorted by path", catalog.map { $0.path },
               ["disp.bl.level", "gpu.freq_mhz", "sensor.adc.wifi"])
    let displayEntry = catalog.first { $0.path == "disp.bl.level" }
    checkEqual("list: group", displayEntry?.group ?? "", "disp")
    checkEqual("list: perms", displayEntry?.perms ?? "", "rw")
    checkEqual("list: level", displayEntry?.level ?? -1, 1)
    check("list: writable from perms", displayEntry?.isWritable == true)
    let wifiEntry = catalog.first { $0.path == "sensor.adc.wifi" }
    checkEqual("list: enabled false", wifiEntry?.enabled ?? true, false)
    checkEqual("list: kind", wifiEntry?.kind ?? "", "i64")
    checkEqual("list: unit", wifiEntry?.unit ?? "", "mC")
    check("list: readonly", wifiEntry?.isWritable == false)
    checkThrows("list: ok=false throws") {
        _ = try DiagdDecoder.decodeCatalog(Data("{\"ok\":false,\"error\":\"list down\"}".utf8))
    }

    let masks = try DiagdDecoder.decodeMasks(Data(maskJSON.utf8))
    checkEqual("mask: cpu", masks["cpu"] ?? -1, 3)
    checkEqual("mask: sensor", masks["sensor"] ?? -1, 3)
    checkEqual("mask: gpu", masks["gpu"] ?? -1, 1)
    checkEqual("mask: empty when absent", try DiagdDecoder.decodeMasks(Data("{\"ok\":true}".utf8)).count, 0)
    checkThrows("mask: ok=false throws") {
        _ = try DiagdDecoder.decodeMasks(Data("{\"ok\":false}".utf8))
    }

    // ------------------------------------------------------------------ POST whitelist
    print("== POST whitelist ==")
    for path in ["/api/node", "/api/mask", "/api/stop", "/api/osd"] {
        check("whitelist allows \(path)", DaguAPI.isAllowedPOST(path))
    }
    let rejectedPaths = ["/api/health", "/api/nodes", "/api/list", "/api/logs/kernel", "/api/node/../stop",
                         "/api/NODE", "/api/stop/", "http://127.0.0.1:8766/api/stop", ""]
    for path in rejectedPaths {
        check("whitelist rejects \(path.isEmpty ? "<empty>" : path)", !DaguAPI.isAllowedPOST(path))
    }
    checkEqual("whitelist set", DaguAPI.postWhitelist, Set(["/api/node", "/api/mask", "/api/stop", "/api/osd"]))
    checkEqual("default base URL", DaguAPI.defaultBaseURL, "http://127.0.0.1:8766")

    let nodePayload = try DaguAPI.validatePOST(
        path: "/api/node",
        body: .object(["path": .string("disp.bl.level"), "value": .string("1024")]))
    if let raw = try? JSONSerialization.jsonObject(with: nodePayload),
       let object = raw as? [String: Any] {
        checkEqual("POST /api/node body path", object["path"] as? String ?? "", "disp.bl.level")
        checkEqual("POST /api/node body value", object["value"] as? String ?? "", "1024")
    } else {
        check("POST /api/node body decodes", false)
    }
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
    let numericPayload = try DaguAPI.validatePOST(
        path: "/api/node", body: .object(["path": .string("x.y"), "value": .number(1024)]))
    if let raw = try? JSONSerialization.jsonObject(with: numericPayload),
       let object = raw as? [String: Any] {
        checkEqual("POST /api/node numeric value stringified", object["value"] as? String ?? "", "1024")
    } else {
        check("POST /api/node numeric body decodes", false)
    }
    checkThrows("POST /api/node rejects non-whitelisted path") {
        _ = try DaguAPI.validatePOST(path: "/api/health", body: .object([:]))
    }

    let maskPayload = try DaguAPI.maskBody(group: "sensor", mask: 3)
    if let raw = try? JSONSerialization.jsonObject(with: maskPayload),
       let object = raw as? [String: Any] {
        checkEqual("POST /api/mask body group", object["group"] as? String ?? "", "sensor")
        checkEqual("POST /api/mask body mask", (object["mask"] as? NSNumber)?.intValue ?? -1, 3)
    } else {
        check("POST /api/mask body decodes", false)
    }
    let cpuMaskPayload = try DaguAPI.maskBody(group: "cpu", mask: 3)
    check("cpu DETAIL mask body contains cpu and 3",
          String(data: cpuMaskPayload, encoding: .utf8) ?? "" == "{\"group\":\"cpu\",\"mask\":3}")
    checkThrows("POST /api/mask rejects 256") { _ = try DaguAPI.maskBody(group: "sensor", mask: 256) }
    checkThrows("POST /api/mask rejects negative") { _ = try DaguAPI.maskBody(group: "sensor", mask: -1) }
    checkThrows("POST /api/mask rejects fractional mask") {
        _ = try DaguAPI.validatePOST(path: "/api/mask",
                                     body: .object(["group": .string("sensor"), "mask": .number(2.5)]))
    }
    checkThrows("POST /api/mask rejects whitespace group") { _ = try DaguAPI.maskBody(group: "sen sor", mask: 1) }
    check("POST /api/mask accepts group 'all'", (try? DaguAPI.maskBody(group: "all", mask: 1)) != nil)

    _ = try DaguAPI.validatePOST(path: "/api/stop", body: nil)
    let stopRequest = try DaguAPI.makePOSTRequest(baseURLString: "http://127.0.0.1:8766",
                                                  path: "/api/stop", body: Data("{}".utf8))
    checkEqual("POST /api/stop method", stopRequest.httpMethod ?? "", "POST")
    checkEqual("POST /api/stop URL", stopRequest.url?.absoluteString ?? "", "http://127.0.0.1:8766/api/stop")
    checkEqual("POST content type", stopRequest.value(forHTTPHeaderField: "Content-Type") ?? "", "application/json")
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
    checkEqual("toggledMask clears one bit", DaguAPI.toggledMask(current: 3, bit: 2), 1)
    checkEqual("toggledMask sets one bit", DaguAPI.toggledMask(current: 1, bit: 2), 3)
    checkEqual("toggledMask keeps other bits", DaguAPI.toggledMask(current: 5, bit: 2), 7)
    checkEqual("format helper missing value", TelemetryStore.format(nil, decimals: 1), "—")
    checkEqual("format helper decimals", TelemetryStore.format(3.14159, decimals: 2), "3.14")

    // ------------------------------------------------------------------ SystemProbe
    print("== SystemProbe ==")
    let probe = SystemProbe()
    let firstProbe = probe.sample()
    check("probe reports CPU cores > 0", firstProbe.coreCount > 0)
    checkEqual("probe load count equals core count", firstProbe.cpuLoads.count, firstProbe.coreCount)
    check("probe loads are percentages", firstProbe.cpuLoads.allSatisfy { $0 >= 0 && $0 <= 100 })
    check("probe reports physical memory > 0", firstProbe.memoryTotalBytes > 0)
    check("probe used memory <= total", firstProbe.memoryUsedBytes <= firstProbe.memoryTotalBytes)
    check("probe thermal state non-empty", !firstProbe.thermalState.isEmpty)
    let secondProbe = probe.sample()
    checkEqual("probe second sample stable core count", secondProbe.coreCount, firstProbe.coreCount)
    check("probe second sample loads are percentages", secondProbe.cpuLoads.allSatisfy { $0 >= 0 && $0 <= 100 })
    check("mock probe battery text", MockTelemetry.system(t: 0).batteryPercent == 78)

    // ------------------------------------------------------------------ MockTelemetry
    print("== MockTelemetry ==")
    let mock = MockTelemetry.snapshot(t: 0)
    var cpuComplete = true
    for core in 0..<8 {
        guard let freq = mock.number("cpu.\(core).freq_mhz"),
              let busy = mock.number("cpu.\(core).busy_pct"),
              let temp = mock.number("sensor.tsens.cpu\(core)") else {
            cpuComplete = false
            break
        }
        let maxFreq: Double = core < 4 ? 1804 : (core < 7 ? 2419 : 2842)
        if freq < 500 || freq > maxFreq || busy < 0 || busy > 100 || temp <= 0 {
            cpuComplete = false
            break
        }
    }
    check("mock CPU 0..7 freq/busy/temp complete", cpuComplete)
    checkEqual("mock CPU clusters", mock.raw("cpu.0.domain") ?? "", "little")
    checkEqual("mock Big domain", mock.raw("cpu.5.domain") ?? "", "big")
    checkEqual("mock Prime domain", mock.raw("cpu.7.domain") ?? "", "prime")
    check("mock GPU complete", mock.raw("gpu.model") == "Adreno 650"
            && mock.number("gpu.freq_mhz") != nil
            && mock.number("sensor.tsens.gpu") != nil && mock.number("gpu.errors") != nil)
    check("mock Video complete", mock.raw("vpu.model") == "Iris2 VPU"
            && mock.number("vpu.freq_mhz") != nil && mock.raw("vpu.active") != nil
            && mock.number("vpu.errors") != nil
            && mock.number("video.freq_mhz") != nil && mock.raw("video.active") != nil
            && mock.number("sensor.tsens.video") != nil)
    check("mock display complete", mock.raw("disp.model") != nil
            && mock.number("disp.panel.hz") != nil && mock.number("disp.fps") != nil
            && mock.number("disp.frame_us") != nil && mock.number("disp.retire_count") != nil)
    check("mock display dropped disp.refresh_hz", mock.raw("disp.refresh_hz") == nil)
    check("mock GPU dropped gpu.busy_pct", mock.raw("gpu.busy_pct") == nil)
    check("mock battery/charging complete", mock.number("power.battery.soc") != nil
            && mock.number("power.battery.voltage_mv") != nil
            && mock.number("power.battery.current_ma") != nil
            && mock.number("power.battery.temp_deci_c") != nil
            && mock.number("power.charging.icl_ma") != nil
            && mock.number("power.charging.fcc_ma") != nil
            && mock.number("power.pmic.usbin") != nil
            && mock.number("power.pmic.charging") != nil)
    check("mock catalog has 8 CPU freq nodes",
          MockTelemetry.catalog.filter { $0.group == "cpu" && $0.path.hasSuffix(".freq_mhz") }.count == 8)
    check("mock catalog has writable test nodes",
          MockTelemetry.catalog.contains { $0.path == "test.rw" && $0.isWritable }
            && MockTelemetry.catalog.contains { $0.path == "disp.bl.level" && $0.isWritable })
    let catalogPaths = Set(MockTelemetry.catalog.map { $0.path })
    check("mock catalog dropped disp.refresh_hz / gpu.busy_pct",
          !catalogPaths.contains("disp.refresh_hz") && !catalogPaths.contains("gpu.busy_pct"))
    check("mock catalog real display nodes",
          catalogPaths.contains("disp.panel.hz") && catalogPaths.contains("disp.fps")
            && catalogPaths.contains("disp.frame_us") && catalogPaths.contains("disp.retire_count"))
    let dispHz = MockTelemetry.catalog.first { $0.path == "disp.panel.hz" }
    let dispFps = MockTelemetry.catalog.first { $0.path == "disp.fps" }
    let dispFrame = MockTelemetry.catalog.first { $0.path == "disp.frame_us" }
    let dispRetire = MockTelemetry.catalog.first { $0.path == "disp.retire_count" }
    check("mock catalog disp.panel.hz unit/level",
          dispHz?.unit == "Hz" && dispHz?.level == 1 && dispHz?.group == "disp")
    check("mock catalog disp.fps unit/level",
          dispFps?.unit == "fps" && dispFps?.level == 1 && dispFps?.group == "disp")
    check("mock catalog disp.frame_us unit/level",
          dispFrame?.unit == "us" && dispFrame?.level == 1 && dispFrame?.group == "disp")
    check("mock catalog disp.retire_count level",
          dispRetire?.unit == "" && dispRetire?.level == 2 && dispRetire?.group == "disp")
    let vpuCatalog = MockTelemetry.catalog.filter { $0.group == "vpu" }
    check("mock catalog vpu group real nodes",
          Set(vpuCatalog.map { $0.path })
            == Set(["vpu.model", "vpu.freq_mhz", "vpu.active", "vpu.errors"]))
    check("mock catalog video perms r",
          MockTelemetry.catalog.first { $0.path == "video.freq_mhz" }?.perms == "r"
            && MockTelemetry.catalog.first { $0.path == "video.active" }?.perms == "r")
    check("mock catalog real battery/charging/pmic nodes",
          ["power.battery.soc", "power.battery.voltage_mv", "power.battery.current_ma",
           "power.battery.temp_deci_c", "power.charging.icl_ma", "power.charging.fcc_ma",
           "power.pmic.usbin", "power.pmic.charging"].allSatisfy { catalogPaths.contains($0) }
            && MockTelemetry.catalog.filter { $0.path.hasPrefix("power.") }.allSatisfy { $0.group == "power" })
    check("mock snapshot varies over time",
          mock.raw("gpu.freq_mhz") != MockTelemetry.snapshot(t: 10).raw("gpu.freq_mhz"))
    check("mock system has 8 CPU loads", MockTelemetry.system(t: 0).coreCount == 8)

    // ------------------------------------------------------------------ Real-name helpers
    print("== TelemetryStore: real-node helper priority ==")
    let realNamesJSON = """
    {"ok":true,"platform":"dagu","nodes":[
      {"path":"power.battery.soc","group":"power","unit":"%","value":"77","num":77},
      {"path":"power.soc","group":"power","unit":"%","value":"55","num":55},
      {"path":"power.battery.voltage_mv","group":"power","unit":"mV","value":"4100","num":4100},
      {"path":"power.voltage_mv","group":"power","unit":"mV","value":"3900","num":3900},
      {"path":"power.battery.current_ma","group":"power","unit":"mA","value":"1200","num":1200},
      {"path":"power.current_ma","group":"power","unit":"mA","value":"900","num":900},
      {"path":"power.battery.temp_deci_c","group":"power","unit":"0.1C","value":"315","num":315},
      {"path":"power.temp_c","group":"power","unit":"°C","value":"40","num":40},
      {"path":"power.charging.icl_ma","group":"power","unit":"mA","value":"2500","num":2500},
      {"path":"charging.icl_ma","group":"charging","unit":"mA","value":"1000","num":1000},
      {"path":"power.charging.fcc_ma","group":"power","unit":"mA","value":"3000","num":3000},
      {"path":"charging.fcc_ma","group":"charging","unit":"mA","value":"2000","num":2000}
    ],"map":{}}
    """
    let realStore = TelemetryStore(transport: FakeTransport(nodes: realNamesJSON,
                                                            list: listJSON, mask: maskJSON))
    _ = await realStore.refreshOnce()
    checkClose("batteryPercent prefers power.battery.soc", realStore.batteryPercent(), 77)
    checkClose("batteryVoltageMV prefers power.battery.voltage_mv", realStore.batteryVoltageMV(), 4100)
    checkClose("batteryCurrentMA prefers power.battery.current_ma", realStore.batteryCurrentMA(), 1200)
    checkClose("batteryTemperature prefers power.battery.temp_deci_c / 10",
               realStore.batteryTemperature(), 31.5)
    checkClose("chargingICLMA prefers power.charging.icl_ma", realStore.chargingICLMA(), 2500)
    checkClose("chargingFCCMA prefers power.charging.fcc_ma", realStore.chargingFCCMA(), 3000)

    let chgTempJSON = """
    {"ok":true,"platform":"dagu","nodes":[
      {"path":"sensor.adc.chg_temp","group":"sensor","unit":"mC","value":"41250","num":41250}
    ],"map":{}}
    """
    let chgTempStore = TelemetryStore(transport: FakeTransport(nodes: chgTempJSON,
                                                               list: listJSON, mask: maskJSON))
    _ = await chgTempStore.refreshOnce()
    checkClose("batteryTemperature falls back to sensor.adc.chg_temp / 1000",
               chgTempStore.batteryTemperature(), 41.25)

    let displayFpsJSON = """
    {"ok":true,"platform":"dagu","nodes":[
      {"path":"disp.panel.hz","group":"disp","unit":"Hz","value":"120","num":120},
      {"path":"disp.fps","group":"disp","unit":"fps","value":"96","num":96},
      {"path":"disp.frame_us","group":"disp","unit":"us","value":"10417","num":10417}
    ],"map":{}}
    """
    let fpsStore = TelemetryStore(transport: FakeTransport(nodes: displayFpsJSON,
                                                           list: listJSON, mask: maskJSON))
    _ = await fpsStore.refreshOnce()
    checkClose("displayRefreshRate reads disp.panel.hz", fpsStore.displayRefreshRate(), 120)
    checkClose("presentedFPS reads disp.fps", fpsStore.presentedFPS(), 96)
    checkClose("displayFrameMs converts disp.frame_us", fpsStore.displayFrameMs(), 10.417)

    let fpsOnlyJSON = """
    {"ok":true,"platform":"dagu","nodes":[
      {"path":"disp.fps","group":"disp","unit":"fps","value":"96","num":96}
    ],"map":{}}
    """
    let fpsOnlyStore = TelemetryStore(transport: FakeTransport(nodes: fpsOnlyJSON,
                                                               list: listJSON, mask: maskJSON))
    _ = await fpsOnlyStore.refreshOnce()
    check("displayRefreshRate does not fall back to disp.fps", fpsOnlyStore.displayRefreshRate() == nil)

    let maskFailFake = FakeTransport(nodes: nodesJSON, list: listJSON, mask: maskJSON)
    maskFailFake.failMaskFetch = true
    let maskFailStore = TelemetryStore(transport: maskFailFake)
    let maskFailOnline = await maskFailStore.refreshOnce()
    check("nodes/list still online when GET /api/mask fails", maskFailOnline)
    check("masksLoaded false when GET /api/mask fails", !maskFailStore.masksLoaded)

    // ------------------------------------------------------------------ TelemetryStore: online
    print("== TelemetryStore: online / offline / mock ==")
    let fake = FakeTransport(nodes: nodesJSON, list: listJSON, mask: maskJSON)
    let store = TelemetryStore(transport: fake)
    check("store starts connecting", store.connection == .connecting)
    check("store masksLoaded starts false", !store.masksLoaded)
    checkEqual("store initial snapshot empty", store.snapshot.values.count, 0)
    checkEqual("store initial missing node shows em dash", store.text("gpu.freq_mhz"), "—")

    let online = await store.refreshOnce()
    check("online refresh succeeds", online)
    check("online state", store.connection == .online)
    checkEqual("online gpu.model", store.text("gpu.model"), "Adreno 650")
    checkEqual("online missing node shows em dash", store.text("does.not.exist"), "—")
    checkEqual("online catalog count", store.catalog.count, 3)
    checkEqual("online masks cpu", store.masks["cpu"] ?? -1, 3)
    check("online masksLoaded", store.masksLoaded)
    checkClose("online gpu temperature mC -> C", store.gpuTemperature(), 36)
    check("online lastSuccessAt set", store.lastSuccessAt != nil)
    check("online lastError cleared", store.lastError == nil)
    check("auto cpu DETAIL mask posted once", fake.posts.count == 1 && fake.posts[0].path == "/api/mask")
    if let body = fake.posts.first?.body,
       let raw = try? JSONSerialization.jsonObject(with: body),
       let object = raw as? [String: Any] {
        checkEqual("auto mask group", object["group"] as? String ?? "", "cpu")
        checkEqual("auto mask value", (object["mask"] as? NSNumber)?.intValue ?? -1, 3)
    } else {
        check("auto mask body decodes", false)
    }
    _ = await store.refreshOnce()
    check("auto cpu DETAIL mask not repeated", fake.posts.count == 1)

    let badNode = await store.postNode(path: "bad path", value: "1")
    if case .failure(.invalidBody) = badNode {
        check("postNode rejects invalid path before network", true)
    } else {
        check("postNode rejects invalid path before network", false)
    }
    check("invalid postNode does not hit transport", fake.posts.count == 1)

    // ------------------------------------------------------------------ TelemetryStore: offline
    fake.fail = true
    let offline = await store.refreshOnce()
    check("offline refresh returns false", !offline)
    check("offline state", store.connection == .offlineFallback)
    checkEqual("offline clears hardware snapshot", store.snapshot.values.count, 0)
    checkEqual("offline hardware value shows em dash", store.text("gpu.freq_mhz"), "—")
    check("offline records lastError", (store.lastError ?? "").contains("connection refused"))
    check("offline masksLoaded false", !store.masksLoaded)
    check("offline falls back to SystemProbe CPU load", store.cpuLoad(core: 0) != nil)
    check("offline SystemProbe memory still alive", store.system.memoryTotalBytes > 0)
    check("offline catalog retained", store.catalog.count == 3)

    fake.fail = false
    let reconnected = await store.refreshOnce()
    check("reconnect refresh succeeds", reconnected && store.connection == .online)
    check("reconnect masksLoaded", store.masksLoaded)
    check("reconnect re-arms auto cpu DETAIL mask", fake.posts.count == 2)

    // ------------------------------------------------------------------ TelemetryStore: mock switch
    let mockStore = TelemetryStore(transport: fake)
    mockStore.useMockData = true
    check("mock switch -> mock state", mockStore.connection == .mock)
    check("mock switch -> masksLoaded", mockStore.masksLoaded)
    checkEqual("mock switch -> catalog", mockStore.catalog.count, MockTelemetry.catalog.count)
    var mockCpuComplete = true
    for core in 0..<8 {
        if mockStore.number("cpu.\(core).freq_mhz") == nil
            || mockStore.number("cpu.\(core).busy_pct") == nil
            || mockStore.number("sensor.tsens.cpu\(core)") == nil {
            mockCpuComplete = false
        }
    }
    check("mock switch -> 8 CPU nodes", mockCpuComplete)
    checkEqual("mock switch -> gpu.model", mockStore.text("gpu.model"), "Adreno 650")
    checkEqual("mock switch -> gpu temperature", mockStore.gpuTemperature() ?? 0, MockTelemetry.snapshot(t: 0).number("sensor.tsens.gpu").map { $0 / 1000 } ?? -1)

    let tickBefore = mockStore.tick
    await mockStore.refreshNow()
    check("mock refresh advances tick", mockStore.tick > tickBefore)
    await mockStore.setMaskBit(group: "cpu", bit: 2, enabled: false)
    checkEqual("mock mask bit toggled off", mockStore.masks["cpu"] ?? -1, 1)
    let mockWrite = await mockStore.postNode(path: "test.rw", value: "7")
    if case .success = mockWrite {
        checkEqual("mock writable node updated", mockStore.text("test.rw"), "7")
    } else {
        check("mock writable node updated", false)
    }
    mockStore.useMockData = false
    check("mock switch off clears snapshot", mockStore.snapshot.values.isEmpty)
    check("mock switch off state", mockStore.connection == .connecting)
    check("mock switch off masksLoaded false", !mockStore.masksLoaded)
    checkEqual("mock switch off catalog empty", mockStore.catalog.count, 0)

    // ------------------------------------------------------------------ TelemetryStore: three-state mode
    print("== TelemetryStore: dual -> systemOnly -> dual / mock ==")
    let modeFake = FakeTransport(nodes: nodesJSON, list: listJSON, mask: maskJSON)
    let modeStore = TelemetryStore(transport: modeFake)
    check("mode starts dual", modeStore.mode == .dual && !modeStore.useMockData)
    let dualOnline = await modeStore.refreshOnce()
    check("dual refresh online", dualOnline && modeStore.connection == .online)
    check("dual online masksLoaded", modeStore.masksLoaded)
    check("dual poll fetched kernel nodes", modeFake.fetchCalls == 3)
    check("dual poll auto-armed cpu DETAIL once", modeFake.postAttempts == 1)

    // .dual -> .systemOnly: kernel state cleared, SystemProbe kept, transport untouched.
    modeStore.mode = .systemOnly
    check("systemOnly immediately sets state", modeStore.connection == .systemOnly)
    check("systemOnly clears kernel snapshot", modeStore.snapshot.values.isEmpty)
    check("systemOnly clears catalog", modeStore.catalog.isEmpty)
    check("systemOnly clears masks", modeStore.masks.isEmpty)
    check("systemOnly masksLoaded false", !modeStore.masksLoaded)
    check("systemOnly clears lastError", modeStore.lastError == nil)
    check("systemOnly clears value helper", modeStore.text("gpu.freq_mhz") == "—")
    check("systemOnly keeps SystemProbe memory", modeStore.system.memoryTotalBytes > 0)
    check("systemOnly keeps SystemProbe CPU loads",
          modeStore.system.coreCount > 0 && modeStore.system.cpuLoads.count == modeStore.system.coreCount)
    check("systemOnly cpuLoad falls back to Mach", modeStore.cpuLoad(core: 0) != nil)
    check("systemOnly sourceDescription", modeStore.sourceDescription.contains("仅系统"))
    let fetchAtSwitch = modeFake.fetchCalls
    let postAtSwitch = modeFake.postAttempts
    let systemOnlyRefresh = await modeStore.refreshOnce()
    check("systemOnly refresh never fetches",
          !systemOnlyRefresh && modeFake.fetchCalls == fetchAtSwitch)
    check("systemOnly refresh keeps SystemProbe",
          modeStore.cpuLoad(core: 0) != nil && modeStore.system.memoryTotalBytes > 0)
    await modeStore.refreshNow()
    check("systemOnly refreshNow never fetches", modeFake.fetchCalls == fetchAtSwitch)
    let nodeResult = await modeStore.postNode(path: "disp.bl.level", value: "1024")
    var nodeRejected = false
    if case .failure = nodeResult { nodeRejected = true }
    check("systemOnly postNode rejected before network",
          nodeRejected && modeFake.postAttempts == postAtSwitch)
    check("systemOnly postNode message",
          (modeStore.lastActionMessage ?? "").contains("当前为仅系统模式"))
    let maskResult = await modeStore.postMask(group: "gpu", mask: 1)
    var maskRejected = false
    if case .failure = maskResult { maskRejected = true }
    check("systemOnly postMask rejected before network",
          maskRejected && modeFake.postAttempts == postAtSwitch)
    check("systemOnly postMask message",
          (modeStore.lastActionMessage ?? "").contains("当前为仅系统模式"))
    await modeStore.setMaskBit(group: "cpu", bit: 2, enabled: true)
    check("systemOnly setMaskBit does not post",
          modeFake.postAttempts == postAtSwitch && modeStore.masks.isEmpty)

    // .systemOnly -> .dual: requests resume and cpu DETAIL is re-armed.
    modeStore.mode = .dual
    check("dual re-entry resets state",
          modeStore.connection == .connecting && !modeStore.useMockData)
    check("dual re-entry masksLoaded false", !modeStore.masksLoaded)
    let resumed = await modeStore.refreshOnce()
    check("dual re-entry fetches again", resumed && modeFake.fetchCalls > fetchAtSwitch)
    check("dual re-entry re-arms cpu DETAIL mask", modeFake.postAttempts == postAtSwitch + 1)
    check("dual re-entry online",
          modeStore.connection == .online && modeStore.text("gpu.model") == "Adreno 650")
    check("dual re-entry masksLoaded", modeStore.masksLoaded)
    if let body = modeFake.posts.last?.body,
       let raw = try? JSONSerialization.jsonObject(with: body),
       let object = raw as? [String: Any] {
        checkEqual("re-armed mask group", object["group"] as? String ?? "", "cpu")
        checkEqual("re-armed mask value", (object["mask"] as? NSNumber)?.intValue ?? -1, 3)
    } else {
        check("re-armed mask body decodes", false)
    }

    // .mock switch through `mode` and the compatibility `useMockData` property.
    modeStore.mode = .mock
    check("mode mock sets state", modeStore.connection == .mock && modeStore.useMockData)
    check("mode mock masksLoaded", modeStore.masksLoaded)
    check("mode mock fills snapshot", modeStore.text("gpu.model") == "Adreno 650")
    modeStore.mode = .dual
    check("mock -> dual clears snapshot",
          modeStore.snapshot.values.isEmpty && modeStore.connection == .connecting)
    check("mock -> dual masksLoaded false", !modeStore.masksLoaded)
    modeStore.useMockData = true
    check("useMockData true maps to mock",
          modeStore.mode == .mock && modeStore.connection == .mock)
    modeStore.useMockData = false
    check("useMockData false maps to dual",
          modeStore.mode == .dual && modeStore.connection == .connecting)
    modeStore.mode = .systemOnly
    modeStore.useMockData = false
    check("useMockData false keeps systemOnly", modeStore.mode == .systemOnly)

    // The systemOnly poll loop keeps sampling SystemProbe every second without any HTTP.
    let pollFake = FakeTransport(nodes: nodesJSON, list: listJSON, mask: maskJSON)
    let pollStore = TelemetryStore(transport: pollFake)
    pollStore.mode = .systemOnly
    pollStore.start()
    let tickAtStart = pollStore.tick
    try? await Task.sleep(nanoseconds: 1_250_000_000)
    pollStore.stop()
    check("systemOnly poll loop ticks every second", pollStore.tick > tickAtStart)
    check("systemOnly poll loop keeps SystemProbe",
          pollStore.cpuLoad(core: 0) != nil && pollStore.system.memoryTotalBytes > 0)
    check("systemOnly poll loop never fetches", pollFake.fetchCalls == 0)
    check("systemOnly poll loop never posts", pollFake.postAttempts == 0)

    // ------------------------------------------------------------------ TelemetryRefreshRate
    print("== TelemetryRefreshRate ==")
    checkEqual("refresh rate tiers", TelemetryRefreshRate.allCases.map { $0.rawValue },
               [1000, 500, 200, 100, 50])
    checkEqual("refresh rate hz mapping", TelemetryRefreshRate.allCases.map { $0.hz },
               [1, 2, 5, 10, 20])
    checkEqual("refresh rate short labels", TelemetryRefreshRate.allCases.map { $0.shortLabel },
               ["1s", "500ms", "200ms", "100ms", "50ms"])
    checkEqual("refresh rate menu labels", TelemetryRefreshRate.allCases.map { $0.menuLabel },
               ["1s (1Hz)", "500ms (2Hz)", "200ms (5Hz)", "100ms (10Hz)", "50ms (20Hz)"])
    checkEqual("refresh rate ids", TelemetryRefreshRate.allCases.map { $0.id }, [1000, 500, 200, 100, 50])
    checkEqual("refresh rate nanoseconds", TelemetryRefreshRate.allCases.map { $0.nanoseconds },
               [1_000_000_000, 500_000_000, 200_000_000, 100_000_000, 50_000_000])
    checkEqual("refresh rate persistence key", TelemetryRefreshRate.defaultsKey,
               "dagudiag.telemetry.refreshRateMs")
    checkEqual("refresh rate nearest 1000", TelemetryRefreshRate.nearest(ms: 1000), .ms1000)
    checkEqual("refresh rate nearest 480", TelemetryRefreshRate.nearest(ms: 480), .ms500)
    checkEqual("refresh rate nearest 150", TelemetryRefreshRate.nearest(ms: 150), .ms200)
    checkEqual("refresh rate nearest 75", TelemetryRefreshRate.nearest(ms: 75), .ms100)
    checkEqual("refresh rate nearest 30", TelemetryRefreshRate.nearest(ms: 30), .ms50)
    check("refresh rate codable roundtrip",
          TelemetryRefreshRate.allCases.allSatisfy {
              (try? JSONDecoder().decode(TelemetryRefreshRate.self,
                                         from: JSONEncoder().encode($0))) == $0
          })

    // Default init must not read the host's UserDefaults.standard (tests stay hermetic).
    let plainRateStore = TelemetryStore(
        transport: FakeTransport(nodes: nodesJSON, list: listJSON, mask: maskJSON))
    checkEqual("store default refresh rate is 1s", plainRateStore.refreshRate, .ms1000)

    // Persistence is opt-in or uses an injected suite.
    let rateSuite = "org.unixnu.dagudiag.telemetryrate.tests"
    if let rateDefaults = UserDefaults(suiteName: rateSuite) {
        rateDefaults.removePersistentDomain(forName: rateSuite)
        let persistedStore = TelemetryStore(
            transport: FakeTransport(nodes: nodesJSON, list: listJSON, mask: maskJSON),
            defaults: rateDefaults)
        persistedStore.refreshRate = .ms50
        checkEqual("store persists refresh rate",
                   rateDefaults.integer(forKey: TelemetryRefreshRate.defaultsKey), 50)
        let reloadedStore = TelemetryStore(
            transport: FakeTransport(nodes: nodesJSON, list: listJSON, mask: maskJSON),
            defaults: rateDefaults)
        checkEqual("store restores refresh rate", reloadedStore.refreshRate, .ms50)
        rateDefaults.removePersistentDomain(forName: rateSuite)
    } else {
        check("refresh rate test defaults suite", false)
    }

    // A 50 ms loop ticks at ~20 Hz and throttles /api/mask to the 10 s real-time window.
    let fastFake = FakeTransport(nodes: nodesJSON, list: listJSON, mask: maskJSON)
    let fastStore = TelemetryStore(transport: fastFake)
    fastStore.refreshRate = .ms50
    fastStore.start()
    try? await Task.sleep(nanoseconds: 500_000_000)
    fastStore.stop()
    check("50ms poll loop ticks at ~20 Hz", fastStore.tick >= 6)
    checkEqual("50ms loop syncs /api/mask once", fastFake.pathCalls["/api/mask"] ?? 0, 1)
    check("50ms loop keeps polling /api/nodes", (fastFake.pathCalls["/api/nodes"] ?? 0) >= 6)

    // Changing the tier while running cancels the old sleep and restarts with the new interval.
    let restartFake = FakeTransport(nodes: nodesJSON, list: listJSON, mask: maskJSON)
    let restartStore = TelemetryStore(transport: restartFake)
    restartStore.start()
    let ticksBeforeSwitch = restartStore.tick
    restartStore.refreshRate = .ms50
    try? await Task.sleep(nanoseconds: 350_000_000)
    restartStore.stop()
    check("rate change restarts polling immediately", restartStore.tick >= ticksBeforeSwitch + 4)

    // ------------------------------------------------------------------ OsdConfig
    print("== OsdConfig ==")
    let osdDefaults = OsdConfig()
    check("osd default disabled", !osdDefaults.enabled)
    checkEqual("osd default preset", osdDefaults.preset, .compact)
    checkEqual("osd preset titles", OsdPreset.allCases.map { $0.title }, ["极简", "紧凑", "完整"])
    checkEqual("osd preset raw values", OsdPreset.allCases.map { $0.rawValue },
               ["minimal", "compact", "standard"])
    checkEqual("osd preset cycle",
               [OsdPreset.minimal.next, OsdPreset.compact.next, OsdPreset.standard.next],
               [.compact, .standard, .minimal])
    checkClose("osd default scale is 1.25", osdDefaults.scale, 1.25)
    checkClose("osd default opacity", osdDefaults.opacity, 0.78)
    checkClose("osd default x", osdDefaults.x, 0.03)
    checkClose("osd default y", osdDefaults.y, 0.04)
    check("osd default flags",
          osdDefaults.followRotation && osdDefaults.refreshHz == 1
            && osdDefaults.showFps && osdDefaults.showCpu && osdDefaults.showGpu
            && osdDefaults.showVpu && osdDefaults.showPower && !osdDefaults.showMem
            && osdDefaults.notifyControlEnabled && !osdDefaults.macClickThrough)
    checkEqual("osd orientation raw values", OsdOrientation.allCases.map { $0.rawValue },
               ["p", "ud", "ll", "lr"])
    check("osd orientation parse", OsdOrientation.parse("ll") == .landscapeLeft
            && OsdOrientation.parse(" ud ") == .upsideDown
            && OsdOrientation.parse("landscapeRight") == .landscapeRight
            && OsdOrientation.parse("bogus") == nil)

    checkEqual("osd supported refresh tiers", OsdConfig.supportedRefreshHz, [1, 2, 5, 10, 20])
    let osdClampCases: [(Int, Int)] = [(0, 1), (1, 1), (2, 2), (3, 2), (4, 5), (5, 5), (7, 5),
                                        (8, 10), (10, 10), (14, 10), (15, 20), (20, 20), (60, 20)]
    for (raw, expected) in osdClampCases {
        checkEqual("osd clampRefreshHz \(raw) -> \(expected)", OsdConfig.clampRefreshHz(raw), expected)
    }
    checkEqual("osd clampRefreshHz double 7.4 -> 5", OsdConfig.clampRefreshHz(7.4), 5)
    checkEqual("osd clampRefreshHz double 7.5 -> 10", OsdConfig.clampRefreshHz(7.5), 10)
    checkEqual("osd refresh labels", OsdConfig.supportedRefreshHz.map { OsdConfig.refreshIntervalLabel(forHz: $0) },
               ["1s", "500ms", "200ms", "100ms", "50ms"])
    for hz in [5, 10, 20] {
        let decodedHz = try JSONDecoder().decode(
            OsdConfig.self, from: Data("{\"refreshHz\":\(hz)}".utf8))
        checkEqual("osd decode keeps refreshHz \(hz) without clamping", decodedHz.refreshHz, hz)
    }

    var osdClamped = OsdConfig(scale: 9, opacity: 0.1, x: -3, y: 7, refreshHz: 9)
    checkClose("osd init clamps scale high", osdClamped.scale, 2.0)
    checkClose("osd init clamps opacity low", osdClamped.opacity, 0.30)
    checkClose("osd init clamps x low", osdClamped.x, 0)
    checkClose("osd init clamps y high", osdClamped.y, 1)
    checkEqual("osd init snaps refreshHz 9 -> 10", osdClamped.refreshHz, 10)
    osdClamped.scale = 0.1
    osdClamped.opacity = 5
    osdClamped.x = 4
    osdClamped.y = -2
    osdClamped.refreshHz = 0
    checkClose("osd property clamps scale low", osdClamped.scale, 0.75)
    checkClose("osd property clamps opacity high", osdClamped.opacity, 0.95)
    checkClose("osd property clamps x high", osdClamped.x, 1)
    checkClose("osd property clamps y low", osdClamped.y, 0)
    checkEqual("osd property clamps refreshHz low", osdClamped.refreshHz, 1)

    let osdOriginal = OsdConfig(enabled: true, preset: .standard, scale: 1.5, opacity: 0.5,
                                x: 0.4, y: 0.6, followRotation: false, refreshHz: 2,
                                showFps: true, showCpu: false, showGpu: true, showVpu: false,
                                showPower: true, showMem: true, notifyControlEnabled: false,
                                macClickThrough: true)
    let osdEncoded = try JSONEncoder().encode(osdOriginal)
    let osdDecoded = try JSONDecoder().decode(OsdConfig.self, from: osdEncoded)
    check("osd codable roundtrip", osdDecoded == osdOriginal)
    if let object = (try? JSONSerialization.jsonObject(with: osdEncoded)) as? [String: Any] {
        checkEqual("osd json key set",
                   Set(object.keys),
                   Set(["enabled", "preset", "scale", "opacity", "x", "y", "followRotation", "refreshHz",
                        "showFps", "showCpu", "showGpu", "showVpu", "showPower", "showMem",
                        "notifyControlEnabled", "macClickThrough"]))
        checkEqual("osd json preset string", object["preset"] as? String ?? "", "standard")
        checkEqual("osd json refreshHz int", (object["refreshHz"] as? NSNumber)?.intValue ?? -1, 2)
    } else {
        check("osd json object decodes", false)
    }
    let osdPartial = try JSONDecoder().decode(
        OsdConfig.self,
        from: Data("{\"enabled\":true,\"preset\":\"minimal\",\"scale\":99,\"opacity\":0.01,\"refreshHz\":5}".utf8))
    check("osd decode missing keys keeps defaults",
          osdPartial.enabled && osdPartial.preset == .minimal && osdPartial.followRotation
            && osdPartial.showFps && !osdPartial.showMem && osdPartial.notifyControlEnabled
            && !osdPartial.macClickThrough)
    checkClose("osd decode clamps scale", osdPartial.scale, 2.0)
    checkClose("osd decode clamps opacity", osdPartial.opacity, 0.30)
    checkEqual("osd decode keeps refreshHz 5", osdPartial.refreshHz, 5)

    // Local persistence + notification-action fallback (no engine running).
    let osdSuite = "org.unixnu.dagudiag.osd.tests"
    if let testDefaults = UserDefaults(suiteName: osdSuite) {
        testDefaults.removePersistentDomain(forName: osdSuite)
        check("osd store empty initially", OsdConfigStore.load(from: testDefaults) == nil)
        var stored = OsdConfig()
        stored.enabled = true
        stored.preset = .standard
        OsdConfigStore.save(stored, to: testDefaults)
        check("osd store roundtrip", OsdConfigStore.load(from: testDefaults) == stored)
        let cycled = OsdConfigStore.applyNotificationAction(OsdNotificationContract.cyclePresetAction,
                                                            to: testDefaults)
        check("osd store cycle action",
              cycled.preset == .minimal && OsdConfigStore.load(from: testDefaults)?.preset == .minimal)
        let closed = OsdConfigStore.applyNotificationAction(OsdNotificationContract.toggleAction,
                                                            to: testDefaults)
        check("osd store toggle action",
              !closed.enabled && OsdConfigStore.load(from: testDefaults)?.enabled == false)
        testDefaults.removePersistentDomain(forName: osdSuite)
    } else {
        check("osd store test defaults suite", false)
    }

    // ------------------------------------------------------------------ OsdLayoutMath
    print("== OsdLayoutMath ==")
    let topLeft = OsdConfig(x: 0, y: 0)
    let pTL = OsdLayoutMath.computePhysicalPlacement(physicalWidth: 1600, physicalHeight: 2560,
                                                     boxWidth: 300, boxHeight: 100,
                                                     config: topLeft, orientation: .portrait)
    checkClose("p x0 centerX = 28 + 150", pTL.centerX, 178)
    checkClose("p y0 centerY = 52 + 50", pTL.centerY, 102)
    checkClose("p angle 0", pTL.rotationRadians, 0)
    checkClose("p logical width", pTL.logicalScreenWidth, 1600)
    checkClose("p logical height", pTL.logicalScreenHeight, 2560)

    let udTL = OsdLayoutMath.computePhysicalPlacement(physicalWidth: 1600, physicalHeight: 2560,
                                                      boxWidth: 300, boxHeight: 100,
                                                      config: topLeft, orientation: .upsideDown)
    checkClose("ud x0 centerX = W - 178", udTL.centerX, 1422)
    checkClose("ud y0 centerY = H - 102", udTL.centerY, 2458)
    checkClose("ud angle pi", udTL.rotationRadians, Double.pi)
    checkClose("ud logical width", udTL.logicalScreenWidth, 1600)

    let llTL = OsdLayoutMath.computePhysicalPlacement(physicalWidth: 1600, physicalHeight: 2560,
                                                      boxWidth: 300, boxHeight: 100,
                                                      config: topLeft, orientation: .landscapeLeft)
    checkClose("ll x0 centerX = W - 102", llTL.centerX, 1498)
    checkClose("ll y0 centerY = 178", llTL.centerY, 178)
    checkClose("ll angle +pi/2", llTL.rotationRadians, Double.pi / 2)
    checkClose("ll logical width = H", llTL.logicalScreenWidth, 2560)
    checkClose("ll logical height = W", llTL.logicalScreenHeight, 1600)

    let lrTL = OsdLayoutMath.computePhysicalPlacement(physicalWidth: 1600, physicalHeight: 2560,
                                                      boxWidth: 300, boxHeight: 100,
                                                      config: topLeft, orientation: .landscapeRight)
    checkClose("lr x0 centerX = 102", lrTL.centerX, 102)
    checkClose("lr y0 centerY = H - 178", lrTL.centerY, 2382)
    checkClose("lr angle -pi/2", lrTL.rotationRadians, -Double.pi / 2)

    let bottomRight = OsdConfig(x: 1, y: 1)
    let pBR = OsdLayoutMath.computePhysicalPlacement(physicalWidth: 1600, physicalHeight: 2560,
                                                     boxWidth: 300, boxHeight: 100,
                                                     config: bottomRight, orientation: .portrait)
    checkClose("p x1 centerX", pBR.centerX, 1422)
    checkClose("p y1 centerY", pBR.centerY, 2474)
    let udBR = OsdLayoutMath.computePhysicalPlacement(physicalWidth: 1600, physicalHeight: 2560,
                                                      boxWidth: 300, boxHeight: 100,
                                                      config: bottomRight, orientation: .upsideDown)
    checkClose("ud x1 centerX", udBR.centerX, 178)
    checkClose("ud y1 centerY", udBR.centerY, 86)
    let llBR = OsdLayoutMath.computePhysicalPlacement(physicalWidth: 1600, physicalHeight: 2560,
                                                      boxWidth: 300, boxHeight: 100,
                                                      config: bottomRight, orientation: .landscapeLeft)
    checkClose("ll x1 centerX", llBR.centerX, 86)
    checkClose("ll y1 centerY", llBR.centerY, 2382)
    let lrBR = OsdLayoutMath.computePhysicalPlacement(physicalWidth: 1600, physicalHeight: 2560,
                                                      boxWidth: 300, boxHeight: 100,
                                                      config: bottomRight, orientation: .landscapeRight)
    checkClose("lr x1 centerX", lrBR.centerX, 1514)
    checkClose("lr y1 centerY", lrBR.centerY, 178)

    let centerConfig = OsdConfig(x: 0.5, y: 0.5)
    let pC = OsdLayoutMath.computePhysicalPlacement(physicalWidth: 1600, physicalHeight: 2560,
                                                    boxWidth: 300, boxHeight: 100,
                                                    config: centerConfig, orientation: .portrait)
    checkClose("p center x", pC.centerX, 800)
    checkClose("p center y", pC.centerY, 1288)
    let llC = OsdLayoutMath.computePhysicalPlacement(physicalWidth: 1600, physicalHeight: 2560,
                                                     boxWidth: 300, boxHeight: 100,
                                                     config: centerConfig, orientation: .landscapeLeft)
    checkClose("ll center x = W - lcy", llC.centerX, 792)
    checkClose("ll center y = lcx", llC.centerY, 1280)
    let lrC = OsdLayoutMath.computePhysicalPlacement(physicalWidth: 1600, physicalHeight: 2560,
                                                     boxWidth: 300, boxHeight: 100,
                                                     config: centerConfig, orientation: .landscapeRight)
    checkClose("lr center x = lcy", lrC.centerX, 808)
    checkClose("lr center y = H - lcx", lrC.centerY, 1280)

    // Vertical card geometry — every number mirrors osd-daemon-mm's PresetMetricsFor.
    let minGeo = OsdLayoutMath.cardGeometry(for: .minimal)
    checkClose("minimal card width", minGeo.width, 132)
    checkClose("minimal rowHeight", minGeo.rowHeight, 20)
    checkClose("minimal rowGap", minGeo.rowGap, 2)
    checkClose("minimal padX", minGeo.padX, 10)
    checkClose("minimal padY", minGeo.padY, 7)
    checkClose("minimal fontSize", minGeo.fontSize, 11.5)
    checkClose("minimal cornerRadius", minGeo.cornerRadius, 10)
    let comGeo = OsdLayoutMath.cardGeometry(for: .compact)
    checkClose("compact card width", comGeo.width, 212)
    checkClose("compact rowHeight", comGeo.rowHeight, 22)
    checkClose("compact rowGap", comGeo.rowGap, 3)
    checkClose("compact padX", comGeo.padX, 11)
    checkClose("compact padY", comGeo.padY, 8)
    checkClose("compact fontSize", comGeo.fontSize, 12.0)
    checkClose("compact cornerRadius", comGeo.cornerRadius, 11)
    let stdGeo = OsdLayoutMath.cardGeometry(for: .standard)
    checkClose("standard card width", stdGeo.width, 296)
    checkClose("standard rowHeight", stdGeo.rowHeight, 22)
    checkClose("standard rowGap", stdGeo.rowGap, 3)
    checkClose("standard padX", stdGeo.padX, 11)
    checkClose("standard padY", stdGeo.padY, 8)
    checkClose("standard fontSize", stdGeo.fontSize, 11.5)
    checkClose("standard cornerRadius", stdGeo.cornerRadius, 12)
    let minBox5 = OsdLayoutMath.boxSize(for: .minimal, rowCount: 5)
    checkClose("minimal 5-row width", minBox5.width, 132)
    checkClose("minimal 5-row height = 7*2+5*20+4*2", minBox5.height, 122)
    let comBox5 = OsdLayoutMath.boxSize(for: .compact, rowCount: 5)
    checkClose("compact 5-row width", comBox5.width, 212)
    checkClose("compact 5-row height = 8*2+5*22+4*3", comBox5.height, 138)
    let comBox6 = OsdLayoutMath.boxSize(for: .compact, rowCount: 6)
    checkClose("compact 6-row height = 8*2+6*22+5*3", comBox6.height, 163)
    let stdBox5 = OsdLayoutMath.boxSize(for: .standard, rowCount: 5)
    checkClose("standard 5-row width", stdBox5.width, 296)
    checkClose("standard 5-row height = 8*2+5*22+4*3", stdBox5.height, 138)
    let comBoxOne = OsdLayoutMath.boxSize(for: .compact, rowCount: 0)
    checkClose("boxSize clamps row count to 1", comBoxOne.height, 38)
    let comBase = OsdLayoutMath.baseBoxSize(for: .compact)
    checkClose("baseBoxSize default 5 rows width", comBase.width, 212)
    checkClose("baseBoxSize default 5 rows height", comBase.height, 138)
    let stdHeight7 = stdGeo.height(rowCount: 7)
    checkClose("geometry height 7 rows", stdHeight7, 188.0)

    var inverseConfig = OsdConfig()
    inverseConfig.x = 0.37
    inverseConfig.y = 0.62
    let inverseLogical = OsdLayoutMath.logicalPlacement(physicalWidth: 1600, physicalHeight: 2560,
                                                        boxWidth: 300, boxHeight: 100,
                                                        config: inverseConfig, orientation: .landscapeLeft)
    let inverseBack = OsdLayoutMath.normalizedPosition(logicalCenterX: inverseLogical.centerX,
                                                       logicalCenterY: inverseLogical.centerY,
                                                       physicalWidth: 1600, physicalHeight: 2560,
                                                       boxWidth: 300, boxHeight: 100,
                                                       orientation: .landscapeLeft)
    checkClose("normalizedPosition inverse x", inverseBack.x, 0.37, tolerance: 1e-9)
    checkClose("normalizedPosition inverse y", inverseBack.y, 0.62, tolerance: 1e-9)
    let outOfRange = OsdLayoutMath.normalizedPosition(logicalCenterX: -1000, logicalCenterY: 99999,
                                                      physicalWidth: 1600, physicalHeight: 2560,
                                                      boxWidth: 300, boxHeight: 100,
                                                      orientation: .portrait)
    check("normalizedPosition clamps to 0...1",
          outOfRange.x == 0 && outOfRange.y == 1)

    // ------------------------------------------------------------------ OsdSummaryFormatter (vertical rows)
    print("== OsdSummaryFormatter ==")
    let gib = 1_073_741_824.0
    let osdSnapshot = NodeSnapshot(values: [
        "disp.fps": "120", "disp.frame_us": "8300",
        "cpu.0.freq_mhz": "1800", "cpu.1.freq_mhz": "2400", "cpu.2.freq_mhz": "1200",
        "cpu.0.busy_pct": "40", "cpu.1.busy_pct": "44",
        "sensor.tsens.cpu0": "44000", "sensor.tsens.cpu1": "43000",
        "gpu.freq_mhz": "600", "sensor.tsens.gpu": "60000",
        "vpu.freq_mhz": "400", "sensor.tsens.video": "49000",
        "power.battery.soc": "80", "power.battery.voltage_mv": "4000",
        "power.battery.current_ma": "1000",
    ])
    let osdMetrics = OsdSystemMetrics(cpuLoad: 50, memoryUsedBytes: 3.2 * gib,
                                      memoryTotalBytes: 6.0 * gib)

    var compactConfig = OsdConfig(preset: .compact)
    compactConfig.showMem = true
    let compactSummary = OsdSummaryFormatter.formatLines(config: compactConfig,
                                                         snapshot: osdSnapshot,
                                                         systemMetrics: osdMetrics)
    checkEqual("compact vertical rows", compactSummary.rows, [
        OsdMetricRow(tag: "FPS", value: "120 fps · 8.3ms", level: .normal),
        OsdMetricRow(tag: "CPU", value: "2400MHz · 44°C", level: .normal),
        OsdMetricRow(tag: "GPU", value: "600MHz · 60°C", level: .normal),
        OsdMetricRow(tag: "VPU", value: "400MHz · 49°C", level: .normal),
        OsdMetricRow(tag: "PWR", value: "80% · +4.0W", level: .normal),
        OsdMetricRow(tag: "MEM", value: "3.2 / 6.0 GiB", level: .normal),
    ])
    checkEqual("compact legacy lines", compactSummary.lines, [
        "FPS 120 fps · 8.3ms", "CPU 2400MHz · 44°C", "GPU 600MHz · 60°C",
        "VPU 400MHz · 49°C", "PWR 80% · +4.0W", "MEM 3.2 / 6.0 GiB",
    ])
    checkEqual("compact notification line", compactSummary.notificationText,
               "FPS 120 fps · 8.3ms · CPU 2400MHz · 44°C · GPU 600MHz · 60°C · VPU 400MHz · 49°C · PWR 80% · +4.0W · MEM 3.2 / 6.0 GiB")
    checkEqual("compact normal color", compactSummary.colorLevel, .normal)
    checkEqual("summary placeholder row", OsdSummary.placeholder.rows,
               [OsdMetricRow(tag: "OSD", value: "--", level: .normal)])

    var standardConfig = OsdConfig(preset: .standard)
    standardConfig.showMem = true
    let standardSummary = OsdSummaryFormatter.formatLines(config: standardConfig,
                                                          snapshot: osdSnapshot,
                                                          systemMetrics: osdMetrics)
    // `.standard` replaces the single CPU row with the 2×4 core grid: 4 CPU rows + 5 other rows.
    checkEqual("standard row count includes 4 CPU core rows", standardSummary.rows.count, 9)
    checkEqual("standard CPU block tags",
               standardSummary.rows[1...4].map { $0.tag }, ["CPU", "", "", ""])
    checkEqual("standard non-CPU rows", [standardSummary.rows[0]] + Array(standardSummary.rows[5...8]), [
        OsdMetricRow(tag: "FPS", value: "120 fps · 8.3ms", level: .normal),
        OsdMetricRow(tag: "GPU", value: "600MHz · 60°C", level: .normal),
        OsdMetricRow(tag: "VPU", value: "400MHz · 49°C", level: .normal),
        OsdMetricRow(tag: "PWR", value: "80% · +4.0W", level: .normal),
        OsdMetricRow(tag: "MEM", value: "3.2 / 6.0 GiB", level: .normal),
    ])
    checkEqual("standard CPU row 0 compat value",
               standardSummary.rows[1].value, "C0 1800MHz 44°C | C4 --")
    checkEqual("standard CPU row 1 compat value",
               standardSummary.rows[2].value, "C1 2400MHz 43°C | C5 --")
    checkEqual("standard CPU row 2 compat value",
               standardSummary.rows[3].value, "C2 1200MHz | C6 --")
    checkEqual("standard CPU row 3 compat value",
               standardSummary.rows[4].value, "C3 -- | C7 --")

    var minimalConfig = OsdConfig(preset: .minimal)
    minimalConfig.showMem = true
    let minimalSummary = OsdSummaryFormatter.formatLines(config: minimalConfig,
                                                         snapshot: osdSnapshot,
                                                         systemMetrics: osdMetrics)
    checkEqual("minimal vertical rows", minimalSummary.rows, [
        OsdMetricRow(tag: "FPS", value: "120", level: .normal),
        OsdMetricRow(tag: "CPU", value: "2400MHz", level: .normal),
        OsdMetricRow(tag: "GPU", value: "600MHz", level: .normal),
        OsdMetricRow(tag: "VPU", value: "400MHz", level: .normal),
        OsdMetricRow(tag: "PWR", value: "+4.0W", level: .normal),
        OsdMetricRow(tag: "MEM", value: "3.2G", level: .normal),
    ])

    // MEM: system/Mach used+total GiB is the primary truth (same as the system-side OSD).
    checkEqual("compact MEM from system metrics", compactSummary.rows.last?.value, "3.2 / 6.0 GiB")
    checkEqual("standard MEM from system metrics", standardSummary.rows.last?.value, "3.2 / 6.0 GiB")
    checkEqual("minimal MEM from system metrics", minimalSummary.rows.last?.value, "3.2G")
    // MEM kernel-node fallback: used = wired_kb / 1048576, total = used + free_kb / 1048576.
    var memCompact = OsdConfig(preset: .compact)
    memCompact.showMem = true
    let kernelMemSnapshot = NodeSnapshot(values: ["mem.free_kb": "2097152", "mem.wired_kb": "3145728"])
    let kernelMem = OsdSummaryFormatter.formatLines(config: memCompact,
                                                    snapshot: kernelMemSnapshot,
                                                    systemMetrics: OsdSystemMetrics())
    checkEqual("kernel MEM wired+free -> 3.0 / 5.0 GiB",
               kernelMem.rows.first(where: { $0.tag == "MEM" })?.value, "3.0 / 5.0 GiB")
    let freeOnlySnapshot = NodeSnapshot(values: ["mem.free_kb": "2097152"])
    let memFreeFallback = OsdSummaryFormatter.formatLines(
        config: memCompact, snapshot: freeOnlySnapshot,
        systemMetrics: OsdSystemMetrics(memoryTotalBytes: 8 * gib))
    checkEqual("kernel MEM total+free -> 6.0 / 8.0 GiB",
               memFreeFallback.rows.first(where: { $0.tag == "MEM" })?.value, "6.0 / 8.0 GiB")
    let memPreferred = OsdSummaryFormatter.formatLines(config: memCompact,
                                                       snapshot: kernelMemSnapshot,
                                                       systemMetrics: osdMetrics)
    checkEqual("system metrics win over kernel MEM nodes",
               memPreferred.rows.first(where: { $0.tag == "MEM" })?.value, "3.2 / 6.0 GiB")
    let memNoData = OsdSummaryFormatter.formatLines(config: memCompact, snapshot: .empty,
                                                    systemMetrics: OsdSystemMetrics())
    checkEqual("MEM without any source shows --",
               memNoData.rows.first(where: { $0.tag == "MEM" })?.value, "--")
    var memStandard = OsdConfig(preset: .standard)
    memStandard.showMem = true
    let memKernelStandard = OsdSummaryFormatter.formatLines(config: memStandard,
                                                            snapshot: kernelMemSnapshot,
                                                            systemMetrics: OsdSystemMetrics())
    checkEqual("standard kernel MEM -> 3.0 / 5.0 GiB",
               memKernelStandard.rows.first(where: { $0.tag == "MEM" })?.value, "3.0 / 5.0 GiB")
    checkEqual("kernel MEM default rows count", kernelMem.rows.count, 6)
    checkEqual("default compact rows count", compactSummary.rows.count, 6)
    var noMemCompact = OsdConfig(preset: .compact)
    let fiveRowSummary = OsdSummaryFormatter.formatLines(config: noMemCompact,
                                                         snapshot: osdSnapshot,
                                                         systemMetrics: osdMetrics)
    checkEqual("compact default is 5 rows (no MEM)", fiveRowSummary.rows.count, 5)
    checkEqual("compact default omits MEM", fiveRowSummary.rows.last?.tag, "PWR")
    noMemCompact.showMem = true
    checkEqual("compact with MEM", OsdSummaryFormatter.formatLines(config: noMemCompact,
                                                                   snapshot: osdSnapshot,
                                                                   systemMetrics: osdMetrics).rows.count, 6)

    // CPU: kernel mode = highest freq (always MHz) + highest tsens; SystemProbe load only without kernel nodes.
    let cpuKernel = OsdSummaryFormatter.formatLines(
        config: OsdConfig(preset: .minimal),
        snapshot: NodeSnapshot(values: ["cpu.0.freq_mhz": "800", "cpu.1.freq_mhz": "1800",
                                        "sensor.tsens.cpu0": "44000", "sensor.tsens.cpu1": "63000"]))
    checkEqual("minimal CPU prefers freq in kernel mode",
               cpuKernel.rows.first(where: { $0.tag == "CPU" })?.value, "1800MHz")
    checkEqual("minimal CPU level still follows temp",
               cpuKernel.rows.first(where: { $0.tag == "CPU" })?.level, .normal)
    let cpuTempOnly = OsdSummaryFormatter.formatLines(
        config: OsdConfig(preset: .minimal),
        snapshot: NodeSnapshot(values: ["sensor.tsens.cpu0": "63000"]))
    checkEqual("minimal CPU temp fallback without freq",
               cpuTempOnly.rows.first(where: { $0.tag == "CPU" })?.value, "63°C")
    let cpuGHz = OsdSummaryFormatter.formatLines(
        config: OsdConfig(preset: .compact),
        snapshot: NodeSnapshot(values: ["cpu.0.freq_mhz": "800"]))
    checkEqual("CPU below 1 GHz uses MHz", cpuGHz.rows.first(where: { $0.tag == "CPU" })?.value, "800MHz")
    let cpuLoadIgnored = OsdSummaryFormatter.formatLines(
        config: OsdConfig(preset: .compact),
        snapshot: NodeSnapshot(values: ["cpu.0.freq_mhz": "2400"]),
        systemMetrics: OsdSystemMetrics(cpuLoad: 95))
    checkEqual("CPU kernel mode ignores SystemProbe load",
               cpuLoadIgnored.rows.first(where: { $0.tag == "CPU" })?.value, "2400MHz")
    checkEqual("CPU kernel mode load 95 is not critical", cpuLoadIgnored.colorLevel, .normal)

    let systemFallback = OsdSummaryFormatter.formatLines(config: OsdConfig(),
                                                         snapshot: .empty,
                                                         systemMetrics: OsdSystemMetrics(cpuLoad: 50))
    checkEqual("system cpu fallback rows", systemFallback.rows, [
        OsdMetricRow(tag: "FPS", value: "--", level: .normal),
        OsdMetricRow(tag: "CPU", value: "50%", level: .normal),
        OsdMetricRow(tag: "GPU", value: "--", level: .normal),
        OsdMetricRow(tag: "VPU", value: "--", level: .normal),
        OsdMetricRow(tag: "PWR", value: "--", level: .normal),
    ])
    let warmCPU = OsdSummaryFormatter.formatLines(config: OsdConfig(), snapshot: .empty,
                                                  systemMetrics: OsdSystemMetrics(cpuLoad: 70))
    checkEqual("cpu load 70 warning row", warmCPU.rows.first(where: { $0.tag == "CPU" })?.level, .warning)
    checkEqual("cpu load 70 warning summary", warmCPU.colorLevel, .warning)
    let hotCPU = OsdSummaryFormatter.formatLines(config: OsdConfig(), snapshot: .empty,
                                                 systemMetrics: OsdSystemMetrics(cpuLoad: 90))
    checkEqual("cpu load 90 critical row", hotCPU.rows.first(where: { $0.tag == "CPU" })?.level, .critical)
    checkEqual("cpu load 90 critical summary", hotCPU.colorLevel, .critical)

    // GPU / VPU / PWR / FPS semantics.
    let hotGPU = OsdSummaryFormatter.formatLines(config: OsdConfig(),
                                                 snapshot: NodeSnapshot(values: ["sensor.tsens.gpu": "85000"]))
    checkEqual("gpu temp 85 critical row", hotGPU.rows.first(where: { $0.tag == "GPU" })?.level, .critical)
    checkEqual("gpu temp 85 critical summary", hotGPU.colorLevel, .critical)
    checkEqual("gpu temp 85 compact value", hotGPU.rows.first(where: { $0.tag == "GPU" })?.value, "85°C")
    let warmGPU = OsdSummaryFormatter.formatLines(config: OsdConfig(),
                                                  snapshot: NodeSnapshot(values: ["gpu.freq_mhz": "600",
                                                                                  "sensor.tsens.gpu": "70000"]))
    checkEqual("gpu temp 70 warning row", warmGPU.rows.first(where: { $0.tag == "GPU" })?.level, .warning)
    checkEqual("gpu compact freq+temp", warmGPU.rows.first(where: { $0.tag == "GPU" })?.value, "600MHz · 70°C")

    let vpuVideo = OsdSummaryFormatter.formatLines(
        config: OsdConfig(preset: .compact),
        snapshot: NodeSnapshot(values: ["video.freq_mhz": "400", "sensor.tsens.video": "49000"]))
    checkEqual("VPU falls back to video.freq_mhz",
               vpuVideo.rows.first(where: { $0.tag == "VPU" })?.value, "400MHz · 49°C")
    let vpuMinimal = OsdSummaryFormatter.formatLines(
        config: OsdConfig(preset: .minimal),
        snapshot: NodeSnapshot(values: ["sensor.tsens.video": "49000"]))
    checkEqual("VPU minimal temp fallback", vpuMinimal.rows.first(where: { $0.tag == "VPU" })?.value, "49°C")

    let powerFallback = OsdSummaryFormatter.formatLines(
        config: OsdConfig(preset: .compact), snapshot: .empty,
        systemMetrics: OsdSystemMetrics(batteryPercent: 75))
    checkEqual("PWR battery system fallback",
               powerFallback.rows.first(where: { $0.tag == "PWR" })?.value, "75%")
    let negativeCurrent = OsdSummaryFormatter.formatLines(
        config: OsdConfig(preset: .compact),
        snapshot: NodeSnapshot(values: ["power.battery.soc": "80",
                                        "power.battery.voltage_mv": "4000",
                                        "power.battery.current_ma": "-1000"]))
    checkEqual("PWR negative current keeps discharge minus sign",
               negativeCurrent.rows.first(where: { $0.tag == "PWR" })?.value, "80% · -4.0W")
    let cpSnap = NodeSnapshot(values: ["power.battery.soc": "73",
                                       "power.battery.voltage_mv": "4419",
                                       "power.battery.current_ma": "3655",
                                       "power.cp.active": "2",
                                       "power.cp.input_mw": "28000"])
    let cpCompact = OsdSummaryFormatter.formatLines(config: OsdConfig(preset: .compact),
                                                    snapshot: cpSnap)
    checkEqual("PWR compact shows net charge + CP input",
               cpCompact.rows.first(where: { $0.tag == "PWR" })?.value, "73% · +16.2W (28W)")
    let cpStandard = OsdSummaryFormatter.formatLines(config: OsdConfig(preset: .standard),
                                                     snapshot: cpSnap)
    checkEqual("PWR standard shows net charge + IN W",
               cpStandard.rows.first(where: { $0.tag == "PWR" })?.value, "73% · +16.2W · IN 28.0W")

    let panelHz = OsdSummaryFormatter.formatLines(
        config: OsdConfig(preset: .compact),
        snapshot: NodeSnapshot(values: ["disp.panel.hz": "90"]))
    checkEqual("FPS falls back to disp.panel.hz",
               panelHz.rows.first(where: { $0.tag == "FPS" })?.value, "90 fps")
    let standardNoFrame = OsdSummaryFormatter.formatLines(
        config: OsdConfig(preset: .standard),
        snapshot: NodeSnapshot(values: ["disp.fps": "120"]))
    checkEqual("standard FPS without frame",
               standardNoFrame.rows.first(where: { $0.tag == "FPS" })?.value, "120 fps")
    let fpsCritical = OsdSummaryFormatter.formatLines(
        config: OsdConfig(), snapshot: NodeSnapshot(values: ["disp.fps": "30"]))
    checkEqual("fps 30 critical row", fpsCritical.rows.first?.level, .critical)
    let fpsWarning = OsdSummaryFormatter.formatLines(
        config: OsdConfig(), snapshot: NodeSnapshot(values: ["disp.fps": "50"]))
    checkEqual("fps 50 warning row", fpsWarning.rows.first?.level, .warning)
    let fpsNormal = OsdSummaryFormatter.formatLines(
        config: OsdConfig(), snapshot: NodeSnapshot(values: ["disp.fps": "120"]))
    checkEqual("fps 120 normal row", fpsNormal.rows.first?.level, .normal)

    var hideCPU = OsdConfig()
    hideCPU.showCpu = false
    let hiddenCPU = OsdSummaryFormatter.formatLines(config: hideCPU, snapshot: .empty,
                                                    systemMetrics: OsdSystemMetrics(cpuLoad: 95))
    checkEqual("hidden cpu metric ignored for color", hiddenCPU.colorLevel, .normal)
    check("hidden cpu metric omits CPU row", !hiddenCPU.rows.contains(where: { $0.tag == "CPU" }))

    var allOff = OsdConfig()
    allOff.showFps = false
    allOff.showCpu = false
    allOff.showGpu = false
    allOff.showVpu = false
    allOff.showPower = false
    allOff.showMem = false
    let allOffSummary = OsdSummaryFormatter.formatLines(config: allOff,
                                                        snapshot: osdSnapshot,
                                                        systemMetrics: osdMetrics)
    checkEqual("all metrics off -> OSD -- row", allOffSummary.rows,
               [OsdMetricRow(tag: "OSD", value: "--", level: .normal)])
    checkEqual("all metrics off placeholder lines", allOffSummary.lines, ["OSD --"])
    checkEqual("all metrics off notification text", allOffSummary.notificationText, "OSD --")

    checkEqual("subtitle default", OsdSummaryFormatter.subtitle(config: OsdConfig()), "紧凑 · 1.25x")
    var subtitleConfig = OsdConfig()
    subtitleConfig.preset = .standard
    subtitleConfig.scale = 2.0
    checkEqual("subtitle standard 2x", OsdSummaryFormatter.subtitle(config: subtitleConfig), "完整 · 2x")
    checkEqual("scaleText 0.75", OsdSummaryFormatter.scaleText(0.75), "0.75")
    checkEqual("scaleText 1.5", OsdSummaryFormatter.scaleText(1.5), "1.5")
    checkEqual("palette label FPS", OsdPalette.label(for: "FPS"), OsdRGB(red: 0.50, green: 1.00, blue: 0.64))
    checkEqual("palette label CPU", OsdPalette.label(for: "CPU"), OsdRGB(red: 0.48, green: 0.90, blue: 1.00))
    checkEqual("palette value warning", OsdPalette.value(for: .warning), OsdRGB(red: 1.00, green: 0.72, blue: 0.22))
    checkEqual("palette value critical", OsdPalette.value(for: .critical), OsdRGB(red: 1.00, green: 0.34, blue: 0.34))
    checkEqual("palette border", OsdPalette.border, OsdRGB(red: 0.45, green: 1.0, blue: 0.62, alpha: 0.80))

    // ------------------------------------------------------------------ OSD unified MHz, three-tier text, 2×4 CPU grid
    print("== Osd unified MHz + 3-tier text + core grid ==")

    // Unified MHz: 2419 / 587 / 366 must stay MHz in every preset (no G/M abbreviation).
    let mhzSnapshot = NodeSnapshot(values: [
        "cpu.0.freq_mhz": "2419", "sensor.tsens.cpu0": "44000",
        "gpu.freq_mhz": "587", "sensor.tsens.gpu": "58000",
        "vpu.freq_mhz": "366", "sensor.tsens.video": "47000",
    ])
    let mhzMinimal = OsdSummaryFormatter.formatLines(config: OsdConfig(preset: .minimal),
                                                     snapshot: mhzSnapshot)
    let mhzCompact = OsdSummaryFormatter.formatLines(config: OsdConfig(preset: .compact),
                                                     snapshot: mhzSnapshot)
    let mhzStandard = OsdSummaryFormatter.formatLines(config: OsdConfig(preset: .standard),
                                                      snapshot: mhzSnapshot)
    checkEqual("MHz minimal CPU", mhzMinimal.rows.first(where: { $0.tag == "CPU" })?.value, "2419MHz")
    checkEqual("MHz minimal GPU", mhzMinimal.rows.first(where: { $0.tag == "GPU" })?.value, "587MHz")
    checkEqual("MHz minimal VPU", mhzMinimal.rows.first(where: { $0.tag == "VPU" })?.value, "366MHz")
    checkEqual("MHz compact CPU", mhzCompact.rows.first(where: { $0.tag == "CPU" })?.value,
               "2419MHz · 44°C")
    checkEqual("MHz compact GPU", mhzCompact.rows.first(where: { $0.tag == "GPU" })?.value,
               "587MHz · 58°C")
    checkEqual("MHz compact VPU", mhzCompact.rows.first(where: { $0.tag == "VPU" })?.value,
               "366MHz · 47°C")
    checkEqual("MHz standard CPU cell",
               mhzStandard.rows.first(where: { $0.corePair != nil })?.corePair?.left.value,
               "2419MHz 44°C")
    checkEqual("MHz standard GPU", mhzStandard.rows.first(where: { $0.tag == "GPU" })?.value,
               "587MHz · 58°C")
    checkEqual("MHz standard VPU", mhzStandard.rows.first(where: { $0.tag == "VPU" })?.value,
               "366MHz · 47°C")
    let mhzValues = mhzMinimal.rows.map { $0.value }
        + mhzCompact.rows.map { $0.value }
        + mhzStandard.rows.map { $0.value }
    check("no GHz abbreviation in any preset", mhzValues.allSatisfy { !$0.contains("GHz") })
    check("no compact M suffix in any preset",
          mhzValues.allSatisfy { !$0.hasSuffix("G") && !$0.hasSuffix("M") && !$0.contains("587M ") && !$0.contains("366M ") })

    // Minimal: one core value per metric, PWR prefers watts, MEM prefers used.
    let minimalPowerSoc = OsdSummaryFormatter.formatLines(
        config: OsdConfig(preset: .minimal), snapshot: .empty,
        systemMetrics: OsdSystemMetrics(batteryPercent: 82))
    checkEqual("minimal PWR falls back to soc",
               minimalPowerSoc.rows.first(where: { $0.tag == "PWR" })?.value, "82%")
    let minimalSystem = OsdSummaryFormatter.formatLines(
        config: OsdConfig(preset: .minimal), snapshot: .empty,
        systemMetrics: OsdSystemMetrics(cpuLoad: 50, cpuCoreLoads: Array(repeating: 50, count: 8)))
    checkEqual("minimal CPU pure-system fallback",
               minimalSystem.rows.first(where: { $0.tag == "CPU" })?.value, "50%")

    // Compact MEM: both / used-only / total-only.
    var memSplitConfig = OsdConfig(preset: .compact)
    memSplitConfig.showMem = true
    let memOnlyUsed = OsdSummaryFormatter.formatLines(
        config: memSplitConfig, snapshot: .empty,
        systemMetrics: OsdSystemMetrics(memoryUsedBytes: 4.8 * gib))
    checkEqual("compact MEM used only -> 4.8 GiB",
               memOnlyUsed.rows.first(where: { $0.tag == "MEM" })?.value, "4.8 GiB")
    let memOnlyTotal = OsdSummaryFormatter.formatLines(
        config: memSplitConfig, snapshot: .empty,
        systemMetrics: OsdSystemMetrics(memoryTotalBytes: 8.0 * gib))
    checkEqual("compact MEM total only -> 8.0 GiB",
               memOnlyTotal.rows.first(where: { $0.tag == "MEM" })?.value, "8.0 GiB")

    // Standard 2×4 CPU grid: 8 kernel cores paired (C0,C4)..(C3,C7), clusters little/big/prime.
    var coreValues: [String: String] = [:]
    for i in 0..<8 {
        coreValues["cpu.\(i).freq_mhz"] = "\(1000 + i * 100)"
        coreValues["sensor.tsens.cpu\(i)"] = "\(40000 + i * 1000)"
    }
    let coreOnlyConfig = OsdConfig(preset: .standard, showFps: false, showCpu: true,
                                   showGpu: false, showVpu: false, showPower: false, showMem: false)
    let coreSummary = OsdSummaryFormatter.formatLines(config: coreOnlyConfig,
                                                      snapshot: NodeSnapshot(values: coreValues))
    checkEqual("standard core grid emits 4 rows", coreSummary.rows.count, 4)
    checkEqual("standard core row tags", coreSummary.rows.map { $0.tag }, ["CPU", "", "", ""])
    check("standard core rows all carry corePair", coreSummary.rows.allSatisfy { $0.corePair != nil })
    checkEqual("standard core pairing labels",
               coreSummary.rows.compactMap { $0.corePair }.map { "\($0.left.label),\($0.right.label)" },
               ["C0,C4", "C1,C5", "C2,C6", "C3,C7"])
    checkEqual("standard core clusters",
               coreSummary.rows.compactMap { $0.corePair }.map { "\($0.left.cluster.rawValue),\($0.right.cluster.rawValue)" },
               ["little,big", "little,big", "little,big", "little,prime"])
    checkEqual("standard core C0 value", coreSummary.rows[0].corePair?.left.value, "1000MHz 40°C")
    checkEqual("standard core C4 value", coreSummary.rows[0].corePair?.right.value, "1400MHz 44°C")
    checkEqual("standard core C7 value", coreSummary.rows[3].corePair?.right.value, "1700MHz 47°C")
    checkEqual("standard core row 0 compat value",
               coreSummary.rows[0].value, "C0 1000MHz 40°C | C4 1400MHz 44°C")
    checkEqual("standard core row 3 compat value",
               coreSummary.rows[3].value, "C3 1300MHz 43°C | C7 1700MHz 47°C")
    checkEqual("standard core row levels all normal",
               coreSummary.rows.map { $0.level }, [.normal, .normal, .normal, .normal])

    // Single-core alert colors: C7 82 °C is critical while C0 40 °C stays normal.
    let hotCoreSnapshot = NodeSnapshot(values: [
        "cpu.0.freq_mhz": "1804", "cpu.7.freq_mhz": "3187",
        "sensor.tsens.cpu0": "40000", "sensor.tsens.cpu4": "70000",
        "sensor.tsens.cpu7": "82000",
    ])
    let hotCoreSummary = OsdSummaryFormatter.formatLines(config: coreOnlyConfig,
                                                         snapshot: hotCoreSnapshot)
    checkEqual("C0 40C normal", hotCoreSummary.rows[0].corePair?.left.level, .normal)
    checkEqual("C4 70C warning", hotCoreSummary.rows[0].corePair?.right.level, .warning)
    checkEqual("C7 82C critical", hotCoreSummary.rows[3].corePair?.right.level, .critical)
    checkEqual("C7 value keeps freq+temp", hotCoreSummary.rows[3].corePair?.right.value, "3187MHz 82°C")
    checkEqual("core row level is max(left,right)", hotCoreSummary.rows[0].level, .warning)
    checkEqual("core row 3 level critical", hotCoreSummary.rows[3].level, .critical)
    checkEqual("summary level follows hottest core", hotCoreSummary.colorLevel, .critical)

    // Missing per-core temp falls back to the shared `sensor.tsens.cpu` node.
    let sharedTempSummary = OsdSummaryFormatter.formatLines(
        config: coreOnlyConfig,
        snapshot: NodeSnapshot(values: ["cpu.0.freq_mhz": "2000", "sensor.tsens.cpu": "45000"]))
    let sharedTempCells = sharedTempSummary.rows.compactMap { $0.corePair }.flatMap { [$0.left, $0.right] }
    checkEqual("shared CPU temp fills all 8 cores",
               sharedTempCells.filter { $0.value.contains("45°C") }.count, 8)
    checkEqual("C0 combines freq + shared temp", sharedTempCells[0].value, "2000MHz 45°C")
    checkEqual("C4 shared temp fallback only", sharedTempCells[1].value, "45°C")
    checkEqual("shared temp 45C normal", sharedTempCells[0].level, .normal)
    let mixedTempSummary = OsdSummaryFormatter.formatLines(
        config: coreOnlyConfig,
        snapshot: NodeSnapshot(values: ["sensor.tsens.cpu": "45000", "sensor.tsens.cpu7": "82000"]))
    let mixedCells = mixedTempSummary.rows.compactMap { $0.corePair }.flatMap { [$0.left, $0.right] }
    checkEqual("per-core temp overrides shared fallback", mixedCells[7].value, "82°C")
    checkEqual("per-core temp overrides shared level", mixedCells[7].level, .critical)
    checkEqual("other cores keep shared temp", mixedCells[0].value, "45°C")

    // Pure-system 8-core load grid + <8 core fallback.
    let loads8 = [10.0, 20, 30, 40, 50, 60, 70, 90]
    let loadCoreSummary = OsdSummaryFormatter.formatLines(
        config: coreOnlyConfig, snapshot: .empty,
        systemMetrics: OsdSystemMetrics(cpuLoad: 46.25, cpuCoreLoads: loads8))
    checkEqual("system 8-core loads -> 4 rows", loadCoreSummary.rows.count, 4)
    checkEqual("system 8-core pairing labels",
               loadCoreSummary.rows.compactMap { $0.corePair }.map { "\($0.left.label),\($0.right.label)" },
               ["C0,C4", "C1,C5", "C2,C6", "C3,C7"])
    checkEqual("system C0 load", loadCoreSummary.rows[0].corePair?.left.value, "10%")
    checkEqual("system C7 load", loadCoreSummary.rows[3].corePair?.right.value, "90%")
    checkEqual("system C7 load critical", loadCoreSummary.rows[3].corePair?.right.level, .critical)
    checkEqual("system C6 load warning", loadCoreSummary.rows[2].corePair?.right.level, .warning)
    checkEqual("system 8-core row compat", loadCoreSummary.rows[0].value, "C0 10% | C4 50%")
    let load4Summary = OsdSummaryFormatter.formatLines(
        config: coreOnlyConfig, snapshot: .empty,
        systemMetrics: OsdSystemMetrics(cpuLoad: 50, cpuCoreLoads: [10, 20, 30, 40]))
    checkEqual("system <8 cores falls back to single CPU row", load4Summary.rows.count, 1)
    checkEqual("system <8 cores CPU value", load4Summary.rows.first?.value, "50%")
    check("system <8 cores has no corePair", load4Summary.rows.first?.corePair == nil)

    // Notification: `.standard` summarizes the CPU peak instead of listing 8 cores.
    let notifSnapshot = NodeSnapshot(values: [
        "disp.fps": "120", "disp.frame_us": "8300",
        "cpu.0.freq_mhz": "2400", "cpu.1.freq_mhz": "3187",
        "sensor.tsens.cpu0": "44000", "sensor.tsens.cpu7": "48000",
        "gpu.freq_mhz": "600", "sensor.tsens.gpu": "60000",
        "vpu.freq_mhz": "400", "sensor.tsens.video": "49000",
        "power.battery.soc": "80", "power.battery.voltage_mv": "4000",
        "power.battery.current_ma": "1000",
    ])
    var notifConfig = OsdConfig(preset: .standard)
    notifConfig.showMem = true
    let notifSummary = OsdSummaryFormatter.formatLines(config: notifConfig,
                                                       snapshot: notifSnapshot,
                                                       systemMetrics: osdMetrics)
    var notifCompactConfig = notifConfig
    notifCompactConfig.preset = .compact
    let notifCompactSummary = OsdSummaryFormatter.formatLines(config: notifCompactConfig,
                                                              snapshot: notifSnapshot,
                                                              systemMetrics: osdMetrics)
    checkEqual("standard notification uses CPU peak", notifSummary.notificationText,
               "FPS 120 fps · 8.3ms · CPU 3187MHz · 48°C · GPU 600MHz · 60°C · VPU 400MHz · 49°C · PWR 80% · +4.0W · MEM 3.2 / 6.0 GiB")
    checkEqual("standard notification equals compact single-line",
               notifSummary.notificationText, notifCompactSummary.notificationText)
    check("standard notification never lists core cells",
          !notifSummary.notificationText.contains("C0")
            && !notifSummary.notificationText.contains(" | ")
            && notifSummary.notificationText.components(separatedBy: "CPU").count == 2)
    check("standard notification stays short", notifSummary.notificationText.count < 160)
    let loadNotif = OsdSummaryFormatter.formatLines(
        config: coreOnlyConfig, snapshot: .empty,
        systemMetrics: OsdSystemMetrics(cpuLoad: 46.25, cpuCoreLoads: loads8))
    checkEqual("system 8-core notification summarizes load", loadNotif.notificationText, "CPU 46%")

    // Type/palette contracts for the core grid + default `corePair == nil` compatibility.
    check("OsdMetricRow default corePair is nil",
          OsdMetricRow(tag: "CPU", value: "1", level: .normal).corePair == nil)
    checkEqual("palette cluster little",
               OsdPalette.cluster(for: .little), OsdRGB(red: 0.48, green: 0.90, blue: 1.00))
    checkEqual("palette cluster big",
               OsdPalette.cluster(for: .big), OsdRGB(red: 0.42, green: 0.72, blue: 1.00))
    checkEqual("palette cluster prime",
               OsdPalette.cluster(for: .prime), OsdRGB(red: 1.00, green: 0.80, blue: 0.36))

    // ------------------------------------------------------------------ /api/osd contract
    print("== /api/osd ==")
    let osdStatusJSON = """
    {"ok":true,"daemonInstalled":true,"enabled":true,"config":{
      "enabled":true,"preset":"standard","scale":1.25,"opacity":0.78,"x":0.03,"y":0.04,
      "followRotation":true,"refreshHz":1,"showFps":true,"showCpu":true,"showGpu":true,
      "showVpu":true,"showPower":true,"showMem":false}}
    """
    let osdStatus = try DiagdDecoder.decodeOsdStatus(Data(osdStatusJSON.utf8))
    check("osd status ok", osdStatus.ok && osdStatus.daemonInstalled && osdStatus.enabled)
    check("osd status config decoded",
          osdStatus.config?.preset == .standard && osdStatus.config?.scale == 1.25)
    let osdStatusBare = try DiagdDecoder.decodeOsdStatus(
        Data("{\"ok\":true,\"daemonInstalled\":false,\"enabled\":false}".utf8))
    check("osd status without config", osdStatusBare.config == nil && !osdStatusBare.daemonInstalled
            && !osdStatusBare.enabled)
    checkThrows("osd status ok=false throws") {
        _ = try DiagdDecoder.decodeOsdStatus(Data("{\"ok\":false,\"error\":\"no osd\"}".utf8))
    }
    let osdBodyData = try DaguAPI.osdBody(OsdConfig(enabled: true))
    if let osdBodyObject = (try? JSONSerialization.jsonObject(with: osdBodyData)) as? [String: Any] {
        checkEqual("osd body enabled", osdBodyObject["enabled"] as? Bool ?? false, true)
        checkEqual("osd body preset", osdBodyObject["preset"] as? String ?? "", "compact")
        checkEqual("osd body scale", (osdBodyObject["scale"] as? NSNumber)?.doubleValue ?? -1, 1.25)
    } else {
        check("osd body decodes", false)
    }
    let osdRequest = try DaguAPI.makePOSTRequest(baseURLString: DaguAPI.defaultBaseURL,
                                                 path: "/api/osd", body: osdBodyData)
    checkEqual("osd POST request path", osdRequest.url?.path ?? "", "/api/osd")
    checkThrows("osd validatePOST rejects non-object") {
        _ = try DaguAPI.validatePOST(path: "/api/osd", body: .string("x"))
    }

    print("")
    print("All check groups finished.")
}
