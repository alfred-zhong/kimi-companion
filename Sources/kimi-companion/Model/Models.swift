import Foundation

// MARK: - Provider

/// kimi-code 经 `~/.kimi-code/config.toml` 的 `[providers.*]` 配置的第三方模型服务商。
///
/// 当前生效四个：`DeepSeek`（账户余额，CNY）、`OpenCode Go`（三窗口配额，百分比）、
/// `CommandCode`（三窗口配额，只展示百分比，ADR-0019）与
/// `Kimi`（Moonshot 开放平台可用余额，CNY）。`OpenCode Go` 曾在 2026-11 停用，
/// 恢复启用见 `docs/adr/0010-disable-opencode-go.md` 的 Amendments。
/// `Kimi` 与其它两个有两处不同（决策见 `docs/adr/0008-kimi-balance-scope-and-currency.md`）：
/// 端点写死国内站 `api.moonshot.cn`，且凭据来自 `[services.moonshot_*]` 而非 provider 段。
/// first-party `managed:kimi-code` 有意不支持：它的 `api_key` 恒为空、走 OAuth，
/// 且本地 `oauth/usage` 端点只覆盖该账号（产品上已排除）。
public enum ProviderID: String, CaseIterable, Sendable {
    case deepseek
    /// 三窗口配额型（`5h` 滚动 / `7d` / 月度）。ADR-0010 曾把它从 `supported` 摘掉，
    /// 2026-11-18 恢复启用；实现、解码器、logo、断言一直保留，启停都是一行。
    case opencodeGo = "opencode-go"
    /// 三窗口配额型（`5h` / `7d` / 账期月度），额度是**美元**但只展示已用百分比（ADR-0019）。
    /// 与 `OpenCode Go` 同形，差别在于窗口上限随所用模型浮动、月度窗需自行推导。
    case commandCode = "command-code"
    case kimi
    /// 未匹配任何受支持 provider；只用作 `default_model` 前缀推导的失败哨兵与 logo 缺省分支。
    case unknown

    /// config.toml 里的段名，**逐字**使用（`"OpenCode Go"` 含空格）。
    ///
    /// `Kimi` 是例外：它没有 `[providers.Kimi]` 段，这里只承担展示名与 `default_model`
    /// 前缀匹配，凭据来自 `[services.moonshot_*]`（ADR-0008）。
    public var configSectionName: String {
        switch self {
        case .deepseek: return "DeepSeek"
        case .opencodeGo: return "OpenCode Go"
        // 段名逐字是 `CommandCode`（无空格），`default_model` 前缀也写成 `CommandCode/...`。
        case .commandCode: return "CommandCode"
        case .kimi: return "Kimi"
        // `.unknown` 不是配置段：查表路径一律遍历 `ProviderID.supported`，走不到这里。
        case .unknown: return rawValue
        }
    }

    /// 面向用户的展示名（菜单 section header）。与段名同值。
    public var displayName: String { configSectionName }

    /// 下拉菜单里始终展示的 provider：DeepSeek → OpenCode Go → CommandCode → Kimi。
    /// 它的顺序是**其余** section 的相对顺序（菜单栏显示的那个 section 置顶，ADR-0012）。
    /// 抓取循环、「菜单栏显示」子菜单、`default_model` 前缀解析都只读它；
    /// 想临时停用某个 provider，把它从这个列表摘掉即可（实现与断言保留，ADR-0010）。
    /// 两个「订阅型配额」相邻，两个「余额型」分居两端。
    public static let supported: [ProviderID] = [.deepseek, .opencodeGo, .commandCode, .kimi]

    /// 由 `usage.record.model` 的 `<Provider>/<model>` 前缀解析 provider。
    /// 段名逐字匹配（含空格），另接受 rawValue 小写形式；未匹配一律 `.unknown`。
    public static func fromModelPrefix(_ prefix: String) -> ProviderID {
        let trimmed = prefix.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return .unknown }
        let lowered = trimmed.lowercased()
        for pid in supported where pid.configSectionName == trimmed || pid.rawValue == lowered {
            return pid
        }
        return .unknown
    }

    /// 由 `default_model = "OpenCode Go/deepseek-v4.1-flash"` 的前缀解析 provider。
    public static func fromDefaultModel(_ model: String?) -> ProviderID {
        guard let model, let slash = model.firstIndex(of: "/") else { return .unknown }
        return fromModelPrefix(String(model[..<slash]))
    }
}

