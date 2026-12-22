import Foundation

/// 设置窗口开关 / 启动对账背后的编排（ADR-0021）。
/// 只跑在主线程；把「计划 → 起监听 → 写配置」的顺序与 fail-safe 集中在一处。
@MainActor
final class CommandCodeProxyCoordinator {

    struct Alert: Equatable {
        let title: String
        let info: String
    }

    private struct EnableFailure: Error {
        let message: String
    }

    let store: SettingsStore
    let port: UInt16
    let configurator: CommandCodeProxyConfigurator
    private let makeServer: (UInt16, String) -> CommandCodeProxyServer?
    private var server: CommandCodeProxyServer?
    /// 运行期监听意外失败时由 AppDelegate 注入的弹窗回调（已在主线程）。
    var onRuntimeAlert: ((Alert) -> Void)?

    init(
        store: SettingsStore,
        port: UInt16 = CommandCodeProxyConfigurator.defaultPort,
        configPath: URL = CommandCodeProxyConfigurator.defaultConfigPath,
        makeServer: ((UInt16, String) -> CommandCodeProxyServer?)? = nil
    ) {
        self.store = store
        self.port = port
        self.configurator = CommandCodeProxyConfigurator(configPath: configPath, port: port)
        self.makeServer = makeServer ?? { port, upstream in
            try? CommandCodeProxyServer(port: port, upstreamBaseURL: upstream)
        }
    }

    /// 启动时按持久化开关对账；返回需要弹给用户的失败说明（成功为 nil）。
    func reconcileOnLaunch() -> Alert? {
        guard store.commandCodeProxyEnabled else {
            store.commandCodeProxyStatus = nil
            return nil
        }
        let stored = store.commandCodeProxyUpstreamBaseURL
        switch performEnable(storedUpstream: stored, onLaunch: true) {
        case .success:
            return nil
        case .failure(let failure):
            store.commandCodeProxyEnabled = false
            return Alert(title: "CommandCode 本地代理未启动", info: failure.message)
        }
    }

    func enableFromUI() -> Alert? {
        guard !store.commandCodeProxyEnabled else { return nil }
        switch performEnable(storedUpstream: nil, onLaunch: false) {
        case .success(let info):
            return Alert(
                title: "CommandCode 本地代理已开启",
                info: info ?? ""
            )
        case .failure(let failure):
            return Alert(title: "未开启 CommandCode 本地代理", info: failure.message)
        }
    }

    func disableFromUI() -> Alert? {
        guard store.commandCodeProxyEnabled || server != nil else { return nil }
        let stored = store.commandCodeProxyUpstreamBaseURL
        switch configurator.disable(storedUpstream: stored) {
        case .failure(let failure):
            let message = CommandCodeProxyConfigurator.message(for: failure)
            store.commandCodeProxyStatus = "关闭失败：\(message)"
            return Alert(
                title: "未关闭 CommandCode 本地代理",
                info: "\(message)\n代理继续运行，避免 base_url 指向无人监听的地址。"
            )
        case .success(let outcome):
            stopServer()
            store.commandCodeProxyEnabled = false
            store.commandCodeProxyUpstreamBaseURL = nil
            store.commandCodeProxyStatus = nil
            let info: String
            switch outcome {
            case .restored(let upstream):
                info = "已把 config.toml 的 base_url 还原为 \(upstream)。若 Kimi Code 未生效请重启 Kimi Code。"
            case .alreadyUpstream:
                info = "配置里的 base_url 已是代理上游，未改动。"
            case .leftUntouched(let current):
                if CommandCodeProxyConfigurator.isLocalBaseURL(current, port: port) {
                    info = "配置里的 base_url 是本机地址（\(current)），但不是托管的代理地址，未改动；本地代理已停止。"
                } else {
                    info = "配置里的 base_url 当前是 \(current)，不是本机地址，未改动。"
                }
            }
            return Alert(title: "已关闭 CommandCode 本地代理", info: info)
        }
    }

    // MARK: - 开启 / 对账

