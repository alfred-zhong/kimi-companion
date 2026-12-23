import Foundation

public protocol BalanceProvider: Sendable {
    var id: ProviderID { get }
    /// 校验该 provider 是否有可用的鉴权凭据。
    func hasCredential(creds: any CredentialSource) -> Bool
    /// 拉取余额 / 配额。
    func fetch(creds: any CredentialSource, http: HTTPClient) async throws -> BalanceResult
}

/// 规范化 config.toml 的 `base_url`：去首尾空白、去尾部 `/`，并强制 HTTPS。
/// 不合格（空 / 非 https / 无 host）→ 回退到 `fallback`。
///
/// 去尾斜杠不只是洁癖：OpenCode Go 的 `…/v1/usage/`（带尾斜杠）会返回 **401**，
/// 而 `…/v1/usage` 才是 200。
func normalizeBaseURL(_ raw: String?, fallback: String) -> String {
    var s = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    while s.hasSuffix("/") { s.removeLast() }
    guard let url = URL(string: s), url.scheme == "https", let host = url.host, !host.isEmpty else {
        return fallback
    }
    return s
}

// MARK: - DeepSeek

/// DeepSeek（`api.deepseek.com`）账户余额 provider：
/// `GET <base_url>/user/balance`，`Authorization: Bearer <api_key>`。
///
/// 响应形状：
/// ```json
/// {"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"65.92",
///   "granted_balance":"0.00","topped_up_balance":"65.92"}]}
/// ```
/// - `total_balance` 是**字符串**（`"65.92"`）而非数字，必须 `Double(String)`；
/// - `is_available` 是真 bool；false 时金额仍然是真数据，但展示层会追加 ` ⚠`；
/// - 401 的 body 是纯文本 `Authentication Fails (governor)`，由 `HTTPClient` 统一转成 `.unauthorized`。
public struct DeepSeekProvider: BalanceProvider {
    public let id: ProviderID = .deepseek
    /// config.toml 的 `base_url`；nil / 空 / 不合格 → 官方默认。
    public let baseURL: String?

    public init(baseURL: String? = nil) {
        self.baseURL = baseURL
    }

    public static let defaultBaseURL = "https://api.deepseek.com"

    /// `<base_url>/user/balance`。
    public static func balanceURL(baseURL: String?) -> URL {
        URL(string: normalizeBaseURL(baseURL, fallback: defaultBaseURL) + "/user/balance")!
    }

    public func hasCredential(creds: any CredentialSource) -> Bool {
        creds.resolve(id.configSectionName) != nil
    }

    public func fetch(creds: any CredentialSource, http: HTTPClient) async throws -> BalanceResult {
        guard let key = creds.resolve(id.configSectionName) else {
            throw HTTPError.missingCredential
        }
        let (data, _) = try await http.get(
            url: Self.balanceURL(baseURL: baseURL),
            headers: ["Authorization": "Bearer \(key)"],
            timeoutSeconds: 10
        )
        return try Self.decode(data)
    }

    /// 解码响应。`balance_infos` 缺失 / 为空 / `total_balance` 不可解析 → `invalidResponse`
    /// （宁可报错，也不展示一个凭空的 `¥0.00`）。
    public static func decode(_ data: Data) throws -> BalanceResult {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let infos = json["balance_infos"] as? [[String: Any]],
              let first = infos.first,
              let total = jsonDouble(first["total_balance"]),
              total.isFinite
        else {
            throw HTTPError.invalidResponse
        }
        let currency = (first["currency"] as? String) ?? "CNY"
        return BalanceResult(
            provider: .deepseek,
            balance: total,
            currency: currency.uppercased() == "CNY" ? .cny : .usd,
            isAvailable: json["is_available"] as? Bool
        )
    }
}

/// JSON 数值兼容取法：线上既可能是字符串（DeepSeek 的 `total_balance` 就是 `"65.92"`）
/// 也可能是数字（Moonshot 的 `available_balance`）。两者都接受，其余返回 nil。
func jsonDouble(_ v: Any?) -> Double? {
    if let s = v as? String { return Double(s) }
    if let n = v as? NSNumber { return n.doubleValue }
    return nil
}

