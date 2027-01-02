import Foundation

/// 设置窗口开关 / 启动对账背后的编排（ADR-0023）。
/// 只跑在主线程；把「计划 → 起监听 → 写配置」的顺序与 fail-safe 集中在一处。
@MainActor
final class WebToolsProxyCoordinator {

    struct Alert: Equatable {
        let title: String
        let info: String
    }

    private struct EnableFailure: Error {
        let message: String
    }

    let store: SettingsStore
    let port: UInt16
    let configurator: WebToolsProxyConfigurator
    private let makeServer: (UInt16) -> WebToolsProxyServer?
    private var server: WebToolsProxyServer?
    /// 运行期监听意外失败时由 AppDelegate 注入的弹窗回调（已在主线程）。
    var onRuntimeAlert: ((Alert) -> Void)?

    init(
        store: SettingsStore,
        port: UInt16 = WebToolsProxyConfigurator.defaultPort,
        configPath: URL = WebToolsProxyConfigurator.defaultConfigPath,
        makeServer: ((UInt16) -> WebToolsProxyServer?)? = nil
    ) {
        self.store = store
        self.port = port
        self.configurator = WebToolsProxyConfigurator(configPath: configPath, port: port)
        self.makeServer = makeServer ?? { port in
            WebToolsProxyServer(port: port)
        }
    }

    /// 启动时按持久化开关对账；返回需要弹给用户的失败说明（成功为 nil）。
    func reconcileOnLaunch() -> Alert? {
        guard store.webToolsProxyEnabled else {
            store.webToolsProxyStatus = nil
            return nil
        }
        let stored = store.webToolsProxyUpstreams
        switch performEnable(storedUpstreams: stored, onLaunch: true) {
        case .success:
            return nil
        case .failure(let failure):
            store.webToolsProxyEnabled = false
            return Alert(title: "Web 工具本地代理未启动", info: failure.message)
        }
    }

    func enableFromUI() -> Alert? {
        guard !store.webToolsProxyEnabled else { return nil }
        switch performEnable(storedUpstreams: store.webToolsProxyUpstreams, onLaunch: false) {
        case .success(let info):
            return Alert(
                title: "Web 工具本地代理已开启",
                info: info ?? ""
            )
        case .failure(let failure):
            return Alert(title: "未开启 Web 工具本地代理", info: failure.message)
        }
    }

    func disableFromUI() -> Alert? {
        guard store.webToolsProxyEnabled || server != nil else { return nil }
        let stored = store.webToolsProxyUpstreams
        switch configurator.disable(storedUpstreams: stored) {
        case .failure(let failure):
            let message = WebToolsProxyConfigurator.message(for: failure)
            store.webToolsProxyStatus = "关闭失败：\(message)"
            return Alert(
                title: "未关闭 Web 工具本地代理",
                info: "\(message)\n代理继续运行，避免 base_url 指向无人监听的地址。"
            )
        case .success(let outcome):
            stopServer()
            store.webToolsProxyEnabled = false
            store.webToolsProxyUpstreams = nil
            store.webToolsProxyStatus = nil
            let info: String
            switch outcome {
            case .restored(let upstreams):
                info = "已把 config.toml 的 search / fetch base_url 还原为 \(upstreams.search) 与 \(upstreams.fetch)。若 Kimi Code 未生效请重启 Kimi Code。"
            case .alreadyUpstream:
                info = "配置里的 base_url 已是原服务地址，未改动。"
            case .leftUntouched(let search, let fetch):
                if WebToolsProxyConfigurator.isLocalBaseURL(search, port: port)
                    || WebToolsProxyConfigurator.isLocalBaseURL(fetch, port: port) {
                    info = "配置里的 base_url 仍是本机地址（search=\(search)，fetch=\(fetch)），未改动；本地代理已停止。"
                } else {
                    info = "配置里的 base_url 当前是 search=\(search)，fetch=\(fetch)，不是本机地址，未改动。"
                }
            }
            return Alert(title: "已关闭 Web 工具本地代理", info: info)
        }
    }

    // MARK: - 开启 / 对账

