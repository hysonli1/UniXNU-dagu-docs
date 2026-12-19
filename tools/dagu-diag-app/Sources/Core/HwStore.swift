// DaguDiag — HWMonitor data store, HTTP client and POST policy.
//
// The store polls dagu-diagd's read-only routes (`/api/nodes`, `/api/list`, `/api/mask`), keeps a
// ring of recent numeric samples per node for charts, and performs every mutation through one
// whitelisted POST helper.  Missing values are never invented: `formattedValue` returns "—" when
// a node is absent, and an offline refresh clears the current snapshot (history is kept because
// those samples really were observed).

import Foundation
import Combine

// MARK: - Errors

public enum DaguAPIError: Error, LocalizedError, Equatable {
    case invalidBaseURL(String)
    case invalidPOSTPath(String)
    case invalidBody(String)
    case invalidParameter(String)
    case network(String)
    case server(String)
    case decoding(String)

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL(let base): return "无效的 agent 地址: \(base)"
        case .invalidPOSTPath(let path): return "POST 路径不在白名单: \(path)"
        case .invalidBody(let message): return "请求体非法: \(message)"
        case .invalidParameter(let message): return "参数非法: \(message)"
        case .network(let message): return "网络错误: \(message)"
        case .server(let message): return "agent 返回失败: \(message)"
        case .decoding(let message): return message
        }
    }
}

// MARK: - Pure API helpers (host-testable)

public enum DaguAPI {
    /// Mirrors DaguPostPolicy; kept as a convenience on the networking type.
    public static let postWhitelist: Set<String> = DaguPostPolicy.allowedPaths
    public static let defaultBaseURL = "http://127.0.0.1:8766"

    public static func isAllowedPOST(_ path: String) -> Bool {
        DaguPostPolicy.isAllowed(path)
    }

    public static func validBaseURL(_ text: String) -> Bool {
        DaguFields.isValidHTTPBase(text)
    }

    /// Join a base URL (optionally carrying a path prefix) with an absolute endpoint path.
    public static func endpointURL(base: String,
                                   path: String,
                                   query: [URLQueryItem] = []) throws -> URL {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DaguFields.isValidHTTPBase(trimmed),
              var components = URLComponents(string: trimmed) else {
            throw DaguAPIError.invalidBaseURL(trimmed)
        }
        var basePath = components.path
        while basePath.hasSuffix("/") { basePath.removeLast() }
        components.path = basePath + path
        components.queryItems = query.isEmpty ? nil : query
        components.fragment = nil
        guard let url = components.url else {
            throw DaguAPIError.invalidBaseURL(trimmed)
        }
        return url
    }

    private static func jsonData(_ object: [String: Any]) throws -> Data {
        do {
            return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        } catch {
            throw DaguAPIError.invalidBody("无法序列化 JSON: \(error.localizedDescription)")
        }
    }

    /// The one and only gate for mutating requests.  It rejects any path outside the whitelist
    /// and validates the body shape/fields exactly as dagu-diagd will.  Returns the canonical
    /// JSON payload to send.
    public static func validatePOST(path: String, body: JSONValue?) throws -> Data {
        guard DaguPostPolicy.isAllowed(path) else {
            throw DaguAPIError.invalidPOSTPath(path)
        }
        switch path {
        case "/api/stop":
            return try jsonData([:])
        case "/api/node":
            guard let body = body, case .object(let object) = body else {
                throw DaguAPIError.invalidBody("/api/node 需要 JSON 对象 body")
            }
            guard let pathValue = object["path"], let nodePath = pathValue.stringValue,
                  DaguFields.isWritable(nodePath) else {
                throw DaguAPIError.invalidBody("/api/node body.path 非法（1..48 字节、无空白）")
            }
            guard let valueValue = object["value"], let nodeValue = valueValue.scalarString,
                  DaguFields.isWritable(nodeValue) else {
                throw DaguAPIError.invalidBody("/api/node body.value 必须是可写字符串或数字")
            }
            return try jsonData(["path": nodePath, "value": nodeValue])
        case "/api/mask":
            guard let body = body, case .object(let object) = body else {
                throw DaguAPIError.invalidBody("/api/mask 需要 JSON 对象 body")
            }
            guard let groupValue = object["group"], let group = groupValue.stringValue,
                  DaguFields.isMaskGroup(group) else {
                throw DaguAPIError.invalidBody("/api/mask body.group 缺失或非法")
            }
            guard let maskValue = object["mask"], let mask = maskValue.strictInt,
                  (0...255).contains(mask) else {
                throw DaguAPIError.invalidBody("/api/mask body.mask 必须是 0..255 的 JSON 整数")
            }
            return try jsonData(["group": group, "mask": mask])
        default:
            throw DaguAPIError.invalidPOSTPath(path)
        }
    }

