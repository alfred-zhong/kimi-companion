import Foundation

/// 一次 Snapshot 抓取的非致命信号。`nil`（在元组 / Optional 位置）表示成功且无异常。
public enum SnapshotError: Error, Sendable, Equatable {
    /// 会话日志扫描 / 解析失败；reason 已是 human-readable 中文。
    case scanError(String)

    /// 菜单里的中文说明。
    public var menuText: String {
        switch self {
        case .scanError(let reason): return reason
        }
    }
}

/// 会话日志根目录的可用性检查（`LiveDailyUsageSource` 与 `DailyHistoryScanner` 共用的中文原因）。
public enum SessionDirectoryCheck {
    public static func failure(for root: String) -> SnapshotError? {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: root, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .scanError("未找到 session 目录：\(root)")
        }
        guard fm.isReadableFile(atPath: root) else {
            return .scanError("无法读取 session 目录：\(root)")
        }
        return nil
    }
}

/// 一次余额采集的完整事实。
///
/// `BalanceSource` 只负责采集，不决定状态迁移：每个 provider 各带一份结果，
/// `RefreshController` 再逐 provider 推进 `AppState`。
public struct BalanceCapture: Sendable {
    /// 本次参与采集的**已启用** provider 全部有键；缺键按 `.providerMissing` 处理。
    /// 停用的 provider 不出现（`RefreshController` 也不会替它推进状态，ADR-0020）。
    public let perProvider: [ProviderID: ProviderCapture]
    /// config.toml 不可读 / 非法 → 全局降级，菜单栏显示 `?kimi`。
    public let configMissing: Bool
    /// 本次的 `default_model`（仅诊断 / 首启推导用）。
    public let defaultModel: String?
    public let capturedAt: Date

    public init(
        perProvider: [ProviderID: ProviderCapture],
        configMissing: Bool,
        defaultModel: String?,
        capturedAt: Date
    ) {
        self.perProvider = perProvider
        self.configMissing = configMissing
        self.defaultModel = defaultModel
        self.capturedAt = capturedAt
    }

    public func capture(for provider: ProviderID) -> ProviderCapture {
        perProvider[provider] ?? ProviderCapture(failure: .providerMissing)
    }

    /// 一次采集里全部**已启用** provider 都是同一个失败原因（config.toml 级失败）。
    /// 停用的 provider 不出现，也不带失败状态。
    public static func allFailed(
        _ failure: ProviderFailure,
        providers: [ProviderID] = ProviderID.supported,
        now: Date,
        defaultModel: String? = nil
    ) -> BalanceCapture {
        var out: [ProviderID: ProviderCapture] = [:]
        for pid in providers { out[pid] = ProviderCapture(failure: failure) }
        return BalanceCapture(perProvider: out, configMissing: true, defaultModel: defaultModel, capturedAt: now)
    }
}

/// `BalanceSource`：对 `RefreshController` 暴露的一次余额采集 seam。
///
/// 把 config 读取 + 凭据解析 + provider 路由 + HTTP + 错误文本化都封在实现里。
/// `enabledProviders` 是本次要抓取的集合（由偏好开关决定，ADR-0020）；空集合 = 不发任何请求。
public protocol BalanceSource: Sendable {
    func capture(now: Date, enabledProviders: [ProviderID]) async -> BalanceCapture
}

/// 一次余额刷新后提交给 `AppState` 的完整显示状态，由 `RefreshController` 计算。
public struct BalanceRefreshOutcome: Sendable {
    public let balances: [ProviderID: ProviderBalanceState]
    public let configMissing: Bool
    public let defaultModel: String?

    public init(balances: [ProviderID: ProviderBalanceState], configMissing: Bool, defaultModel: String?) {
        self.balances = balances
        self.configMissing = configMissing
        self.defaultModel = defaultModel
    }
}

/// `DailyUsageSource`：对 `RefreshController` 暴露的「一次日用量聚合」最小 seam。
public protocol DailyUsageSource: Sendable {
    func capture(now: Date) async -> (DailyUsageSnapshot?, SnapshotError?)
}
