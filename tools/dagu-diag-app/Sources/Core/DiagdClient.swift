// DaguDiag v3 — dagu-diagd JSON contract, decoding and the POST whitelist.
//
// Field names and decoding rules are lifted verbatim from the v2 HwStore.swift so this app stays
// 100% compatible with the shipped dagu-diagd (`/api/nodes`, `/api/list`, `/api/mask`).
// Only the mutating routes `/api/node`, `/api/mask`, `/api/stop` and the OSD config route
// `/api/osd` may ever be POSTed.

import Foundation

// MARK: - Errors

public enum DaguAPIError: Error, LocalizedError, Equatable {
    case invalidBaseURL(String)
    case invalidPOSTPath(String)
    case invalidBody(String)
    case network(String)
    case server(String)
    case decoding(String)

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL(let base): return "无效的 dagu-diagd 地址: \(base)"
        case .invalidPOSTPath(let path): return "POST 路径不在白名单: \(path)"
        case .invalidBody(let message): return "请求体非法: \(message)"
        case .network(let message): return "网络错误: \(message)"
        case .server(let message): return "dagu-diagd 返回失败: \(message)"
        case .decoding(let message): return message
        }
    }
}

// MARK: - Whitelisted POST body value

public enum JSONValue: Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    /// String or numeric scalar (numbers are stringified the same way dagu-diagd accepts).
    public var scalarString: String? {
        switch self {
        case .string(let value): return value
        case .number(let value):
            guard value.isFinite else { return nil }
            if value == value.rounded(), abs(value) <= 9_000_000_000_000_000 {
                return String(Int64(value))
            }
            return String(value)
        default: return nil
        }
    }

    /// Integral numbers only (dagu-diagd requires a true JSON integer for a mask).
    public var strictInt: Int? {
        guard case .number(let value) = self else { return nil }
        guard value.isFinite, value == value.rounded(), abs(value) <= 9_000_000_000_000_000 else {
            return nil
        }
        return Int(value)
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}

// MARK: - Policy and field rules (mirrors dagu-diagd)

public enum DaguPostPolicy {
    public static let allowedPaths: Set<String> = ["/api/node", "/api/mask", "/api/stop", "/api/osd"]

    public static func isAllowed(_ path: String) -> Bool {
        allowedPaths.contains(path)
    }
}

public enum DaguFields {
    /// 1..48 bytes, no whitespace and no control characters (dagu-diagd's write constraint).
    public static func isWritable(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 48 else { return false }
        return bytes.allSatisfy { $0 >= 0x21 && $0 != 0x7F }
    }

    /// Read-side node path: 1..255 printable non-space bytes. Iterates the UTF-8 view directly
    /// so validating every node row never allocates a temporary `[UInt8]` array.
    public static func isNodePath(_ text: String) -> Bool {
        var count = 0
        for byte in text.utf8 {
            guard byte >= 0x21, byte != 0x7F else { return false }
            count += 1
            guard count <= 255 else { return false }
        }
        return count > 0
    }

    /// `/api/mask` group: 1..31 printable non-space bytes.
    public static func isMaskGroup(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 31 else { return false }
        return bytes.allSatisfy { $0 >= 0x21 && $0 != 0x7F }
    }

    /// Absolute http(s) base URL with a non-empty host.
    public static func isValidHTTPBase(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let comps = URLComponents(string: trimmed) else { return false }
        guard let scheme = comps.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        guard let host = comps.host, !host.isEmpty else { return false }
        return true
    }
}

// MARK: - Pure API helpers (host-testable)

public enum DaguAPI {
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