/// 共享的 ISO 8601 解析器：标准格式与带小数秒格式各复用同一个 formatter，避免每次解析
/// 新建两个 `ISO8601DateFormatter`。解析可能来自并发抓取与后台清理，内部用锁串行化。
enum ISO8601Parser {
    private static let lock = NSLock()
    private static let standardFormatter = ISO8601DateFormatter()
    private static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func date(from text: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        if let date = standardFormatter.date(from: text) { return date }
        return fractionalFormatter.date(from: text)
    }
}

// MARK: - OpenCode Go

/// OpenCode Go（`opencode.ai/zen/go` 订阅网关）配额 provider：
/// `GET <usage_base_url>/usage`，`Authorization: Bearer <api_key>`。
///
/// 响应形状：
/// ```json
/// {"usage":{"rolling":{"status":"ok","percent":16,"resetsAt":"2026-09-22T11:17:56.356Z"},
///           "weekly":{"status":"ok","percent":22,"resetsAt":"..."},
///           "monthly":{"status":"ok","percent":13,"resetsAt":"..."}}}
/// ```
/// 四条实测坑：
/// 1. **尾部 `/` 会 401**（`…/v1/usage` → 200，`…/v1/usage/` → 401 `AuthError`），
///    故 base_url 先去掉尾斜杠再拼 `/usage`（`normalizeBaseURL`）。
/// 2. **`x-opencode-session` 头不需要**：带与不带该头的响应逐字节一致，
///    且响应声明的 `access-control-allow-headers` 里根本没有它 —— 因此不解析 `custom_headers`。
/// 3. `percent` 是 JSON 数字、含义是**已用**百分比（0-100）；`status` 原样保留，
///    `!= "ok"` 一律按已限流处理（菜单里进度条转红并带出原始状态串）。
/// 4. kimi-code 里 `base_url` 配的是 **OpenAI 兼容地址**
///    （`https://opencode.ai/inference/go/openai/v1`，客户端再拼 `/chat/completions`），
///    而配额接口挂在产品路径下：`…/inference/go/openai/v1/usage` → **404**，
///    `…/inference/go/v1/usage` → 200。两者只差一个 `openai` 路径段，
///    故拼 `/usage` 前先摘掉该段（`usageBaseURL`）；老写法 `…/zen/go/v1` 没有这一段，原样使用。
///
/// 三窗口 all-or-nothing：任一窗口缺失 / malformed → `invalidResponse`，不返回半截报告。
public struct OpenCodeGoProvider: BalanceProvider {
    public let id: ProviderID = .opencodeGo
    public let baseURL: String?

    public init(baseURL: String? = nil) {
        self.baseURL = baseURL
    }

    public static let defaultBaseURL = "https://opencode.ai/zen/go/v1"

    /// `/usage` 所在的 base：去尾斜杠，并摘掉 OpenAI 兼容地址里的 `openai` 路径段。
    /// 例：`https://opencode.ai/inference/go/openai/v1` → `https://opencode.ai/inference/go/v1`；
    /// `https://opencode.ai/zen/go/v1` 原样返回。
    public static func usageBaseURL(_ raw: String?) -> String {
        let base = normalizeBaseURL(raw, fallback: defaultBaseURL)
        guard var components = URLComponents(string: base) else { return base }
        var segments = components.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let index = segments.firstIndex(where: { $0.lowercased() == "openai" }) else { return base }
        segments.remove(at: index)
        components.path = "/" + segments.joined(separator: "/")
        return components.url?.absoluteString ?? base
    }

    /// `<usageBaseURL>/usage`。
    public static func usageURL(baseURL: String?) -> URL {
        URL(string: usageBaseURL(baseURL) + "/usage")!
    }

    public func hasCredential(creds: any CredentialSource) -> Bool {
        creds.resolve(id.configSectionName) != nil
    }

