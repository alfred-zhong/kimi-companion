import Foundation
import TOMLKit

/// config.toml 里单个 `[providers.<name>]` 段的可见字段。
public struct KimiProviderEntry: Sendable, Equatable {
    /// 段名，逐字（含空格，如 `OpenCode Go`）。
    public let name: String
    public let baseURL: String?
    /// 内联 `api_key`；空 / 全空白 → nil（等于「没有凭据」）。
    public let apiKey: String?
    /// 该段是否用 `api_key_env` 指定凭据。本 app 不解析环境变量，遇此标记视为凭据不可解析。
    public let usesAPIKeyEnv: Bool

    public init(name: String, baseURL: String?, apiKey: String?, usesAPIKeyEnv: Bool) {
        self.name = name
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.usesAPIKeyEnv = usesAPIKeyEnv
    }
}

/// `~/.kimi-code/config.toml` 中本 app 关心的部分。
public struct KimiConfig: Sendable, Equatable {
    /// `default_model`，形如 `OpenCode Go/deepseek-v4.1-flash`。
    public let defaultModel: String?
    /// `[providers.<段名>]` → 条目。段名保留原样大小写与空格。
    public let providers: [String: KimiProviderEntry]
    /// `[services.<段名>]` → 条目：kimi-code 的内置工具服务段（如 `moonshot_search`）。
    /// 本 app 只把它当作 `Kimi` 的凭据来源（ADR-0008），不参与余额 / 配额路由。
    public let services: [String: KimiProviderEntry]

    public init(
        defaultModel: String?,
        providers: [String: KimiProviderEntry],
        services: [String: KimiProviderEntry] = [:]
    ) {
        self.defaultModel = defaultModel
        self.providers = providers
        self.services = services
    }

    public func provider(_ name: String) -> KimiProviderEntry? { providers[name] }

    public func service(_ name: String) -> KimiProviderEntry? { services[name] }

    /// 按**凭据路径**取段：裸段名（`DeepSeek`）查 `[providers.DeepSeek]`；
    /// `services.<段名>`（`services.moonshot_search`）查 `[services.moonshot_search]`。
    ///
    /// 先查 provider 段、再解析点号，因此段名本身含 `.` 的 provider
    /// （TOML 里写 `[providers."a.b"]`）不会被误当成 services 路径。
    public func credentialSection(_ path: String) -> KimiProviderEntry? {
        if let entry = providers[path] { return entry }
        guard let dot = path.firstIndex(of: "."), path[..<dot] == "services" else { return nil }
        return services[String(path[path.index(after: dot)...])]
    }

    /// 生成一个只替换指定 provider 段 `base_url` 的副本（保留凭据及其余字段）。
    public func replacingProviderBaseURL(_ baseURL: String, forProvider name: String) -> KimiConfig {
        guard let entry = providers[name] else { return self }
        var updated = providers
        updated[name] = KimiProviderEntry(
            name: entry.name,
            baseURL: baseURL,
            apiKey: entry.apiKey,
            usesAPIKeyEnv: entry.usesAPIKeyEnv
        )
        return KimiConfig(defaultModel: defaultModel, providers: updated, services: services)
    }
}

/// 一次 config.toml 读取的结果。
public enum KimiConfigLoad: Sendable, Equatable {
    case loaded(KimiConfig)
    /// 文件不存在 / 无权限 / 非 UTF-8；reason 是可直接展示的中文文案。
    case unreadable(String)
    /// 文件可读但 TOML 非法。
    case malformed

    public var config: KimiConfig? {
        if case .loaded(let c) = self { return c }
        return nil
    }
}

/// 读 kimi-code 的 `~/.kimi-code/config.toml`。
///
/// 只做一件事：把 `default_model`、`[providers.*]` 段与 `[services.*]` 段里的
/// `base_url` / `api_key` 读出来（services 段只作 `Kimi` 的凭据来源，ADR-0008）。
/// **不读** `api_key_env`（不调用 `getenv`）、不读 Keychain、不读本地 kimi-code HTTP server
/// （`~/.kimi-code/server/instances/*.json`、`server.token`、`mcp.json` 一律不碰）。
public struct KimiConfigSource: Sendable {
    public let configPath: String
    private let cache = LoadCache()