    private func performEnable(storedUpstream: String?, onLaunch: Bool) -> Result<String?, EnableFailure> {
        let plan: CommandCodeProxyConfigurator.EnablePlan
        switch configurator.planEnable(storedUpstream: storedUpstream) {
        case .success(let value):
            plan = value
        case .failure(let failure):
            return failEnable(
                message: CommandCodeProxyConfigurator.message(for: failure),
                storedUpstream: storedUpstream
            )
        }

        guard let candidate = makeServer(port, plan.upstream) else {
            return failEnable(
                message: "无法初始化本地代理（上游地址 \(plan.upstream) 不可用）。",
                storedUpstream: plan.upstream,
                restore: true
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
                storedUpstream: plan.upstream,
                restore: true
            )
        case .success:
            break
        }

        // 无论是否需要改写，都复用 applyEnable 的二次校验：plan 与起监听之间配置若被改动，
        // 这里能拦住并进入 fail-safe（不再出现「已本机路径跳过复核」）。
        switch configurator.applyEnable(plan) {
        case .failure(let failure):
            candidate.stop()
            return failEnable(
                message: CommandCodeProxyConfigurator.message(for: failure),
                storedUpstream: plan.upstream,
                restore: true
            )
        case .success:
            break
        }

        stopServer()
        server = candidate
        store.commandCodeProxyUpstreamBaseURL = plan.upstream
        store.commandCodeProxyEnabled = true
        store.commandCodeProxyStatus = "运行中 · 127.0.0.1:\(port)"
        if onLaunch {
            return .success(nil)
        }
        let info = "已将 [providers.CommandCode].base_url 指向 \(plan.localBaseURL)，代理上游为 \(plan.upstream)。\n需保持 kimi-companion 运行；若 Kimi Code 未生效请重启 Kimi Code。"
        return .success(info)
    }

    private func failEnable(
        message: String,
        storedUpstream: String?,
        restore: Bool = true
    ) -> Result<String?, EnableFailure> {
        var restoreFailure: String?
        if restore {
            // fail-safe：绝不留下「base_url 指向本机却无人监听」的配置。
            switch configurator.disable(storedUpstream: storedUpstream) {
            case .failure(let failure):
                restoreFailure = CommandCodeProxyConfigurator.message(for: failure)
            case .success(.restored), .success(.alreadyUpstream):
                break
            case .success(.leftUntouched(let current)):
                if CommandCodeProxyConfigurator.isLocalBaseURL(current, port: port) {
                    restoreFailure = "配置仍指向本机（\(current)），无法确认原上游地址。"
                }
            }
        }
        stopServer()
        store.commandCodeProxyEnabled = false
        // 还原失败时保留代理上游记录，方便用户 / 下次重试手动恢复；还原成功才清掉。
        if restoreFailure == nil {
            store.commandCodeProxyUpstreamBaseURL = nil
        } else if let storedUpstream {
            store.commandCodeProxyUpstreamBaseURL = storedUpstream
        }
        var combined = message
        if let restoreFailure {
            combined += "\n还原 base_url 失败：\(restoreFailure)。请手动检查 config.toml。"
        }
        store.commandCodeProxyStatus = "未运行：\(combined)"
        return .failure(EnableFailure(message: combined))
    }

    /// 监听 ready 后意外失败：尽力还原配置并停用开关，避免「base_url 指向本机却无人监听」。
    private func handleRuntimeFailure(_ detail: String) {
        guard store.commandCodeProxyEnabled || server != nil else { return }
        let stored = store.commandCodeProxyUpstreamBaseURL
        let restoreResult = configurator.disable(storedUpstream: stored)
        stopServer()
        store.commandCodeProxyEnabled = false
        var info = "\(detail)。本地代理已停止。"
        switch restoreResult {
        case .failure(let failure):
            info += "\n还原 base_url 失败：\(CommandCodeProxyConfigurator.message(for: failure))。请手动检查 config.toml。"
            if let stored { store.commandCodeProxyUpstreamBaseURL = stored }
        case .success(let outcome):
            store.commandCodeProxyUpstreamBaseURL = nil
            switch outcome {
            case .restored(let upstream):
                info += "\n已把 config.toml 的 base_url 还原为 \(upstream)。若 Kimi Code 未生效请重启 Kimi Code。"
            case .alreadyUpstream:
                break
            case .leftUntouched(let current):
                info += "\n配置里的 base_url 当前是 \(current)，未改动。"
            }
        }
        store.commandCodeProxyStatus = "已停止：\(detail)"
        onRuntimeAlert?(Alert(title: "CommandCode 本地代理已停止", info: info))
    }

    private func stopServer() {
        server?.stop()
        server = nil
    }

    private static func message(for failure: CommandCodeProxyServer.StartFailure, port: UInt16) -> String {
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