/// 「自动」模式解析 `default_model` 失败的原因（ADR-0013）。
public enum MenuBarAutoFailure: Equatable, Sendable {
    /// config.toml 可读，但没有 `default_model`（或为空串）。
    case missingDefaultModel
    /// 无法匹配任何受支持 provider；关联值是 `default_model` 的前缀（值里没有 `/` 时为整串）。
    case unmatched(String)
    /// 前缀匹配到了受支持 provider，但它在偏好设置里被停用了（ADR-0020）。
    /// 与 `.unmatched` 分开：模型归属是事实，失败原因是「已停用」而不是「认不出」。
    case disabledProvider(ProviderID)

    /// 拼在子菜单「自动（跟随默认模型」之后的说明（前导 ` · `）。
    public var menuSuffix: String {
        switch self {
        case .missingDefaultModel: return " · 未设置 default_model"
        case .unmatched(let raw): return " · 未匹配 \"\(raw)\""
        case .disabledProvider(let pid): return " · \"\(pid.displayName)\" 已停用"
        }
    }
}

/// 「自动」模式对一次 `default_model` 的解析结果：要么落到一个受支持 provider，要么说明原因。
public enum MenuBarAutoResolution: Equatable, Sendable {
    case provider(ProviderID)
    case failure(MenuBarAutoFailure)
}

/// 菜单栏 provider 的推导 / 解析规则。
public enum MenuBarSelection {
    /// 首次运行时由 config.toml `default_model` 前缀推导；推导不出（缺配置 / 未匹配）回退 `DeepSeek`。
    /// 只服务首启初值，运行期的「自动」模式走 `resolveAuto`（ADR-0013）。
    public static func deriveDefault(fromDefaultModel model: String?) -> ProviderID {
        let pid = ProviderID.fromDefaultModel(model)
        return pid == .unknown ? .deepseek : pid
    }

    /// 「自动」模式：每 tick 由 `default_model` 解析当前应展示的 provider，**不做兜底**——
    /// 解析不出时返回失败原因，由展示层给出 `⚠︎模型` 标记（ADR-0013）。
    public static func resolveAuto(fromDefaultModel model: String?) -> MenuBarAutoResolution {
        let trimmed = (model ?? "").trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return .failure(.missingDefaultModel) }
        guard let slash = trimmed.firstIndex(of: "/") else { return .failure(.unmatched(trimmed)) }
        let prefix = String(trimmed[..<slash]).trimmingCharacters(in: .whitespaces)
        let pid = ProviderID.fromModelPrefix(prefix)
        guard pid != .unknown else {
            return .failure(.unmatched(prefix.isEmpty ? trimmed : prefix))
        }
        return .provider(pid)
    }
}

// MARK: - Balance

public enum BalanceCurrency: String, Sendable {
    case cny = "CNY"
    /// DeepSeek 账户币种理论上可配；线上实测为 CNY。
    case usd = "USD"
    case percent = "PERCENT"
}

/// 余额 / 配额查询结果。
public struct BalanceResult: Equatable, Sendable {
    public let provider: ProviderID
    /// CNY 时是金额；percent 时是窗口已用百分比（与 `usedPercent` 同值，保留兼容）。
    public let balance: Double
    public let currency: BalanceCurrency
    /// 已用百分比（0-100，服务端原样，展示层不换算）。
    public let usedPercent: Double?
    public let resetRemaining: TimeInterval?
    /// 额度窗口：`OpenCode Go` / `CommandCode` 的三窗口（5h / 7d / 月度）；金额型 provider
    /// （DeepSeek / Kimi）为 nil。
    public let quotaWindows: [QuotaWindow]?
    /// 本应存在、但这次拿不到数据的窗口（标签 + 原因），由展示层渲染在进度条之后。
    /// 目前只有 `CommandCode` 会用到：月度窗依赖两个端点，任一失败就没有完整数据（ADR-0019）。
    /// 空数组 / nil = 没有缺失窗口。
    public let quotaWindowGaps: [QuotaWindowGap]
    /// 「当前是否可用」：DeepSeek 取响应里的 `is_available`；Kimi 取 `available_balance > 0`
    /// （≤ 0 时推理调用会报 `exceeded_current_quota_error`）。nil = 该 provider 不返回此信号。
    public let isAvailable: Bool?