    public func fetch(creds: any CredentialSource, http: HTTPClient) async throws -> BalanceResult {
        guard let key = creds.resolve(id.configSectionName) else {
            throw HTTPError.missingCredential
        }
        let (data, _) = try await http.get(
            url: Self.usageURL(baseURL: baseURL),
            headers: ["Authorization": "Bearer \(key)"],
            timeoutSeconds: 10
        )
        return try Self.decode(data)
    }

    /// 窗口描述表：响应键 → (id, 展示标签)。顺序即菜单里的展示顺序。
    static let windowDescriptors: [(key: String, id: String, label: String)] = [
        ("rolling", "5h", "5h"),
        ("weekly", "7d", "7d"),
        ("monthly", "monthly", "月度"),
    ]

    public static func decode(_ data: Data) throws -> BalanceResult {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let usage = json["usage"] as? [String: Any]
        else {
            throw HTTPError.invalidResponse
        }
        let windows = try decodeWindows(usage)
        // 状态栏主窗口取 rolling（5h）。
        guard let rolling = windows.first(where: { $0.id == "5h" }) else {
            throw HTTPError.invalidResponse
        }
        return BalanceResult(
            provider: .opencodeGo,
            balance: rolling.usedPercent,
            currency: .percent,
            usedPercent: rolling.usedPercent,
            resetRemaining: rolling.resetsAt.map { max(0, $0.timeIntervalSince(Date())) },
            quotaWindows: windows
        )
    }

    static func decodeWindows(_ usage: [String: Any]) throws -> [QuotaWindow] {
        var out: [QuotaWindow] = []
        out.reserveCapacity(windowDescriptors.count)
        for descriptor in windowDescriptors {
            guard let raw = usage[descriptor.key] as? [String: Any],
                  let percentNumber = raw["percent"] as? NSNumber,
                  let status = raw["status"] as? String,
                  let resetsAtRaw = raw["resetsAt"] as? String,
                  let resetsAt = parseISO(resetsAtRaw)
            else {
                throw HTTPError.invalidResponse
            }
            let percent = percentNumber.doubleValue
            guard percent.isFinite, percent >= 0, percent <= 100 else {
                throw HTTPError.invalidResponse
            }
            out.append(QuotaWindow(
                id: descriptor.id,
                label: descriptor.label,
                usedPercent: percent,
                status: status,
                resetsAt: resetsAt
            ))
        }
        return out
    }

    /// ISO 时间戳解析：默认格式先试（`…T12:00:00Z`），失败再试带小数秒
    /// （live 响应形状 `…T13:02:42.270Z`，`ISO8601DateFormatter` 默认解析不了）。
    static func parseISO(_ s: String) -> Date? {
        ISO8601Parser.date(from: s)
    }
}

// MARK: - Kimi（Moonshot 开放平台）

/// Kimi / Moonshot 开放平台余额 provider：
/// `GET https://api.moonshot.cn/v1/users/me/balance`，`Authorization: Bearer <api_key>`。
///
/// 响应形状（国内站 / 国际站同构，单位由站点隐含）：
/// ```json
/// {"code":0,"data":{"available_balance":49.58894,"voucher_balance":46.58893,
///   "cash_balance":3.00001},"scode":"0x0","status":true}
/// ```
/// 与另两个 provider 的两处不同（决策见 `docs/adr/0008-kimi-balance-scope-and-currency.md`）：
/// 1. **地址与币种写死国内站**，不读 `base_url`：响应里**没有** currency 字段，单位只由站点
///    隐含（`api.moonshot.cn` = 人民币，`api.moonshot.ai` = 美元），本 app 只服务国内站；
///    拿国际站 key 来查的后果是一次响亮的 `鉴权失败 (401)`，不是静默错值。
/// 2. **凭据来自 kimi-code 的内置工具服务段**（`[services.moonshot_search]` /
///    `[services.moonshot_fetch]`），而不是 `[providers.*]` 段。
///
/// `available_balance` = 现金 + 代金券，就是「还能不能调用推理 API」的那个数：`≤ 0` 时推理调用
/// 返回 `exceeded_current_quota_error`，故 `isAvailable = balance > 0`（菜单里会追加 ` ⚠`）。
/// 三个余额字段 all-or-nothing：任一缺失 / 不可解析 → `invalidResponse`，
/// 宁可报错也不展示一个凭空的 `¥0.00`。
public struct KimiProvider: BalanceProvider {
    public let id: ProviderID = .kimi

