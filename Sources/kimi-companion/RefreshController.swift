import Combine
import Foundation

/// 菜单栏所需的状态：每个 provider 自己的余额状态（互不影响）+ 日用量 + 阻止休眠会话 +
/// 当前菜单栏展示的 provider。
///
/// 所有修改必须经过 setter，且 setter 都在主线程被调用（`RefreshController` 走 `MainActor.run`）。
public final class AppState: ObservableObject, @unchecked Sendable {
    /// config.toml 不可读 / 非法（全局降级 → 菜单栏 `?kimi`）。
    @Published public private(set) var configMissing: Bool = false
    /// provider → 该 provider 的余额状态。`ProviderID.supported` 全部有键。
    @Published public private(set) var balances: [ProviderID: ProviderBalanceState] = [:]
    @Published public private(set) var daily: DailyUsageSnapshot?
    @Published public private(set) var lastDailyError: String?
    @Published public private(set) var caffeinateSession: CaffeinateSession?
    /// 菜单栏展示哪个 provider 的值。显式选择，或「自动」模式下由 `default_model` 解析出的值；
    /// 自动解析失败时为 `.unknown`（只存在于内存，永不落盘）。**失败时不自动切换**。
    @Published public private(set) var selectedProvider: ProviderID = .deepseek
    /// 菜单栏是否跟随 config.toml 的 `default_model`（ADR-0013）。
    @Published public private(set) var autoEnabled: Bool = false
    /// 自动解析失败的原因；解析成功或关闭自动时为 nil。
    @Published public private(set) var autoFailure: MenuBarAutoFailure?
    /// 参与抓取与菜单展示的已启用 provider（按 `ProviderID.supported` 相对顺序）。
    /// 停用项的余额状态不保留、菜单不渲染（ADR-0020）。
    @Published public private(set) var enabledProviders: [ProviderID] = ProviderID.supported

    /// 最近一次**可读** config 的 `default_model`（configMissing 的 tick 不覆盖它）；
    /// 用户点「自动」时据此立即解析，不必等下一个 tick。
    private var lastDefaultModel: String?
    private var sawDefaultModel = false

    public init() {}

    /// 一次写入完整 Balance Refresh Outcome；逐 provider 的合并细节不泄漏给调用方。
    /// 值未变时不 publish：Combine 的下游是整条渲染管线，无谓的发布会让它每分钟重跑一遍。
    public func applyBalance(_ outcome: BalanceRefreshOutcome) {
        if self.balances != outcome.balances { self.balances = outcome.balances }
        if self.configMissing != outcome.configMissing { self.configMissing = outcome.configMissing }
        // config 读不到时「default_model 是什么」没有新事实：保留上一次的解析结果与展示值，
        // 菜单栏由 `configMissing` 分支渲染 `?kimi`。
        guard !outcome.configMissing else { return }
        lastDefaultModel = outcome.defaultModel
        sawDefaultModel = true
        if autoEnabled { applyAutoResolution(defaultModel: outcome.defaultModel) }
    }

    /// 更新已启用集合。自动模式下顺带按最近一次 `default_model` 重新解析——
    /// 停用/启用会直接改变「解析出的 provider 还能不能展示」。
    public func setEnabledProviders(_ providers: [ProviderID]) {
        if self.enabledProviders != providers {
            self.enabledProviders = providers
            // 停用即丢弃旧状态：重新启用时从 `···` 开始，不把几小时前的数字当成本次读数。
            let kept = balances.filter { providers.contains($0.key) }
            if kept != balances { self.balances = kept }
        }
        guard autoEnabled, sawDefaultModel else { return }
        applyAutoResolution(defaultModel: lastDefaultModel)
    }

    public func setDaily(_ snap: DailyUsageSnapshot?) {
        guard snap != self.daily else { return }
        self.daily = snap
    }

    public func setDailyError(_ msg: String?) {
        guard msg != self.lastDailyError else { return }
        self.lastDailyError = msg
    }
    public func setCaffeinateSession(_ s: CaffeinateSession?) { self.caffeinateSession = s }
    public func setSelectedProvider(_ p: ProviderID) { self.selectedProvider = p }

    /// 开关「自动」。开启时用最近一次可读 config 的 `default_model` 立即解析一次；
    /// `defaultModel` 非 nil 时顺带把它作为种子（启动路径用）。从未读到过 config 时保持当前展示值，
    /// 等下一次 tick 落地（此刻菜单栏显示 `?kimi`）。
    public func setAutoEnabled(_ enabled: Bool, defaultModel: String? = nil) {
        autoEnabled = enabled
        guard enabled else {
            autoFailure = nil
            return
        }
        if let defaultModel {
            lastDefaultModel = defaultModel
            sawDefaultModel = true
        }
        guard sawDefaultModel else { return }
        applyAutoResolution(defaultModel: lastDefaultModel)
    }

    /// 自动模式的唯一解析入口：成功 → 换成该 provider；失败 → `.unknown` + 失败原因。
    /// 解析结果每 tick 重算，成功后立即清空失败原因。
    private func applyAutoResolution(defaultModel: String?) {
        switch MenuBarSelection.resolveAuto(fromDefaultModel: defaultModel) {
        case .provider(let pid):
            // 匹配上了但被停用：不换源、不假装未匹配，给出「已停用」这个具体原因（ADR-0020）。
            guard enabledProviders.contains(pid) else {
                let failure = MenuBarAutoFailure.disabledProvider(pid)
                if autoFailure != failure { autoFailure = failure }
                if selectedProvider != .unknown { selectedProvider = .unknown }
                return
            }
            if autoFailure != nil { autoFailure = nil }
            if selectedProvider != pid { selectedProvider = pid }
        case .failure(let failure):
            if autoFailure != failure { autoFailure = failure }
            if selectedProvider != .unknown { selectedProvider = .unknown }
        }
    }