    public init(
        provider: ProviderID,
        balance: Double,
        currency: BalanceCurrency,
        usedPercent: Double? = nil,
        resetRemaining: TimeInterval? = nil,
        quotaWindows: [QuotaWindow]? = nil,
        quotaWindowGaps: [QuotaWindowGap] = [],
        isAvailable: Bool? = nil
    ) {
        self.provider = provider
        self.balance = balance
        self.currency = currency
        self.usedPercent = usedPercent
        self.resetRemaining = resetRemaining
        self.quotaWindows = quotaWindows
        self.quotaWindowGaps = quotaWindowGaps
        self.isAvailable = isAvailable
    }
}

/// 一个「结构上应该有、这次却没能拿到」的额度窗口。
///
/// 存在的意义是让菜单保持「这里有三个窗口」的结构认知：静默少一行会被读成
/// 「额度已经用完」（ADR-0019）。
public struct QuotaWindowGap: Equatable, Sendable {
    /// 窗口标签，与 `QuotaWindow.label` 同一套词（`"月度"`）。
    public let label: String
    /// 中文原因，直接作为菜单行的后半段。
    public let reason: String

    public init(label: String, reason: String) {
        self.label = label
        self.reason = reason
    }
}

// MARK: - Quota Window（OpenCode Go）

/// 一个额度窗口：`OpenCode Go` / `CommandCode` 的 5h / 7d / 月度。
public struct QuotaWindow: Equatable, Sendable {
    /// 窗口标识：`"5h"` | `"7d"` | `"monthly"`。
    public let id: String
    /// 展示标签：`"5h"` | `"7d"` | `"月度"`。
    public let label: String
    public let usedPercent: Double
    /// 服务端状态串。`OpenCode Go` 用它表示限流（`!= "ok"`）；`CommandCode` 由 `exceeded` 派生，
    /// 只产出 `"ok"` / `"exceeded"` 两种。
    public let status: String
    /// 重置时刻；nil = 该窗口的重置时间不可得（`CommandCode` 的月度窗依赖另一个端点，
    /// 那个端点失败时就没有时间，但百分比仍然可信）。nil 时菜单不画倒计时。
    public let resetsAt: Date?

    public init(id: String, label: String, usedPercent: Double, status: String, resetsAt: Date?) {
        self.id = id
        self.label = label
        self.usedPercent = usedPercent
        self.status = status
        self.resetsAt = resetsAt
    }

    public var isOK: Bool { status == "ok" }
    public var isRateLimited: Bool { !isOK }
}

// MARK: - Provider Failure / Balance State

/// 单个 provider 的一次失败原因。
///
/// 类型化而非裸字符串：菜单栏短标签（`⚠︎配置` / `⚠︎凭据`）与菜单长文案都由它纯函数派生，
/// 因此 `StatusBarPresenter` 不需要嗅探文案内容。
public enum ProviderFailure: Equatable, Sendable {
    /// config.toml 不可读 / 非法（全局失败，每个 provider 各带一份）。
    case configUnreadable(String)
    /// config.toml 可读但不存在该 `[providers.<name>]` 段。
    case providerMissing
    /// 段的 `api_key` 为空 / 全空白。
    case credentialEmpty
    /// 段用 `api_key_env` 指定凭据；本 app 只读内联 key，不解析环境变量。
    case credentialEnv
    /// 凭据段本身不可用：`[services.<段名>]` 不存在 / 其 `api_key` 为空 / 只写了 `api_key_env`。
    /// 目前只有 `Kimi` 会走到这里（凭据来自 kimi-code 内置工具服务段，ADR-0008）；
    /// reason 已是中文，由知道候选段名的一方（`KimiProvider.credentialPreflight`）拼好。
    case credentialSection(String)
    /// 远端 / 网络 / 解析失败；reason 已是中文。
    case fetch(String)