    /// 余额端点：写死国内站，`base_url` 不参与（ADR-0008）。
    public static let balanceURL = URL(string: "https://api.moonshot.cn/v1/users/me/balance")!

    /// 凭据段候选，按顺序取第一个存在的；两段通常指向同一把平台 key。
    /// 用「凭据路径」写法（`services.<段名>`），与 `KimiConfig.credentialSection(_:)` 对齐。
    public static let credentialSectionNames = [
        "services.moonshot_search",
        "services.moonshot_fetch",
    ]

    public init() {}

    /// 凭据预检：段缺失 / `api_key` 为空 / 只写了 `api_key_env` 各给一条可照抄的中文说明，
    /// 可用时返回 nil。文案在这里拼 —— 只有它知道候选段名，`ProviderFailure` 不需要知道。
    public static func credentialPreflight(_ cfg: KimiConfig) -> ProviderFailure? {
        let present = presentCredentialSections(cfg)
        guard let first = present.first else {
            let names = credentialSectionNames.joined(separator: " 或 ")
            return .credentialSection("config 中未找到 \(names) 的 api_key")
        }
        // 与 `resolveKey` 对齐：任一候选段带内联 key 就算可用。否则会出现自相矛盾的情形 ——
        // 第一段空着（或只写 `api_key_env`）、第二段有 key 时，预检报凭据失败却明明查得到凭据。
        if present.contains(where: { $0.entry.apiKey != nil }) { return nil }
        if first.entry.usesAPIKeyEnv {
            return .credentialSection("\(first.path) 使用 api_key_env，本 app 只读内联 api_key")
        }
        return .credentialSection("\(first.path) 的 api_key 为空")
    }

    /// 按候选顺序列出**存在**的凭据段（存在性判断，不看是否有 key）。
    static func presentCredentialSections(_ cfg: KimiConfig) -> [(path: String, entry: KimiProviderEntry)] {
        var out: [(path: String, entry: KimiProviderEntry)] = []
        for path in credentialSectionNames {
            if let entry = cfg.credentialSection(path) { out.append((path: path, entry: entry)) }
        }
        return out
    }

    /// 第一个存在的凭据段。
    static func firstCredentialSection(_ cfg: KimiConfig) -> (path: String, entry: KimiProviderEntry)? {
        presentCredentialSections(cfg).first
    }

    /// 第一把可用凭据；候选段都没有内联 key 时 nil。
    static func resolveKey(creds: any CredentialSource) -> String? {
        for path in credentialSectionNames {
            if let key = creds.resolve(path) { return key }
        }
        return nil
    }

    public func hasCredential(creds: any CredentialSource) -> Bool {
        Self.resolveKey(creds: creds) != nil
    }

    public func fetch(creds: any CredentialSource, http: HTTPClient) async throws -> BalanceResult {
        guard let key = Self.resolveKey(creds: creds) else {
            throw HTTPError.missingCredential
        }
        let (data, _) = try await http.get(
            url: Self.balanceURL,
            headers: ["Authorization": "Bearer \(key)"],
            timeoutSeconds: 10
        )
        return try Self.decode(data)
    }

    /// 解码响应：`code` 必须为 0、`status` 必须为 true、三个余额字段必须都可解析。
    public static func decode(_ data: Data) throws -> BalanceResult {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              jsonDouble(json["code"]) == 0,
              json["status"] as? Bool == true,
              let payload = json["data"] as? [String: Any],
              let available = jsonDouble(payload["available_balance"]),
              jsonDouble(payload["voucher_balance"])?.isFinite == true,
              jsonDouble(payload["cash_balance"])?.isFinite == true,
              available.isFinite
        else {
            throw HTTPError.invalidResponse
        }
        return BalanceResult(
            provider: .kimi,
            balance: available,
            currency: .cny,
            isAvailable: available > 0
        )
    }
}

