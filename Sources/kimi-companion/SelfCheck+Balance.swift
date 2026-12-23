import AppKit
import Combine
import Foundation
import Network

extension SelfCheck {
    // MARK: - CommandCode 解码 / URL / 月度推导
    static func section10(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            // 线上真实形状（2026-12 实测，GOAT 套餐、$70 额度模型）：
            // 5h cap 14 与 7d cap 35 恰为月度额度的 20% / 50%，随所用模型浮动。
            let credits = #"{"credits":{"belowThreshold":false,"creditThreshold":0,"monthlyCredits":69.936880867,"purchasedCredits":0,"freeCredits":0},"windowLimits":{"limited":true,"exceeded":null,"fiveHour":{"used":0.0631,"cap":14,"exceeded":false,"resetAt":1796719801412},"weekly":{"used":0.0631,"cap":35,"exceeded":false,"resetAt":1797306601412}},"sandboxAccess":true}"#
            let subscriptions = #"{"success":true,"data":{"status":"active","currentPeriodStart":"2026-12-08T03:44:48.000Z","currentPeriodEnd":"2027-01-08T03:44:48.000Z","planId":"individual-goat","cancelAtPeriodEnd":false}}"#
            let summary = #"{"totalCount":31,"totalCost":0.0489,"totalMonthlyCredits":0.0631,"totalTokensIn":1359526,"totalTokensOut":7373,"periodBasis":"billing-period"}"#

            let result = try? CommandCodeProvider.decode(
                credits: Data(credits.utf8),
                subscriptions: Data(subscriptions.utf8),
                summary: Data(summary.utf8)
            )
            check("CommandCode.decode.provider", result?.provider == .commandCode)
            check("CommandCode.decode.currency", result?.currency == .percent)
            check("CommandCode.decode.windowCount", result?.quotaWindows?.count == 3)
            check("CommandCode.decode.windowOrder", result?.quotaWindows?.map(\.id) == ["5h", "7d", "monthly"])
            check("CommandCode.decode.windowLabels", result?.quotaWindows?.map(\.label) == ["5h", "7d", "月度"])
            check("CommandCode.decode.statusBarUsesFiveHour", result?.usedPercent == result?.quotaWindows?[0].usedPercent)
            // 0.0631 / 14 = 0.4507%：官网四舍五入显示 0%。
            check("CommandCode.decode.fiveHourPercent",
                  abs((result?.quotaWindows?[0].usedPercent ?? -1) - 0.4507142857142857) < 0.0001)
            check("CommandCode.decode.weeklyPercent",
                  abs((result?.quotaWindows?[1].usedPercent ?? -1) - 0.1802857142857143) < 0.0001)
            // 月度分母 = 剩余 69.9369 + 本期已花 0.0631 ≈ 70.00（该模型的 $70 额度）。
            check("CommandCode.decode.monthlyPercent",
                  abs((result?.quotaWindows?[2].usedPercent ?? -1) - 0.0901428791853788) < 0.001)
            check("CommandCode.decode.noGaps", result?.quotaWindowGaps.isEmpty == true)
            check("CommandCode.decode.allOK", result?.quotaWindows?.allSatisfy(\.isOK) == true)

            // 全局 `limited: true` 不是限流信号：每窗自己的 exceeded 才作数。
            check("CommandCode.decode.globalLimitedIgnored",
                  result?.quotaWindows?.allSatisfy(\.isOK) == true)

            // 窗口上限随模型浮动：同一份 used 配不同 cap 必须得到不同百分比。
            // 这条断言专门防「把 14 / 35 写死」的回归。
            let widerCap = #"{"credits":{"monthlyCredits":99.4},"windowLimits":{"fiveHour":{"used":0.0631,"cap":20,"exceeded":false},"weekly":{"used":0.0631,"cap":50,"exceeded":false}}}"#
            let wide = try? CommandCodeProvider.decode(
                credits: Data(widerCap.utf8), subscriptions: nil, summary: nil
            )
            check("CommandCode.decode.capScaling.fiveHour",
                  abs((wide?.quotaWindows?[0].usedPercent ?? -1) - 0.3155) < 0.0001)
            check("CommandCode.decode.capScaling.differsFromNarrowCap",
                  wide?.quotaWindows?[0].usedPercent != result?.quotaWindows?[0].usedPercent)

            // exceeded → 进度条红（isOK == false），status 落成 "exceeded"。
            let exceeded = #"{"credits":{"monthlyCredits":1.0},"windowLimits":{"fiveHour":{"used":14,"cap":14,"exceeded":true},"weekly":{"used":5,"cap":35,"exceeded":false}}}"#
            let lim = try? CommandCodeProvider.decode(credits: Data(exceeded.utf8), subscriptions: nil, summary: nil)
            check("CommandCode.decode.exceeded.status", lim?.quotaWindows?[0].status == "exceeded")
            check("CommandCode.decode.exceeded.isOK", lim?.quotaWindows?[0].isOK == false)
            check("CommandCode.decode.exceeded.clampedTo100", lim?.quotaWindows?[0].usedPercent == 100)
            check("CommandCode.decode.exceeded.siblingStillOK", lim?.quotaWindows?[1].isOK == true)

            // 月度窗依赖另外两个端点：summary 缺失 → 月度退化成 gap，5h / 7d 照常。
            let noSummary = try? CommandCodeProvider.decode(
                credits: Data(credits.utf8), subscriptions: Data(subscriptions.utf8), summary: nil
            )
            check("CommandCode.decode.noSummary.windowCount", noSummary?.quotaWindows?.count == 2)
            check("CommandCode.decode.noSummary.gapLabel", noSummary?.quotaWindowGaps.first?.label == "月度")
            check("CommandCode.decode.noSummary.gapReason",
                  noSummary?.quotaWindowGaps.first?.reason == "用量统计不可用")

            // subscriptions 缺失 → 月度仍有百分比，只是没有重置时间（菜单不画倒计时）。
            let noSubscriptions = try? CommandCodeProvider.decode(
                credits: Data(credits.utf8), subscriptions: nil, summary: Data(summary.utf8)
            )
            check("CommandCode.decode.noSubscriptions.monthlyKept", noSubscriptions?.quotaWindows?.count == 3)
            check("CommandCode.decode.noSubscriptions.noResetsAt",
                  noSubscriptions?.quotaWindows?[2].resetsAt == nil)
            check("CommandCode.decode.withSubscriptions.resetsAt",
                  noSubscriptions?.quotaWindows?[1].resetsAt != nil)

            // credits 缺 windowLimits / 窗口不可用 → invalidResponse，不画 0/0 的假条。
            let noWindows = #"{"credits":{"monthlyCredits":69.9}}"#
            check("CommandCode.decode.noWindowLimitsThrows",
                  syncResult {
                      try CommandCodeProvider.decode(credits: Data(noWindows.utf8), subscriptions: nil, summary: nil)
                  }.failure == HTTPError.invalidResponse)
            let zeroCap = #"{"credits":{"monthlyCredits":69.9},"windowLimits":{"fiveHour":{"used":1,"cap":0,"exceeded":false},"weekly":{"used":1,"cap":35,"exceeded":false}}}"#
            check("CommandCode.decode.zeroCapThrows",
                  syncResult {
                      try CommandCodeProvider.decode(credits: Data(zeroCap.utf8), subscriptions: nil, summary: nil)
                  }.failure == HTTPError.invalidResponse)
            let missingCap = #"{"credits":{"monthlyCredits":69.9},"windowLimits":{"fiveHour":{"used":1,"exceeded":false},"weekly":{"used":1,"cap":35,"exceeded":false}}}"#
            check("CommandCode.decode.missingCapThrows",
                  syncResult {
                      try CommandCodeProvider.decode(credits: Data(missingCap.utf8), subscriptions: nil, summary: nil)
                  }.failure == HTTPError.invalidResponse)

            // 字符串数值 / 秒级 epoch 也要收（字段漂移是未公开接口的常态）。
            let driftedCredits = #"{"credits":{"monthly_credits":"69.9"},"windowLimits":{"fiveHour":{"used":"1.4","cap":"14","exceeded":false,"reset_at":1796719801},"weekly":{"used":1.4,"cap":35,"exceeded":false}}}"#
            let driftSummary = #"{"data":{"total_credits":"0.1"}}"#
            let drifted = try? CommandCodeProvider.decode(
                credits: Data(driftedCredits.utf8), subscriptions: nil, summary: Data(driftSummary.utf8)
            )
            check("CommandCode.decode.drift.stringNumbers", abs((drifted?.quotaWindows?[0].usedPercent ?? -1) - 10) < 0.001)
            check("CommandCode.decode.drift.snakeKeys", drifted?.quotaWindows?.count == 3)
            check("CommandCode.decode.drift.secondsEpoch",
                  abs((drifted?.quotaWindows?[0].resetsAt?.timeIntervalSince1970 ?? 0) - 1796719801) < 1)

            // URL：kimi-code 的 base_url 是 OpenAI 兼容地址（`…/provider/v1`），
            // `/alpha/*` 挂在裸域名下，必须摘掉该后缀。
            check("CommandCode.url.configBase",
                  CommandCodeProvider.creditsURL(baseURL: "https://api.commandcode.ai/provider/v1").absoluteString
                      == "https://api.commandcode.ai/alpha/billing/credits")
            check("CommandCode.url.trailingSlashFolded",
                  CommandCodeProvider.creditsURL(baseURL: "https://api.commandcode.ai/provider/v1/").absoluteString
                      == "https://api.commandcode.ai/alpha/billing/credits")
            check("CommandCode.url.subscriptions",
                  CommandCodeProvider.subscriptionsURL(baseURL: nil).absoluteString
                      == "https://api.commandcode.ai/alpha/billing/subscriptions")
            check("CommandCode.url.usageSummary",
                  CommandCodeProvider.usageSummaryURL(baseURL: nil).absoluteString
                      == "https://api.commandcode.ai/alpha/usage/summary")
            check("CommandCode.url.alphaBaseStripsProvider",
                  CommandCodeProvider.alphaBaseURL("https://api.commandcode.ai/provider/v1") == "https://api.commandcode.ai")
            check("CommandCode.url.alphaBaseStripsProviderOnly",
                  CommandCodeProvider.alphaBaseURL("https://api.commandcode.ai/provider") == "https://api.commandcode.ai")
            check("CommandCode.url.bareHostUntouched",
                  CommandCodeProvider.alphaBaseURL("https://api.commandcode.ai") == "https://api.commandcode.ai")
            check("CommandCode.url.rejectsHTTP",
                  CommandCodeProvider.creditsURL(baseURL: "http://api.commandcode.ai/provider/v1").absoluteString
                      == "https://api.commandcode.ai/alpha/billing/credits")
            // Cloudflare 按 UA 拦：请求头必须显式声明，且带 Authorization。
            check("CommandCode.headers.hasUserAgent", CommandCodeProvider.requestHeaders["User-Agent"] != nil)
        }

    }

    // MARK: - Kimi 解码 / URL / 凭据预检
    static func section11(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            // 线上真实形状：三个余额字段是**数字**，`code` 是数字 0，`status` 是真 bool。
            let body = #"{"code":0,"data":{"available_balance":49.58894,"voucher_balance":46.58893,"cash_balance":3.00001},"scode":"0x0","status":true}"#
            let result = try? KimiProvider.decode(Data(body.utf8))
            check("Kimi.decode.balance", result?.balance == 49.58894)
            check("Kimi.decode.provider", result?.provider == .kimi)
            check("Kimi.decode.currency", result?.currency == .cny)
            check("Kimi.decode.isAvailable", result?.isAvailable == true)
            // 金额型 provider：没有配额窗口，也没有已用百分比。
            check("Kimi.decode.noQuotaWindows", result?.quotaWindows == nil)
            check("Kimi.decode.noUsedPercent", result?.usedPercent == nil)

            // 字符串型数字也容忍（与 DeepSeek 同一套 `jsonDouble`）；`code` 为字符串 "0" 亦然。
            let stringly = #"{"code":"0","data":{"available_balance":"12.5","voucher_balance":"10","cash_balance":"2.5"},"status":true}"#
            let strResult = try? KimiProvider.decode(Data(stringly.utf8))
            check("Kimi.decode.numericStrings", strResult?.balance == 12.5)
            check("Kimi.decode.numericStrings.available", strResult?.isAvailable == true)

            // 余额为 0 / 负数：仍是真数据，但 `isAvailable` 为 false（≤ 0 时推理调用会报额度超限）。
            let zero = #"{"code":0,"data":{"available_balance":0,"voucher_balance":0,"cash_balance":0},"status":true}"#
            check("Kimi.decode.zeroBalance", (try? KimiProvider.decode(Data(zero.utf8)))?.balance == 0)
            check("Kimi.decode.zeroNotAvailable", (try? KimiProvider.decode(Data(zero.utf8)))?.isAvailable == false)
            let negative = #"{"code":0,"data":{"available_balance":-3.5,"voucher_balance":1,"cash_balance":-4.5},"status":true}"#
            check("Kimi.decode.negativeAvailable", (try? KimiProvider.decode(Data(negative.utf8)))?.balance == -3.5)
            check("Kimi.decode.negativeNotAvailable", (try? KimiProvider.decode(Data(negative.utf8)))?.isAvailable == false)
            // 负的 `cash_balance` 也照常解码（只要求可解析，不要求非负）。
            check("Kimi.decode.negativeCashDecodes",
                  (try? KimiProvider.decode(Data(negative.utf8)))?.currency == .cny)

            // all-or-nothing：`code` / `status` / `data` / 三个余额字段任一不满足 → invalidResponse。
            func kimiThrows(_ json: String) -> Bool {
                syncResult { try KimiProvider.decode(Data(json.utf8)) }.failure == HTTPError.invalidResponse
            }
            check("Kimi.decode.codeNonZeroThrows",
                  kimiThrows(#"{"code":1,"data":{"available_balance":1,"voucher_balance":1,"cash_balance":1},"status":true}"#))
            check("Kimi.decode.codeMissingThrows",
                  kimiThrows(#"{"data":{"available_balance":1,"voucher_balance":1,"cash_balance":1},"status":true}"#))
            check("Kimi.decode.statusFalseThrows",
                  kimiThrows(#"{"code":0,"data":{"available_balance":1,"voucher_balance":1,"cash_balance":1},"status":false}"#))
            check("Kimi.decode.statusMissingThrows",
                  kimiThrows(#"{"code":0,"data":{"available_balance":1,"voucher_balance":1,"cash_balance":1}}"#))
            check("Kimi.decode.dataMissingThrows",
                  kimiThrows(#"{"code":0,"status":true}"#))
            check("Kimi.decode.availableMissingThrows",
                  kimiThrows(#"{"code":0,"data":{"voucher_balance":1,"cash_balance":1},"status":true}"#))
            check("Kimi.decode.voucherMissingThrows",
                  kimiThrows(#"{"code":0,"data":{"available_balance":1,"cash_balance":1},"status":true}"#))
            check("Kimi.decode.cashMissingThrows",
                  kimiThrows(#"{"code":0,"data":{"available_balance":1,"voucher_balance":1},"status":true}"#))
            check("Kimi.decode.availableJunkThrows",
                  kimiThrows(#"{"code":0,"data":{"available_balance":"abc","voucher_balance":1,"cash_balance":1},"status":true}"#))
            check("Kimi.decode.notObjectThrows", kimiThrows("[]"))

            // 端点写死国内站、必须 HTTPS（`base_url` 不参与，ADR-0008）。
            check("Kimi.url.cn", KimiProvider.balanceURL.absoluteString == "https://api.moonshot.cn/v1/users/me/balance")
            check("Kimi.url.https", KimiProvider.balanceURL.scheme == "https")
            check("Kimi.url.host", KimiProvider.balanceURL.host == "api.moonshot.cn")
            check("Kimi.url.path", KimiProvider.balanceURL.path == "/v1/users/me/balance")
            check("Kimi.credentialSectionNames",
                  KimiProvider.credentialSectionNames == ["services.moonshot_search", "services.moonshot_fetch"])
            check("Kimi.id", KimiProvider().id == .kimi)

            // 凭据预检：段缺失 / 空 key / 只有 api_key_env 各一条可照抄的文案，可用时为 nil。
            // 注意 entry 复刻 `KimiConfigSource.parseSections` 的归一化：空 / 全空白 api_key → nil，
            // 因此「空 key」与「只有 api_key_env」都表现为 `apiKey == nil`，靠 `usesAPIKeyEnv` 区分。
            func entry(_ name: String, _ key: String? = nil, env: Bool = false) -> KimiProviderEntry {
                let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines)
                return KimiProviderEntry(
                    name: name,
                    baseURL: nil,
                    apiKey: (trimmed?.isEmpty == false) ? trimmed : nil,
                    usesAPIKeyEnv: env
                )
            }
            func cfg(_ services: [String: KimiProviderEntry]) -> KimiConfig {
                KimiConfig(defaultModel: nil, providers: [:], services: services)
            }
            let none = cfg([:])
            check("Kimi.preflight.noSection",
                  KimiProvider.credentialPreflight(none)
                  == .credentialSection("config 中未找到 services.moonshot_search 或 services.moonshot_fetch 的 api_key"))
            check("Kimi.preflight.emptyKey",
                  KimiProvider.credentialPreflight(cfg(["moonshot_search": entry("moonshot_search", "")]))
                  == .credentialSection("services.moonshot_search 的 api_key 为空"))
            check("Kimi.preflight.envOnly",
                  KimiProvider.credentialPreflight(cfg(["moonshot_search": entry("moonshot_search", nil, env: true)]))
                  == .credentialSection("services.moonshot_search 使用 api_key_env，本 app 只读内联 api_key"))
            check("Kimi.preflight.usable",
                  KimiProvider.credentialPreflight(cfg(["moonshot_search": entry("moonshot_search", "sk-ms")])) == nil)
            // 首选 `moonshot_search`；它不存在时回退 `moonshot_fetch`，文案里的段名跟着换。
            check("Kimi.preflight.fetchFallback",
                  KimiProvider.credentialPreflight(cfg(["moonshot_fetch": entry("moonshot_fetch", "")]))
                  == .credentialSection("services.moonshot_fetch 的 api_key 为空"))
            check("Kimi.preflight.fetchFallbackUsable",
                  KimiProvider.credentialPreflight(cfg(["moonshot_fetch": entry("moonshot_fetch", "sk-f")])) == nil)
            check("Kimi.firstSection.prefersSearch",
                  KimiProvider.firstCredentialSection(
                      cfg(["moonshot_search": entry("moonshot_search", "a"), "moonshot_fetch": entry("moonshot_fetch", "b")])
                  )?.path == "services.moonshot_search")
            check("Kimi.firstSection.fallsBackToFetch",
                  KimiProvider.firstCredentialSection(cfg(["moonshot_fetch": entry("moonshot_fetch", "b")]))?.path
                  == "services.moonshot_fetch")
            check("Kimi.firstSection.none", KimiProvider.firstCredentialSection(none) == nil)
            // 预检与 `resolveKey` 同口径：任一候选段带内联 key 就算可用 —— 第一段空着、第二段有
            // key 时不该报凭据失败（否则「明明查得到凭据」与「预检失败」自相矛盾）。
            check("Kimi.preflight.anyUsableSectionWins",
                  KimiProvider.credentialPreflight(cfg([
                      "moonshot_search": entry("moonshot_search", ""),
                      "moonshot_fetch": entry("moonshot_fetch", "sk-f"),
                  ])) == nil)
            // 两段都不可用时，报**第一个存在**的那段的毛病（文案里的段名跟着换）。
            check("Kimi.preflight.firstPresentReportedWhenNoneUsable",
                  KimiProvider.credentialPreflight(cfg([
                      "moonshot_search": entry("moonshot_search", nil, env: true),
                      "moonshot_fetch": entry("moonshot_fetch", ""),
                  ])) == .credentialSection("services.moonshot_search 使用 api_key_env，本 app 只读内联 api_key"))

            // resolveKey：经 `TomlCredentialSource` 逐候选取第一把可用 key。
            let kimiCfg = cfg(["moonshot_fetch": entry("moonshot_fetch", "sk-fetch")])
            check("Kimi.resolveKey.tomlSource", KimiProvider.resolveKey(creds: TomlCredentialSource(config: kimiCfg)) == "sk-fetch")
            check("Kimi.resolveKey.none", KimiProvider.resolveKey(creds: TomlCredentialSource(config: none)) == nil)
            check("Kimi.hasCredential.servicesPath",
                  KimiProvider().hasCredential(creds: MapCredentialSource(values: ["services.moonshot_search": "sk-ms"])))
            check("Kimi.hasCredential.fetchPath",
                  KimiProvider().hasCredential(creds: MapCredentialSource(values: ["services.moonshot_fetch": "sk-f"])))
            check("Kimi.hasCredential.none", !KimiProvider().hasCredential(creds: MapCredentialSource()))
        }

    }

    // MARK: - BalanceRegistry 路由
    static func section12(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            // `Kimi` 刻意忽略 `base_url`：即使 config 里写了个假地址也不改端点（ADR-0008）。
            let cfg = KimiConfig(
                defaultModel: nil,
                providers: ["Kimi": KimiProviderEntry(
                    name: "Kimi", baseURL: "https://bogus.example.com/v9", apiKey: "k", usesAPIKeyEnv: false
                )],
                services: [:]
            )
            let kimi = BalanceRegistry.provider(for: .kimi, config: cfg)
            check("Registry.kimi.isKimiProvider", kimi is KimiProvider)
            check("Registry.kimi.id", kimi?.id == .kimi)
            check("Registry.kimi.ignoresBaseURL",
                  KimiProvider.balanceURL.absoluteString == "https://api.moonshot.cn/v1/users/me/balance")
            check("Registry.deepseek.readsBaseURL",
                  (BalanceRegistry.provider(for: .deepseek, config: cfg) as? DeepSeekProvider)?.baseURL == nil)
            check("Registry.unknown.nil", BalanceRegistry.provider(for: .unknown, config: cfg) == nil)
            check("Registry.all.count", BalanceRegistry.all(config: cfg).count == ProviderID.supported.count)
            check("Registry.all.order", BalanceRegistry.all(config: cfg).map(\.id) == ProviderID.supported)
            check("Registry.opencode.route",
                  BalanceRegistry.provider(for: .opencodeGo, config: cfg)?.id == .opencodeGo)
        }

    }

    // MARK: - Provider fetch（请求头 / 走 fake HTTP）
    static func section13(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            let http = RecordingHTTP()
            http.body = #"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"65.92"}]}"#
            let p = DeepSeekProvider(baseURL: "https://api.deepseek.com")
            let result = syncResult { try await p.fetch(creds: MapCredentialSource(values: ["DeepSeek": "sk-test"]), http: http) }
            check("Fetch.deepseek.ok", result.value?.balance == 65.92)
            check("Fetch.deepseek.url", http.requestedURLs == ["https://api.deepseek.com/user/balance"])
            check("Fetch.deepseek.auth", http.requestedHeaders["Authorization"] == "Bearer sk-test")

            let ocHTTP = RecordingHTTP()
            ocHTTP.body = #"{"usage":{"rolling":{"status":"ok","percent":16,"resetsAt":"2026-09-22T11:17:56Z"},"weekly":{"status":"ok","percent":22,"resetsAt":"2026-09-28T00:00:00Z"},"monthly":{"status":"ok","percent":13,"resetsAt":"2026-10-19T00:00:00Z"}}}"#
            let oc = OpenCodeGoProvider(baseURL: "https://opencode.ai/zen/go/v1/")
            _ = syncResult { try await oc.fetch(creds: MapCredentialSource(values: ["OpenCode Go": "oc_test"]), http: ocHTTP) }
            check("Fetch.opencode.urlNoTrailingSlash", ocHTTP.requestedURLs == ["https://opencode.ai/zen/go/v1/usage"])
            check("Fetch.opencode.auth", ocHTTP.requestedHeaders["Authorization"] == "Bearer oc_test")

            // 线上 kimi-code 配的 OpenAI 兼容 base_url：请求必须落到 `/inference/go/v1/usage`。
            let ocCompatHTTP = RecordingHTTP()
            ocCompatHTTP.body = ocHTTP.body
            let ocCompat = OpenCodeGoProvider(baseURL: "https://opencode.ai/inference/go/openai/v1")
            _ = syncResult { try await ocCompat.fetch(creds: MapCredentialSource(values: ["OpenCode Go": "oc_test"]), http: ocCompatHTTP) }
            check("Fetch.opencode.openaiCompatURL", ocCompatHTTP.requestedURLs == ["https://opencode.ai/inference/go/v1/usage"])

            // Kimi：端点写死国内站（不看 base_url），凭据走 `services.<段名>` 路径。
            let kimiHTTP = RecordingHTTP()
            kimiHTTP.body = #"{"code":0,"data":{"available_balance":49.58894,"voucher_balance":46.58893,"cash_balance":3.00001},"status":true}"#
            let kimiResult = syncResult {
                try await KimiProvider().fetch(creds: MapCredentialSource(values: ["services.moonshot_search": "sk-ms"]), http: kimiHTTP)
            }
            check("Fetch.kimi.ok", kimiResult.value?.balance == 49.58894)
            check("Fetch.kimi.currency", kimiResult.value?.currency == .cny)
            check("Fetch.kimi.url", kimiHTTP.requestedURLs == ["https://api.moonshot.cn/v1/users/me/balance"])
            check("Fetch.kimi.auth", kimiHTTP.requestedHeaders["Authorization"] == "Bearer sk-ms")

            // `moonshot_search` 缺席时回退到 `moonshot_fetch`。
            let kimiFetchHTTP = RecordingHTTP()
            kimiFetchHTTP.body = kimiHTTP.body
            _ = syncResult {
                try await KimiProvider().fetch(creds: MapCredentialSource(values: ["services.moonshot_fetch": "sk-f"]), http: kimiFetchHTTP)
            }
            check("Fetch.kimi.fetchFallbackAuth", kimiFetchHTTP.requestedHeaders["Authorization"] == "Bearer sk-f")
            check("Fetch.kimi.fetchFallbackRequested", kimiFetchHTTP.calls == 1)

            // Kimi 无凭据：不发请求。
            let kimiNoCred = RecordingHTTP()
            let kimiThrown = syncResult { try await KimiProvider().fetch(creds: MapCredentialSource(), http: kimiNoCred) }
            check("Fetch.kimi.noCredential.throws", kimiThrown.failure == HTTPError.missingCredential)
            check("Fetch.kimi.noCredential.noRequest", kimiNoCred.calls == 0)

            // CommandCode：三个 `/alpha/*` 端点并发；`credits` 是硬依赖，另两个失败各自降级。
            let ccBodies: [String: String] = [
                "/alpha/billing/credits":
                    #"{"credits":{"monthlyCredits":69.936880867},"windowLimits":{"limited":true,"exceeded":null,"fiveHour":{"used":0.0631,"cap":14,"exceeded":false,"resetAt":1796719801412},"weekly":{"used":0.0631,"cap":35,"exceeded":false,"resetAt":1797306601412}}}"#,
                "/alpha/billing/subscriptions":
                    #"{"success":true,"data":{"planId":"individual-goat","currentPeriodEnd":"2027-01-08T03:44:48.000Z"}}"#,
                "/alpha/usage/summary":
                    #"{"totalCount":31,"totalMonthlyCredits":0.0631,"periodBasis":"billing-period"}"#,
            ]
            let ccHTTP = RoutingHTTP(bodies: ccBodies)
            let ccResult = syncResult {
                try await CommandCodeProvider(baseURL: "https://api.commandcode.ai/provider/v1")
                    .fetch(creds: MapCredentialSource(values: ["CommandCode": "cc_test"]), http: ccHTTP)
            }
            check("Fetch.commandCode.ok", ccResult.value?.quotaWindows?.count == 3)
            check("Fetch.commandCode.urls", Set(ccHTTP.requestedURLs) == [
                "https://api.commandcode.ai/alpha/billing/credits",
                "https://api.commandcode.ai/alpha/billing/subscriptions",
                "https://api.commandcode.ai/alpha/usage/summary",
            ])
            check("Fetch.commandCode.auth", ccHTTP.requestedHeaders["Authorization"] == "Bearer cc_test")
            check("Fetch.commandCode.userAgent", ccHTTP.requestedHeaders["User-Agent"]?.isEmpty == false)

            // `credits` 失败 → 整段失败（另两个成功也不救）。
            let ccCreditsDown = RoutingHTTP(bodies: ccBodies, failingPaths: ["/alpha/billing/credits"])
            let ccDown = syncResult {
                try await CommandCodeProvider().fetch(
                    creds: MapCredentialSource(values: ["CommandCode": "cc_test"]), http: ccCreditsDown
                )
            }
            check("Fetch.commandCode.creditsIsHardDependency", ccDown.failure != nil)

            // `summary` 失败 → 5h / 7d 照常，月度退化成 gap。
            let ccNoSummary = RoutingHTTP(bodies: ccBodies, failingPaths: ["/alpha/usage/summary"])
            let ccPartial = syncResult {
                try await CommandCodeProvider().fetch(
                    creds: MapCredentialSource(values: ["CommandCode": "cc_test"]), http: ccNoSummary
                )
            }
            check("Fetch.commandCode.summaryFailureKeepsWindows", ccPartial.value?.quotaWindows?.count == 2)
            check("Fetch.commandCode.summaryFailureGap", ccPartial.value?.quotaWindowGaps.first?.label == "月度")

            // `subscriptions` 失败 → 月度条还在，只是没有重置时间。
            let ccNoSubs = RoutingHTTP(bodies: ccBodies, failingPaths: ["/alpha/billing/subscriptions"])
            let ccNoReset = syncResult {
                try await CommandCodeProvider().fetch(
                    creds: MapCredentialSource(values: ["CommandCode": "cc_test"]), http: ccNoSubs
                )
            }
            check("Fetch.commandCode.subscriptionsFailureKeepsMonthly", ccNoReset.value?.quotaWindows?.count == 3)
            check("Fetch.commandCode.subscriptionsFailureNoReset",
                  ccNoReset.value?.quotaWindows?[2].resetsAt == nil)

            // 无凭据：三个请求一个都不发。
            let ccNoCredHTTP = RoutingHTTP(bodies: ccBodies)
            let ccNoCred = syncResult { try await CommandCodeProvider().fetch(creds: MapCredentialSource(), http: ccNoCredHTTP) }
            check("Fetch.commandCode.noCredential.throws", ccNoCred.failure == HTTPError.missingCredential)
            check("Fetch.commandCode.noCredential.noRequest", ccNoCredHTTP.requestedURLs.isEmpty)

            // 无凭据：不发请求。
            let noCredHTTP = RecordingHTTP()
            let thrown = syncResult { try await DeepSeekProvider().fetch(creds: MapCredentialSource(), http: noCredHTTP) }
            check("Fetch.noCredential.throws", thrown.failure == HTTPError.missingCredential)
            check("Fetch.noCredential.noRequest", noCredHTTP.calls == 0)

            // 401（body 是纯文本，与 omp 不同）→ URLSessionHTTPClient 统一抛 unauthorized；这里用 fake 模拟抛错路径。
            check("Fetch.401.mapsToChinese", LiveBalanceSource.humanReadable(HTTPError.unauthorized(status: 401)) == "鉴权失败 (401)")
        }

    }

    // MARK: - config.toml 解析
    static func section14(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent("kimi-companion-config-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: root) }
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
            func write(_ name: String, _ text: String) -> String {
                let url = root.appendingPathComponent(name)
                try? Data(text.utf8).write(to: url)
                return url.path
            }

            // 真实形状：含空格引号段名、无空格段名、空 api_key 段、内联 table、`#` 在字符串里。
            let real = """
            default_model = "OpenCode Go/deepseek-v4.1-flash"

            [providers."managed:kimi-code"]
            base_url = "https://api.kimi.com/coding/v1"
            type = "kimi"
            api_key = ""

            [providers.DeepSeek]
            base_url = "https://api.deepseek.com"
            type = "openai"
            api_key = "sk-0123456789abcdef0123456789abcdef"

            [providers."OpenCode Go"]
            base_url = "https://opencode.ai/zen/go/v1"
            type = "openai"
            api_key = "oc_sk_a#b_0123456789"
            custom_headers = { x-opencode-session = "4DD877B9-056A-4015-A1F2-421430DAA7D3" }

            [services.moonshot_search]
            type = "openai"
            base_url = "https://api.moonshot.cn/v1"
            api_key = "sk-moonshot-search"

            [services.moonshot_fetch]
            type = "openai"
            base_url = "https://api.moonshot.cn/v1"
            api_key = "sk-moonshot-fetch"
            """
            let source = KimiConfigSource(configPath: write("real.toml", real))
            guard case .loaded(let cfg) = source.load() else {
                check("Config.loaded", false)
                return
            }
            check("Config.loaded", true)
            check("Config.defaultModel", cfg.defaultModel == "OpenCode Go/deepseek-v4.1-flash")
            check("Config.providerKeys", Set(cfg.providers.keys) == ["managed:kimi-code", "DeepSeek", "OpenCode Go"])
            // 带空格的引号段名逐字命中，且 `.table` 是唯一正确取法（`as? TOMLTable` 恒为 nil）。
            check("Config.quotedKeyWithSpace", cfg.provider("OpenCode Go") != nil)
            check("Config.quotedKeyBaseURL", cfg.provider("OpenCode Go")?.baseURL == "https://opencode.ai/zen/go/v1")
            check("Config.quotedKeyAPIKey", cfg.provider("OpenCode Go")?.apiKey == "oc_sk_a#b_0123456789")
            check("Config.hashInsideString", cfg.provider("OpenCode Go")?.apiKey?.contains("#") == true)
            check("Config.dotInsideKey", cfg.provider("DeepSeek")?.apiKey?.count == 35)
            check("Config.inlineTableDoesNotBreak", cfg.provider("OpenCode Go")?.usesAPIKeyEnv == false)
            // 空字符串 api_key == 无凭据。
            check("Config.emptyAPIKeyIsNil", cfg.provider("managed:kimi-code")?.apiKey == nil)
            // 不存在的段。
            check("Config.missingSection", cfg.provider("MiniMax") == nil)
            // 「supported 每个都有 provider 段」这条守卫只对读 provider 段的 provider 成立
            // （`Kimi` 例外，它的凭据来自 `[services.*]`）。
            check("Config.missingSectionGuard",
                  [ProviderID.deepseek, .opencodeGo].allSatisfy { cfg.provider($0.configSectionName) != nil })
            check("Config.kimiHasNoProviderSection", cfg.provider(ProviderID.kimi.configSectionName) == nil)
            // 未使用 api_key_env。
            check("Config.noEnvKey", cfg.provider("DeepSeek")?.usesAPIKeyEnv == false)

            // `[services.*]` 段：只作 `Kimi` 的凭据来源，不参与 provider 路由。
            check("Config.serviceKeys", Set(cfg.services.keys) == ["moonshot_search", "moonshot_fetch"])
            check("Config.serviceLookup", cfg.service("moonshot_search")?.apiKey == "sk-moonshot-search")
            check("Config.serviceBaseURL", cfg.service("moonshot_fetch")?.baseURL == "https://api.moonshot.cn/v1")
            check("Config.serviceMissing", cfg.service("nope") == nil)
            check("Config.servicesNotInProviders", cfg.provider("moonshot_search") == nil)

            // 凭据路径：裸段名 → provider 段；`services.<段名>` → services 段。
            check("Config.credentialSection.servicesPath",
                  cfg.credentialSection("services.moonshot_search")?.apiKey == "sk-moonshot-search")
            check("Config.credentialSection.bareProvider",
                  cfg.credentialSection("DeepSeek")?.apiKey?.count == 35)
            check("Config.credentialSection.missingServicesPath", cfg.credentialSection("services.nope") == nil)
            check("Config.credentialSection.bareServiceNameNotRouted", cfg.credentialSection("moonshot_search") == nil)
            check("Config.credentialSection.unknownBareName", cfg.credentialSection("MiniMax") == nil)

            // CredentialSource 只认内联 api_key（两种凭据路径都认）。
            let creds = TomlCredentialSource(config: cfg)
            check("Creds.resolve", creds.resolve("OpenCode Go") == "oc_sk_a#b_0123456789")
            check("Creds.resolveEmpty", creds.resolve("managed:kimi-code") == nil)
            check("Creds.resolveMissing", creds.resolve("MiniMax") == nil)
            check("Creds.resolveServicesPath", creds.resolve("services.moonshot_search") == "sk-moonshot-search")
            check("Creds.resolveBareServiceNameNil", creds.resolve("moonshot_search") == nil)

            // 段名本身含 `.` 的 provider 优先于 services 路径解析（先查 provider 段再解析点号）。
            let dotsToml = """
            [providers."a.b"]
            api_key = "sk-provider-dot"

            [services.b]
            api_key = "sk-service-b"
            """
            let dotsCfg = KimiConfigSource(configPath: write("dots.toml", dotsToml)).load().config
            check("Config.dotPrecedence.providerWins", dotsCfg?.credentialSection("a.b")?.apiKey == "sk-provider-dot")
            check("Config.dotPrecedence.servicesStillReachable", dotsCfg?.credentialSection("services.b")?.apiKey == "sk-service-b")
            check("Config.dotPrecedence.bareBIsNil", dotsCfg?.credentialSection("b") == nil)
            check("Config.dotPrecedence.keysSeparated",
                  dotsCfg?.providers.keys.contains("a.b") == true && dotsCfg?.services.keys.contains("b") == true)

            // api_key_env 段：凭据不可解析（不调用 getenv）。
            let envToml = """
            [providers.DeepSeek]
            base_url = "https://api.deepseek.com"
            api_key_env = "DEEPSEEK_API_KEY"
            """
            let envSource = KimiConfigSource(configPath: write("env.toml", envToml))
            let envCfg = envSource.load().config
            check("Config.apiKeyEnv.flag", envCfg?.provider("DeepSeek")?.usesAPIKeyEnv == true)
            check("Config.apiKeyEnv.keyNil", envCfg?.provider("DeepSeek")?.apiKey == nil)
            check("Creds.apiKeyEnv.unresolvable", TomlCredentialSource(config: envCfg).resolve("DeepSeek") == nil)

            // 全空白 api_key 视为缺失。
            let blankToml = """
            [providers.DeepSeek]
            api_key = "   "
            """
            let blankCfg = KimiConfigSource(configPath: write("blank.toml", blankToml)).load().config
            check("Config.blankKeyIsNil", blankCfg?.provider("DeepSeek")?.apiKey == nil)

            // services 段与 providers 段共用同一套解析规则：空 / 全空白 api_key → nil。
            let blankServiceToml = """
            [services.moonshot_search]
            api_key = "   "
            """
            let blankServiceCfg = KimiConfigSource(configPath: write("blank-service.toml", blankServiceToml)).load().config
            check("Config.serviceBlankKeyIsNil", blankServiceCfg?.service("moonshot_search")?.apiKey == nil)
            check("Config.serviceBlankKeyPreflight",
                  blankServiceCfg.flatMap(KimiProvider.credentialPreflight)
                  == .credentialSection("services.moonshot_search 的 api_key 为空"))

            // 无 providers 段 / 空文件：仍可加载，只是没有条目。
            let bareCfg = KimiConfigSource(configPath: write("bare.toml", "default_model = \"DeepSeek/x\"\n")).load().config
            check("Config.noProvidersTable", bareCfg?.providers.isEmpty == true)
            check("Config.noServicesTable", bareCfg?.services.isEmpty == true)
            check("Config.noProvidersTable.defaultModel", bareCfg?.defaultModel == "DeepSeek/x")

            // 非法 TOML / 不存在的文件。
            if case .malformed = KimiConfigSource(configPath: write("bad.toml", "this is [not toml")).load() {
                check("Config.malformed", true)
            } else {
                check("Config.malformed", false)
            }
            if case .unreadable(let reason) = KimiConfigSource(configPath: "\(root.path)/nope.toml").load() {
                check("Config.unreadable", reason.contains("nope.toml"))
            } else {
                check("Config.unreadable", false)
            }

            // mtime + size 缓存：文件变化后必须重新解析，不能把旧配置粘住。
            let cachePath = write("cache.toml", "default_model = \"DeepSeek/a\"\n")
            let cachedSource = KimiConfigSource(configPath: cachePath)
            check("Config.cache.initial", cachedSource.load().config?.defaultModel == "DeepSeek/a")
            let cachedAgain = cachedSource.load()
            check("Config.cache.reused", cachedAgain.config?.defaultModel == "DeepSeek/a")
            let rewritten = "default_model = \"OpenCode Go/b\"\n"
            try? Data(rewritten.utf8).write(to: URL(fileURLWithPath: cachePath))
            try? fm.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1_700_000_100)],
                ofItemAtPath: cachePath
            )
            check("Config.cache.invalidated", cachedSource.load().config?.defaultModel == "OpenCode Go/b")
        }

    }

    // MARK: - LiveBalanceSource：逐 provider 独立
    static func section15(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent("kimi-companion-source-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: root) }
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
            let configPath = root.appendingPathComponent("config.toml").path

            let goodKey = String(repeating: "k", count: 40)
            let both = """
            default_model = "OpenCode Go/deepseek-v4.1-flash"

            [providers.DeepSeek]
            base_url = "https://api.deepseek.com"
            api_key = "\(goodKey)"

            [providers."OpenCode Go"]
            base_url = "https://opencode.ai/zen/go/v1"
            api_key = "\(goodKey)"

            [services.moonshot_search]
            api_key = "\(goodKey)"
            """
            try? Data(both.utf8).write(to: URL(fileURLWithPath: configPath))

            // 三个都成功。
            final class ScriptedHTTP: HTTPClient, @unchecked Sendable {
                /// 三个 provider 现在并发抓取，`get` 会被多个任务同时调用：计数与配置表都必须加锁。
                private let lock = NSLock()
                private var recordedURLs: [String] = []
                private var statusByHost: [String: Int] = [:]
                private var bodyByPath: [String: String] = [:]

                var urls: [String] {
                    lock.withLock { recordedURLs }
                }

                func setStatus(_ status: Int, forHost host: String) {
                    lock.withLock { statusByHost[host] = status }
                }

                func setBody(_ body: String, forPath path: String) {
                    lock.withLock { bodyByPath[path] = body }
                }

                func get(url: URL, headers: [String: String], timeoutSeconds: Double) async throws -> (Data, HTTPURLResponse) {
                    let (status, body) = lock.withLock { () -> (Int, String) in
                        recordedURLs.append(url.absoluteString)
                        return (statusByHost[url.host ?? ""] ?? 200, bodyByPath[url.path] ?? "{}")
                    }
                    if status != 200 {
                        throw HTTPError.unauthorized(status: status)
                    }
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                    return (Data(body.utf8), resp)
                }
            }

            let http = ScriptedHTTP()
            http.setBody(#"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"65.92"}]}"#, forPath: "/user/balance")
            http.setBody(#"{"usage":{"rolling":{"status":"ok","percent":16,"resetsAt":"2026-09-22T11:17:56Z"},"weekly":{"status":"ok","percent":22,"resetsAt":"2026-09-28T00:00:00Z"},"monthly":{"status":"ok","percent":13,"resetsAt":"2026-10-19T00:00:00Z"}}}"#, forPath: "/zen/go/v1/usage")
            http.setBody(#"{"code":0,"data":{"available_balance":49.58894,"voucher_balance":46.58893,"cash_balance":3.00001},"status":true}"#, forPath: "/v1/users/me/balance")

            let source = LiveBalanceSource(config: KimiConfigSource(configPath: configPath), http: http)

            // 三个 provider 都在 `capture` 循环里；凭据判定 / 请求 / 解码各走各的。
            let capture = sync { await source.capture(now: now, enabledProviders: ProviderID.supported) }
            // `ProviderID.supported` 每个都有键：即使某个 provider 失败，事实也照记。
            check("Source.perProvider.count", capture.perProvider.count == ProviderID.supported.count)
            check("Source.perProvider.includesOpencode", capture.perProvider.keys.contains(.opencodeGo))
            check("Source.deepseek.value", capture.capture(for: .deepseek).result?.balance == 65.92)
            check("Source.opencode.value", capture.capture(for: .opencodeGo).result?.usedPercent == 16)
            check("Source.kimi.value", capture.capture(for: .kimi).result?.balance == 49.58894)
            check("Source.kimi.currency", capture.capture(for: .kimi).result?.currency == .cny)
            check("Source.kimi.noFailure", capture.capture(for: .kimi).failure == nil)
            check("Source.notConfigMissing", capture.configMissing == false)
            check("Source.defaultModel", capture.defaultModel == "OpenCode Go/deepseek-v4.1-flash")
            // 生效 provider 各打自己的端点（DeepSeek / OpenCode Go 读 config 的 `base_url`，Kimi 写死国内站）。
            check("Source.usedConfigBaseURL", Set(http.urls) == [
                "https://api.deepseek.com/user/balance",
                "https://opencode.ai/zen/go/v1/usage",
                "https://api.moonshot.cn/v1/users/me/balance",
            ])

            // 停用项完全不参与（ADR-0020）：只发已启用项的请求，事实里也只有它们。
            let enabledURLsBefore = http.urls.count
            let onlyEnabled = sync {
                await source.capture(now: now, enabledProviders: [.deepseek])
            }
            check("Source.enabled.onlyKeys", Set(onlyEnabled.perProvider.keys) == [.deepseek])
            check("Source.enabled.onlyRequests", http.urls.count - enabledURLsBefore == 1)
            check("Source.enabled.value", onlyEnabled.capture(for: .deepseek).result?.balance == 65.92)
            // 全停用：config 仍被读取（`default_model` 有值），但零请求、零事实。
            let noneURLsBefore = http.urls.count
            let noneEnabled = sync {
                await source.capture(now: now, enabledProviders: [])
            }
            check("Source.enabledNone.noRequests", http.urls.count == noneURLsBefore)
            check("Source.enabledNone.emptyFacts", noneEnabled.perProvider.isEmpty)
            check("Source.enabledNone.notConfigMissing", noneEnabled.configMissing == false)
            check("Source.enabledNone.defaultModel", noneEnabled.defaultModel == "OpenCode Go/deepseek-v4.1-flash")

            // 只让 Kimi 失败：另一个必须不受影响。
            http.setStatus(401, forHost: "api.moonshot.cn")
            let partial = sync { await source.capture(now: now, enabledProviders: ProviderID.supported) }
            check("Source.independent.deepseekStillOK", partial.capture(for: .deepseek).result?.balance == 65.92)
            check("Source.independent.kimiFailed", partial.capture(for: .kimi).result == nil)
            check("Source.independent.kimiReason",
                  partial.capture(for: .kimi).failure == .fetch("鉴权失败 (401)"))
            check("Source.independent.deepseekNoFailure", partial.capture(for: .deepseek).failure == nil)

            // 段缺失：只有该 provider 报 providerMissing；`Kimi` 没有 provider 段可查，
            // 报的是「服务段缺失」（ADR-0008）。
            let kimiNoSectionText = "config 中未找到 services.moonshot_search 或 services.moonshot_fetch 的 api_key"
            let onlyDeepSeek = """
            [providers.DeepSeek]
            api_key = "\(goodKey)"
            """
            try? Data(onlyDeepSeek.utf8).write(to: URL(fileURLWithPath: configPath))
            http.setStatus(200, forHost: "api.moonshot.cn")
            let missing = sync { await source.capture(now: now, enabledProviders: ProviderID.supported) }
            check("Source.sectionMissing.deepseekOK", missing.capture(for: .deepseek).result?.balance == 65.92)
            check("Source.sectionMissing.opencode", missing.capture(for: .opencodeGo).failure == .providerMissing)
            check("Source.sectionMissing.kimi", missing.capture(for: .kimi).failure == .credentialSection(kimiNoSectionText))

            // 空 api_key。
            let emptyKey = """
            [providers.DeepSeek]
            api_key = ""

            [providers."OpenCode Go"]
            api_key = ""
            """
            try? Data(emptyKey.utf8).write(to: URL(fileURLWithPath: configPath))
            let empty = sync { await source.capture(now: now, enabledProviders: ProviderID.supported) }
            check("Source.emptyKey.deepseek", empty.capture(for: .deepseek).failure == .credentialEmpty)
            check("Source.emptyKey.opencode", empty.capture(for: .opencodeGo).failure == .credentialEmpty)
            check("Source.emptyKey.kimi", empty.capture(for: .kimi).failure == .credentialSection(kimiNoSectionText))

            // api_key_env：凭据不可解析，且明确与「空」区分。
            let envKey = """
            [providers.DeepSeek]
            api_key_env = "DEEPSEEK_API_KEY"

            [providers."OpenCode Go"]
            api_key = "\(goodKey)"
            """
            try? Data(envKey.utf8).write(to: URL(fileURLWithPath: configPath))
            let envCapture = sync { await source.capture(now: now, enabledProviders: ProviderID.supported) }
            check("Source.envKey.deepseek", envCapture.capture(for: .deepseek).failure == .credentialEnv)
            check("Source.envKey.opencodeOK", envCapture.capture(for: .opencodeGo).result != nil)
            check("Source.envKey.kimi", envCapture.capture(for: .kimi).failure == .credentialSection(kimiNoSectionText))

            // Kimi 凭据段三种不可用形态：文案里的段名跟着首选段走，另两个 provider 不受牵连。
            let kimiEmptyKey = """
            [providers.DeepSeek]
            api_key = "\(goodKey)"

            [providers."OpenCode Go"]
            api_key = "\(goodKey)"

            [services.moonshot_search]
            api_key = ""
            """
            try? Data(kimiEmptyKey.utf8).write(to: URL(fileURLWithPath: configPath))
            let kimiEmpty = sync { await source.capture(now: now, enabledProviders: ProviderID.supported) }
            check("Source.kimi.emptyKey",
                  kimiEmpty.capture(for: .kimi).failure == .credentialSection("services.moonshot_search 的 api_key 为空"))
            check("Source.kimi.emptyKey.doesNotDisturbOthers",
                  kimiEmpty.capture(for: .deepseek).result?.balance == 65.92
                      && kimiEmpty.capture(for: .opencodeGo).result?.usedPercent == 16)

            let kimiEnvOnly = """
            [providers.DeepSeek]
            api_key = "\(goodKey)"

            [services.moonshot_search]
            api_key_env = "MOONSHOT_API_KEY"
            """
            try? Data(kimiEnvOnly.utf8).write(to: URL(fileURLWithPath: configPath))
            let kimiEnv = sync { await source.capture(now: now, enabledProviders: ProviderID.supported) }
            check("Source.kimi.envOnly",
                  kimiEnv.capture(for: .kimi).failure
                  == .credentialSection("services.moonshot_search 使用 api_key_env，本 app 只读内联 api_key"))
            check("Source.kimi.envOnly.deepseekUnaffected", kimiEnv.capture(for: .deepseek).result?.balance == 65.92)

            // 首选段缺席 → 回退 `moonshot_fetch`，Kimi 照常成功；另两个缺段也不影响它。
            let kimiFetchOnly = """
            [services.moonshot_fetch]
            api_key = "\(goodKey)"
            """
            try? Data(kimiFetchOnly.utf8).write(to: URL(fileURLWithPath: configPath))
            let kimiOnly = sync { await source.capture(now: now, enabledProviders: ProviderID.supported) }
            check("Source.kimi.fetchFallbackSucceeds", kimiOnly.capture(for: .kimi).result?.balance == 49.58894)
            check("Source.kimi.fetchFallbackOthersMissing",
                  kimiOnly.capture(for: .deepseek).failure == .providerMissing
                      && kimiOnly.capture(for: .opencodeGo).failure == .providerMissing)

            // config.toml 不可读 → 全局降级，每个都带 configUnreadable。
            let missingConfig = LiveBalanceSource(config: KimiConfigSource(configPath: "\(root.path)/gone.toml"), http: http)
            let unreadable = sync { await missingConfig.capture(now: now, enabledProviders: ProviderID.supported) }
            check("Source.configMissing.flag", unreadable.configMissing == true)
            check("Source.configMissing.deepseek", unreadable.capture(for: .deepseek).failure?.statusBarTag == "配置")
            check("Source.configMissing.opencode",
                  unreadable.capture(for: .opencodeGo).failure?.statusBarTag == "配置")
            check("Source.configMissing.kimi", unreadable.capture(for: .kimi).failure?.statusBarTag == "配置")
            check("Source.configMissing.noHTTP", unreadable.capture(for: .deepseek).result == nil)
            // 全局失败也只覆盖已启用项：停用项不该带着 `配置` 错误出现在事实里。
            let unreadableSubset = sync {
                await missingConfig.capture(now: now, enabledProviders: [.kimi])
            }
            check("Source.configMissing.subsetOnly", Set(unreadableSubset.perProvider.keys) == [.kimi])
            check("Source.configMissing.subsetFlag", unreadableSubset.configMissing == true)
        }

    }

    // MARK: - WireLineParser（usage.record + step.begin 解析）
    static func section16(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            let p = WireLineParser()
            let line = #"{"type":"usage.record","agentId":"main","model":"DeepSeek/deepseek-flash","usage":{"inputOther":18938,"output":187,"inputCacheRead":145024,"inputCacheCreation":0},"usageScope":"turn","time":1790065336874}"#
            let ev = p.parse(line: line, relPath: "w/s/agents/main/wire.jsonl", lineOffset: 128)
            check("Wire.parsed", ev != nil)
            check("Wire.tsMs", ev?.tsMs == 1790065336874)
            check("Wire.inputOther", ev?.inputOther == 18_938)
            check("Wire.output", ev?.output == 187)
            check("Wire.cacheRead", ev?.cacheRead == 145_024)
            check("Wire.cacheCreation", ev?.cacheCreation == 0)
            check("Wire.dedupeKey", ev?.dedupeKey == "w/s/agents/main/wire.jsonl:128")

            // `model` 不参与解析：另一个前缀的记录产出形状完全相同的 UsageEvent（只有时间与计数）。
            let ocLine = #"{"type":"usage.record","agentId":"agent-3","model":"OpenCode Go/deepseek-v4.1-flash","usage":{"inputOther":1057,"output":279,"inputCacheRead":164224,"inputCacheCreation":0},"usageScope":"turn","time":1790069954636}"#
            let ocEvent = p.parse(line: ocLine, relPath: "a", lineOffset: 0)
            check("Wire.otherPrefixParsed", ocEvent?.inputOther == 1_057 && ocEvent?.cacheRead == 164_224)

            // 未匹配任何受支持 provider 的 `model` 前缀照常计数（没有任何东西被丢弃）。
            let unknownLoad = #"{"type":"usage.record","agentId":"main","model":"zenmux/foo","usage":{"inputOther":1,"output":1,"inputCacheRead":0,"inputCacheCreation":0},"usageScope":"turn","time":1}"#
            check("Wire.unmatchedPrefixCounted",
                  p.parse(line: unknownLoad, relPath: "a", lineOffset: 0)?.stats == TokenStats(inputTokens: 1, outputTokens: 1))
            // 连 `model` 字段都没有也是一条合法记录（parser 不再读它）。
            let noModel = #"{"type":"usage.record","agentId":"main","usage":{"inputOther":4,"output":2,"inputCacheRead":0,"inputCacheCreation":0},"usageScope":"turn","time":9}"#
            check("Wire.noModelFieldStillParsed",
                  p.parse(line: noModel, relPath: "a", lineOffset: 0)?.stats == TokenStats(inputTokens: 4, outputTokens: 2))

            // 非 usage.record / step.begin 一律不计（含 metadata / agent.message.appended / token_counting.measured）。
            let metadata = #"{"type":"metadata","protocol_version":"1.5","created_at":1790069942091}"#
            check("Wire.skip.metadata", p.parse(line: metadata, relPath: "a", lineOffset: 0) == nil)
            let appended = #"{"type":"agent.message.appended","kind":"text","agentId":"main","model":"agent-loop","message":{},"time":1}"#
            check("Wire.skip.agentMessage", p.parse(line: appended, relPath: "a", lineOffset: 0) == nil)
            let tokenCounting = #"{"type":"token_counting.measured","agentId":"main","tokens":123456,"time":1}"#
            check("Wire.skip.tokenCounting", p.parse(line: tokenCounting, relPath: "a", lineOffset: 0) == nil)
            let toolsSnapshot = #"{"type":"llm.tools_snapshot","agentId":"main","toolsHash":"x","time":1}"#
            check("Wire.skip.llmToolsSnapshot", p.parse(line: toolsSnapshot, relPath: "a", lineOffset: 0) == nil)

            // `step.begin` = 一次实际发起的调用：只贡献请求计数，token 全 0。
            let stepBegin = #"{"type":"context.append_loop_event","agentId":"main","event":{"type":"step.begin","uuid":"1f6250fd-036c-49d9-99e5-b8cc0bc90dc0","turnId":"0","step":1},"time":1794549319126}"#
            let req = p.parse(line: stepBegin, relPath: "w/s/agents/main/wire.jsonl", lineOffset: 64)
            check("Wire.request.parsed", req != nil)
            check("Wire.request.tsMs", req?.tsMs == 1794549319126)
            check("Wire.request.countsOne", req?.requestCount == 1)
            check("Wire.request.statsRequestCount", req?.stats.requestCount == 1)
            check("Wire.request.noTokens", req?.stats.totalInputTokens == 0 && req?.stats.outputTokens == 0)
            check("Wire.request.dedupeKey", req?.dedupeKey == "w/s/agents/main/wire.jsonl:64")
            // 归属字段（`model` / `modelAlias` / `provider`）一律不读：另一个 agent / 前缀产出形状完全相同的请求事件。
            let otherPrefixRequest = #"{"type":"context.append_loop_event","agentId":"agent-3","event":{"type":"step.begin","turnId":"7","step":14},"time":7}"#
            check("Wire.request.attributionIgnored",
                  p.parse(line: otherPrefixRequest, relPath: "a", lineOffset: 0)?.stats == TokenStats(requestCount: 1))
            // 同一行族的其它事件不是请求：content.part（哪怕正文里出现 `step.begin`）不计；
            // step.end 也不计请求，只可能带性能观测。
            let contentPart = #"{"type":"context.append_loop_event","agentId":"main","event":{"type":"content.part","turnId":"0","step":1,"part":{"type":"think","think":"next tick logs step.begin"}},"time":9}"#
            check("Wire.request.skip.contentPart", p.parse(line: contentPart, relPath: "a", lineOffset: 0) == nil)
            let stepEndWithoutPerf = #"{"type":"context.append_loop_event","agentId":"main","event":{"type":"step.end","turnId":"0","step":1,"finishReason":"tool_use"},"time":10}"#
            check("Wire.stepEnd.skipWithoutPerformance", p.parse(line: stepEndWithoutPerf, relPath: "a", lineOffset: 0) == nil)
            // step.end 的性能观测：token / 请求次数都为 0，只带输出量、解码耗时、首字延迟与 finishReason。
            let stepEnd = #"{"type":"context.append_loop_event","agentId":"main","event":{"type":"step.end","turnId":"0","step":1,"finishReason":"end_turn","usage":{"inputOther":100,"output":50,"inputCacheRead":10,"inputCacheCreation":2},"llmFirstTokenLatencyMs":1200,"llmServerDecodeMs":2000},"time":11}"#
            let perf = p.parse(line: stepEnd, relPath: "w/s/agents/main/wire.jsonl", lineOffset: 80)
            check("Wire.stepEnd.parsed", perf != nil)
            check("Wire.stepEnd.noTokens", perf?.stats.isEmpty == true)
            check("Wire.stepEnd.noRequest", perf?.requestCount == 0)
            check("Wire.stepEnd.performance",
                  perf?.performance == StepPerformance(
                      outputTokens: 50, decodeMs: 2000, firstTokenMs: 1200, finishReason: "end_turn"
                  ))
            check("Wire.stepEnd.dedupeKey", perf?.dedupeKey == "w/s/agents/main/wire.jsonl:80")
            // error / interrupted 也解析出来，由聚合器决定是否进入性能均值。
            let errorEnd = #"{"type":"context.append_loop_event","agentId":"main","event":{"type":"step.end","finishReason":"error","usage":{"output":5},"llmServerDecodeMs":100},"time":12}"#
            check("Wire.stepEnd.errorParsed",
                  p.parse(line: errorEnd, relPath: "a", lineOffset: 0)?.performance?.isUsable == false)
            // `llm.request` 不再计入：桌面版不写它（2026-11-13 起当日实测 0 行），CLI 同时写 `step.begin`，
            // 两个都数就会双计。
            let llmRequest = #"{"type":"llm.request","provider":"openai","modelAlias":"OpenCode Go/deepseek-v4.1-flash","agentId":"main","kind":"loop","turnStep":"0.1","time":1791598954798}"#
            check("Wire.request.skip.llmRequest", p.parse(line: llmRequest, relPath: "a", lineOffset: 0) == nil)
            // 缺 time / 缺 event → 不计（不能用别的字段凑时间）。
            let stepNoTime = #"{"type":"context.append_loop_event","agentId":"main","event":{"type":"step.begin","step":1}}"#
            check("Wire.request.skip.noTime", p.parse(line: stepNoTime, relPath: "a", lineOffset: 0) == nil)
            let loopNoEvent = #"{"type":"context.append_loop_event","agentId":"main","note":"step.begin","time":11}"#
            check("Wire.request.skip.noEvent", p.parse(line: loopNoEvent, relPath: "a", lineOffset: 0) == nil)
            // 反过来：usage.record 不贡献请求计数。
            check("Wire.usageRecord.countsNoRequest", ev?.requestCount == 0 && ev?.stats.requestCount == 0)

            // 缺 time → 不计（不能用别的字段凑时间）。
            let noTime = #"{"type":"usage.record","agentId":"main","model":"DeepSeek/x","usage":{"inputOther":1,"output":1,"inputCacheRead":0,"inputCacheCreation":0},"usageScope":"turn"}"#
            check("Wire.skip.noTime", p.parse(line: noTime, relPath: "a", lineOffset: 0) == nil)
            // 缺 usage → 仍然是一条记录，字段按 0 计。
            let noUsage = #"{"type":"usage.record","agentId":"main","model":"DeepSeek/x","usageScope":"turn","time":7}"#
            let zeroed = p.parse(line: noUsage, relPath: "a", lineOffset: 0)
            check("Wire.noUsage.zeroed", zeroed?.tsMs == 7 && (zeroed?.stats.isEmpty ?? false))
            check("Wire.stats.mapping", ev?.stats == TokenStats(inputTokens: 18_938, outputTokens: 187, cacheCreationTokens: 0, cacheReadTokens: 145_024))
        }

    }

    // MARK: - DailyUsageAggregator（今日合并 + 最近 10 次性能）
    static func section17(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            let hourMs: Int64 = 3_600_000
            let nowMs: Int64 = 24 * hourMs
            let todayStartMs: Int64 = 0
            func event(_ id: String, _ tsMs: Int64, input: Int = 10, output: Int = 1, cacheRead: Int = 0, cacheCreation: Int = 0, requests: Int = 0) -> UsageEvent {
                UsageEvent(tsMs: tsMs, inputOther: input, output: output,
                           cacheRead: cacheRead, cacheCreation: cacheCreation,
                           requestCount: requests, dedupeKey: id)
            }
            func performance(_ id: String, _ tsMs: Int64, output: Int, decodeMs: Int, firstTokenMs: Int? = 1000, finishReason: String? = "end_turn") -> UsageEvent {
                UsageEvent(tsMs: tsMs, inputOther: 0, output: 0, cacheRead: 0, cacheCreation: 0,
                           performance: StepPerformance(outputTokens: output, decodeMs: decodeMs,
                                                        firstTokenMs: firstTokenMs, finishReason: finishReason),
                           dedupeKey: id)
            }

            let events: [UsageEvent] = [
                event("a", nowMs - hourMs / 2, input: 5),
                event("b", nowMs - 6 * hourMs, input: 10),
                event("c", nowMs - 14 * hourMs, input: 100),
                event("d", -hourMs, input: 999),
                event("e", nowMs - hourMs / 2, input: 7),
                event("f", nowMs - 4 * hourMs, input: 3),
            ]
            let snap = DailyUsageAggregator().aggregate(events: events, nowMs: nowMs, todayStartMs: todayStartMs)

            // 合并口径：a+b+c+e+f = 125 全部并入同一份合计；d 在今日零点之前，不计。
            check("Agg.today.combined", snap.today.inputTokens == 125)
            check("Agg.droppedBeforeToday", snap.today.inputTokens != 1_124)
            check("Agg.recentPerformance.empty", snap.recentPerformance.isEmpty)

            // 请求次数与 token 走同一套今日边界：step.begin 只贡献请求，usage.record 只贡献 token。
            let requestEvents: [UsageEvent] = [
                event("r1", nowMs - hourMs / 2, input: 0, output: 0, requests: 1),
                event("r2", nowMs - 6 * hourMs, input: 0, output: 0, requests: 1),
                event("r3", nowMs - 4 * hourMs, input: 0, output: 0, requests: 1),
                event("r4", -hourMs, input: 0, output: 0, requests: 1),
                event("r5", nowMs - 14 * hourMs, input: 0, output: 0, requests: 1),
            ]
            let reqSnap = DailyUsageAggregator().aggregate(events: requestEvents, nowMs: nowMs, todayStartMs: todayStartMs)
            check("Agg.requests.today", reqSnap.today.requestCount == 4)
            check("Agg.requests.noTokens", !reqSnap.today.isEmpty && reqSnap.today.totalInputTokens == 0)

            // 混合事件流：一次调用留下 token / 请求 / 性能三种事件，token 与请求各自求和，
            // 性能只进 recentPerformance，绝不并入 TokenStats。
            let mixed = DailyUsageAggregator().aggregate(
                events: [
                    event("u1", nowMs - 60_000, input: 10, output: 5),
                    event("q1", nowMs - 60_000, input: 0, output: 0, requests: 1),
                    performance("p1", nowMs - 60_000, output: 50, decodeMs: 1000),
                ],
                nowMs: nowMs, todayStartMs: todayStartMs
            )
            check("Agg.mixed.bothSummed",
                  mixed.today.inputTokens == 10 && mixed.today.outputTokens == 5 && mixed.today.requestCount == 1)
            check("Agg.mixed.performanceNotSummed",
                  mixed.today.outputTokens == 5 && mixed.recentPerformance.sampleCount == 1)
            check("Agg.mixed.pooledSpeed", mixed.recentPerformance.pooledTokensPerSecond == 50)

            // 最近 10 次：p1 / p2 是更早的样本，必须被 p3…p12 挤掉；
            // pooled 速度 = (3+…+12) / 10s = 75 / 10 = 7.5 tok/s；首字均值 = (1003+…+1012)/10 = 1007.5ms。
            let perfEvents: [UsageEvent] = (1...12).reversed().map { i in
                let output = i <= 2 ? 1000 : i
                return performance("p\(i)", Int64(i), output: output, decodeMs: 1000, firstTokenMs: 1000 + i)
            }
            let perfSnap = DailyUsageAggregator().aggregate(events: perfEvents, nowMs: nowMs, todayStartMs: todayStartMs)
            check("Agg.recent.limitTen", perfSnap.recentPerformance.sampleCount == 10)
            check("Agg.recent.oldestDropped", perfSnap.recentPerformance.samples.first?.outputTokens == 3)
            check("Agg.recent.chronological", perfSnap.recentPerformance.samples.map(\.outputTokens) == Array(3...12))
            check("Agg.recent.pooledSpeed", abs((perfSnap.recentPerformance.pooledTokensPerSecond ?? 0) - 7.5) < 1e-9)
            check("Agg.recent.meanFirstToken", abs((perfSnap.recentPerformance.meanFirstTokenMs ?? 0) - 1007.5) < 1e-9)

            // 样本筛选：error / interrupted / 零输出 / 零解码耗时都不进均值；缺首字仍可算速度。
            let noisy: [UsageEvent] = [
                performance("ok", 1, output: 10, decodeMs: 1000, firstTokenMs: 500),
                performance("err", 2, output: 100, decodeMs: 1000, finishReason: "error"),
                performance("int", 3, output: 100, decodeMs: 1000, finishReason: "interrupted"),
                performance("noout", 4, output: 0, decodeMs: 1000),
                performance("nodecode", 5, output: 100, decodeMs: 0),
                performance("nolat", 6, output: 5, decodeMs: 1000, firstTokenMs: nil),
            ]
            let noisySnap = DailyUsageAggregator().aggregate(events: noisy, nowMs: nowMs, todayStartMs: todayStartMs)
            check("Agg.recent.filtersUnusable", noisySnap.recentPerformance.sampleCount == 2)
            check("Agg.recent.speedWithoutLatency", abs((noisySnap.recentPerformance.pooledTokensPerSecond ?? 0) - 7.5) < 1e-9)
            check("Agg.recent.meanSkipsMissingLatency", noisySnap.recentPerformance.meanFirstTokenMs == 500)

            // 今日零点之前的性能样本同样丢弃。
            let oldPerf = DailyUsageAggregator().aggregate(
                events: [performance("old", -1, output: 50, decodeMs: 1000)],
                nowMs: nowMs, todayStartMs: todayStartMs
            )
            check("Agg.recent.beforeTodayDropped", oldPerf.recentPerformance.isEmpty)

            // 空事件：今日全零、没有性能行。
            let emptySnap = DailyUsageAggregator().aggregate(events: [], nowMs: nowMs, todayStartMs: todayStartMs)
            check("Agg.empty.zeroed", emptySnap.today.isEmpty)
            check("Agg.empty.noRecentPerformance", emptySnap.recentPerformance.isEmpty)
            check("Agg.empty.pooledSpeedNil", emptySnap.recentPerformance.pooledTokensPerSecond == nil)
            check("Agg.empty.meanFirstTokenNil", emptySnap.recentPerformance.meanFirstTokenMs == nil)
            check("Agg.empty.capturedAt", emptySnap.capturedAt == Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000))

            // StepPerformance 语义：error / interrupted / 零值都不可用。
            check("Perf.usable", StepPerformance(outputTokens: 1, decodeMs: 1).isUsable)
            check("Perf.errorUnusable", !StepPerformance(outputTokens: 1, decodeMs: 1, finishReason: "error").isUsable)
            check("Perf.interruptedUnusable", !StepPerformance(outputTokens: 1, decodeMs: 1, finishReason: "interrupted").isUsable)
            check("Perf.zeroOutputUnusable", !StepPerformance(outputTokens: 0, decodeMs: 1).isUsable)
            check("Perf.zeroDecodeUnusable", !StepPerformance(outputTokens: 1, decodeMs: 0).isUsable)
        }

    }
}