    /// The one and only gate for mutating requests. Rejects any path outside the whitelist and
    /// validates the body shape/fields exactly as dagu-diagd will; returns the canonical payload.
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
        case "/api/osd":
            guard let body = body, case .object(let object) = body else {
                throw DaguAPIError.invalidBody("/api/osd 需要 JSON 对象 body")
            }
            return try jsonData(object.mapValues { jsonObject($0) })
        default:
            throw DaguAPIError.invalidPOSTPath(path)
        }
    }

    /// Recursive `JSONValue` -> `JSONSerialization` bridge used by validatePOST.
    private static func jsonObject(_ value: JSONValue) -> Any {
        switch value {
        case .null: return NSNull()
        case .bool(let flag): return flag
        case .number(let number): return number
        case .string(let text): return text
        case .array(let items): return items.map { jsonObject($0) }
        case .object(let object): return object.mapValues { jsonObject($0) }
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

    /// Canonical `/api/osd` POST body: the exact `OsdConfig` JSON contract.
    public static func osdBody(_ config: OsdConfig) throws -> Data {
        do {
            return try JSONEncoder().encode(config)
        } catch {
            throw DaguAPIError.invalidBody("无法编码 OsdConfig: \(error.localizedDescription)")
        }
    }

    /// Build a whitelisted POST request; the path is checked again so no caller can bypass policy.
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

    public static func getData(url: URL, timeout: TimeInterval = 2.0) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("DaguDiag", forHTTPHeaderField: "User-Agent")
        return try await perform(request)
    }

    public static func perform(_ request: URLRequest) async throws -> Data {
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

    /// Toggle one mask bit while keeping the other bits intact.
    public static func toggledMask(current: Int, bit: Int) -> Int {
        (current ^ bit) & 0xFF
    }
}

// MARK: - Models

/// One `/api/nodes` snapshot: node path -> agent-formatted value string (never invented).
public struct NodeSnapshot: Equatable {
    public var values: [String: String]
    public var units: [String: String]
    public var platform: String?

    public init(values: [String: String] = [:], units: [String: String] = [:], platform: String? = nil) {
        self.values = values
        self.units = units
        self.platform = platform
    }

    public static let empty = NodeSnapshot()

    public func raw(_ path: String) -> String? {
        guard let value = values[path], !value.isEmpty else { return nil }
        return value
    }

    public func number(_ path: String) -> Double? {
        guard let raw = raw(path), let value = Double(raw), value.isFinite else { return nil }
        return value
    }
}

/// One `/api/list` catalog entry (field names match dagu-diagd's `diagd_list_json`).
public struct NodeCatalogEntry: Equatable, Identifiable {
    public let path: String
    public let group: String
    public let unit: String
    public let kind: String
    public let perms: String
    public let level: Int
    public let enabled: Bool

    public var id: String { path }
    public var isWritable: Bool { perms.contains("w") }

    public init(path: String, group: String = "", unit: String = "", kind: String = "",
                perms: String = "", level: Int = 0, enabled: Bool = true) {
        self.path = path
        self.group = group
        self.unit = unit
        self.kind = kind
        self.perms = perms
        self.level = level
        self.enabled = enabled
    }
}

// MARK: - Decoding (compatible with the shipped dagu-diagd JSON)

public enum DiagdDecoder {
    public static func decodeNodes(_ data: Data) throws -> NodeSnapshot {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw DaguAPIError.decoding("无法解析 /api/nodes 响应")
        }
        if let ok = object["ok"] as? Bool, !ok {
            throw DaguAPIError.server(object["error"] as? String ?? "nodes: ok=false")
        }
        var values: [String: String] = [:]
        var units: [String: String] = [:]
        var platform: String?
        if let platformText = object["platform"] as? String, !platformText.isEmpty {
            platform = platformText
        }
        if let rows = object["nodes"] as? [[String: Any]] {
            for row in rows {
                guard let path = row["path"] as? String, DaguFields.isNodePath(path),
                      let value = stringify(row["value"]), !value.isEmpty else { continue }
                values[path] = value
                if let unit = row["unit"] as? String, !unit.isEmpty {
                    units[path] = unit
                }
            }
        }
        // `map` keeps older agents working for nodes missing from the `nodes` array.
        if let map = object["map"] as? [String: Any] {
            for (path, raw) in map where values[path] == nil {
                guard DaguFields.isNodePath(path),
                      let value = stringify(raw), !value.isEmpty else { continue }
                values[path] = value
            }
        }
        return NodeSnapshot(values: values, units: units, platform: platform)
    }

    public static func decodeCatalog(_ data: Data) throws -> [NodeCatalogEntry] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw DaguAPIError.decoding("无法解析 /api/list 响应")
        }
        if let ok = object["ok"] as? Bool, !ok {
            throw DaguAPIError.server(object["error"] as? String ?? "list: ok=false")
        }
        var entries: [NodeCatalogEntry] = []
        if let rows = object["nodes"] as? [[String: Any]] {
            for row in rows {
                guard let path = row["path"] as? String, DaguFields.isNodePath(path) else { continue }
                entries.append(NodeCatalogEntry(
                    path: path,
                    group: row["group"] as? String ?? "",
                    unit: row["unit"] as? String ?? "",
                    kind: row["kind"] as? String ?? "",
                    perms: row["perms"] as? String ?? "",
                    level: (row["level"] as? NSNumber)?.intValue ?? 0,
                    enabled: row["enabled"] as? Bool ?? true))
            }
        }
        return entries.sorted { $0.path < $1.path }
    }

    public static func decodeMasks(_ data: Data) throws -> [String: Int] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw DaguAPIError.decoding("无法解析 /api/mask 响应")
        }
        if let ok = object["ok"] as? Bool, !ok {
            throw DaguAPIError.server(object["error"] as? String ?? "mask: ok=false")
        }
        var masks: [String: Int] = [:]
        if let rawMasks = object["masks"] as? [String: Any] {
            for (group, raw) in rawMasks {
                if let number = raw as? NSNumber {
                    masks[group] = number.intValue
                } else if let text = raw as? String, let value = Int(text) {
                    masks[group] = value
                }
            }
        }
        return masks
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
}