    /// 菜单栏短标签，跟在 `⚠︎` 之后。
    public var statusBarTag: String {
        switch self {
        case .configUnreadable, .providerMissing: return "配置"
        case .credentialEmpty, .credentialEnv, .credentialSection: return "凭据"
        case .fetch: return ""
        }
    }

    /// 菜单里的中文说明（`provider` 用于拼出段名，保证用户能照抄去改配置）。
    public func menuText(provider: ProviderID) -> String {
        switch self {
        case .configUnreadable(let reason):
            return reason
        case .providerMissing:
            return "config 中未找到 provider \"\(provider.configSectionName)\""
        case .credentialEmpty:
            return "provider \"\(provider.configSectionName)\" 的 api_key 为空"
        case .credentialEnv:
            return "provider \"\(provider.configSectionName)\" 使用 api_key_env，本 app 只读内联 api_key"
        case .credentialSection(let reason):
            return reason
        case .fetch(let reason):
            return reason
        }
    }
}

/// 一次余额采集里单个 provider 的原始事实：`result` 与 `failure` 至多一个非 nil。
public struct ProviderCapture: Sendable, Equatable {
    public let result: BalanceResult?
    public let failure: ProviderFailure?

    public init(result: BalanceResult? = nil, failure: ProviderFailure? = nil) {
        self.result = result
        self.failure = failure
    }
}

/// 单个 provider 的展示状态。每个 provider 各自独立演化 —— 一个失败绝不触碰另一个，
/// 菜单栏也绝不因此自动切到另一个（用户的显式选择高于网络抖动）。
public struct ProviderBalanceState: Equatable, Sendable {
    public let provider: ProviderID
    /// 最近一次成功的余额 / 配额；从未成功时为 nil。
    public let result: BalanceResult?
    /// 最近一次失败原因；本轮回合成功时为 nil。
    public let failure: ProviderFailure?
    /// `result` 是否为「抓取失败后保留的上一次值」。
    public let isStale: Bool
    public let capturedAt: Date?

    public init(
        provider: ProviderID,
        result: BalanceResult? = nil,
        failure: ProviderFailure? = nil,
        isStale: Bool = false,
        capturedAt: Date? = nil
    ) {
        self.provider = provider
        self.result = result
        self.failure = failure
        self.isStale = isStale
        self.capturedAt = capturedAt
    }

    /// 用本次采集结果推进一个 provider 的状态：
    /// - 成功 → 覆盖为新值并清空 failure；
    /// - 失败且有旧值 → 保留旧值、标 `isStale`，同时记下 failure（钱是真数据，但必须能看到为什么没更新）；
    /// - 失败且无旧值 → 只有 failure。
    public static func advanced(
        provider: ProviderID,
        previous: ProviderBalanceState?,
        incoming: ProviderCapture,
        now: Date
    ) -> ProviderBalanceState {
        if let result = incoming.result {
            return ProviderBalanceState(provider: provider, result: result, failure: nil, isStale: false, capturedAt: now)
        }
        if let kept = previous?.result {
            return ProviderBalanceState(
                provider: provider,
                result: kept,
                failure: incoming.failure,
                isStale: true,
                capturedAt: previous?.capturedAt
            )
        }
        return ProviderBalanceState(provider: provider, result: nil, failure: incoming.failure, isStale: false, capturedAt: nil)
    }

    /// 展示相等性：`capturedAt` 只是观测时间元数据，不应让每个 tick 的「值没变」守卫失效。
    public static func == (lhs: ProviderBalanceState, rhs: ProviderBalanceState) -> Bool {
        lhs.provider == rhs.provider &&
            lhs.result == rhs.result &&
            lhs.failure == rhs.failure &&
            lhs.isStale == rhs.isStale
    }
}

