// DaguDiag — configuration loading, priority resolution, hot reload and session overrides.
//
// Priority (highest first):
//   1. macOS CLI `--config <path>` / `--config=<path>`
//   2. external override files:
//        iOS/iPadOS : /var/mobile/Media/diag/app-config.json
//                     <App Documents>/app-config.json
//        macOS      : ~/.dagu-diag-app/config.json
//   3. the bundled `default-config.json`
//
// A missing file is skipped.  A file that exists but does not parse is reported as a warning and
// the loader falls through to the next source (so a broken override never bricks the app).
// ConfigStore adds mtime watching and in-memory overrides (settings / pasted JSON).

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

    /// Resolve the highest-priority parseable source.  Throws only when no candidate at all can be
    /// read and parsed (the caller then opens with `AppConfig.emergency` and shows the error).
    public func resolve() throws -> ConfigLoadResult {
        let fileManager = FileManager.default
        var candidates: [(url: URL, source: String)] = []
        var warnings: [String] = []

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

        if let bundle = bundleDefaultURL {
            if fileManager.fileExists(atPath: bundle.path) {
                candidates.append((bundle, "内置默认 \(bundle.lastPathComponent)"))
            } else {
                warnings.append("内置默认配置缺失: \(bundle.path)")
            }
        }

        for candidate in candidates {
            do {
                let data = try Data(contentsOf: candidate.url)
                let config = try ConfigLoader.parse(data)
                let modified = ConfigLoader.modificationDate(of: candidate.url)
                return ConfigLoadResult(
                    loaded: LoadedConfig(config: config,
                                         source: candidate.source,
                                         fileURL: candidate.url,
                                         modified: modified),
                    warnings: warnings)
            } catch {
                warnings.append("跳过 \(candidate.source): \(error.localizedDescription)")
            }
        }

        if candidates.isEmpty {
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

    public init(loader: ConfigLoader = ConfigLoader()) {
        self.loader = loader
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
    }

    // MARK: Reload / overrides

    /// One-click Reload Config: drop any in-memory override and re-resolve CLI → overrides → bundle.
    public func reloadFromSources() {
        do {
            let result = try loader.resolve()
            lastSignature = loader.watchSignature
            let changed = result.loaded != loaded
            loaded = result.loaded
            lastError = result.warnings.first
            isPinned = false
            if changed { generation += 1 }
        } catch {
            lastSignature = loader.watchSignature
            lastError = error.localizedDescription
        }
    }

    /// Use a config only for this session (settings apply / pasted JSON preview apply).
    public func applyInMemory(_ config: AppConfig, source: String) {
        let newLoaded = LoadedConfig(config: config, source: source, fileURL: nil, modified: nil)
        let changed = newLoaded != loaded
        loaded = newLoaded
        lastError = nil
        isPinned = true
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
