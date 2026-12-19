// DaguDiag — configuration loading, priority resolution, hot reload and session overrides.
//
// Priority (highest first, dagu.app/2):
//   1. local files (CLI / push-config override):
//        macOS CLI : `--config <path>` / `--config=<path>`
//        iOS/iPadOS: /var/mobile/Media/diag/app-config.json
//                    <App Documents>/app-config.json
//        macOS     : ~/.dagu-diag-app/config.json
//   2. `GET <base>/api/ui/config` (optional, served with the current boot.img)
//   3. the bundled `default-config.json`
//
// `ConfigLoader.resolve()` is the synchronous local → bundle path used at launch/tests.
// `ConfigStore.refreshRemoteIfNeeded()` adds the remote level between local and bundle.  A missing
// local file is skipped; a broken local file is a warning and falls through.  Remote failures
// (404, unreachable, invalid JSON) are silent so the bundled default never shows a red error.
// ConfigStore also adds mtime watching and in-memory overrides (settings / pasted JSON).

import Foundation
import Combine

public struct LoadedConfig: Equatable {
    public let config: AppConfig
    public let source: String
    public let fileURL: URL?
    public let modified: Date?

    public init(config: AppConfig, source: String, fileURL: URL? = nil, modified: Date? = nil) {
        self.config = config
        self.source = source
        self.fileURL = fileURL
        self.modified = modified
    }
}

public struct ConfigLoadResult {
    public let loaded: LoadedConfig
    /// Non-fatal notes: missing CLI path, a broken higher-priority candidate that was skipped, etc.
    public let warnings: [String]

    public init(loaded: LoadedConfig, warnings: [String] = []) {
        self.loaded = loaded
        self.warnings = warnings
    }
}

public struct ConfigLoader {
    public var cliConfigPath: String?
    public var overridePaths: [URL]
    public var bundleDefaultURL: URL?

    public init(cliConfigPath: String? = ConfigLoader.detectCLIConfigPath(),
                overridePaths: [URL] = ConfigLoader.defaultOverrideURLs(),
                bundleDefaultURL: URL? = ConfigLoader.defaultBundleURL()) {
        self.cliConfigPath = cliConfigPath
        self.overridePaths = overridePaths
        self.bundleDefaultURL = bundleDefaultURL
    }

    // MARK: Defaults