// MARK: - OSD daemon contract (`GET/POST /api/osd`)

/// Response of `GET /api/osd` and `POST /api/osd`.
/// `daemonInstalled == false` means the device does not ship `/usr/libexec/dagu-osd`; the app then
/// renders the overlay itself (in-app CAContext on iPadOS) instead of showing an error.
public struct OsdDaemonStatus: Decodable, Equatable {
    public let ok: Bool
    public let daemonInstalled: Bool
    public let enabled: Bool
    public let config: OsdConfig?

    public init(ok: Bool = true,
                daemonInstalled: Bool,
                enabled: Bool,
                config: OsdConfig? = nil) {
        self.ok = ok
        self.daemonInstalled = daemonInstalled
        self.enabled = enabled
        self.config = config
    }

    private enum CodingKeys: String, CodingKey {
        case ok, daemonInstalled, enabled, config
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = try container.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        daemonInstalled = try container.decodeIfPresent(Bool.self, forKey: .daemonInstalled) ?? false
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        config = try? container.decodeIfPresent(OsdConfig.self, forKey: .config)
    }
}

extension DiagdDecoder {
    /// Decode `/api/osd`; `ok == false` is a server error, `config` is optional and tolerant of
    /// newer/older daemons (missing keys fall back to `OsdConfig` defaults).
    public static func decodeOsdStatus(_ data: Data) throws -> OsdDaemonStatus {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw DaguAPIError.decoding("无法解析 /api/osd 响应")
        }
        if let ok = object["ok"] as? Bool, !ok {
            throw DaguAPIError.server(object["error"] as? String ?? "osd: ok=false")
        }
        guard let status = try? JSONDecoder().decode(OsdDaemonStatus.self, from: data) else {
            throw DaguAPIError.decoding("无法解析 /api/osd 状态")
        }
        return status
    }
}

extension URLSessionDiagdTransport {
    /// `GET /api/osd`. Throws `DaguAPIError.network("HTTP 404")` on a pre-OSD daemon; callers must
    /// treat that as "daemon not installed" and fall back to the in-app renderer.
    public func fetchOsdStatus() async throws -> OsdDaemonStatus {
        let url = try DaguAPI.endpointURL(base: baseURL, path: "/api/osd")
        let data = try await DaguAPI.getData(url: url, timeout: 1.5)
        return try DiagdDecoder.decodeOsdStatus(data)
    }

    /// `POST /api/osd` with the canonical `OsdConfig` JSON body.
    public func pushOsdConfig(_ config: OsdConfig) async throws -> OsdDaemonStatus {
        let body = try DaguAPI.osdBody(config)
        let request = try DaguAPI.makePOSTRequest(baseURLString: baseURL, path: "/api/osd", body: body)
        let data = try await DaguAPI.perform(request)
        return try DiagdDecoder.decodeOsdStatus(data)
    }
}