    /// 单个 provider 的状态；尚未采集过时返回空态（result / failure 皆 nil）。
    public func balance(for provider: ProviderID) -> ProviderBalanceState {
        balances[provider] ?? ProviderBalanceState(provider: provider)
    }
}

/// 定时刷新编排：每次 tick 从两个 Source 抓快照，根据采集事实落 `AppState`。
/// 抓取细节（config / creds / http / reader / aggregate）由 Source 实现封进。
public final class RefreshController: @unchecked Sendable {
    public let balanceSource: BalanceSource
    public let dailySource: DailyUsageSource
    public let state: AppState
    public var intervalSeconds: TimeInterval
    /// 选择被服务端/偏好开关改动时的持久化回调（菜单显式选择走同一路径）。
    /// 只在主线程被调用；默认 no-op，测试不必接。
    public var onSelectionChanged: ((ProviderID) -> Void)?
    /// 每个 tick 拿到今日用量快照后的回调（全量扫描之外的第二条写档来源）。
    /// 只在主线程被调用；快照缺失 / 本轮报错时不触发。
    public var onDailyCaptured: ((DailyUsageSnapshot) -> Void)?

    public init(
        balanceSource: BalanceSource,
        dailySource: DailyUsageSource,
        state: AppState,
        intervalSeconds: TimeInterval = 60
    ) {
        self.balanceSource = balanceSource
        self.dailySource = dailySource
        self.state = state
        self.intervalSeconds = intervalSeconds
    }

    public func tick() async {
        let now = Date()
        // 抓取集合在主线程快照一次；回包落地时再按当时的集合过滤（见 `balanceOutcome`），
        // 避免 tick 途中被停用的 provider 又把结果显示回来。
        let enabled = await MainActor.run { self.state.enabledProviders }
        // 余额（网络）与今日用量（本地日志）互不依赖，并发采集；回主线程仍只落一次状态。
        async let balanceCapture = balanceSource.capture(now: now, enabledProviders: enabled)
        async let dailyCapture = dailySource.capture(now: now)
        let balance = await balanceCapture
        let daily = await dailyCapture
        await MainActor.run {
            self.state.applyBalance(self.balanceOutcome(for: balance))
            self.applyDaily(snap: daily.0, err: daily.1)
        }
    }

    public func refreshBalance() async {
        let enabled = await MainActor.run { self.state.enabledProviders }
        let capture = await balanceSource.capture(now: Date(), enabledProviders: enabled)
        await MainActor.run {
            self.state.applyBalance(self.balanceOutcome(for: capture))
        }
    }

    public func refreshDaily() async {
        let (snap, err) = await dailySource.capture(now: Date())
        await MainActor.run {
            self.applyDaily(snap: snap, err: err)
        }
    }

    /// 用户从菜单显式选择菜单栏 provider：同时退出「自动」（ADR-0013）。
    /// 只接受已启用的 provider；调用即持久化（`onSelectionChanged`）。
    @MainActor
    public func selectProvider(_ provider: ProviderID) {
        guard state.enabledProviders.contains(provider) else { return }
        state.setAutoEnabled(false)
        state.setSelectedProvider(provider)
        onSelectionChanged?(provider)
    }

    /// 偏好开关变化后的唯一入口（ADR-0020）：
    /// - 更新已启用集合（自动模式下会立刻重新解析 `default_model`）；
    /// - 显式模式下，若当前选择已不可用，改选「刚启用的那个」，没有则按 `supported` 顺序取第一个；
    /// - 有新启用的 provider 时立即抓一次余额（不等下个 tick）。
    @MainActor
    public func updateEnabledProviders(_ providers: [ProviderID]) {
        let enabled = ProviderID.supported.filter { providers.contains($0) }
        let previous = state.enabledProviders
        let newlyEnabled = enabled.filter { !previous.contains($0) }

        state.setEnabledProviders(enabled)

        if !state.autoEnabled, !enabled.contains(state.selectedProvider) {
            if let next = newlyEnabled.last ?? enabled.first {
                state.setSelectedProvider(next)
                onSelectionChanged?(next)
            }
        }

        if !newlyEnabled.isEmpty {
            Task { @MainActor in await self.refreshBalance() }
        }
    }

    /// 用户从菜单选择「自动」：立即按最近一次可读的 `default_model` 解析。
    @MainActor
    public func enableAuto() {
        state.setAutoEnabled(true)
    }

    /// 逐 provider 推进状态：一个 provider 的失败绝不触碰另一个，
    /// 也绝不改变 `selectedProvider`（网络抖动不能覆盖用户的显式选择）。
    private func balanceOutcome(for capture: BalanceCapture) -> BalanceRefreshOutcome {
        var merged: [ProviderID: ProviderBalanceState] = [:]
        // 只推进**此刻**仍启用的 provider：抓取途中被停用的回包直接丢弃，停用项的状态也从字典里消失。
        for pid in state.enabledProviders {
            merged[pid] = ProviderBalanceState.advanced(
                provider: pid,
                previous: state.balances[pid],
                incoming: capture.capture(for: pid),
                now: capture.capturedAt
            )
        }
        return BalanceRefreshOutcome(
            balances: merged,
            configMissing: capture.configMissing,
            defaultModel: capture.defaultModel
        )
    }

    private func applyDaily(snap: DailyUsageSnapshot?, err: SnapshotError?) {
        self.state.setDaily(snap)
        if let err {
            self.state.setDailyError(err.menuText)
        } else {
            self.state.setDailyError(nil)
        }
        // 本轮报错时不写档（沿用「快照缺失 / 报错不写」的规则）。
        if let snap, err == nil {
            onDailyCaptured?(snap)
        }
    }
}