    public static func nodeBody(path: String, value: String) throws -> Data {
        guard DaguFields.isWritable(path) else {
            throw DaguAPIError.invalidBody("node path 非法")
        }
        guard DaguFields.isWritable(value) else {
            throw DaguAPIError.invalidBody("node value 非法")
        }
        return try validatePOST(path: "/api/node",
                                body: .object(["path": .string(path), "value": .string(value)]))
    }

    public static func maskBody(group: String, mask: Int) throws -> Data {
        guard DaguFields.isMaskGroup(group) else {
            throw DaguAPIError.invalidBody("mask group 非法")
        }
        guard (0...255).contains(mask) else {
            throw DaguAPIError.invalidBody("mask 必须在 0..255 之间")
        }
        return try validatePOST(path: "/api/mask",
                                body: .object(["group": .string(group), "mask": .number(Double(mask))]))
    }

    /// Build a whitelisted POST request.  The path is checked again here so no caller can bypass
    /// the policy by constructing a request directly.
    public static func makePOSTRequest(baseURLString: String, path: String, body: Data) throws -> URLRequest {
        guard DaguPostPolicy.isAllowed(path) else {
            throw DaguAPIError.invalidPOSTPath(path)
        }
        let url = try endpointURL(base: baseURLString, path: path)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 5.0
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("DaguDiag", forHTTPHeaderField: "User-Agent")
        return request
    }

    public static func getData(url: URL, timeout: TimeInterval = 3.0) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("DaguDiag", forHTTPHeaderField: "User-Agent")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw DaguAPIError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw DaguAPIError.network("非 HTTP 响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw DaguAPIError.network("HTTP \(http.statusCode)")
        }
        return data
    }

    public static func decodeLogChunk(_ data: Data) throws -> KernelLogChunk {
        do {
            return try JSONDecoder().decode(KernelLogChunk.self, from: data)
        } catch {
            throw DaguAPIError.decoding("无法解析 /api/logs/kernel 响应: \(error.localizedDescription)")
        }
    }
}

// MARK: - Model types

/// Optional self-description published by dagu-diagd on `/api/list`.
public enum NodeSemantic: String, Equatable {
    case gauge
    case counter
    case bool
    case range
    case enumeration = "enum"
    case unknown

    /// Case-insensitive decode; an unrecognized value degrades to `.unknown` (never fails the list).
    public init(raw: String) {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "gauge": self = .gauge
        case "counter": self = .counter
        case "bool", "boolean": self = .bool
        case "range": self = .range
        case "enum", "enumeration": self = .enumeration
        default: self = .unknown
        }
    }
}

/// One selectable value of an `enum` node (`/api/list` `choices[]`).
public struct NodeChoice: Equatable {
    public let label: String
    public let value: String

    public init(label: String, value: String) {
        self.label = label
        self.value = value
    }
}

public struct NodeCatalogEntry: Equatable, Identifiable {
    public let path: String
    public let group: String
    public let unit: String
    public let kind: String
    public let perms: String
    public let level: Int
    public let enabled: Bool
    /// Optional metadata (all default to nil/empty for an older dagu-diagd).
    public let semantic: NodeSemantic?
    public let min: Double?
    public let max: Double?
    public let step: Double?
    public let choices: [NodeChoice]

    public var id: String { path }

    public var isWritable: Bool { perms.contains("w") }

    public init(path: String,
                group: String = "",
                unit: String = "",
                kind: String = "",
                perms: String = "",
                level: Int = 0,
                enabled: Bool = true,
                semantic: NodeSemantic? = nil,
                min: Double? = nil,
                max: Double? = nil,
                step: Double? = nil,
                choices: [NodeChoice] = []) {
        self.path = path
        self.group = group
        self.unit = unit
        self.kind = kind
        self.perms = perms
        self.level = level
        self.enabled = enabled
        self.semantic = semantic
        self.min = min
        self.max = max
        self.step = step
        self.choices = choices
    }
}