// MARK: - Token Usage

/// 一段时间窗口的用量聚合：token 计数 + 模型请求次数。
///
/// 两项同源（同一份 wire 事件流、同一套窗口边界），因此放在一起求和，不另开并行数组。
public struct TokenStats: Equatable, Sendable, Codable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var cacheCreationTokens: Int
    public var cacheReadTokens: Int
    /// 窗口内实际发起的模型调用次数（`step.begin` 行数）：含被中断的尝试，也含上下文压缩调用。
    /// 因此它**大于或等于**「拿到 usage 的调用数」——后者等于 `usage.record` 行数。
    /// 同一 step 内的重试不新开 `step.begin`，这部分尝试不计入。不参与任何 token 派生量。
    public var requestCount: Int

    public init(
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cacheCreationTokens: Int = 0,
        cacheReadTokens: Int = 0,
        requestCount: Int = 0
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheCreationTokens = cacheCreationTokens
        self.cacheReadTokens = cacheReadTokens
        self.requestCount = requestCount
    }

    public var totalInputTokens: Int {
        inputTokens + cacheCreationTokens + cacheReadTokens
    }

    public var realConsumptionTokens: Int {
        totalInputTokens + outputTokens
    }

    /// 缓存命中率：`inputCacheRead / (inputOther + inputCacheCreation + inputCacheRead)`。
    public var cacheHitRate: Double {
        guard totalInputTokens > 0 else { return 0 }
        return Double(cacheReadTokens) / Double(totalInputTokens)
    }

    public var isEmpty: Bool {
        inputTokens == 0 && outputTokens == 0 && cacheCreationTokens == 0 && cacheReadTokens == 0
            && requestCount == 0
    }

    public static func += (lhs: inout TokenStats, rhs: TokenStats) {
        lhs.inputTokens += rhs.inputTokens
        lhs.outputTokens += rhs.outputTokens
        lhs.cacheCreationTokens += rhs.cacheCreationTokens
        lhs.cacheReadTokens += rhs.cacheReadTokens
        lhs.requestCount += rhs.requestCount
    }
}

/// 一次模型调用在 `step.end` 里留下的性能观测。
///
/// 与 token 口径分离：`usage.record` 已经贡献了调用 token，`step.end` 里的 `usage`
/// 只用来取本次输出量参与速度计算，**绝不**并入 `TokenStats`（否则同一次调用双计）。
public struct StepPerformance: Equatable, Sendable {
    /// 本次调用的输出 token（`step.end.usage.output`）。
    public let outputTokens: Int
    /// 服务端解码耗时（`llmServerDecodeMs`）。
    public let decodeMs: Int
    /// 端到端首 token 延迟（`llmFirstTokenLatencyMs`）；缺失时为 nil。
    public let firstTokenMs: Int?
    /// `step.end.finishReason`；`error` / `interrupted` 不进入性能均值。
    public let finishReason: String?

    public init(outputTokens: Int, decodeMs: Int, firstTokenMs: Int? = nil, finishReason: String? = nil) {
        self.outputTokens = outputTokens
        self.decodeMs = decodeMs
        self.firstTokenMs = firstTokenMs
        self.finishReason = finishReason
    }

    /// 成功完成且数据可用：排除 error / interrupted，要求 output、decodeMs 都大于 0。
    public var isUsable: Bool {
        guard finishReason != "error", finishReason != "interrupted" else { return false }
        return outputTokens > 0 && decodeMs > 0
    }
}

/// 今日最近若干次成功调用的性能聚合（最多 10 次，按时间升序）。
public struct RecentPerformance: Equatable, Sendable {
    public static let sampleLimit = 10
    /// 只含 `StepPerformance.isUsable` 的观测；不足 10 次时就是全部可用观测。
    public let samples: [StepPerformance]

    public init(samples: [StepPerformance] = []) {
        self.samples = samples
    }

    public var sampleCount: Int { samples.count }
    public var isEmpty: Bool { samples.isEmpty }

