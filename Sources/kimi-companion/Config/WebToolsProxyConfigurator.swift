import Foundation

/// 托管 `[services.moonshot_search].base_url` 与 `[services.moonshot_fetch].base_url`：
/// 开启时把两个 kimi-code 内置工具服务的地址改指本机 Web 工具代理，关闭时还原（ADR-0023）。
///
/// 写盘沿用 ADR-0017 / 0018 / 0021：`.tmp` 原子替换、保留权限位、不生成 `.bak`；
/// 两个键一起改写，写入前二次读校验，最多 3 次。
public struct WebToolsProxyConfigurator: Sendable {

    public static let defaultPort: UInt16 = 48621
    public static let localHost = "127.0.0.1"
    public static let searchSectionPath: [String] = ["services", "moonshot_search"]
    public static let fetchSectionPath: [String] = ["services", "moonshot_fetch"]
    public static let searchSectionDisplay = "[services.moonshot_search]"
    public static let fetchSectionDisplay = "[services.moonshot_fetch]"
    public static let searchLocalPath = "/search"
    public static let fetchLocalPath = "/fetch"

    public struct Upstreams: Equatable, Sendable {
        public let search: String
        public let fetch: String

        public init(search: String, fetch: String) {
            self.search = search
            self.fetch = fetch
        }
    }

    public let configPath: URL
    public let port: UInt16

    public init(configPath: URL = WebToolsProxyConfigurator.defaultConfigPath, port: UInt16 = defaultPort) {
        self.configPath = configPath
        self.port = port
    }

    public static var defaultConfigPath: URL {
        CommandCodeProxyConfigurator.defaultConfigPath
    }

    public enum Failure: Error, Equatable, Sendable {
        case configMissing
        case unreadable
        case edit(section: String, TOMLBaseURLEditor.EditError)
        case concurrentlyModified
        case writeFailed
        case unsupportedUpstream(String)
        case drifted(current: String)
        case unexpectedLocalBaseURL(String)
        case inconsistentState(search: String, fetch: String)
    }

    public struct EnablePlan: Equatable, Sendable {
        public let upstreams: Upstreams
        public let currentSearchBaseURL: String
        public let currentFetchBaseURL: String
        public let localSearchBaseURL: String
        public let localFetchBaseURL: String
        public let needsRewrite: Bool

        public init(
            upstreams: Upstreams,
            currentSearchBaseURL: String,
            currentFetchBaseURL: String,
            localSearchBaseURL: String,
            localFetchBaseURL: String,
            needsRewrite: Bool
        ) {
            self.upstreams = upstreams
            self.currentSearchBaseURL = currentSearchBaseURL
            self.currentFetchBaseURL = currentFetchBaseURL
            self.localSearchBaseURL = localSearchBaseURL
            self.localFetchBaseURL = localFetchBaseURL
            self.needsRewrite = needsRewrite
        }
    }

    public enum EnableOutcome: Equatable, Sendable {
        case rewritten(upstreams: Upstreams, newSearchBaseURL: String, newFetchBaseURL: String)
        case alreadyLocal(upstreams: Upstreams)
    }

    public enum DisableOutcome: Equatable, Sendable {
        case restored(upstreams: Upstreams)
        case alreadyUpstream(upstreams: Upstreams)
        case leftUntouched(search: String, fetch: String)
    }

    // MARK: - URL 推导

    public static func localSearchBaseURL(port: UInt16 = defaultPort) -> String {
        "http://\(localHost):\(port)\(searchLocalPath)"
    }

    public static func localFetchBaseURL(port: UInt16 = defaultPort) -> String {
        "http://\(localHost):\(port)\(fetchLocalPath)"
    }

    /// 是否为本机代理地址（只校验 scheme / host / port，不校验路径）。
    public static func isLocalBaseURL(_ value: String, port: UInt16 = defaultPort) -> Bool {
        guard let url = URL(string: value),
              url.scheme?.lowercased() == "http",
              url.host == localHost,
              url.port == Int(port)
        else { return false }
        return true
    }

    /// 上游必须是 HTTPS 地址；只用于校验（转发目标固定为 DeepSeek，不用它拼地址）。
    public static func isValidUpstream(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty
        else { return false }
        return true
    }

    // MARK: - 读取 / 计划 / 应用