// MARK: - CommandCode

/// Command Code（`commandcode.ai`，GOAT 等订阅套餐）配额 provider。
///
/// 与 `OpenCode Go` 同形——三窗口已用百分比——但额度是**美元**：5h 与 7d 有服务端下发的
/// 动态上限，月度窗要自己推导。接口**没有官方文档**（决策与实测坑见
/// `docs/adr/0019-command-code-alpha-quota.md`）：
///
/// | 端点 | 用途 | 失败时 |
/// |---|---|---|
/// | `GET <base>/alpha/billing/credits` | `monthlyCredits` + `windowLimits.{fiveHour,weekly}` | 整段失败 |
/// | `GET <base>/alpha/billing/subscriptions` | `planId` + `currentPeriodEnd`（月度重置点） | 月度窗无倒计时 |
/// | `GET <base>/alpha/usage/summary` | `totalMonthlyCredits`（月度已花） | 月度窗消失，留一条说明 |
///
/// 四条实测坑：
/// 1. **没有月度窗口对象**：`windowLimits` 只有 `fiveHour` / `weekly`。月度分母只能是
///    `monthlyCredits + usage.totalMonthlyCredits`（剩余 + 本期已花），实测 69.9369 + 0.0631
///    = 70.00，正好是该模型的 $70 额度。
/// 2. **上限随模型浮动**：实测 5h `cap 14`、7d `cap 35`，恰为 $70 额度的 20% / 50%。
///    因此**绝不硬编码 20 / 50**，一律用响应里的 `cap` 算百分比 —— 换到 $100 额度的模型
///    时同一份 `used` 会得到不同的百分比。
/// 3. **全局 `limited` 不是限流信号**：实测 `limited: true` 而两窗 `exceeded: false`、
///    全局 `exceeded: null`。只看每窗自己的 `exceeded`。
/// 4. **`/alpha/*` 挂在裸域名下**，不是 `base_url` 的 `/provider/v1` 前缀下；kimi-code 里
///    `base_url` 配的是 OpenAI 兼容地址 `https://api.commandcode.ai/provider/v1`，
///    故先摘掉 `/provider/v1` 再拼 `/alpha/*`。Cloudflare 还会按 UA 拦（Python urllib
///    实测 1010），因此显式声明一个 CLI 风格的 UA。
///
/// 三个请求并发发出：它们互不依赖（`summary` 忽略查询参数），串行会白等两次 RTT。
public struct CommandCodeProvider: BalanceProvider {
    public let id: ProviderID = .commandCode
    /// config.toml 的 `base_url`（OpenAI 兼容地址）。
    public let baseURL: String?

    public init(baseURL: String? = nil) {
        self.baseURL = baseURL
    }

    public static let defaultBaseURL = "https://api.commandcode.ai/provider/v1"

    /// `/alpha/*` 所在的 base：去尾斜杠，并摘掉 OpenAI 兼容地址的 `/provider/v1` 后缀。
    /// 例：`https://api.commandcode.ai/provider/v1` → `https://api.commandcode.ai`。
    public static func alphaBaseURL(_ raw: String?) -> String {
        let base = normalizeBaseURL(raw, fallback: defaultBaseURL)
        for suffix in ["/provider/v1", "/provider"] where base.hasSuffix(suffix) {
            return String(base.dropLast(suffix.count))
        }
        return base
    }

    public static func creditsURL(baseURL: String?) -> URL {
        URL(string: alphaBaseURL(baseURL) + "/alpha/billing/credits")!
    }

    public static func subscriptionsURL(baseURL: String?) -> URL {
        URL(string: alphaBaseURL(baseURL) + "/alpha/billing/subscriptions")!
    }

    public static func usageSummaryURL(baseURL: String?) -> URL {
        URL(string: alphaBaseURL(baseURL) + "/alpha/usage/summary")!
    }