    /// 最近 N 次的合并吞吐：总输出 ÷ 总解码时间。
    /// 用 pooled 而不是逐次速度的算术平均——“输出 1 个 token、解码几毫秒”的短调用
    /// 会把逐次均值拉到几百 tok/s，pooled 才反映实际吞吐。
    public var pooledTokensPerSecond: Double? {
        let output = samples.reduce(0) { $0 + $1.outputTokens }
        let decodeMs = samples.reduce(0) { $0 + $1.decodeMs }
        guard output > 0, decodeMs > 0 else { return nil }
        return Double(output) / (Double(decodeMs) / 1000)
    }

    /// 首 token 延迟的算术平均；只统计带 `firstTokenMs` 且大于 0 的调用。
    public var meanFirstTokenMs: Double? {
        let values = samples.compactMap(\.firstTokenMs).filter { $0 > 0 }
        guard !values.isEmpty else { return nil }
        return Double(values.reduce(0, +)) / Double(values.count)
    }
}

/// 日用量快照：全部会话合并成**一份**，不按 provider / model 区分（ADR-0006）。
public struct DailyUsageSnapshot: Sendable, Equatable {
    /// 当日（本地零点至 `capturedAt`）全部会话的 token 与请求次数合计。
    public let today: TokenStats
    /// 今日最近 10 次成功调用的性能；与 `today` 来自同一份 wire 事件流。
    public let recentPerformance: RecentPerformance
    public let capturedAt: Date

    public init(
        today: TokenStats,
        recentPerformance: RecentPerformance = RecentPerformance(),
        capturedAt: Date
    ) {
        self.today = today
        self.recentPerformance = recentPerformance
        self.capturedAt = capturedAt
    }

    /// 展示相等性：`capturedAt` 只是观测时间元数据，不应让每个 tick 的「值没变」守卫失效。
    public static func == (lhs: DailyUsageSnapshot, rhs: DailyUsageSnapshot) -> Bool {
        lhs.today == rhs.today &&
            lhs.recentPerformance == rhs.recentPerformance
    }
}

// MARK: - Caffeinate (阻止系统休眠)

/// 阻止系统休眠的预设档位。
public enum CaffeinateBucket: Int, CaseIterable, Sendable {
    case thirtyMinutes = 30
    case sixtyMinutes = 60
    case oneTwentyMinutes = 120

    public var minutes: Int { rawValue }
    public var label: String { "\(rawValue) 分钟" }

    public static let `default`: CaffeinateBucket = .sixtyMinutes
}

/// 一次 IOPMAssertion 守护会话。
public struct CaffeinateSession: Equatable, Sendable {
    public let bucket: CaffeinateBucket
    public let startedAt: Date
    public let endAt: Date

    public init(bucket: CaffeinateBucket, startedAt: Date, endAt: Date) {
        self.bucket = bucket
        self.startedAt = startedAt
        self.endAt = endAt
    }

    /// 现在到 endAt 的剩余秒数；<= 0 表示已到期。
    public func remainingSeconds(now: Date) -> TimeInterval {
        endAt.timeIntervalSince(now)
    }

    public func isActive(now: Date) -> Bool {
        endAt > now
    }
}

// MARK: - RefreshInterval (刷新间隔)

/// 偏好面板的刷新间隔档位：固定三档，默认 60s。
public enum RefreshInterval: Int, CaseIterable, Sendable {
    case seconds30 = 30
    case seconds60 = 60
    case seconds120 = 120

    public var seconds: TimeInterval { TimeInterval(rawValue) }

    public static let `default`: RefreshInterval = .seconds60

    /// 校验 UserDefaults 里存下的秒数：只有恰好命中三档才采用，否则落回默认档。
    /// `needsRewrite = true` 表示存量脏值（例如手改过 plist），调用方应写回自愈。
    /// `rawSeconds <= 0` 视为「从未设置」，不回写。
    public static func persisted(rawSeconds: Double) -> (interval: RefreshInterval, needsRewrite: Bool) {
        guard rawSeconds > 0 else { return (.default, false) }
        guard let interval = RefreshInterval(rawValue: Int(rawSeconds)) else { return (.default, true) }
        return (interval, false)
    }
}