/// `/api/logs/kernel` response (dagu-diagd `diagd_log_json`).
public struct KernelLogChunk: Decodable, Equatable {
    public let ok: Bool
    public let source: String?
    public let next: UInt64?
    public let lost: UInt64?
    public let len: UInt64?
    public let text: String?
    public let error: String?

    public init(ok: Bool,
                source: String? = nil,
                next: UInt64? = nil,
                lost: UInt64? = nil,
                len: UInt64? = nil,
                text: String? = nil,
                error: String? = nil) {
        self.ok = ok
        self.source = source
        self.next = next
        self.lost = lost
        self.len = len
        self.text = text
        self.error = error
    }
}

/// Incremental kernel-log buffer: `cursor: tail` on the first request, then the numeric `next`
/// the agent returns.  Keeps complete lines plus the unterminated tail, and caps memory.
public struct KernelLogState: Equatable {
    public private(set) var cursor: String
    public private(set) var lines: [String]
    public private(set) var partial: String
    public private(set) var lost: UInt64
    public private(set) var lastError: String?
    public private(set) var revision: Int
    public let maxLines: Int

    public init(maxLines: Int = 2000) {
        self.maxLines = max(1, maxLines)
        self.cursor = "tail"
        self.lines = []
        self.partial = ""
        self.lost = 0
        self.lastError = nil
        self.revision = 0
    }

    public mutating func consume(_ chunk: KernelLogChunk) {
        guard chunk.ok else {
            lastError = chunk.error ?? "日志接口返回 ok=false"
            revision += 1
            return
        }
        lastError = nil
        if let next = chunk.next { cursor = String(next) }
        if let lost = chunk.lost { self.lost &+= lost }
        if let text = chunk.text, !text.isEmpty { append(text) }
        revision += 1
    }

    public mutating func append(_ text: String) {
        guard !text.isEmpty else { return }
        let combined = partial + text
        let pieces = combined.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if combined.hasSuffix("\n") {
            lines.append(contentsOf: pieces.dropLast())
            partial = ""
        } else {
            lines.append(contentsOf: pieces.dropLast())
            partial = pieces.last ?? ""
        }
        if lines.count > maxLines {
            lines.removeFirst(lines.count - maxLines)
        }
        if partial.count > 65536 {
            partial = String(partial.suffix(65536))
        }
        revision += 1
    }

    /// Clear what is displayed; the cursor is kept so the next poll does not replay the tail.
    public mutating func clear() {
        lines.removeAll()
        partial = ""
        lost = 0
        lastError = nil
        revision += 1
    }

    public mutating func fail(_ message: String) {
        lastError = message
        revision += 1
    }

    public var hasLines: Bool { !lines.isEmpty || !partial.isEmpty }

    public func text(filter: String = "") -> String {
        let all = partial.isEmpty ? lines : lines + [partial]
        let needle = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if needle.isEmpty { return all.joined(separator: "\n") }
        return all.filter { $0.localizedCaseInsensitiveContains(needle) }.joined(separator: "\n")
    }
}

// MARK: - Store

@MainActor
public final class HwStore: ObservableObject {
    @Published public private(set) var connected = false
    @Published public private(set) var values: [String: String] = [:]
    @Published public private(set) var catalog: [String: NodeCatalogEntry] = [:]
    @Published public private(set) var masks: [String: Int] = [:]
    @Published public private(set) var platform: String?
    @Published public private(set) var lastError: String?
    @Published public private(set) var lastSuccessAt: Date?
    @Published public private(set) var lastActionMessage: String?
    /// Bumped on every snapshot; views can observe any @Published change, tick makes the intent explicit.
    @Published public private(set) var tick = 0

    /// Recent numeric samples per node (oldest first).  Not @Published: `values`/`tick` invalidate
    /// views on every snapshot, and charts read this directly.
    public private(set) var history: [String: [Double]] = [:]
    /// Sample timestamps (seconds since 1970), aligned 1:1 with `history`; used by counter rates.
    public private(set) var historyTimes: [String: [Double]] = [:]
    public private(set) var nodeUnits: [String: String] = [:]
    public var historyLimit = 240