    /// Cloudflare 会按 UA 拦请求（`Python-urllib/*` → 1010）；显式声明身份而不是靠默认 UA。
    static let requestHeaders = [
        "User-Agent": "kimi-companion (CommandCode provider)",
        "Accept": "application/json",
    ]

    public func hasCredential(creds: any CredentialSource) -> Bool {
        creds.resolve(id.configSectionName) != nil
    }

    public func fetch(creds: any CredentialSource, http: HTTPClient) async throws -> BalanceResult {
        guard let key = creds.resolve(id.configSectionName) else {
            throw HTTPError.missingCredential
        }
        // 三个请求并发：`credits` 是硬依赖，另两个只服务月度窗。
        // `headers` 必须在这里定稿成 let：`async let` 的闭包里捕获 var 在 Swift 6 会直接报错。
        var mutableHeaders = Self.requestHeaders
        mutableHeaders["Authorization"] = "Bearer \(key)"
        let headers = mutableHeaders

        async let creditsTask = http.get(url: Self.creditsURL(baseURL: baseURL), headers: headers, timeoutSeconds: 10)
        async let subscriptionsTask = http.get(url: Self.subscriptionsURL(baseURL: baseURL), headers: headers, timeoutSeconds: 10)
        async let summaryTask = http.get(url: Self.usageSummaryURL(baseURL: baseURL), headers: headers, timeoutSeconds: 10)

        // 先等硬依赖：它失败就整段失败，不必等另外两个（`async let` 仍在飞，作用域结束会取消）。
        let creditsResponse = try await creditsTask

        // 另两个的失败只影响月度窗，收敛成 nil 而不是抛出。
        let subscriptionsData: Data?
        do { subscriptionsData = try await subscriptionsTask.0 } catch { subscriptionsData = nil }
        let summaryData: Data?
        do { summaryData = try await summaryTask.0 } catch { summaryData = nil }
        return try Self.decode(
            credits: creditsResponse.0,
            subscriptions: subscriptionsData,
            summary: summaryData
        )
    }

    /// 解码三份响应的组合。
    ///
    /// `credits` 缺失 / 两窗任一不可用 → `invalidResponse`（不画半截报告）。
    /// 月度窗：分母 = `monthlyCredits + totalMonthlyCredits`，重置点取 `currentPeriodEnd`；
    /// 任一输入缺失就退化成一条 `QuotaWindowGap`，而不是猜一个数字。
    public static func decode(credits: Data, subscriptions: Data?, summary: Data?) throws -> BalanceResult {
        guard let creditsJSON = jsonObject(credits),
              let windowsRaw = creditsJSON["windowLimits"] as? [String: Any]
        else {
            throw HTTPError.invalidResponse
        }

        let fiveHour = try decodeWindow(
            windowsRaw["fiveHour"] as? [String: Any],
            id: "5h",
            label: "5h"
        )
        let weekly = try decodeWindow(
            windowsRaw["weekly"] as? [String: Any],
            id: "7d",
            label: "7d"
        )

        var windows = [fiveHour, weekly]
        var gaps: [QuotaWindowGap] = []

        let creditsBlock = creditsJSON["credits"] as? [String: Any]
        let monthlyCredits = jsonDouble(creditsBlock?["monthlyCredits"])
            ?? jsonDouble(creditsBlock?["monthly_credits"])
        let periodEnd = subscriptions.flatMap { subscriptionsJSON -> Date? in
            guard let json = jsonObject(subscriptionsJSON) else { return nil }
            let data = (json["data"] as? [String: Any]) ?? (json["subscription"] as? [String: Any])
            return dateField(data ?? [:], keys: ["currentPeriodEnd", "current_period_end"])
        }
        let spentThisPeriod: Double? = summary.flatMap { summaryData -> Double? in
            guard let json = jsonObject(summaryData) else { return nil }
            let root = (json["data"] as? [String: Any]) ?? json
            return jsonDouble(root["totalMonthlyCredits"]) ?? jsonDouble(root["total_credits"])
        }

        switch (monthlyCredits, spentThisPeriod) {
        case let (remaining?, spent?):
            let denominator = remaining + spent
            if denominator > 0 {
                let used = min(100, max(0, spent / denominator * 100))
                windows.append(QuotaWindow(
                    id: "monthly",
                    label: "月度",
                    usedPercent: used,
                    status: "ok",
                    resetsAt: periodEnd
                ))
            } else {
                gaps.append(QuotaWindowGap(label: "月度", reason: "额度为 0"))
            }
        case (nil, _):
            gaps.append(QuotaWindowGap(label: "月度", reason: "缺少余额字段"))
        case (_, nil):
            gaps.append(QuotaWindowGap(label: "月度", reason: "用量统计不可用"))
        }

        return BalanceResult(
            provider: .commandCode,
            balance: fiveHour.usedPercent,
            currency: .percent,
            usedPercent: fiveHour.usedPercent,
            resetRemaining: fiveHour.resetsAt.map { max(0, $0.timeIntervalSince(Date())) },
            quotaWindows: windows,
            quotaWindowGaps: gaps
        )
    }