    /// macOS only: `--config <path>` or `--config=<path>` from the process arguments.
    public static func detectCLIConfigPath() -> String? {
        #if os(macOS)
        let arguments = CommandLine.arguments
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--config", index + 1 < arguments.count {
                return arguments[index + 1]
            }
            if argument.hasPrefix("--config=") {
                return String(argument.dropFirst("--config=".count))
            }
            index += 1
        }
        #endif
        return nil
    }

    public static func defaultOverrideURLs() -> [URL] {
        var urls: [URL] = []
        #if os(iOS)
        urls.append(URL(fileURLWithPath: "/var/mobile/Media/diag/app-config.json"))
        if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            urls.append(documents.appendingPathComponent("app-config.json"))
        }
        #elseif os(macOS)
        urls.append(FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".dagu-diag-app", isDirectory: true)
            .appendingPathComponent("config.json"))
        #endif
        return urls
    }

    /// Write targets for "save as override", in the same priority order as the read order (the
    /// first writable file wins on the next resolve).
    public static func writableOverrideURLs() -> [URL] {
        defaultOverrideURLs()
    }

    public static func defaultBundleURL() -> URL? {
        Bundle.main.url(forResource: "default-config", withExtension: "json")
    }

    /// Optional layout endpoint served by dagu-diagd alongside the boot image.
    public static let remoteConfigPath = "/api/ui/config"

    public static func remoteConfigURL(base: String) throws -> URL {
        try DaguAPI.endpointURL(base: base, path: remoteConfigPath)
    }

    // MARK: Parsing

    public static func parse(_ data: Data) throws -> AppConfig {
        do {
            let config = try JSONDecoder().decode(AppConfig.self, from: data)
            try config.validate()
            return config
        } catch let error as ConfigError {
            throw error
        } catch let error as DecodingError {
            throw ConfigError.invalid(ConfigLoader.describe(error))
        } catch {
            throw ConfigError.invalid("JSON 解析失败: \(error.localizedDescription)")
        }
    }

    public static func describe(_ error: DecodingError) -> String {
        func path(_ codingPath: [CodingKey]) -> String {
            guard !codingPath.isEmpty else { return "(根)" }
            return codingPath.map { key in
                if let index = key.intValue { return "[\(index)]" }
                return key.stringValue
            }
            .joined(separator: ".")
            .replacingOccurrences(of: ".[", with: "[")
        }
        switch error {
        case .keyNotFound(let key, let context):
            let fullPath = path(context.codingPath + [key])
            return "缺少必填字段 \(fullPath)"
        case .typeMismatch(_, let context):
            return "字段类型不匹配 \(path(context.codingPath)): \(context.debugDescription)"
        case .valueNotFound(_, let context):
            return "缺少值 \(path(context.codingPath)): \(context.debugDescription)"
        case .dataCorrupted(let context):
            return "JSON 内容非法 \(path(context.codingPath)): \(context.debugDescription)"
        @unknown default:
            return "\(error)"
        }
    }

    public static func modificationDate(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
    }

    public static func fileSignature(_ url: URL) -> String {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { return "none" }
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else {
            return "unreadable"
        }
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        return String(format: "%.3f-%lld", modified, size)
    }

    /// A compact fingerprint of every file that can change the resolved config (CLI + overrides).
    public var watchSignature: String {
        var parts: [String] = []
        #if os(macOS)
        if let cli = cliConfigPath?.trimmingCharacters(in: .whitespacesAndNewlines), !cli.isEmpty {
            let url = URL(fileURLWithPath: (cli as NSString).expandingTildeInPath)
            parts.append("cli:\(url.path):\(ConfigLoader.fileSignature(url))")
        }
        #endif
        for url in overridePaths {
            parts.append("ov:\(url.path):\(ConfigLoader.fileSignature(url))")
        }
        return parts.joined(separator: "|")
    }

    // MARK: Resolution

    /// Local files only (CLI + push-config overrides), highest priority first.  Missing files are
    /// skipped silently; a present-but-unreadable/invalid file adds a warning.
    private func localCandidates(warnings: inout [String]) -> [(url: URL, source: String)] {
        let fileManager = FileManager.default
        var candidates: [(url: URL, source: String)] = []

        #if os(macOS)
        if let cli = cliConfigPath?.trimmingCharacters(in: .whitespacesAndNewlines), !cli.isEmpty {
            let url = URL(fileURLWithPath: (cli as NSString).expandingTildeInPath)
            if fileManager.fileExists(atPath: url.path) {
                candidates.append((url, "CLI --config \(url.path)"))
            } else {
                warnings.append("CLI --config 指定的文件不存在: \(url.path)")
            }
        }
        #endif

        for url in overridePaths where fileManager.fileExists(atPath: url.path) {
            candidates.append((url, "外部覆盖 \(url.path)"))
        }
        return candidates
    }

    private func parseCandidate(_ candidate: (url: URL, source: String),
                                warnings: inout [String]) -> LoadedConfig? {
        do {
            let data = try Data(contentsOf: candidate.url)
            let config = try ConfigLoader.parse(data)
            let modified = ConfigLoader.modificationDate(of: candidate.url)
            return LoadedConfig(config: config,
                                source: candidate.source,
                                fileURL: candidate.url,
                                modified: modified)
        } catch {
            warnings.append("跳过 \(candidate.source): \(error.localizedDescription)")
            return nil
        }
    }

    /// Resolve local files only (no bundle, no network).  Returns nil when no local file parses.
    public func resolveLocal() -> ConfigLoadResult? {
        var warnings: [String] = []
        for candidate in localCandidates(warnings: &warnings) {
            if let loaded = parseCandidate(candidate, warnings: &warnings) {
                return ConfigLoadResult(loaded: loaded, warnings: warnings)
            }
        }
        return nil
    }

    /// True when a local CLI/override file exists and parses; remote config must then be skipped.
    public func hasParsedLocalSource() -> Bool {
        var warnings: [String] = []
        for candidate in localCandidates(warnings: &warnings) {
            if (try? ConfigLoader.parse(Data(contentsOf: candidate.url))) != nil {
                return true
            }
        }
        return false
    }

    /// Resolve the highest-priority parseable local or bundled source.  Throws only when no
    /// candidate at all can be read and parsed (the caller then opens with `AppConfig.emergency`).
    public func resolve() throws -> ConfigLoadResult {
        let fileManager = FileManager.default
        var warnings: [String] = []
        let localFileCandidates = localCandidates(warnings: &warnings)

        for candidate in localFileCandidates {
            if let loaded = parseCandidate(candidate, warnings: &warnings) {
                return ConfigLoadResult(loaded: loaded, warnings: warnings)
            }
        }

        var hadCandidate = !localFileCandidates.isEmpty
        if let bundle = bundleDefaultURL {
            if fileManager.fileExists(atPath: bundle.path) {
                hadCandidate = true
                if let loaded = parseCandidate((bundle, "内置默认 \(bundle.lastPathComponent)"),
                                               warnings: &warnings) {
                    return ConfigLoadResult(loaded: loaded, warnings: warnings)
                }
            } else {
                warnings.append("内置默认配置缺失: \(bundle.path)")
            }
        }

        if !hadCandidate {
            throw ConfigError.empty("找不到可用的配置（CLI、外部覆盖与内置 default-config.json 均不存在）")
        }
        throw ConfigError.empty("所有配置来源都无法解析: " + warnings.joined(separator: " | "))
    }
}