    public private(set) var baseURLString = DaguAPI.defaultBaseURL
    public private(set) var pollMs = 1000
    public private(set) var offlineBackoffMs = 15000

    private var pollTask: Task<Void, Never>?
    private var shouldRun = false

    public init() {}

    public var endpoint: String { baseURLString }

    // MARK: Lifecycle / configuration

    /// Apply the agent settings and, when polling is already running and something changed,
    /// restart the poll loop with the new cadence/endpoint.
    public func configure(agent: AgentConfig) {
        let newBase = agent.effectiveBase().trimmingCharacters(in: .whitespacesAndNewlines)
        let newPoll = max(50, agent.pollMs)
        let newBackoff = max(200, agent.offlineBackoffMs)
        let changed = newBase != baseURLString || newPoll != pollMs || newBackoff != offlineBackoffMs
        baseURLString = newBase
        pollMs = newPoll
        offlineBackoffMs = newBackoff
        if changed && pollTask != nil {
            restartPolling()
        }
    }

    public func start() {
        shouldRun = true
        guard pollTask == nil else { return }
        startPollingTask()
    }

    public func stop() {
        shouldRun = false
        pollTask?.cancel()
        pollTask = nil
    }

    private func restartPolling() {
        pollTask?.cancel()
        pollTask = nil
        guard shouldRun else { return }
        startPollingTask()
    }

    private func startPollingTask() {
        pollTask = Task { [weak self] in
            await self?.pollLoop()
        }
    }

    private func pollLoop() async {
        while !Task.isCancelled {
            let ok = await refreshOnce()
            if Task.isCancelled { break }
            let delay = ok ? pollMs : offlineBackoffMs
            do {
                try await Task.sleep(nanoseconds: UInt64(max(50, delay)) * 1_000_000)
            } catch {
                break
            }
        }
    }

    // MARK: Polling

    /// One poll cycle: `/api/nodes`, `/api/list` and `/api/mask`.  Any transport failure marks the
    /// store offline (values cleared, history kept) and returns false so the caller backs off.
    @discardableResult
    public func refreshOnce() async -> Bool {
        do {
            let base = baseURLString
            let nodesData = try await fetchData(path: "/api/nodes", base: base)
            let listData = try await fetchData(path: "/api/list", base: base)
            let maskData = try await fetchData(path: "/api/mask", base: base)
            connected = true
            lastError = nil
            lastSuccessAt = Date()
            applyNodesData(nodesData)
            applyListData(listData)
            applyMaskData(maskData)
            return true
        } catch {
            if Task.isCancelled { return false }
            markOffline(error.localizedDescription)
            return false
        }
    }

    private func fetchData(path: String, base: String) async throws -> Data {
        let url = try DaguAPI.endpointURL(base: base, path: path)
        return try await DaguAPI.getData(url: url, timeout: 2.5)
    }

    public func markOffline(_ message: String) {
        connected = false
        values = [:]
        lastError = message
    }

    // MARK: Snapshot ingestion

