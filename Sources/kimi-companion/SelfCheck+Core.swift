import AppKit
import Combine
import Foundation
import Network

extension SelfCheck {
    // MARK: - TokenStats
    static func section01(_ support: SelfCheckSupport) {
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
            let s = TokenStats(inputTokens: 100, outputTokens: 50, cacheCreationTokens: 20, cacheReadTokens: 30, requestCount: 7)
            check("TokenStats.totalInput", s.totalInputTokens == 150)
            check("TokenStats.realConsumption", s.realConsumptionTokens == 200)
            check("TokenStats.cacheHitRate", abs(TokenStats(inputTokens: 100, cacheReadTokens: 400).cacheHitRate - 0.8) < 1e-9)
            check("TokenStats.zeroHit", TokenStats().cacheHitRate == 0)
            check("TokenStats.isEmpty", TokenStats().isEmpty && !TokenStats(outputTokens: 1).isEmpty)
            // 请求次数也算「有内容」：只有请求、没有任何 token 时不是空窗口。
            check("TokenStats.isEmpty.countsRequests", !TokenStats(requestCount: 1).isEmpty)
            // 请求次数不参与任何 token 派生量。
            check("TokenStats.requestsDontAffectTokens",
                  s.totalInputTokens == 150 && s.realConsumptionTokens == 200
                      && abs(s.cacheHitRate - 30.0 / 150.0) < 1e-9)
            var acc = TokenStats()
            acc += TokenStats(inputTokens: 1, outputTokens: 2, cacheCreationTokens: 3, cacheReadTokens: 4, requestCount: 5)
            acc += TokenStats(requestCount: 6)
            check("TokenStats.plusEquals", acc == TokenStats(inputTokens: 1, outputTokens: 2, cacheCreationTokens: 3, cacheReadTokens: 4, requestCount: 11))
            check("TokenStats.plusEquals.requestsSum", acc.requestCount == 11)
        }

    }

    // MARK: - CompactFormatter
    static func section02(_ support: SelfCheckSupport) {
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

        check("Compact.0", CompactFormatter.format(0) == "0")
        check("Compact.999", CompactFormatter.format(999) == "999")
        check("Compact.1K", CompactFormatter.format(1_000) == "1.0K")
        check("Compact.1.5K", CompactFormatter.format(1_500) == "1.5K")
        check("Compact.18.9K", CompactFormatter.format(18_938) == "18.9K")
        check("Compact.1M", CompactFormatter.format(1_000_000) == "1.0M")
        check("Compact.2.5M", CompactFormatter.format(2_500_000) == "2.5M")
        check("Compact.1B", CompactFormatter.format(1_000_000_000) == "1.0B")
        check("Compact.rollover", CompactFormatter.format(999_950) == "1.0M")
        check("Compact.negative", CompactFormatter.format(-1_500) == "-1.5K")

    }

    // MARK: - BalanceFormatter
    static func section03(_ support: SelfCheckSupport) {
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

        let cny = BalanceResult(provider: .deepseek, balance: 65.92, currency: .cny, isAvailable: true)
        check("Balance.CNY.2dp", BalanceFormatter.statusBarText(cny) == "¥65.92")
        check("Balance.CNY.rounds", BalanceFormatter.statusBarText(BalanceResult(provider: .deepseek, balance: 12.5, currency: .cny)) == "¥12.50")
        check("Balance.menuBarTextCNY", BalanceFormatter.menuBarText(cny) == "¥65.92")
        check("Balance.USD", BalanceFormatter.statusBarText(BalanceResult(provider: .deepseek, balance: 3.5, currency: .usd)) == "$3.50")
        let pct = BalanceResult(provider: .opencodeGo, balance: 16, currency: .percent, usedPercent: 16)
        check("Balance.percent", BalanceFormatter.statusBarText(pct) == "16%")
        check("Balance.percentRounds", BalanceFormatter.statusBarText(BalanceResult(provider: .opencodeGo, balance: 22.6, currency: .percent, usedPercent: 22.6)) == "23%")
        check("Balance.percentFallsBackToBalance", BalanceFormatter.statusBarText(BalanceResult(provider: .opencodeGo, balance: 8, currency: .percent)) == "92%")
        check("Balance.hms0", BalanceFormatter.formatHMS(0) == "0h0m")
        check("Balance.hms125", BalanceFormatter.formatHMS(125) == "0h2m")
        check("Balance.hms3661", BalanceFormatter.formatHMS(3661) == "1h1m")
        check("Duration.hms", BalanceFormatter.formatDuration(3 * 3600 + 15 * 60) == "3h15m")
        check("Duration.23h59m", BalanceFormatter.formatDuration(86_399) == "23h59m")
        check("Duration.1d", BalanceFormatter.formatDuration(86_400) == "1d")
        check("Duration.5d3h", BalanceFormatter.formatDuration(5 * 86_400 + 3 * 3600) == "5d3h")
        check("Duration.26d", BalanceFormatter.formatDuration(26 * 86_400) == "26d")

    }

    // MARK: - ProviderID（default_model 前缀推导 + 段名 / logo 查表路由）
    static func section04(_ support: SelfCheckSupport) {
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

        // `fromModelPrefix` 现在唯一的调用方是 `fromDefaultModel`（首启菜单栏 provider 推导）；
        // 用量已不再按 `model` 前缀归属（ADR-0006），这里覆盖的是推导路径本身。
        check("Provider.deepseek.verbatim", ProviderID.fromModelPrefix("DeepSeek") == .deepseek)
        check("Provider.opencode.verbatim", ProviderID.fromModelPrefix("OpenCode Go") == .opencodeGo)
        check("Provider.opencode.rawValue", ProviderID.fromModelPrefix("opencode-go") == .opencodeGo)
        check("Provider.kimi.verbatim", ProviderID.fromModelPrefix("Kimi") == .kimi)
        check("Provider.kimi.rawValue", ProviderID.fromModelPrefix("kimi") == .kimi)
        // `Moonshot` 是 Kimi 背后的开放平台名，但不是 config 段名也不是 rawValue → 不匹配任何 provider。
        check("Provider.kimi.moonshotIsUnknown", ProviderID.fromModelPrefix("Moonshot") == .unknown)
        check("Provider.unknown", ProviderID.fromModelPrefix("agent-loop") == .unknown)
        check("Provider.empty", ProviderID.fromModelPrefix("") == .unknown)
        check("Provider.fromDefaultModel.opencode", ProviderID.fromDefaultModel("OpenCode Go/deepseek-v4.1-flash") == .opencodeGo)
        check("Provider.fromDefaultModel.deepseek", ProviderID.fromDefaultModel("DeepSeek/deepseek-flash") == .deepseek)
        check("Provider.fromDefaultModel.kimi", ProviderID.fromDefaultModel("Kimi/k3") == .kimi)
        check("Provider.fromDefaultModel.noSlash", ProviderID.fromDefaultModel("deepseek-flash") == .unknown)
        check("Provider.fromDefaultModel.nil", ProviderID.fromDefaultModel(nil) == .unknown)
        check("Provider.sectionName.space", ProviderID.opencodeGo.configSectionName == "OpenCode Go")
        check("Provider.displayName", ProviderID.deepseek.displayName == "DeepSeek")
        check("Provider.kimi.rawValueLiteral", ProviderID.kimi.rawValue == "kimi")
        check("Provider.kimi.sectionName", ProviderID.kimi.configSectionName == "Kimi")
        check("Provider.kimi.displayName", ProviderID.kimi.displayName == "Kimi")
        check("Provider.supportedOrder", ProviderID.supported == [.deepseek, .opencodeGo, .commandCode, .kimi])
        check("Provider.supportedExcludesUnknown", !ProviderID.supported.contains(.unknown))
        check("Provider.allCasesIncludesUnknown", ProviderID.allCases.contains(.unknown))
        check("Provider.allCasesIncludesOpencodeGo", ProviderID.allCases.contains(.opencodeGo))

    }

    // MARK: - MenuBarSelection（首启默认 provider）
    static func section05(_ support: SelfCheckSupport) {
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

        check("Selection.opencode", MenuBarSelection.deriveDefault(fromDefaultModel: "OpenCode Go/deepseek-v4.1-flash") == .opencodeGo)
        check("Selection.deepseek", MenuBarSelection.deriveDefault(fromDefaultModel: "DeepSeek/deepseek-flash") == .deepseek)
        check("Selection.kimi", MenuBarSelection.deriveDefault(fromDefaultModel: "Kimi/k3") == .kimi)
        check("Selection.fallbackOnUnknown", MenuBarSelection.deriveDefault(fromDefaultModel: "zenmux/foo") == .deepseek)
        check("Selection.fallbackOnNil", MenuBarSelection.deriveDefault(fromDefaultModel: nil) == .deepseek)

        // 「自动」模式：解析成功 → provider；解析不出 → 失败原因（不兜底，ADR-0013）。
        check("Selection.auto.opencode", MenuBarSelection.resolveAuto(fromDefaultModel: "OpenCode Go/deepseek-v4.1-flash") == .provider(.opencodeGo))
        check("Selection.auto.deepseek", MenuBarSelection.resolveAuto(fromDefaultModel: "DeepSeek/deepseek-flash") == .provider(.deepseek))
        check("Selection.auto.kimi", MenuBarSelection.resolveAuto(fromDefaultModel: "Kimi/k3") == .provider(.kimi))
        check("Selection.auto.rawValue", MenuBarSelection.resolveAuto(fromDefaultModel: "opencode-go/x") == .provider(.opencodeGo))
        check("Selection.auto.trimmed", MenuBarSelection.resolveAuto(fromDefaultModel: "  Kimi/k3  ") == .provider(.kimi))
        check("Selection.auto.missingNil", MenuBarSelection.resolveAuto(fromDefaultModel: nil) == .failure(.missingDefaultModel))
        check("Selection.auto.missingEmpty", MenuBarSelection.resolveAuto(fromDefaultModel: "   ") == .failure(.missingDefaultModel))
        check("Selection.auto.noSlash", MenuBarSelection.resolveAuto(fromDefaultModel: "kimi-k2") == .failure(.unmatched("kimi-k2")))
        check("Selection.auto.unmatched", MenuBarSelection.resolveAuto(fromDefaultModel: "zenmux/foo") == .failure(.unmatched("zenmux")))
        // first-party 账号的默认模型有意不支持（ADR-0008），自动模式如实报未匹配。
        check("Selection.auto.firstParty",
              MenuBarSelection.resolveAuto(fromDefaultModel: "managed:kimi-code/kimi-k2") == .failure(.unmatched("managed:kimi-code")))
        check("Selection.auto.suffix.missing",
              MenuBarAutoFailure.missingDefaultModel.menuSuffix == " · 未设置 default_model")
        check("Selection.auto.suffix.unmatched",
              MenuBarAutoFailure.unmatched("zenmux").menuSuffix == " · 未匹配 \"zenmux\"")

    }

    // MARK: - ProviderFailure 文案
    static func section06(_ support: SelfCheckSupport) {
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
            check("Failure.missingSection", ProviderFailure.providerMissing.menuText(provider: .opencodeGo)
                == "config 中未找到 provider \"OpenCode Go\"")
            check("Failure.credentialEmpty", ProviderFailure.credentialEmpty.menuText(provider: .deepseek)
                == "provider \"DeepSeek\" 的 api_key 为空")
            check("Failure.credentialEnv.containsEnv", ProviderFailure.credentialEnv.menuText(provider: .deepseek).contains("api_key_env"))
            check("Failure.fetchPassthrough", ProviderFailure.fetch("鉴权失败 (401)").menuText(provider: .deepseek) == "鉴权失败 (401)")
            check("Failure.tag.config", ProviderFailure.providerMissing.statusBarTag == "配置")
            check("Failure.tag.cred", ProviderFailure.credentialEmpty.statusBarTag == "凭据")
            check("Failure.tag.credEnv", ProviderFailure.credentialEnv.statusBarTag == "凭据")
            check("Failure.tag.fetchEmpty", ProviderFailure.fetch("x").statusBarTag.isEmpty)
            // 凭据段失败：短标签同「凭据」，长文案原样透传（拼文案的一方知道候选段名）。
            check("Failure.tag.credSection", ProviderFailure.credentialSection("x").statusBarTag == "凭据")
            check("Failure.credSection.passthrough",
                  ProviderFailure.credentialSection("services.moonshot_search 的 api_key 为空").menuText(provider: .kimi)
                  == "services.moonshot_search 的 api_key 为空")
            check("Failure.credSection.verbatimRegardlessOfProvider",
                  ProviderFailure.credentialSection("理由").menuText(provider: .deepseek) == "理由")
        }

    }

    // MARK: - HTTPError → 中文
    static func section07(_ support: SelfCheckSupport) {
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

        check("Human.timeout", LiveBalanceSource.humanReadable(HTTPError.timeout) == "请求超时 (10 秒)")
        check("Human.unauthorized", LiveBalanceSource.humanReadable(HTTPError.unauthorized(status: 401)) == "鉴权失败 (401)")
        check("Human.rateLimited", LiveBalanceSource.humanReadable(HTTPError.rateLimited) == "请求过快 (429)")
        check("Human.server", LiveBalanceSource.humanReadable(HTTPError.server(status: 500)) == "服务异常 (500)")
        check("Human.invalidResponse", LiveBalanceSource.humanReadable(HTTPError.invalidResponse) == "响应解析失败")
        check("Human.missingCredential", LiveBalanceSource.humanReadable(HTTPError.missingCredential) == "凭据缺失")
        check("Human.url.offline", LiveBalanceSource.humanReadable(URLError(.notConnectedToInternet)) == "网络未连接")
        check("Human.url.dns", LiveBalanceSource.humanReadable(URLError(.cannotFindHost)) == "无法解析服务器地址")
        check("Human.url.connect", LiveBalanceSource.humanReadable(URLError(.cannotConnectToHost)) == "无法连接服务器")
        check("Human.url.lost", LiveBalanceSource.humanReadable(URLError(.networkConnectionLost)) == "网络连接中断")
        check("Human.url.tls", LiveBalanceSource.humanReadable(URLError(.serverCertificateUntrusted)) == "TLS 证书校验失败")
        check("Human.url.timeout", LiveBalanceSource.humanReadable(URLError(.timedOut)) == "请求超时 (10 秒)")

    }

    // MARK: - DeepSeek 解码 / URL
    static func section08(_ support: SelfCheckSupport) {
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
            // 线上真实形状：total_balance 是**字符串**。
            let body = #"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"65.92","granted_balance":"0.00","topped_up_balance":"65.92"}]}"#
            let result = try? DeepSeekProvider.decode(Data(body.utf8))
            check("DeepSeek.decode.string", result?.balance == 65.92)
            check("DeepSeek.decode.provider", result?.provider == .deepseek)
            check("DeepSeek.decode.currency", result?.currency == .cny)
            check("DeepSeek.decode.isAvailable", result?.isAvailable == true)

            // is_available: false —— 金额仍解析出来，由展示层追加 ⚠。
            let unavailable = #"{"is_available":false,"balance_infos":[{"currency":"CNY","total_balance":"0.00"}]}"#
            let na = try? DeepSeekProvider.decode(Data(unavailable.utf8))
            check("DeepSeek.decode.unavailable.amount", na?.balance == 0)
            check("DeepSeek.decode.unavailable.flag", na?.isAvailable == false)

            // 数字型 total_balance 也容忍（防御性）。
            let numeric = #"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":12.34}]}"#
            check("DeepSeek.decode.numeric", (try? DeepSeekProvider.decode(Data(numeric.utf8)))?.balance == 12.34)

            // 非 CNY 币种。
            let usd = #"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"9.99"}]}"#
            check("DeepSeek.decode.usd", (try? DeepSeekProvider.decode(Data(usd.utf8)))?.currency == .usd)

            // 空 balance_infos / 不可解析金额 → invalidResponse（不返回凭空的 ¥0.00）。
            let empty = #"{"is_available":true,"balance_infos":[]}"#
            check("DeepSeek.decode.emptyThrows",
                  syncResult { try DeepSeekProvider.decode(Data(empty.utf8)) }.failure == HTTPError.invalidResponse)
            let junk = #"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"abc"}]}"#
            check("DeepSeek.decode.junkThrows",
                  syncResult { try DeepSeekProvider.decode(Data(junk.utf8)) }.failure == HTTPError.invalidResponse)

            // URL：base_url + /user/balance，尾部斜杠折叠。
            check("DeepSeek.url.default", DeepSeekProvider.balanceURL(baseURL: nil).absoluteString == "https://api.deepseek.com/user/balance")
            check("DeepSeek.url.plain", DeepSeekProvider.balanceURL(baseURL: "https://api.deepseek.com").absoluteString == "https://api.deepseek.com/user/balance")
            check("DeepSeek.url.trailingSlash", DeepSeekProvider.balanceURL(baseURL: "https://api.deepseek.com/").absoluteString == "https://api.deepseek.com/user/balance")
            check("DeepSeek.url.whitespace", DeepSeekProvider.balanceURL(baseURL: "  https://api.deepseek.com  ").absoluteString == "https://api.deepseek.com/user/balance")
            // 非 HTTPS / 乱值 → 回退官方默认（本 app 只允许 HTTPS）。
            check("DeepSeek.url.rejectsHTTP", DeepSeekProvider.balanceURL(baseURL: "http://api.deepseek.com").absoluteString == "https://api.deepseek.com/user/balance")
            check("DeepSeek.url.rejectsJunk", DeepSeekProvider.balanceURL(baseURL: "not a url").absoluteString == "https://api.deepseek.com/user/balance")
        }

    }

    // MARK: - OpenCode Go 解码 / URL
    static func section09(_ support: SelfCheckSupport) {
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
            let p = OpenCodeGoProvider()
            let body = #"{"usage":{"rolling":{"status":"ok","percent":16,"resetsAt":"2026-09-22T11:17:56.356Z"},"weekly":{"status":"ok","percent":22,"resetsAt":"2026-09-28T00:00:00.000Z"},"monthly":{"status":"ok","percent":13,"resetsAt":"2026-10-19T13:23:15.000Z"}}}"#
            let result = try? OpenCodeGoProvider.decode(Data(body.utf8))
            check("OpenCode.decode.provider", result?.provider == .opencodeGo)
            check("OpenCode.decode.currency", result?.currency == .percent)
            check("OpenCode.decode.rolling.main", result?.usedPercent == 16)
            check("OpenCode.decode.rolling.balance", result?.balance == 16)
            check("OpenCode.decode.windowCount", result?.quotaWindows?.count == 3)
            check("OpenCode.decode.windowOrder", result?.quotaWindows?.map(\.id) == ["5h", "7d", "monthly"])
            check("OpenCode.decode.windowLabels", result?.quotaWindows?.map(\.label) == ["5h", "7d", "月度"])
            check("OpenCode.decode.percents", result?.quotaWindows?.map(\.usedPercent) == [16, 22, 13])
            check("OpenCode.decode.allOK", result?.quotaWindows?.allSatisfy(\.isOK) == true)
            // 小数秒必须能解析（默认 ISO8601DateFormatter 解析不了）。
            let expected = ISO8601DateFormatter().date(from: "2026-09-22T11:17:56Z")
            let parsed = result?.quotaWindows?[0].resetsAt
            check("OpenCode.decode.fractionalSeconds",
                  abs((parsed?.timeIntervalSince1970 ?? 0) - (expected?.timeIntervalSince1970 ?? -1)) < 1)
            check("OpenCode.decode.fractionalSeconds.millisKept",
                  abs((parsed?.timeIntervalSince1970 ?? 0) - ((expected?.timeIntervalSince1970 ?? 0) + 0.356)) < 0.001)

            // 非 "ok"：原样保留 status 串，并按已限流处理。
            let limited = #"{"usage":{"rolling":{"status":"rate-limited","percent":99,"resetsAt":"2026-09-22T11:17:56Z"},"weekly":{"status":"ok","percent":5,"resetsAt":"2026-09-28T00:00:00Z"},"monthly":{"status":"weird-future-value","percent":7,"resetsAt":"2026-10-19T00:00:00Z"}}}"#
            let lim = try? OpenCodeGoProvider.decode(Data(limited.utf8))
            check("OpenCode.decode.limited.status", lim?.quotaWindows?[0].status == "rate-limited")
            check("OpenCode.decode.limited.isOK", lim?.quotaWindows?[0].isOK == false)
            check("OpenCode.decode.limited.isRateLimited", lim?.quotaWindows?[0].isRateLimited == true)
            check("OpenCode.decode.unknownStatusPreserved", lim?.quotaWindows?[2].status == "weird-future-value")
            check("OpenCode.decode.unknownStatusRateLimited", lim?.quotaWindows?[2].isRateLimited == true)

            // percent 是小数也接受。
            let fractional = #"{"usage":{"rolling":{"status":"ok","percent":16.5,"resetsAt":"2026-09-22T11:17:56Z"},"weekly":{"status":"ok","percent":1,"resetsAt":"2026-09-28T00:00:00Z"},"monthly":{"status":"ok","percent":2,"resetsAt":"2026-10-19T00:00:00Z"}}}"#
            check("OpenCode.decode.fractionalPercent", (try? OpenCodeGoProvider.decode(Data(fractional.utf8)))?.usedPercent == 16.5)

            // all-or-nothing：缺窗口 / 越界 / 缺 usage → invalidResponse。
            let missingWindow = #"{"usage":{"rolling":{"status":"ok","percent":10,"resetsAt":"2026-09-22T11:17:56Z"},"weekly":{"status":"ok","percent":10,"resetsAt":"2026-09-28T00:00:00Z"}}}"#
            check("OpenCode.decode.missingWindowThrows",
                  syncResult { try OpenCodeGoProvider.decode(Data(missingWindow.utf8)) }.failure == HTTPError.invalidResponse)
            let outOfRange = #"{"usage":{"rolling":{"status":"ok","percent":150,"resetsAt":"2026-09-22T11:17:56Z"},"weekly":{"status":"ok","percent":1,"resetsAt":"2026-09-28T00:00:00Z"},"monthly":{"status":"ok","percent":2,"resetsAt":"2026-10-19T00:00:00Z"}}}"#
            check("OpenCode.decode.outOfRangeThrows",
                  syncResult { try OpenCodeGoProvider.decode(Data(outOfRange.utf8)) }.failure == HTTPError.invalidResponse)
            let noUsage = #"{"error":{"type":"AuthError"}}"#
            check("OpenCode.decode.noUsageThrows",
                  syncResult { try OpenCodeGoProvider.decode(Data(noUsage.utf8)) }.failure == HTTPError.invalidResponse)

            // URL 归一化：**带尾斜杠会 401**，所以拼 /usage 之前必须先去掉尾斜杠。
            check("OpenCode.url.configBase", OpenCodeGoProvider.usageURL(baseURL: "https://opencode.ai/zen/go/v1").absoluteString
                == "https://opencode.ai/zen/go/v1/usage")
            check("OpenCode.url.trailingSlashFolded", OpenCodeGoProvider.usageURL(baseURL: "https://opencode.ai/zen/go/v1/").absoluteString
                == "https://opencode.ai/zen/go/v1/usage")
            check("OpenCode.url.multipleTrailingSlashes", OpenCodeGoProvider.usageURL(baseURL: "https://opencode.ai/zen/go/v1///").absoluteString
                == "https://opencode.ai/zen/go/v1/usage")
            check("OpenCode.url.neverTrailingSlash", !OpenCodeGoProvider.usageURL(baseURL: "https://opencode.ai/zen/go/v1/").absoluteString.hasSuffix("/"))
            check("OpenCode.url.default", OpenCodeGoProvider.usageURL(baseURL: nil).absoluteString == "https://opencode.ai/zen/go/v1/usage")
            check("OpenCode.url.rejectsHTTP", OpenCodeGoProvider.usageURL(baseURL: "http://opencode.ai/zen/go/v1").absoluteString == "https://opencode.ai/zen/go/v1/usage")
            // kimi-code 的 base_url 是 OpenAI 兼容地址（末尾 `…/openai/v1`）：直接拼 /usage 会 404，
            // 必须摘掉 `openai` 段（实测 `…/inference/go/v1/usage` 才是 200）。
            check("OpenCode.url.openaiCompatBase", OpenCodeGoProvider.usageURL(baseURL: "https://opencode.ai/inference/go/openai/v1").absoluteString
                == "https://opencode.ai/inference/go/v1/usage")
            check("OpenCode.url.openaiCompatBaseTrailingSlash", OpenCodeGoProvider.usageURL(baseURL: "https://opencode.ai/inference/go/openai/v1/").absoluteString
                == "https://opencode.ai/inference/go/v1/usage")
            check("OpenCode.url.openaiSegmentCaseInsensitive", OpenCodeGoProvider.usageURL(baseURL: "https://opencode.ai/inference/go/OpenAI/v1").absoluteString
                == "https://opencode.ai/inference/go/v1/usage")
            check("OpenCode.url.zenBaseUntouched", OpenCodeGoProvider.usageBaseURL("https://opencode.ai/zen/go/v1") == "https://opencode.ai/zen/go/v1")
            check("OpenCode.url.noOpenaiSegmentNoChange", OpenCodeGoProvider.usageBaseURL("https://opencode.ai") == "https://opencode.ai")
            check("OpenCode.baseURLUsed", p.id == .opencodeGo)
        }

    }
}