    private func performEnable(
        storedUpstreams: WebToolsProxyConfigurator.Upstreams?,
        onLaunch: Bool
    ) -> Result<String?, EnableFailure> {
        let plan: WebToolsProxyConfigurator.EnablePlan
        switch configurator.planEnable(storedUpstreams: storedUpstreams) {
        case .success(let value):
            plan = value
        case .failure(let failure):
            return failEnable(
                message: WebToolsProxyConfigurator.message(for: failure),
                storedUpstreams: storedUpstreams
            )
        }

        guard let candidate = makeServer(port) else {
            return failEnable(
                message: "无法初始化本地代理。",
                storedUpstreams: plan.upstreams
            )
        }
        candidate.onRuntimeFailure = { [weak self] detail in
            Task { @MainActor in
                self?.handleRuntimeFailure(detail)
            }
        }

        switch candidate.start(timeout: 3) {
        case .failure(let startFailure):
            candidate.stop()
            let detail = Self.message(for: startFailure, port: port)
            return failEnable(
                message: detail,
                storedUpstreams: plan.upstreams
            )
        case .success:
            break
        }

        // 无论是否需要改写，都复用 applyEnable 的二次校验：plan 与起监听之间配置若被改动，
        // 这里能拦住并进入 fail-safe。
        switch configurator.applyEnable(plan) {
        case .failure(let failure):
            candidate.stop()
            return failEnable(
                message: WebToolsProxyConfigurator.message(for: failure),
                storedUpstreams: plan.upstreams
            )
        case .success:
            break
        }

        stopServer()
        server = candidate
        store.webToolsProxyUpstreams = plan.upstreams
        store.webToolsProxyEnabled = true
        store.webToolsProxyStatus = "运行中 · 127.0.0.1:\(port)"
        if onLaunch {
            return .success(nil)
        }
        let info = "已将 [services.moonshot_search].base_url 指向 \(plan.localSearchBaseURL)，[services.moonshot_fetch].base_url 指向 \(plan.localFetchBaseURL)，转发目标为 DeepSeek Search / Fetch API。\n需保持 kimi-companion 运行；若 Kimi Code 未生效请重启 Kimi Code。"
        return .success(info)
    }

    private func failEnable(
        message: String,
        storedUpstreams: WebToolsProxyConfigurator.Upstreams?
    ) -> Result<String?, EnableFailure> {
        var restoreFailure: String?
        // fail-safe：绝不留下「base_url 指向本机却无人监听」的配置。
        switch configurator.disable(storedUpstreams: storedUpstreams) {
        case .failure(let failure):
            restoreFailure = WebToolsProxyConfigurator.message(for: failure)
        case .success(.restored), .success(.alreadyUpstream):
            break
        case .success(.leftUntouched(let search, let fetch)):
            if WebToolsProxyConfigurator.isLocalBaseURL(search, port: port)
                || WebToolsProxyConfigurator.isLocalBaseURL(fetch, port: port) {
                restoreFailure = "配置仍指向本机（search=\(search)，fetch=\(fetch)），无法确认原服务地址。"
            }
        }
        stopServer()
        store.webToolsProxyEnabled = false
        // 还原失败时保留原上游记录，方便用户 / 下次重试手动恢复；还原成功才清掉。
        if restoreFailure == nil {
            store.webToolsProxyUpstreams = nil
        } else if let storedUpstreams {
            store.webToolsProxyUpstreams = storedUpstreams
        }
        var combined = message
        if let restoreFailure {
            combined += "\n还原 base_url 失败：\(restoreFailure)。请手动检查 config.toml。"
        }
        store.webToolsProxyStatus = "未运行：\(combined)"
        return .failure(EnableFailure(message: combined))
    }

    /// 监听 ready 后意外失败：尽力还原配置并停用开关，避免「base_url 指向本机却无人监听」。
    private func handleRuntimeFailure(_ detail: String) {
        guard store.webToolsProxyEnabled || server != nil else { return }
        let stored = store.webToolsProxyUpstreams
        let restoreResult = configurator.disable(storedUpstreams: stored)
        stopServer()
        store.webToolsProxyEnabled = false
        var info = "\(detail)。本地代理已停止。"
        switch restoreResult {
        case .failure(let failure):
            info += "\n还原 base_url 失败：\(WebToolsProxyConfigurator.message(for: failure))。请手动检查 config.toml。"
            if let stored { store.webToolsProxyUpstreams = stored }
        case .success(let outcome):
            store.webToolsProxyUpstreams = nil
            switch outcome {
            case .restored(let upstreams):
                info += "\n已把 config.toml 的 base_url 还原为 \(upstreams.search) 与 \(upstreams.fetch)。若 Kimi Code 未生效请重启 Kimi Code。"
            case .alreadyUpstream:
                break
            case .leftUntouched(let search, let fetch):
                info += "\n配置里的 base_url 当前是 search=\(search)，fetch=\(fetch)，未改动。"
            }
        }
        store.webToolsProxyStatus = "已停止：\(detail)"
        onRuntimeAlert?(Alert(title: "Web 工具本地代理已停止", info: info))
    }

    private func stopServer() {
        server?.stop()
        server = nil
    }

    private static func message(for failure: WebToolsProxyServer.StartFailure, port: UInt16) -> String {
        switch failure {
        case .invalidPort:
            return "监听端口无效（\(port)）。"
        case .listenerFailed(let detail):
            return detail
        case .timedOut:
            return "启动本地监听超时。"
        }
    }
}