// MARK: - Observable config store (hot reload, settings/paste overrides)

@MainActor
public final class ConfigStore: ObservableObject {
    @Published public private(set) var loaded: LoadedConfig
    @Published public private(set) var lastError: String?
    @Published public private(set) var generation: Int = 0
    /// True while the active config comes from an in-memory override (settings or pasted JSON)
    /// rather than a file.  A changed file still wins and clears the pin.
    @Published public private(set) var isPinned: Bool = false
    @Published public private(set) var isWatching: Bool = false

    private var loader: ConfigLoader
    private var timer: Timer?
    private var lastSignature: String = ""
    /// Last successfully parsed `GET /api/ui/config`; kept while no local file exists.
    private var remoteLoaded: LoadedConfig?
    /// Injected in tests; the app uses DaguAPI.getData with a short 2.5 s timeout.
    private let remoteFetcher: (URL) async throws -> Data

    public init(loader: ConfigLoader = ConfigLoader(),
                remoteFetcher: ((URL) async throws -> Data)? = nil) {
        self.loader = loader
        self.remoteFetcher = remoteFetcher ?? { url in
            try await DaguAPI.getData(url: url, timeout: 2.5)
        }
        do {
            let result = try loader.resolve()
            self.loaded = result.loaded
            self.lastError = result.warnings.first
        } catch {
            self.loaded = LoadedConfig(config: AppConfig.emergency,
                                       source: "内置兜底（配置加载失败）",
                                       fileURL: nil,
                                       modified: nil)
            self.lastError = error.localizedDescription
        }
        self.lastSignature = loader.watchSignature
    }

    public var config: AppConfig { loaded.config }

    // MARK: File watching