    /// 单个窗口解码。`cap <= 0` 或 `used` 不可解析 → `invalidResponse`（不画 `0 / 0` 的假条）。
    /// `isOK` 只看本窗 `exceeded`，不看全局 `limited`（实测它恒为 true）。
    static func decodeWindow(_ raw: [String: Any]?, id: String, label: String) throws -> QuotaWindow {
        guard let raw,
              let used = jsonDouble(raw["used"]),
              let cap = jsonDouble(raw["cap"]),
              used.isFinite, cap.isFinite, cap > 0
        else {
            throw HTTPError.invalidResponse
        }
        let exceeded = (raw["exceeded"] as? Bool) ?? false
        let percent = min(100, max(0, used / cap * 100))
        return QuotaWindow(
            id: id,
            label: label,
            usedPercent: percent,
            status: exceeded ? "exceeded" : "ok",
            resetsAt: dateField(raw, keys: ["resetAt", "reset_at", "resetsAt"])
        )
    }

    /// 宽松取时间：接受 epoch 秒 / 毫秒 / ISO 字符串。
    static func dateField(_ raw: [String: Any], keys: [String]) -> Date? {
        for key in keys {
            guard let value = raw[key] else { continue }
            if let text = value as? String {
                if let date = parseISO(text) { return date }
                if let number = Double(text) { return epochDate(number) }
            }
            if let number = value as? NSNumber { return epochDate(number.doubleValue) }
        }
        return nil
    }

    /// epoch 数值 → `Date`；`< 1e12` 视为秒，否则视为毫秒。
    static func epochDate(_ value: Double) -> Date? {
        guard value > 0, value.isFinite else { return nil }
        return Date(timeIntervalSince1970: value < 1e12 ? value : value / 1000)
    }

    static func jsonObject(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// ISO 时间戳解析（与 `OpenCodeGoProvider.parseISO` 同一套兜底）。
    static func parseISO(_ s: String) -> Date? {
        OpenCodeGoProvider.parseISO(s)
    }
}


// MARK: - Registry

public enum BalanceRegistry {
    /// 生产 provider 列表：顺序与 `ProviderID.supported` 一致；`base_url` 来自 config（`Kimi` 除外）。
    public static func all(config: KimiConfig?) -> [BalanceProvider] {
        ProviderID.supported.compactMap { provider(for: $0, config: config) }
    }

    public static func provider(for id: ProviderID, config: KimiConfig?) -> BalanceProvider? {
        switch id {
        case .deepseek:
            return DeepSeekProvider(baseURL: config?.provider(id.configSectionName)?.baseURL)
        case .opencodeGo:
            return OpenCodeGoProvider(baseURL: config?.provider(id.configSectionName)?.baseURL)
        case .commandCode:
            return CommandCodeProvider(baseURL: config?.provider(id.configSectionName)?.baseURL)
        // `Kimi` 的地址与币种写死国内站，刻意不读 `base_url`（ADR-0008）。
        case .kimi: return KimiProvider()
        case .unknown: return nil
        }
    }
}