    @discardableResult
    public func applyNodesData(_ data: Data) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            lastError = "无法解析 /api/nodes 响应"
            return false
        }
        if let ok = object["ok"] as? Bool, !ok {
            lastError = object["error"] as? String ?? "nodes: ok=false"
            values = [:]
            return false
        }
        if let platform = object["platform"] as? String, !platform.isEmpty {
            self.platform = platform
        }
        var newValues: [String: String] = [:]
        var newUnits: [String: String] = [:]
        if let rows = object["nodes"] as? [[String: Any]] {
            for row in rows {
                guard let path = row["path"] as? String, DaguFields.isNodePath(path),
                      let value = HwStore.stringify(row["value"]), !value.isEmpty else { continue }
                newValues[path] = value
                if let unit = row["unit"] as? String, !unit.isEmpty {
                    newUnits[path] = unit
                }
            }
        }
        // Fall back to `map` for nodes missing from the `nodes` array (kept for compatibility).
        if let map = object["map"] as? [String: Any] {
            for (path, raw) in map where newValues[path] == nil {
                guard DaguFields.isNodePath(path),
                      let value = HwStore.stringify(raw), !value.isEmpty else { continue }
                newValues[path] = value
            }
        }
        values = newValues
        nodeUnits = newUnits
        for (path, text) in newValues {
            if let numeric = Double(text), numeric.isFinite {
                appendHistory(path: path, value: numeric)
            }
        }
        tick += 1
        return true
    }

    @discardableResult
    public func applyListData(_ data: Data) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            lastError = "无法解析 /api/list 响应"
            return false
        }
        if let ok = object["ok"] as? Bool, !ok {
            lastError = object["error"] as? String ?? "list: ok=false"
            return false
        }
        var newCatalog: [String: NodeCatalogEntry] = [:]
        if let rows = object["nodes"] as? [[String: Any]] {
            for row in rows {
                guard let path = row["path"] as? String, DaguFields.isNodePath(path) else { continue }
                let semantic: NodeSemantic?
                if let rawSemantic = row["semantic"] as? String,
                   !rawSemantic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    semantic = NodeSemantic(raw: rawSemantic)
                } else {
                    semantic = nil
                }
                let entry = NodeCatalogEntry(
                    path: path,
                    group: row["group"] as? String ?? "",
                    unit: row["unit"] as? String ?? "",
                    kind: row["kind"] as? String ?? "",
                    perms: row["perms"] as? String ?? "",
                    level: (row["level"] as? NSNumber)?.intValue ?? 0,
                    enabled: row["enabled"] as? Bool ?? true,
                    semantic: semantic,
                    min: HwStore.optionalNumber(row["min"]),
                    max: HwStore.optionalNumber(row["max"]),
                    step: HwStore.optionalNumber(row["step"]),
                    choices: HwStore.parseChoices(row["choices"]))
                newCatalog[path] = entry
            }
        }
        if catalog != newCatalog { catalog = newCatalog }
        tick += 1
        return true
    }

    /// Number or numeric string from `/api/list` metadata (`min` / `max` / `step`).
    private static func optionalNumber(_ raw: Any?) -> Double? {
        let value: Double?
        if let number = raw as? NSNumber {
            value = number.doubleValue
        } else if let text = raw as? String {
            value = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            value = nil
        }
        guard let value = value, value.isFinite else { return nil }
        return value
    }

    /// `choices` is normally `[{"label": "...", "value": ...}]`; bare scalars are accepted too.
    private static func parseChoices(_ raw: Any?) -> [NodeChoice] {
        guard let items = raw as? [Any] else { return [] }
        var result: [NodeChoice] = []
        for item in items {
            if let object = item as? [String: Any] {
                guard let value = stringify(object["value"]), !value.isEmpty else { continue }
                let label = (object["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                result.append(NodeChoice(label: (label?.isEmpty == false) ? label! : value, value: value))
            } else if let value = stringify(item), !value.isEmpty {
                result.append(NodeChoice(label: value, value: value))
            }
        }
        return result
    }

    @discardableResult
    public func applyMaskData(_ data: Data) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            lastError = "无法解析 /api/mask 响应"
            return false
        }
        if let ok = object["ok"] as? Bool, !ok {
            lastError = object["error"] as? String ?? "mask: ok=false"
            return false
        }
        if let rawMasks = object["masks"] as? [String: Any] {
            var newMasks: [String: Int] = [:]
            for (group, raw) in rawMasks {
                if let number = raw as? NSNumber {
                    newMasks[group] = number.intValue
                } else if let text = raw as? String, let value = Int(text) {
                    newMasks[group] = value
                }
            }
            masks = newMasks
        } else {
            masks = [:]
        }
        tick += 1
        return true
    }

    private static func stringify(_ raw: Any?) -> String? {
        switch raw {
        case let text as String:
            return text
        case let number as NSNumber:
            let value = number.doubleValue
            if value.isFinite, value == value.rounded(), abs(value) <= 9_000_000_000_000_000 {
                return String(number.int64Value)
            }
            return String(value)
        case is NSNull:
            return nil
        default:
            return nil
        }
    }

    public func appendHistory(path: String, value: Double,
                              at timestamp: Double = Date().timeIntervalSince1970) {
        guard value.isFinite, timestamp.isFinite else { return }
        let limit = max(1, historyLimit)
        var samples = history[path] ?? []
        var times = historyTimes[path] ?? []
        samples.append(value)
        times.append(timestamp)
        if samples.count > limit {
            samples.removeFirst(samples.count - limit)
        }
        if times.count > limit {
            times.removeFirst(times.count - limit)
        }
        history[path] = samples
        historyTimes[path] = times
    }

    /// Pure rate computation for a monotonic counter: `(current - previous) / elapsed seconds`.
    /// Returns nil for non-finite input, a non-positive interval, or a counter reset/wrap.
    public static func counterRate(previousValue: Double,
                                   previousTime: Double,
                                   currentValue: Double,
                                   currentTime: Double) -> Double? {
        guard previousValue.isFinite, currentValue.isFinite,
              previousTime.isFinite, currentTime.isFinite else { return nil }
        let elapsed = currentTime - previousTime
        guard elapsed > 0 else { return nil }
        let delta = currentValue - previousValue
        guard delta >= 0 else { return nil }
        return delta / elapsed
    }

    /// Rate (`/s`) from the two newest numeric samples of a counter node.
    public func counterRate(for path: String) -> Double? {
        guard let samples = history[path], let times = historyTimes[path],
              samples.count >= 2, samples.count == times.count else { return nil }
        let last = samples.count - 1
        return HwStore.counterRate(previousValue: samples[last - 1],
                                   previousTime: times[last - 1],
                                   currentValue: samples[last],
                                   currentTime: times[last])
    }

    // MARK: Read helpers

    public func rawValue(_ path: String) -> String? {
        guard let value = values[path], !value.isEmpty else { return nil }
        return value
    }

    public func unitFor(_ path: String) -> String {
        if let unit = catalog[path]?.unit, !unit.isEmpty { return unit }
        if let unit = nodeUnits[path], !unit.isEmpty { return unit }
        return ""
    }

    public func groupFor(_ path: String) -> String {
        catalog[path]?.group ?? ""
    }

    /// Numeric value multiplied by `scale`; nil when the node is missing or non-numeric.
    public func doubleValue(_ path: String, scale: Double = 1) -> Double? {
        guard let raw = rawValue(path), let value = Double(raw), value.isFinite else { return nil }
        return value * scale
    }

    public func scaledNumber(_ path: String, scale: Double? = nil) -> Double? {
        doubleValue(path, scale: scale ?? 1)
    }

    /// Display text for a node.  Missing values are always "—" (no unit, never a fake zero).
    /// With a scale other than 1 the scaled number is formatted with at most 2 decimals and
    /// trailing zeros trimmed; otherwise the agent's own string is shown verbatim.
    public func formattedValue(_ path: String, scale: Double? = nil, unit: String? = nil) -> String {
        guard let raw = rawValue(path) else { return "—" }
        let factor = scale ?? 1
        let resolvedUnit = (unit ?? unitFor(path)).trimmingCharacters(in: .whitespaces)
        if let number = Double(raw), number.isFinite {
            if factor != 1 {
                return HwStore.withUnit(HwStore.formatNumber(number * factor), resolvedUnit)
            }
            return HwStore.withUnit(raw, resolvedUnit)
        }
        return HwStore.withUnit(raw, resolvedUnit)
    }

    public static func withUnit(_ text: String, _ unit: String) -> String {
        unit.isEmpty ? text : "\(text) \(unit)"
    }

    public static func formatNumber(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        var text = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        if text == "-0" { text = "0" }
        return text
    }

    public func history(for path: String, window: Int? = nil) -> [Double] {
        let samples = history[path] ?? []
        guard let window = window, window > 0, samples.count > window else { return samples }
        return Array(samples.suffix(window))
    }

    public func isOn(_ path: String) -> Bool {
        guard let raw = rawValue(path)?.lowercased() else { return false }
        if raw == "true" { return true }
        if raw == "false" { return false }
        if let number = Double(raw) { return number != 0 }
        return false
    }

    public func maskValue(for group: String) -> Int? {
        masks[group]
    }

    public func isWritable(_ path: String) -> Bool {
        catalog[path]?.isWritable ?? false
    }

    // MARK: Mutations (all gated by DaguAPI.validatePOST)

    /// Toggle one mask bit while keeping the other bits intact.
    public static func toggledMask(current: Int, bit: Int) -> Int {
        (current ^ bit) & 0xFF
    }

    public func postNode(path: String, value: String) async -> Result<Data, DaguAPIError> {
        guard DaguFields.isWritable(path) else {
            let error = DaguAPIError.invalidBody("节点路径非法: \(path)")
            lastActionMessage = error.errorDescription
            return .failure(error)
        }
        guard DaguFields.isWritable(value) else {
            let error = DaguAPIError.invalidBody("节点值非法: \(value)")
            lastActionMessage = error.errorDescription
            return .failure(error)
        }
        return await performAction(path: "/api/node",
                                   body: .object(["path": .string(path), "value": .string(value)]))
    }

    public func postMask(group: String, mask: Int) async -> Result<Data, DaguAPIError> {
        await performAction(path: "/api/mask",
                            body: .object(["group": .string(group), "mask": .number(Double(mask))]))
    }

    /// Perform one whitelisted POST (used by action widgets, sliders, toggles and masks).
    public func performAction(path: String, body: JSONValue? = nil) async -> Result<Data, DaguAPIError> {
        let payload: Data
        let request: URLRequest
        do {
            payload = try DaguAPI.validatePOST(path: path, body: body)
            request = try DaguAPI.makePOSTRequest(baseURLString: baseURLString, path: path, body: payload)
        } catch let error as DaguAPIError {
            lastActionMessage = error.errorDescription
            return .failure(error)
        } catch {
            let wrapped = DaguAPIError.network(error.localizedDescription)
            lastActionMessage = wrapped.errorDescription
            return .failure(wrapped)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            let wrapped = DaguAPIError.network(error.localizedDescription)
            lastActionMessage = wrapped.errorDescription
            return .failure(wrapped)
        }
        guard let http = response as? HTTPURLResponse else {
            let error = DaguAPIError.network("非 HTTP 响应")
            lastActionMessage = error.errorDescription
            return .failure(error)
        }
        guard (200..<300).contains(http.statusCode) else {
            let error = DaguAPIError.network("HTTP \(http.statusCode)")
            lastActionMessage = error.errorDescription
            return .failure(error)
        }
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let ok = object["ok"] as? Bool, !ok {
            let message = object["error"] as? String ?? "\(path): ok=false"
            lastActionMessage = message
            return .failure(.server(message))
        }
        switch path {
        case "/api/mask":
            applyMaskData(data)
        case "/api/stop":
            lastActionMessage = "已发送停止请求（dagu-diagd 将退出）"
            connected = false
            values = [:]
            return .success(data)
        default:
            break
        }
        lastActionMessage = "已执行 POST \(path)"
        // Pull fresh values immediately when connected so controls reflect the write.
        _ = await refreshOnce()
        return .success(data)
    }

    // MARK: Kernel logs

    /// Fetch one incremental chunk of `/api/logs/kernel`.
    public func fetchLog(source: String,
                         cursor: String,
                         maxBytes: Int = 16384) async -> Result<KernelLogChunk, DaguAPIError> {
        guard DaguFields.isLogSource(source) else {
            return .failure(.invalidParameter("source 必须为 1..15 个 [A-Za-z0-9._-] 字符"))
        }
        guard cursor == "tail" || UInt64(cursor) != nil else {
            return .failure(.invalidParameter("cursor 必须为 tail 或十进制 u64"))
        }
        guard (1...65536).contains(maxBytes) else {
            return .failure(.invalidParameter("max 必须在 1..65536 之间"))
        }
        do {
            let url = try DaguAPI.endpointURL(base: baseURLString, path: "/api/logs/kernel", query: [
                URLQueryItem(name: "source", value: source),
                URLQueryItem(name: "cursor", value: cursor),
                URLQueryItem(name: "max", value: String(maxBytes)),
            ])
            let data = try await DaguAPI.getData(url: url, timeout: 3.0)
            let chunk = try DaguAPI.decodeLogChunk(data)
            guard chunk.ok else {
                return .failure(.server(chunk.error ?? "logs/kernel: ok=false"))
            }
            return .success(chunk)
        } catch let error as DaguAPIError {
            return .failure(error)
        } catch {
            return .failure(.network(error.localizedDescription))
        }
    }
}