    public init(homeDir: String = NSHomeDirectory()) {
        self.configPath = "\(homeDir)/.kimi-code/config.toml"
    }

    /// 显式指定路径（SelfCheck 用临时文件）。
    public init(configPath: String) {
        self.configPath = configPath
    }

    public func load() -> KimiConfigLoad {
        let url = URL(fileURLWithPath: configPath)
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let mtime = values.contentModificationDate
        else {
            return .unreadable("未找到 \(configPath)")
        }
        let size = UInt64(max(values.fileSize ?? 0, 0))
        if let cached = cache.lookup(path: configPath, mtime: mtime, size: size) {
            return cached
        }
        guard let raw = try? String(contentsOfFile: configPath, encoding: .utf8) else {
            return .unreadable("未找到 \(configPath)")
        }
        guard let root = try? TOMLTable(string: raw) else {
            let result = KimiConfigLoad.malformed
            cache.store(path: configPath, mtime: mtime, size: size, result: result)
            return result
        }
        let providers = Self.parseSections(root["providers"]?.table)
        let services = Self.parseSections(root["services"]?.table)
        let result = KimiConfigLoad.loaded(KimiConfig(
            defaultModel: root["default_model"]?.string,
            providers: providers,
            services: services
        ))
        cache.store(path: configPath, mtime: mtime, size: size, result: result)
        return result
    }

    /// 把一张 TOML 表（`[providers.*]` / `[services.*]`）解析成「段名 → 条目」。
    static func parseSections(_ table: TOMLTable?) -> [String: KimiProviderEntry] {
        guard let table else { return [:] }
        var entries: [String: KimiProviderEntry] = [:]
        for name in table.keys {
            // `.table` 是 TOMLKit 的唯一正确取法；`as? TOMLTable` 恒为 nil（subscript 返回 TOMLValueConvertible?）。
            guard let entry = table[name]?.table else { continue }
            let inlineKey = entry["api_key"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let envName = entry["api_key_env"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            entries[name] = KimiProviderEntry(
                name: name,
                baseURL: entry["base_url"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                apiKey: (inlineKey?.isEmpty == false) ? inlineKey : nil,
                usesAPIKeyEnv: (envName?.isEmpty == false)
            )
        }
        return entries
    }
}

/// 单文件 mtime + size 缓存：config.toml 未变化时不重复读盘与 TOML 解析。
/// `KimiConfigSource` 可能被并发调用（定时 tick 与手动刷新），访问经锁串行化。
private final class LoadCache: @unchecked Sendable {
    private struct Entry {
        let path: String
        let mtime: Date
        let size: UInt64
        let result: KimiConfigLoad
    }

    private let lock = NSLock()
    private var entry: Entry?

    func lookup(path: String, mtime: Date, size: UInt64) -> KimiConfigLoad? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry,
              entry.path == path,
              entry.mtime == mtime,
              entry.size == size
        else { return nil }
        return entry.result
    }

    func store(path: String, mtime: Date, size: UInt64, result: KimiConfigLoad) {
        lock.lock()
        defer { lock.unlock() }
        entry = Entry(path: path, mtime: mtime, size: size, result: result)
    }
}

/// 由已解析的 `KimiConfig` 提供 provider 凭据的 `CredentialSource`。///
/// 与 omp-companion 的区别：那边凭据来自偏好面板（UserDefaults），这边只认 config.toml 的内联
/// `api_key`。协议形状保持不变（`resolve(_ name: String) -> String?`），
/// 因此 `BalanceProvider` 的实现可以保持平行。
/// `name` 是凭据路径，逐字（如 `OpenCode Go` / `services.moonshot_search`）。
public struct TomlCredentialSource: CredentialSource {
    public let config: KimiConfig?

    public init(config: KimiConfig?) {
        self.config = config
    }

    public func resolve(_ name: String) -> String? {
        config?.credentialSection(name)?.apiKey
    }
}