    public func startWatching(interval: TimeInterval = 1.0) {
        guard timer == nil else { return }
        lastSignature = loader.watchSignature
        let newTimer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkForChanges()
            }
        }
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
        isWatching = true
    }

    public func stopWatching() {
        timer?.invalidate()
        timer = nil
        isWatching = false
    }

    private func checkForChanges() {
        let signature = loader.watchSignature
        guard signature != lastSignature else { return }
        lastSignature = signature
        reloadFromSources()
        Task { [weak self] in
            await self?.refreshRemoteIfNeeded()
        }
    }

    // MARK: Reload / overrides

    /// Drop any in-memory override and re-resolve local → remote cache → bundle synchronously.
    /// A cached remote config is preferred over the bundle while no local file parses; call
    /// `refreshRemoteIfNeeded()` (or `reloadFromSourcesAsync()`) to actually hit the network.
    public func reloadFromSources() {
        do {
            let localParsed = loader.hasParsedLocalSource()
            let result = try loader.resolve()
            lastSignature = loader.watchSignature
            let previous = loaded
            if !localParsed, let remote = remoteLoaded {
                loaded = remote
                lastError = nil
            } else {
                loaded = result.loaded
                lastError = result.warnings.first
            }
            isPinned = false
            if loaded != previous { generation += 1 }
        } catch {
            lastSignature = loader.watchSignature
            lastError = error.localizedDescription
        }
    }

    /// Priority ②: when no local CLI/push-config file parses and no session override is pinned,
    /// try `GET <base>/api/ui/config`.  Success replaces the bundled default; 404, an unreachable
    /// agent or an invalid payload is completely silent (current config stays, no red error).
    public func refreshRemoteIfNeeded() async {
        guard !isPinned else { return }
        guard !loader.hasParsedLocalSource() else { return }
        let base = loaded.config.agent.effectiveBase()
        guard let url = try? ConfigLoader.remoteConfigURL(base: base) else { return }
        do {
            let data = try await remoteFetcher(url)
            let config = try ConfigLoader.parse(data)
            // A local push-config file or a session override that appeared during the fetch wins.
            guard !isPinned, !loader.hasParsedLocalSource() else { return }
            let remote = LoadedConfig(config: config,
                                      source: "远端 /api/ui/config (\(base))",
                                      fileURL: nil,
                                      modified: Date())
            remoteLoaded = remote
            guard remote != loaded else { return }
            loaded = remote
            lastError = nil
            generation += 1
        } catch {
            // Silent fallback: keep the bundle/current config, leave lastError untouched.
        }
    }

    /// One-click Reload Config: local files first, then the optional remote config, then bundle.
    public func reloadFromSourcesAsync() async {
        reloadFromSources()
        await refreshRemoteIfNeeded()
    }

    /// Use a config only for this session (settings apply / pasted JSON preview apply).
    public func applyInMemory(_ config: AppConfig, source: String) {
        let newLoaded = LoadedConfig(config: config, source: source, fileURL: nil, modified: nil)
        let changed = newLoaded != loaded
        loaded = newLoaded
        lastError = nil
        isPinned = true
        remoteLoaded = nil
        if changed { generation += 1 }
    }

    public func applyPasted(_ data: Data, source: String = "粘贴导入（本次会话）") throws {
        let config = try ConfigLoader.parse(data)
        applyInMemory(config, source: source)
    }

    /// Update only the agent settings (base URL / polling cadence) for this session.  On macOS the
    /// edited URL is written to both `base` and `macBase` so `effectiveBase()` uses it.
    public func applyAgentOverrides(base: String? = nil,
                                    pollMs: Int? = nil,
                                    offlineBackoffMs: Int? = nil) {
        var config = loaded.config
        var changed = false
        if let base = base?.trimmingCharacters(in: .whitespacesAndNewlines),
           !base.isEmpty, config.agent.base != base {
            config.agent.base = base
            #if os(macOS)
            config.agent.macBase = base
            #endif
            changed = true
        }
        if let pollMs = pollMs, pollMs >= 100, config.agent.pollMs != pollMs {
            config.agent.pollMs = pollMs
            changed = true
        }
        if let backoff = offlineBackoffMs, backoff >= 1000,
           config.agent.offlineBackoffMs != backoff {
            config.agent.offlineBackoffMs = backoff
            changed = true
        }
        guard changed else { return }
        applyInMemory(config, source: "设置覆盖（本次会话）")
    }

    /// Validate the JSON, write it to the first writable override file (Media → Documents on iOS,
    /// ~/.dagu-diag-app/config.json on macOS) and reload using the normal priority rules.
    @discardableResult
    public func saveOverride(_ data: Data) throws -> URL {
        _ = try ConfigLoader.parse(data)
        let fileManager = FileManager.default
        var lastFailure: Error?
        for url in ConfigLoader.writableOverrideURLs() {
            do {
                try fileManager.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                reloadFromSources()
                return url
            } catch {
                lastFailure = error
                continue
            }
        }
        throw lastFailure ?? ConfigError.unreadable("没有可写的覆盖配置路径")
    }
}