    public func currentBaseURLs() -> Result<(search: String, fetch: String), Failure> {
        switch readText() {
        case .failure(let failure): return .failure(failure)
        case .success(let text):
            switch readBoth(from: text) {
            case .success(let value): return .success(value)
            case .failure(let failure): return .failure(failure)
            }
        }
    }

    /// 只读规划，不写盘。调用方据此先起监听、再 `applyEnable`。
    public func planEnable(storedUpstreams: Upstreams?) -> Result<EnablePlan, Failure> {
        switch currentBaseURLs() {
        case .failure(let failure): return .failure(failure)
        case .success(let current):
            let localSearch = Self.localSearchBaseURL(port: port)
            let localFetch = Self.localFetchBaseURL(port: port)
            let searchLocal = current.search == localSearch
            let fetchLocal = current.fetch == localFetch
            let searchLocalAny = Self.isLocalBaseURL(current.search, port: port)
            let fetchLocalAny = Self.isLocalBaseURL(current.fetch, port: port)

            if searchLocal && fetchLocal {
                guard let upstreams = storedUpstreams else {
                    return .failure(.unexpectedLocalBaseURL(current.search))
                }
                guard Self.isValidUpstream(upstreams.search), Self.isValidUpstream(upstreams.fetch) else {
                    return .failure(.unsupportedUpstream(
                        !Self.isValidUpstream(upstreams.search) ? upstreams.search : upstreams.fetch
                    ))
                }
                return .success(EnablePlan(
                    upstreams: upstreams,
                    currentSearchBaseURL: current.search,
                    currentFetchBaseURL: current.fetch,
                    localSearchBaseURL: localSearch,
                    localFetchBaseURL: localFetch,
                    needsRewrite: false
                ))
            }
            if searchLocalAny || fetchLocalAny {
                if searchLocalAny && !searchLocal {
                    return .failure(.unexpectedLocalBaseURL(current.search))
                }
                if fetchLocalAny && !fetchLocal {
                    return .failure(.unexpectedLocalBaseURL(current.fetch))
                }
                return .failure(.inconsistentState(search: current.search, fetch: current.fetch))
            }
            guard Self.isValidUpstream(current.search) else {
                return .failure(.unsupportedUpstream(current.search))
            }
            guard Self.isValidUpstream(current.fetch) else {
                return .failure(.unsupportedUpstream(current.fetch))
            }
            let upstreams = Upstreams(search: current.search, fetch: current.fetch)
            if let stored = storedUpstreams, stored != upstreams {
                let drifted = stored.search != upstreams.search ? upstreams.search : upstreams.fetch
                return .failure(.drifted(current: drifted))
            }
            return .success(EnablePlan(
                upstreams: upstreams,
                currentSearchBaseURL: current.search,
                currentFetchBaseURL: current.fetch,
                localSearchBaseURL: localSearch,
                localFetchBaseURL: localFetch,
                needsRewrite: true
            ))
        }
    }

    public func applyEnable(_ plan: EnablePlan) -> Result<EnableOutcome, Failure> {
        if !plan.needsRewrite {
            switch currentBaseURLs() {
            case .failure(let failure): return .failure(failure)
            case .success(let current):
                guard current.search == plan.localSearchBaseURL, current.fetch == plan.localFetchBaseURL else {
                    if Self.isLocalBaseURL(current.search, port: port)
                        || Self.isLocalBaseURL(current.fetch, port: port) {
                        return .failure(.unexpectedLocalBaseURL(
                            current.search == plan.localSearchBaseURL ? current.fetch : current.search
                        ))
                    }
                    return .failure(.drifted(current: current.search))
                }
                return .success(.alreadyLocal(upstreams: plan.upstreams))
            }
        }
        return rewriteBoth(
            expectedSearch: plan.currentSearchBaseURL,
            expectedFetch: plan.currentFetchBaseURL,
            newSearch: plan.localSearchBaseURL,
            newFetch: plan.localFetchBaseURL
        ).map {
            .rewritten(
                upstreams: plan.upstreams,
                newSearchBaseURL: plan.localSearchBaseURL,
                newFetchBaseURL: plan.localFetchBaseURL
            )
        }
    }

