import Foundation

/// 托管 `[providers.CommandCode].base_url`：开启时把 kimi-code 的 `base_url` 改指本机，关闭时还原（ADR-0021）。
///
/// 写盘沿用 ADR-0017 / 0018：`.tmp` 原子替换、保留权限位、不生成 `.bak`；
/// 写入前二次读校验，最多 3 次。
public struct CommandCodeProxyConfigurator: Sendable {

    public static let defaultPort: UInt16 = 48620
    public static let defaultUpstreamBaseURL = "https://api.commandcode.ai/provider/v1"
    public static let localHost = "127.0.0.1"

    public let configPath: URL
    public let port: UInt16

    public init(configPath: URL = CommandCodeProxyConfigurator.defaultConfigPath, port: UInt16 = defaultPort) {
        self.configPath = configPath
        self.port = port
    }

    public static var defaultConfigPath: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".kimi-code", isDirectory: true)
            .appendingPathComponent("config.toml", isDirectory: false)
    }

    public enum Failure: Error, Equatable, Sendable {
        case configMissing
        case unreadable
        case edit(CommandCodeBaseURLEditor.EditError)
        case concurrentlyModified
        case writeFailed
        case unsupportedUpstream(String)
        case drifted(current: String)
        case unexpectedLocalBaseURL(String)
    }

    public struct EnablePlan: Equatable, Sendable {
        public let upstream: String
        public let currentBaseURL: String
        public let localBaseURL: String
        public let needsRewrite: Bool

        public init(upstream: String, currentBaseURL: String, localBaseURL: String, needsRewrite: Bool) {
            self.upstream = upstream
            self.currentBaseURL = currentBaseURL
            self.localBaseURL = localBaseURL
            self.needsRewrite = needsRewrite
        }
    }

    public enum EnableOutcome: Equatable, Sendable {
        case rewritten(upstream: String, newBaseURL: String)
        case alreadyLocal(upstream: String)
    }

    public enum DisableOutcome: Equatable, Sendable {
        case restored(upstream: String)
        case alreadyUpstream(upstream: String)
        case leftUntouched(current: String)
    }

    // MARK: - URL 推导

    /// 校验代理上游（HTTPS）并推导指向本机的 `base_url`：本机 origin + 上游路径。
    public static func localBaseURL(forUpstream upstream: String, port: UInt16 = defaultPort) -> String? {
        let trimmed = upstream.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty
        else { return nil }
        var path = url.path
        if path == "/" { path = "" }
        while path.hasSuffix("/") { path.removeLast() }
        return "http://\(localHost):\(port)\(path)"
    }

    public static func isLocalBaseURL(_ value: String, port: UInt16 = defaultPort) -> Bool {
        guard let url = URL(string: value),
              url.scheme?.lowercased() == "http",
              url.host == localHost,
              url.port == Int(port)
        else { return false }
        return true
    }

    // MARK: - 读取 / 计划 / 应用

    public func currentBaseURL() -> Result<String, Failure> {
        switch readText() {
        case .failure(let failure): return .failure(failure)
        case .success(let text):
            switch CommandCodeBaseURLEditor.baseURL(in: text) {
            case .success(let value): return .success(value)
            case .failure(let error): return .failure(.edit(error))
            }
        }
    }

    /// 只读规划，不写盘。调用方据此先起监听、再 `applyEnable`。
    public func planEnable(storedUpstream: String?) -> Result<EnablePlan, Failure> {
        switch currentBaseURL() {
        case .failure(let failure): return .failure(failure)
        case .success(let current):
            if Self.isLocalBaseURL(current, port: port) {
                let fallback = Self.localBaseURL(forUpstream: Self.defaultUpstreamBaseURL, port: port)
                let upstream = storedUpstream ?? (current == fallback ? Self.defaultUpstreamBaseURL : nil)
                guard let upstream,
                      Self.localBaseURL(forUpstream: upstream, port: port) == current
                else { return .failure(.unexpectedLocalBaseURL(current)) }
                return .success(EnablePlan(
                    upstream: upstream,
                    currentBaseURL: current,
                    localBaseURL: current,
                    needsRewrite: false
                ))
            }
            guard let local = Self.localBaseURL(forUpstream: current, port: port) else {
                return .failure(.unsupportedUpstream(current))
            }
            if let stored = storedUpstream, current != stored {
                return .failure(.drifted(current: current))
            }
            return .success(EnablePlan(
                upstream: current,
                currentBaseURL: current,
                localBaseURL: local,
                needsRewrite: true
            ))
        }
    }

    public func applyEnable(_ plan: EnablePlan) -> Result<EnableOutcome, Failure> {
        if !plan.needsRewrite {
            switch currentBaseURL() {
            case .failure(let failure): return .failure(failure)
            case .success(let current):
                guard current == plan.localBaseURL else {
                    if Self.isLocalBaseURL(current, port: port) {
                        return .failure(.unexpectedLocalBaseURL(current))
                    }
                    return .failure(.drifted(current: current))
                }
                return .success(.alreadyLocal(upstream: plan.upstream))
            }
        }
        return rewriteBaseURL(
            expectedCurrent: plan.currentBaseURL,
            newValue: plan.localBaseURL
        ).map { .rewritten(upstream: plan.upstream, newBaseURL: plan.localBaseURL) }
    }

    public func disable(storedUpstream: String?) -> Result<DisableOutcome, Failure> {
        switch currentBaseURL() {
        case .failure(let failure): return .failure(failure)
        case .success(let current):
            if Self.isLocalBaseURL(current, port: port) {
                let upstream = storedUpstream ?? Self.defaultUpstreamBaseURL
                guard let expectedLocal = Self.localBaseURL(forUpstream: upstream, port: port),
                      current == expectedLocal
                else {
                    return .success(.leftUntouched(current: current))
                }
                return rewriteBaseURL(expectedCurrent: current, newValue: upstream)
                    .map { .restored(upstream: upstream) }
            }
            if let stored = storedUpstream, current == stored {
                return .success(.alreadyUpstream(upstream: stored))
            }
            return .success(.leftUntouched(current: current))
        }
    }

    // MARK: - 文件层

    private func readText() -> Result<String, Failure> {
        guard FileManager.default.fileExists(atPath: configPath.path) else {
            return .failure(.configMissing)
        }
        guard let data = try? Data(contentsOf: configPath),
              let text = String(data: data, encoding: .utf8)
        else { return .failure(.unreadable) }
        return .success(text)
    }

    private func rewriteBaseURL(expectedCurrent: String, newValue: String) -> Result<Void, Failure> {
        guard FileManager.default.fileExists(atPath: configPath.path) else {
            return .failure(.configMissing)
        }
        for _ in 0..<3 {
            guard let before = try? Data(contentsOf: configPath),
                  let text = String(data: before, encoding: .utf8)
            else {
                return FileManager.default.fileExists(atPath: configPath.path)
                    ? .failure(.unreadable)
                    : .failure(.configMissing)
            }
            let current: String
            switch CommandCodeBaseURLEditor.baseURL(in: text) {
            case .success(let value): current = value
            case .failure(let error): return .failure(.edit(error))
            }
            guard current == expectedCurrent else {
                return .failure(.drifted(current: current))
            }
            let updated: String
            switch CommandCodeBaseURLEditor.replacingBaseURL(in: text, with: newValue) {
            case .success(let value): updated = value
            case .failure(let error): return .failure(.edit(error))
            }
            guard let check = try? Data(contentsOf: configPath), check == before else { continue }
            do {
                try write(updated)
                return .success(())
            } catch {
                return .failure(.writeFailed)
            }
        }
        return .failure(.concurrentlyModified)
    }

    private func write(_ text: String) throws {
        let fm = FileManager.default
        let directory = configPath.deletingLastPathComponent()
        let tmp = directory.appendingPathComponent(
            "\(configPath.lastPathComponent).tmp-\(UUID().uuidString)"
        )
        defer { try? fm.removeItem(at: tmp) }
        try Data(text.utf8).write(to: tmp)
        if let permissions = try? fm.attributesOfItem(atPath: configPath.path)[.posixPermissions] as? NSNumber {
            try? fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: tmp.path)
        }
        _ = try fm.replaceItemAt(configPath, withItemAt: tmp)
    }

    public static func message(for failure: Failure) -> String {
        switch failure {
        case .configMissing:
            return "找不到 ~/.kimi-code/config.toml。"
        case .unreadable:
            return "config.toml 读取失败（可能不是 UTF-8 文本）。"
        case .edit(.providerSectionMissing):
            return "配置里没有 [providers.CommandCode] 段，无法托管 base_url。"
        case .edit(.baseURLMissing):
            return "配置的 [providers.CommandCode] 段里没有 base_url 键，无法托管。"
        case .edit(.unsupportedValueShape):
            return "[providers.CommandCode] 的 base_url 不是带引号的字符串，未改动配置。"
        case .concurrentlyModified:
            return "config.toml 正在被其他程序修改，请稍后重试。"
        case .writeFailed:
            return "写入 config.toml 失败（权限或磁盘问题），未改动配置。"
        case .unsupportedUpstream(let value):
            return "base_url 不是 HTTPS 上游地址（\(value)），未改动配置。"
        case .drifted(let current):
            return "base_url 已被改成其他地址（\(current)），与记录的上游不一致，未改动配置。"
        case .unexpectedLocalBaseURL(let value):
            return "base_url 指向本机（\(value)），但无法确认原上游地址，未改动配置。"
        }
    }
}