    public func disable(storedUpstreams: Upstreams?) -> Result<DisableOutcome, Failure> {
        switch currentBaseURLs() {
        case .failure(let failure): return .failure(failure)
        case .success(let current):
            let localSearch = Self.localSearchBaseURL(port: port)
            let localFetch = Self.localFetchBaseURL(port: port)
            let searchLocal = current.search == localSearch
            let fetchLocal = current.fetch == localFetch

            if searchLocal && fetchLocal {
                guard let upstreams = storedUpstreams,
                      Self.isValidUpstream(upstreams.search), Self.isValidUpstream(upstreams.fetch)
                else {
                    return .success(.leftUntouched(search: current.search, fetch: current.fetch))
                }
                return rewriteBoth(
                    expectedSearch: current.search,
                    expectedFetch: current.fetch,
                    newSearch: upstreams.search,
                    newFetch: upstreams.fetch
                ).map { .restored(upstreams: upstreams) }
            }
            if !searchLocal && !fetchLocal {
                let searchLocalAny = Self.isLocalBaseURL(current.search, port: port)
                let fetchLocalAny = Self.isLocalBaseURL(current.fetch, port: port)
                if searchLocalAny || fetchLocalAny {
                    return .success(.leftUntouched(search: current.search, fetch: current.fetch))
                }
                if let stored = storedUpstreams, stored.search == current.search, stored.fetch == current.fetch {
                    return .success(.alreadyUpstream(upstreams: stored))
                }
            }
            return .success(.leftUntouched(search: current.search, fetch: current.fetch))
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

    private func readBoth(from text: String) -> Result<(search: String, fetch: String), Failure> {
        let search: String
        switch TOMLBaseURLEditor.baseURL(in: text, sectionPath: Self.searchSectionPath) {
        case .success(let value): search = value
        case .failure(let error): return .failure(.edit(section: Self.searchSectionDisplay, error))
        }
        let fetch: String
        switch TOMLBaseURLEditor.baseURL(in: text, sectionPath: Self.fetchSectionPath) {
        case .success(let value): fetch = value
        case .failure(let error): return .failure(.edit(section: Self.fetchSectionDisplay, error))
        }
        return .success((search, fetch))
    }

    private func rewriteBoth(
        expectedSearch: String,
        expectedFetch: String,
        newSearch: String,
        newFetch: String
    ) -> Result<Void, Failure> {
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
            let current: (search: String, fetch: String)
            switch readBoth(from: text) {
            case .success(let value): current = value
            case .failure(let failure): return .failure(failure)
            }
            guard current.search == expectedSearch else {
                return .failure(.drifted(current: current.search))
            }
            guard current.fetch == expectedFetch else {
                return .failure(.drifted(current: current.fetch))
            }
            let updated: String
            switch TOMLBaseURLEditor.replacingBaseURL(
                in: text, sectionPath: Self.searchSectionPath, with: newSearch
            ) {
            case .success(let value): updated = value
            case .failure(let error): return .failure(.edit(section: Self.searchSectionDisplay, error))
            }
            let finalText: String
            switch TOMLBaseURLEditor.replacingBaseURL(
                in: updated, sectionPath: Self.fetchSectionPath, with: newFetch
            ) {
            case .success(let value): finalText = value
            case .failure(let error): return .failure(.edit(section: Self.fetchSectionDisplay, error))
            }
            guard let check = try? Data(contentsOf: configPath), check == before else { continue }
            do {
                try write(finalText)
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
        case .edit(let section, let error):
            switch error {
            case .sectionMissing:
                return "配置里没有 \(section) 段，无法托管 base_url。"
            case .baseURLMissing:
                return "配置的 \(section) 段里没有 base_url 键，无法托管。"
            case .unsupportedValueShape:
                return "\(section) 的 base_url 不是带引号的字符串，未改动配置。"
            }
        case .concurrentlyModified:
            return "config.toml 正在被其他程序修改，请稍后重试。"
        case .writeFailed:
            return "写入 config.toml 失败（权限或磁盘问题），未改动配置。"
        case .unsupportedUpstream(let value):
            return "base_url 不是 HTTPS 上游地址（\(value)），未改动配置。"
        case .drifted(let current):
            return "base_url 已被改成其他地址（\(current)），与记录的原服务地址不一致，未改动配置。"
        case .unexpectedLocalBaseURL(let value):
            return "base_url 指向本机（\(value)），但无法确认原服务地址，未改动配置。"
        case .inconsistentState(let search, let fetch):
            return "两个 service 的 base_url 状态不一致（search=\(search)，fetch=\(fetch)），未改动配置。"
        }
    }
}
