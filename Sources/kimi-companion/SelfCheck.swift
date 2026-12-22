import AppKit
import Combine
import Foundation
import Network

/// 自检入口：纯函数断言 + 集成断言（含 HTTP 解码、增量读取契约、tick 状态机）。
/// `swift run kimi-companion --self-check` 调用；**不做任何真实网络请求**，也不碰真实 UI。
public enum SelfCheck {
    public static func run() -> Int {
        var failures: [String] = []

        func check(_ name: String, _ cond: Bool) {
            if !cond { failures.append(name) }
        }

        /// 北京时间构造固定时刻：峰谷断言必须钉死时刻，不能跟墙上时钟走。
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
            return calendar.date(from: DateComponents(
                year: year, month: month, day: day, hour: hour, minute: minute
            ))!
        }

        // 等 async 结果时泵主 runloop，让 RefreshController 能在 MainActor 上发布。
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T {
            let sema = DispatchSemaphore(value: 0)
            let box = UncheckedSendableBox<T>(nil)
            Task.detached {
                let v = await op()
                box.set(v)
                sema.signal()
            }
            while sema.wait(timeout: .now()) == .timedOut {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.001))
            }
            return box.get()!
        }

        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            let sema = DispatchSemaphore(value: 0)
            let box = UncheckedSendableBox<Result<T, Error>>(nil)
            Task.detached {
                do { box.set(.success(try await op())) }
                catch { box.set(.failure(error)) }
                sema.signal()
            }
            while sema.wait(timeout: .now()) == .timedOut {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.001))
            }
            return box.get()!
        }

        /// 内存凭据源：绕过 config.toml，直接指定「段名 → key」。
        struct MapCredentialSource: CredentialSource {
            let values: [String: String]
            init(values: [String: String] = [:]) { self.values = values }
            func resolve(_ name: String) -> String? {
                guard let v = values[name]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else {
                    return nil
                }
                return v
            }
        }

        // 固定响应的 fake HTTP（可选回传 statusCode 以模拟 401）。
        struct FixedHTTP: HTTPClient {
            let body: String
            var statusCode: Int = 200
            func get(url: URL, headers: [String: String], timeoutSeconds: Double) async throws -> (Data, HTTPURLResponse) {
                let resp = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(body.utf8), resp)
            }
        }

        // 记录请求的 fake HTTP：用于断言 URL 归一化与 Authorization 头。
        final class RecordingHTTP: HTTPClient, @unchecked Sendable {
            var calls = 0
            var requestedURLs: [String] = []
            var requestedHeaders: [String: String] = [:]
            var body: String = "{}"
            var statusCode: Int = 200

            func get(url: URL, headers: [String: String], timeoutSeconds: Double) async throws -> (Data, HTTPURLResponse) {
                calls += 1
                requestedURLs.append(url.absoluteString)
                requestedHeaders = headers
                let resp = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(body.utf8), resp)
            }
        }

        /// 按路径返回不同响应的 fake：`CommandCode` 一次要打三个不同端点。
        /// `failingPaths` 里的路径返回 500，用来验证分级降级。
        final class RoutingHTTP: HTTPClient, @unchecked Sendable {
            let bodies: [String: String]
            let failingPaths: Set<String>
            var requestedURLs: [String] = []
            var requestedHeaders: [String: String] = [:]
            private let lock = NSLock()

            init(bodies: [String: String], failingPaths: Set<String> = []) {
                self.bodies = bodies
                self.failingPaths = failingPaths
            }

            func get(url: URL, headers: [String: String], timeoutSeconds: Double) async throws -> (Data, HTTPURLResponse) {
                lock.withLock {
                    requestedURLs.append(url.absoluteString)
                    requestedHeaders.merge(headers) { _, new in new }
                }
                let path = url.path
                if failingPaths.contains(path) {
                    throw HTTPError.server(status: 500)
                }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data((bodies[path] ?? "{}").utf8), resp)
            }
        }

        let now = Date()

        // MARK: - TokenStats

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

        // MARK: - CompactFormatter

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

        // MARK: - BalanceFormatter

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

        // MARK: - ProviderID（default_model 前缀推导 + 段名 / logo 查表路由）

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

        // MARK: - MenuBarSelection（首启默认 provider）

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

        // MARK: - ProviderFailure 文案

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

        // MARK: - HTTPError → 中文

        check("Human.timeout", LiveBalanceSource.humanReadable(HTTPError.timeout) == "请求超时 (10 秒)")
        check("Human.unauthorized", LiveBalanceSource.humanReadable(HTTPError.unauthorized(status: 401)) == "鉴权失败 (401)")
        check("Human.rateLimited", LiveBalanceSource.humanReadable(HTTPError.rateLimited) == "请求过快 (429)")
        check("Human.server", LiveBalanceSource.humanReadable(HTTPError.server(status: 500)) == "服务异常 (500)")
        check("Human.invalidResponse", LiveBalanceSource.humanReadable(HTTPError.invalidResponse) == "响应解析失败")
        check("Human.missingCredential", LiveBalanceSource.humanReadable(HTTPError.missingCredential) == "凭据缺失")

        // MARK: - DeepSeek 解码 / URL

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

        // MARK: - OpenCode Go 解码 / URL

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

        // MARK: - CommandCode 解码 / URL / 月度推导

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

        // MARK: - Kimi 解码 / URL / 凭据预检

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

        // MARK: - BalanceRegistry 路由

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

        // MARK: - Provider fetch（请求头 / 走 fake HTTP）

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

        // MARK: - config.toml 解析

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
                return finish(&failures)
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
        }

        // MARK: - OpenCodeSessionHeader（文本外科手术）

        do {
            let newValue = "11111111-2222-4333-8444-555555555555"
            let original = """
            # keep me
            default_model = "OpenCode Go/deepseek-v4.1-flash"

            [providers."OpenCode Go"]
            base_url = "https://opencode.ai/inference/go/openai/v1"
            api_key = "oc_sk_test"

            [providers."OpenCode Go".custom_headers]
            x-opencode-session = "5DE874B9-054A-4015-A0F2-321432DAA7D3" # 固定值

            [models."OpenCode Go/x"]
            provider = "OpenCode Go"
            """
            check("SessionHeader.current", OpenCodeSessionHeader.currentValue(in: original)
                  == "5DE874B9-054A-4015-A0F2-321432DAA7D3")
            check("SessionHeader.current.missing",
                  OpenCodeSessionHeader.currentValue(in: "[providers.DeepSeek]\napi_key = \"x\"\n") == nil)
            if case .success(let updated) = OpenCodeSessionHeader.replacingValue(in: original, with: newValue) {
                check("SessionHeader.replace.value",
                      updated.contains("x-opencode-session = \"\(newValue)\" # 固定值"))
                check("SessionHeader.replace.keepsComment", updated.contains("# keep me"))
                check("SessionHeader.replace.keepsOtherKeys", updated.contains("api_key = \"oc_sk_test\""))
                check("SessionHeader.replace.lineCount",
                      updated.components(separatedBy: "\n").count == original.components(separatedBy: "\n").count)
                check("SessionHeader.replace.roundTrip", OpenCodeSessionHeader.currentValue(in: updated) == newValue)
            } else {
                check("SessionHeader.replace.succeeds", false)
            }

            // 子表缺失：在文件末尾追加；provider 段内的其他内容不动。
            let withoutHeaders = """
            [providers."OpenCode Go"]
            api_key = "oc_sk_test"
            """
            if case .success(let appended) = OpenCodeSessionHeader.replacingValue(in: withoutHeaders, with: newValue) {
                check("SessionHeader.append.section", appended.contains("[providers.\"OpenCode Go\".custom_headers]"))
                check("SessionHeader.append.key", appended.contains("x-opencode-session = \"\(newValue)\""))
                check("SessionHeader.append.keepsExisting", appended.hasPrefix(withoutHeaders))
                check("SessionHeader.append.roundTrip",
                      OpenCodeSessionHeader.currentValue(in: appended) == newValue)
            } else {
                check("SessionHeader.append.succeeds", false)
            }

            // 子表存在但键缺失：插在子表头之后。
            let emptySubtable = """
            [providers."OpenCode Go"]
            api_key = "oc_sk_test"
            [providers."OpenCode Go".custom_headers]
            # 还没有 session 键
            """
            if case .success(let inserted) = OpenCodeSessionHeader.replacingValue(in: emptySubtable, with: newValue) {
                let lines = inserted.components(separatedBy: "\n")
                check("SessionHeader.insert.position", lines.count > 3 && lines[3] == "x-opencode-session = \"\(newValue)\"")
                check("SessionHeader.insert.roundTrip",
                      OpenCodeSessionHeader.currentValue(in: inserted) == newValue)
            } else {
                check("SessionHeader.insert.succeeds", false)
            }

            // 单引号段名与单引号值：按同一规则识别，并保留原有引号风格。
            let singleQuoted = """
            [providers.'OpenCode Go']
            api_key = 'oc_sk_test'
            [providers.'OpenCode Go'.custom_headers]
            x-opencode-session = '5DE874B9-054A-4015-A0F2-321432DAA7D3'
            """
            if case .success(let updated) = OpenCodeSessionHeader.replacingValue(in: singleQuoted, with: newValue) {
                check("SessionHeader.singleQuote.value", updated.contains("x-opencode-session = '\(newValue)'"))
            } else {
                check("SessionHeader.singleQuote.succeeds", false)
            }

            // 点号键形式也能替换，不重复追加子表。
            let dotted = """
            [providers."OpenCode Go"]
            custom_headers.x-opencode-session = "old"
            """
            if case .success(let updated) = OpenCodeSessionHeader.replacingValue(in: dotted, with: newValue) {
                check("SessionHeader.dotted.value",
                      updated.contains("custom_headers.x-opencode-session = \"\(newValue)\""))
                check("SessionHeader.dotted.noAppend",
                      !updated.contains("[providers.\"OpenCode Go\".custom_headers]"))
            } else {
                check("SessionHeader.dotted.succeeds", false)
            }

            // 拒绝：没有 provider 段 / 内联表 / 非字符串值。
            check("SessionHeader.error.providerMissing",
                  OpenCodeSessionHeader.replacingValue(in: "default_model = \"x\"\n", with: newValue)
                  == .failure(.providerSectionMissing))
            check("SessionHeader.error.inline",
                  OpenCodeSessionHeader.replacingValue(
                      in: "[providers.\"OpenCode Go\"]\ncustom_headers = { x-opencode-session = \"old\" }\n",
                      with: newValue
                  ) == .failure(.inlineCustomHeaders))
            check("SessionHeader.error.unquoted",
                  OpenCodeSessionHeader.replacingValue(
                      in: "[providers.\"OpenCode Go\".custom_headers]\nx-opencode-session = abc\n",
                      with: newValue
                  ) == .failure(.unsupportedValueShape))

            // CRLF 文件不引入混合换行。
            let crlf = "[providers.\"OpenCode Go\".custom_headers]\r\nx-opencode-session = \"old\"\r\n"
            if case .success(let updated) = OpenCodeSessionHeader.replacingValue(in: crlf, with: newValue) {
                check("SessionHeader.crlf.value", updated.contains("x-opencode-session = \"\(newValue)\"\r\n"))
                check("SessionHeader.crlf.noLoneLF",
                      !updated.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
            } else {
                check("SessionHeader.crlf.succeeds", false)
            }

            // 新值：UUID v4、大写、每次不同。
            let v1 = OpenCodeSessionHeader.newValue()
            let v2 = OpenCodeSessionHeader.newValue()
            let groups = v1.split(separator: "-")
            check("SessionHeader.newValue.uuid", UUID(uuidString: v1) != nil)
            check("SessionHeader.newValue.v4", groups.count == 5 && groups[2].hasPrefix("4"))
            check("SessionHeader.newValue.uppercase", v1 == v1.uppercased())
            check("SessionHeader.newValue.unique", v1 != v2)

            // 失败文案都明确「未做任何修改」。
            let failures: [OpenCodeSessionRotator.Failure] = [
                .configMissing, .unreadable, .edit(.providerSectionMissing), .edit(.inlineCustomHeaders),
                .edit(.unsupportedValueShape), .concurrentlyModified, .writeFailed,
            ]
            check("SessionHeader.message.allSayUntouched",
                  failures.allSatisfy { OpenCodeSessionRotator.message(for: $0).contains("未做任何修改") })
        }

        // MARK: - OpenCodeSessionRotator（临时目录端到端）

        do {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory
                .appendingPathComponent("kimi-companion-session-rotate-\(UUID().uuidString)")
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

            let file = dir.appendingPathComponent("config.toml")
            let content = """
            [providers."OpenCode Go"]
            api_key = "oc_sk_test"

            [providers."OpenCode Go".custom_headers]
            x-opencode-session = "OLD-VALUE"
            """
            check("Rotator.seed", (try? Data(content.utf8).write(to: file)) != nil)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)

            let rotator = OpenCodeSessionRotator(configPath: file)
            switch rotator.rotate(newValue: "NEW-VALUE") {
            case .success(let outcome):
                check("Rotator.outcome.old", outcome.oldValue == "OLD-VALUE")
                check("Rotator.outcome.new", outcome.newValue == "NEW-VALUE")
                let after = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                check("Rotator.file.written", after.contains("x-opencode-session = \"NEW-VALUE\""))
                check("Rotator.file.current", OpenCodeSessionHeader.currentValue(in: after) == "NEW-VALUE")
                let permissions = (try? fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue
                check("Rotator.file.permissions", permissions == 0o600)
                let leftovers = (try? fm.contentsOfDirectory(atPath: dir.path))?
                    .filter { $0.contains(".tmp-") } ?? []
                check("Rotator.file.noTempLeftover", leftovers.isEmpty)
            case .failure:
                check("Rotator.rotate.succeeds", false)
            }

            let missing = OpenCodeSessionRotator(configPath: dir.appendingPathComponent("nope.toml")).rotate()
            check("Rotator.missing", missing == .failure(.configMissing))

            // 缺 provider 段：错误要带得出来，文件字节不动。
            let bad = dir.appendingPathComponent("bad.toml")
            try? Data("default_model = \"x\"\n".utf8).write(to: bad)
            let before = try? Data(contentsOf: bad)
            check("Rotator.editFailure",
                  OpenCodeSessionRotator(configPath: bad).rotate(newValue: "X")
                  == .failure(.edit(.providerSectionMissing)))
            check("Rotator.editFailure.untouched", (try? Data(contentsOf: bad)) == before)

            try? fm.removeItem(at: dir)
        }

        // MARK: - LiveBalanceSource：逐 provider 独立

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

        // MARK: - WireLineParser（usage.record + step.begin 解析）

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

        // MARK: - DailyUsageAggregator（今日合并 + 最近 10 次性能）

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

        // MARK: - WireLogReader：增量契约 == 全量重扫

        do {
            let fm = FileManager.default
            let root = fm.temporaryDirectory
                .appendingPathComponent("kimi-companion-reader-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: root) }

            let nowMs = Int64(now.timeIntervalSince1970 * 1000)
            let boundary = WireLogReader(sessionsRoot: root.path).boundaryMs(now: now)
            check("Reader.boundaryIsTodayStart",
                  boundary == WireLogReader(sessionsRoot: root.path).todayStartMs(now: now))

            func line(_ model: String, _ tsMs: Int64, output: Int = 1) -> String {
                #"{"type":"usage.record","agentId":"main","model":"\#(model)","usage":{"inputOther":10,"output":\#(output),"inputCacheRead":0,"inputCacheCreation":0},"usageScope":"turn","time":\#(tsMs)}"# + "\n"
            }
            func stepBeginLine(_ tsMs: Int64) -> String {
                #"{"type":"context.append_loop_event","agentId":"main","event":{"type":"step.begin","turnId":"0","step":1},"time":\#(tsMs)}"# + "\n"
            }
            func stepEndLine(_ tsMs: Int64) -> String {
                #"{"type":"context.append_loop_event","agentId":"main","event":{"type":"step.end","turnId":"0","step":1,"finishReason":"end_turn","usage":{"inputOther":999,"output":8,"inputCacheRead":0,"inputCacheCreation":0},"llmFirstTokenLatencyMs":500,"llmServerDecodeMs":1000},"time":\#(tsMs)}"# + "\n"
            }
            func write(_ rel: String, _ content: String, mtime: Date = now) {
                let url = root.appendingPathComponent(rel)
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(content.utf8).write(to: url)
                try? fm.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
            }
            func append(_ rel: String, _ content: String) {
                guard let handle = try? FileHandle(forWritingTo: root.appendingPathComponent(rel)) else { return }
                defer { try? handle.close() }
                handle.seekToEndOfFile()
                handle.write(Data(content.utf8))
            }
            func keys(_ events: [UsageEvent]) -> Set<String> { Set(events.map(\.dedupeKey)) }
            /// 期望值：同一份文件状态，换一个全新 reader 全量读取。
            func oracle(_ rel: String, now: Date = now) -> Set<String> {
                keys(WireLogReader(sessionsRoot: root.appendingPathComponent(rel).path).events(now: now))
            }

            // 真实路径形状：sessions/<workspace>/<session>/agents/<agent>/wire.jsonl
            write("incremental/wd_x_aaaaaaaaaaaa/session_1/agents/main/wire.jsonl",
                  line("DeepSeek/deepseek-flash", nowMs - 120_000) + line("DeepSeek/deepseek-flash", nowMs - 60_000))
            write("incremental/wd_x_aaaaaaaaaaaa/session_1/agents/agent-3/wire.jsonl",
                  line("OpenCode Go/deepseek-v4.1-flash", nowMs - 30_000))
            // 只有 wire.jsonl 会被读取；同目录下的其它 .jsonl 忽略。
            write("incremental/wd_x_aaaaaaaaaaaa/session_1/agents/main/other.jsonl",
                  line("DeepSeek/deepseek-flash", nowMs - 10_000))
            let reader = WireLogReader(sessionsRoot: root.appendingPathComponent("incremental").path)
            let first = reader.events(now: now)
            check("Reader.initialCount", first.count == 3)
            check("Reader.initialParity", keys(first) == oracle("incremental"))
            // 每个 agent 的文件都必须被读到（跨文件零重复；只读 main 会严重漏计）。
            check("Reader.multiAgentFiles",
                  first.contains { $0.dedupeKey.hasPrefix("wd_x_aaaaaaaaaaaa/session_1/agents/agent-3/wire.jsonl:") }
                  && first.contains { $0.dedupeKey.hasPrefix("wd_x_aaaaaaaaaaaa/session_1/agents/main/wire.jsonl:") })

            // 增量：第二次读取是「窗口内全量」而不是「本轮新增」，且与全量结果一致。
            append("incremental/wd_x_aaaaaaaaaaaa/session_1/agents/main/wire.jsonl",
                   line("DeepSeek/deepseek-flash", nowMs - 10_000) + line("DeepSeek/deepseek-flash", nowMs - 5_000))
            let second = reader.events(now: now)
            check("Reader.incrementalCount", second.count == 5)
            check("Reader.incrementalParity", keys(second) == oracle("incremental"))

            // 写入中的半行：不补齐就不计入，补上换行后恰好计一次。
            append("incremental/wd_x_aaaaaaaaaaaa/session_1/agents/main/wire.jsonl",
                   String(line("DeepSeek/deepseek-flash", nowMs - 2_000).dropLast()))
            let pending = reader.events(now: now)
            check("Reader.partialLinePending", pending.count == 5 && keys(pending) == oracle("incremental"))
            append("incremental/wd_x_aaaaaaaaaaaa/session_1/agents/main/wire.jsonl", "\n")
            let completed = reader.events(now: now)
            check("Reader.partialLineCompleted", completed.count == 6 && keys(completed) == oracle("incremental"))

            // 截断：已计入的事件随重读一起作废，结果仍等于全量。
            write("rewrite/wd_y_bbbbbbbbbbbb/session_2/agents/main/wire.jsonl",
                  line("DeepSeek/deepseek-flash", nowMs - 180_000) + line("DeepSeek/deepseek-flash", nowMs - 120_000))
            let rewriting = WireLogReader(sessionsRoot: root.appendingPathComponent("rewrite").path)
            check("Reader.rewriteBefore", rewriting.events(now: now).count == 2)
            write("rewrite/wd_y_bbbbbbbbbbbb/session_2/agents/main/wire.jsonl",
                  line("DeepSeek/deepseek-flash", nowMs - 60_000))
            let rewritten = rewriting.events(now: now)
            check("Reader.truncationCount", rewritten.count == 1)
            check("Reader.truncationParity", keys(rewritten) == oracle("rewrite"))

            // 删除：游标退休，不再贡献事件。
            write("deletion/wd_z_cccccccccccc/session_3/agents/main/wire.jsonl", line("DeepSeek/deepseek-flash", nowMs - 30_000))
            let deleting = WireLogReader(sessionsRoot: root.appendingPathComponent("deletion").path)
            check("Reader.deleteBefore", deleting.events(now: now).count == 1)
            try? fm.removeItem(at: root.appendingPathComponent("deletion/wd_z_cccccccccccc/session_3/agents/main/wire.jsonl"))
            let deleted = deleting.events(now: now)
            check("Reader.deletionParity", deleted.isEmpty && oracle("deletion").isEmpty)

            // mtime 剪枝：文件 mtime 早于边界时，再新的事件也不计（记录按时间序追加）。
            write("prune/wd_p_dddddddddddd/session_4/agents/main/wire.jsonl",
                  line("DeepSeek/deepseek-flash", nowMs - 30_000),
                  mtime: Date(timeIntervalSince1970: Double(boundary) / 1000 - 3600))
            let pruned = WireLogReader(sessionsRoot: root.appendingPathComponent("prune").path).events(now: now)
            check("Reader.mtimePrune", pruned.isEmpty && oracle("prune").isEmpty)

            // 窗口过滤 + 时钟回拨：两者都必须仍与全量一致。
            write("window/wd_w_eeeeeeeeeeee/session_5/agents/main/wire.jsonl",
                  line("DeepSeek/deepseek-flash", boundary - 60_000, output: 100) + line("OpenCode Go/x", nowMs - 30_000, output: 200))
            let rolling = WireLogReader(sessionsRoot: root.appendingPathComponent("window").path)
            let windowed = rolling.events(now: now)
            check("Reader.windowEviction", windowed.count == 1)
            check("Reader.windowEviction.content", windowed.first?.output == 200)
            check("Reader.windowParity", keys(windowed) == oracle("window"))
            let earlier = Date(timeIntervalSince1970: TimeInterval(nowMs - 3_600_000) / 1000)
            let rolledBack = rolling.events(now: earlier)
            check("Reader.clockRollbackParity", keys(rolledBack) == oracle("window", now: earlier))

            // 不存在的 sessions 根目录：返回空，不崩。
            check("Reader.missingRoot", WireLogReader(sessionsRoot: "\(root.path)/nope").events(now: now).isEmpty)

            // 空行不该让游标偏移错位（去重键稳定性）：同一文件里插空行后仍与全量一致。
            write("blank/wd_b_ffffffffffff/session_6/agents/main/wire.jsonl", "\n\n" + line("DeepSeek/x", nowMs - 20_000) + "\n")
            let blankReader = WireLogReader(sessionsRoot: root.appendingPathComponent("blank").path)
            check("Reader.blankLines.count", blankReader.events(now: now).count == 1)
            check("Reader.blankLines.parity", keys(blankReader.events(now: now)) == oracle("blank"))

            // 三种事件行混在同一文件里：增量读取、去重、窗口淘汰对 `step.begin` / `step.end`
            // 一视同仁，且 token 仍只来自 usage.record 行。
            write("mixed/wd_m_111122223333/session_8/agents/main/wire.jsonl",
                  line("DeepSeek/deepseek-flash", nowMs - 30_000)
                      + stepBeginLine(nowMs - 25_000)
                      + stepEndLine(nowMs - 20_000))
            let mixedReader = WireLogReader(sessionsRoot: root.appendingPathComponent("mixed").path)
            let mixedEvents = mixedReader.events(now: now)
            check("Reader.mixedKinds.count", mixedEvents.count == 3)
            check("Reader.mixedKinds.parity", keys(mixedEvents) == oracle("mixed"))
            check("Reader.mixedKinds.requestsSummed", mixedEvents.reduce(0) { $0 + $1.requestCount } == 1)
            check("Reader.mixedKinds.performanceKept", mixedEvents.compactMap(\.performance).count == 1)
            check("Reader.mixedKinds.tokensUnaffected",
                  mixedEvents.reduce(0) { $0 + $1.stats.inputTokens } == 10
                      && mixedEvents.reduce(0) { $0 + $1.stats.outputTokens } == 1)
        }

        // MARK: - WireLogReader：目录项缓存失效后仍等价全量（ADR-0004 Amendment）

        do {
            let fm = FileManager.default
            let root = fm.temporaryDirectory
                .appendingPathComponent("kimi-companion-dircache-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: root) }
            let nowMs = Int64(now.timeIntervalSince1970 * 1000)

            func line(_ tsMs: Int64, output: Int = 1) -> String {
                #"{"type":"usage.record","agentId":"main","model":"DeepSeek/x","usage":{"inputOther":10,"output":\#(output),"inputCacheRead":0,"inputCacheCreation":0},"usageScope":"turn","time":\#(tsMs)}"# + "\n"
            }
            func write(_ rel: String, _ content: String) {
                let url = root.appendingPathComponent(rel)
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(content.utf8).write(to: url)
            }
            func append(_ rel: String, _ content: String) {
                guard let handle = try? FileHandle(forWritingTo: root.appendingPathComponent(rel)) else { return }
                defer { try? handle.close() }
                handle.seekToEndOfFile()
                handle.write(Data(content.utf8))
            }
            func keys(_ events: [UsageEvent]) -> Set<String> { Set(events.map(\.dedupeKey)) }
            /// 期望值：同一份文件状态，换一个全新 reader 全量读取。
            func oracle() -> Set<String> {
                keys(WireLogReader(sessionsRoot: root.path).events(now: now))
            }

            let reader = WireLogReader(sessionsRoot: root.path)
            write("wd_a/session_1/agents/main/wire.jsonl", line(nowMs - 50_000))
            check("DirCache.initial", reader.events(now: now).count == 1)

            // 新 agent 目录：父目录 mtime 变化 → 缓存必须重列，新文件被读到。
            write("wd_a/session_1/agents/agent-2/wire.jsonl", line(nowMs - 40_000))
            let newAgent = reader.events(now: now)
            check("DirCache.newSiblingDir", newAgent.count == 2 && keys(newAgent) == oracle())

            // 新 workspace / session：顶层目录 mtime 变化 → 逐层发现。
            write("wd_b/session_2/agents/main/wire.jsonl", line(nowMs - 30_000))
            let newWorkspace = reader.events(now: now)
            check("DirCache.newWorkspace", newWorkspace.count == 3 && keys(newWorkspace) == oracle())

            // 缓存命中路径上的追加：目录 mtime 不变，新行仍要被读出来。
            append("wd_a/session_1/agents/main/wire.jsonl", line(nowMs - 20_000))
            let appended = reader.events(now: now)
            check("DirCache.appendWithoutDirChange", appended.count == 4 && keys(appended) == oracle())

            // 同目录下的其它 .jsonl 不改变结论。
            write("wd_a/session_1/agents/agent-2/other.jsonl", line(nowMs - 10_000))
            let others = reader.events(now: now)
            check("DirCache.ignoresOtherFiles", others.count == 4 && keys(others) == oracle())

            // 目录删除：缓存条目与它贡献的事件一起退休。
            try? fm.removeItem(at: root.appendingPathComponent("wd_b"))
            let removed = reader.events(now: now)
            check("DirCache.removedWorkspace", removed.count == 3 && keys(removed) == oracle())

            // 缓存命中路径上的截断：目录 mtime 不变，文件变短 → 旧事件作废并重读。
            write("wd_a/session_1/agents/main/wire.jsonl", line(nowMs - 5_000))
            let truncated = reader.events(now: now)
            check("DirCache.truncationOnCacheHit", truncated.count == 2 && keys(truncated) == oracle())

            // mtime 剪枝：新目录里 mtime 早于边界的文件既不进入结果，也不污染缓存。
            let boundary = reader.boundaryMs(now: now)
            let stale = root.appendingPathComponent("wd_c/session_3/agents/main/wire.jsonl")
            try? fm.createDirectory(at: stale.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(line(nowMs - 30_000).utf8).write(to: stale)
            try? fm.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: Double(boundary) / 1000 - 3600)],
                ofItemAtPath: stale.path
            )
            let pruned = reader.events(now: now)
            check("DirCache.pruneUnaffected", pruned.count == 2 && keys(pruned) == oracle())
        }

        // MARK: - SessionIndex：只读解析

        do {
            let text = [
                #"{"sessionId":"a","sessionDir":"/x/sessions/wd_a/s1","workDir":"/repo/a"}"#,
                #"{"sessionId":"b","deleted":true}"#,
                "not json",
                #"{"sessionId":"c","sessionDir":"relative/path","workDir":"  "}"#,
            ].joined(separator: "\n") + "\n"
            let index = SessionIndex.parse(text)
            check("SessionIndex.lineCount", index.lines.count == 4)
            check("SessionIndex.sessionDirs", index.sessionDirs == ["/x/sessions/wd_a/s1"])
            check("SessionIndex.workDir", index.lines[0].workDir == "/repo/a")
            check("SessionIndex.tombstoneIgnored", index.lines[1].sessionDir == nil)
            check("SessionIndex.garbageIgnored", index.lines[2].sessionDir == nil)
            check("SessionIndex.relativeRejected", index.lines[3].sessionDir == nil)
            check("SessionIndex.blankWorkDirNil", index.lines[3].workDir == nil)
            check("SessionIndex.rawPreserved", index.lines[2].raw == "not json")
            check("SessionIndex.trailingNewline", index.hadTrailingNewline)
            check("SessionIndex.noTrailingNewline", !SessionIndex.parse("{}").hadTrailingNewline)
            check("SessionIndex.missingFile", SessionIndex.read(at: URL(fileURLWithPath: "/nonexistent/x.jsonl")) == nil)
        }

        // MARK: - WireLogReader：索引提示（只加不减 + 缺失回退 + 全量兜底）

        do {
            let fm = FileManager.default
            let root = fm.temporaryDirectory
                .appendingPathComponent("kimi-companion-index-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: root) }
            let sessionsRoot = root.appendingPathComponent("sessions").path
            let indexURL = root.appendingPathComponent("session_index.jsonl")
            let nowMs = Int64(now.timeIntervalSince1970 * 1000)

            func line(_ tsMs: Int64, output: Int = 1) -> String {
                #"{"type":"usage.record","agentId":"main","model":"DeepSeek/x","usage":{"inputOther":10,"output":\#(output),"inputCacheRead":0,"inputCacheCreation":0},"usageScope":"turn","time":\#(tsMs)}"# + "\n"
            }
            func write(_ rel: String, _ content: String) {
                let url = root.appendingPathComponent("sessions/" + rel)
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(content.utf8).write(to: url)
            }
            func append(_ rel: String, _ content: String) {
                guard let handle = try? FileHandle(forWritingTo: root.appendingPathComponent("sessions/" + rel)) else { return }
                defer { try? handle.close() }
                handle.seekToEndOfFile()
                handle.write(Data(content.utf8))
            }
            var indexWrites = 0
            /// 每次写入都推进 mtime，确保 reader 的 (mtime, size) 缓存一定失效。
            func setIndex(_ sessionDirs: [String]) {
                indexWrites += 1
                let text = sessionDirs
                    .map { #"{"sessionId":"s","sessionDir":"\#($0)","workDir":"/repo"}"# }
                    .joined(separator: "\n") + "\n"
                try? Data(text.utf8).write(to: indexURL)
                try? fm.setAttributes(
                    [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(indexWrites))],
                    ofItemAtPath: indexURL.path
                )
            }

            write("wd_a/s1/agents/main/wire.jsonl", line(nowMs - 50_000))
            setIndex(["\(sessionsRoot)/wd_a/s1"])
            let reader = WireLogReader(sessionsRoot: sessionsRoot, sessionIndexPath: indexURL.path)

            check("IndexReader.initial", reader.events(now: now).count == 1)

            // 索引没变、目录 mtime 没变：追加仍要读到（已知 wire 每 tick 都 stat）。
            append("wd_a/s1/agents/main/wire.jsonl", line(nowMs - 40_000))
            check("IndexReader.append", reader.events(now: now).count == 2)

            // 同一会话新建 agent：`agents/` 目录 mtime 变化 → 重新列目录发现。
            write("wd_a/s1/agents/agent-2/wire.jsonl", line(nowMs - 30_000))
            check("IndexReader.newAgent", reader.events(now: now).count == 3)

            // 新会话没进索引：steady tick 看不到（由全量兜底负责）。
            write("wd_b/s2/agents/main/wire.jsonl", line(nowMs - 20_000))
            check("IndexReader.unindexedHidden", reader.events(now: now).count == 3)

            // 新会话进入索引：当次 tick 立即补读，不等兜底。
            setIndex(["\(sessionsRoot)/wd_a/s1", "\(sessionsRoot)/wd_b/s2"])
            check("IndexReader.indexedImmediately", reader.events(now: now).count == 4)

            // 会话从索引消失但目录还在：已知 wire 照旧 stat，计数不闪断。
            setIndex(["\(sessionsRoot)/wd_b/s2"])
            check("IndexReader.removedFromIndexStillCounted", reader.events(now: now).count == 4)

            // 目录真删了：游标退休。
            try? fm.removeItem(at: root.appendingPathComponent("sessions/wd_a"))
            check("IndexReader.directoryDeleted", reader.events(now: now).count == 1)

            // 索引整个消失：回退全树 walk，结果与全量一致。
            try? fm.removeItem(at: indexURL)
            write("wd_c/s3/agents/main/wire.jsonl", line(nowMs - 10_000))
            check("IndexReader.missingIndexFallsBack", reader.events(now: now).count == 2)

            // 未入索引的新会话：steady tick 看不到，兜底全树 walk（第 30 次调用）后可见。
            write("wd_d/s4/agents/main/wire.jsonl", line(nowMs - 5_000))
            setIndex(["\(sessionsRoot)/wd_b/s2"])
            check("IndexReader.backstopNotYet", reader.events(now: now).count == 2)
            for _ in 0..<28 { _ = reader.events(now: now) }
            check("IndexReader.backstopFullWalk", reader.events(now: now).count == 3)
        }


        do {
            let configuration = URLSessionHTTPClient.ephemeralConfiguration()
            check("HTTP.noURLCache", configuration.urlCache == nil)
            check("HTTP.reloadIgnoringCache", configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
            check("HTTP.noCookieStorage", configuration.httpCookieStorage == nil)
            check("HTTP.noCredentialStorage", configuration.urlCredentialStorage == nil)
        }

        // MARK: - 能耗：状态值未变不 publish

        do {
            let state = AppState()
            var dailyEmissions = 0
            var balanceEmissions = 0
            var errorEmissions = 0
            let dailySink = state.$daily.dropFirst().sink { _ in dailyEmissions += 1 }
            let balanceSink = state.$balances.dropFirst().sink { _ in balanceEmissions += 1 }
            let errorSink = state.$lastDailyError.dropFirst().sink { _ in errorEmissions += 1 }

            let snap = DailyUsageSnapshot(
                today: TokenStats(inputTokens: 1, outputTokens: 2),
                capturedAt: now
            )
            state.setDaily(snap)
            state.setDaily(snap)
            check("State.daily.dedupedPublish", dailyEmissions == 1)

            state.setDailyError("扫描失败")
            state.setDailyError("扫描失败")
            check("State.dailyError.dedupedPublish", errorEmissions == 1)

            let outcome = BalanceRefreshOutcome(
                balances: [.deepseek: ProviderBalanceState(provider: .deepseek)],
                configMissing: false,
                defaultModel: nil
            )
            state.applyBalance(outcome)
            state.applyBalance(outcome)
            check("State.balances.dedupedPublish", balanceEmissions == 1)
            check("State.balances.applied", state.balances[.deepseek]?.provider == .deepseek)

            dailySink.cancel()
            balanceSink.cancel()
            errorSink.cancel()
        }

        // MARK: - LiveDailyUsageSource（reader + aggregator 串起来）

        do {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent("kimi-companion-daily-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: root) }
            let nowMs = Int64(now.timeIntervalSince1970 * 1000)
            let file = root.appendingPathComponent("wd_d_111111111111/session_7/agents/main/wire.jsonl")
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let content = [
                #"{"type":"usage.record","agentId":"main","model":"DeepSeek/deepseek-flash","usage":{"inputOther":10,"output":5,"inputCacheRead":90,"inputCacheCreation":0},"usageScope":"turn","time":\#(nowMs - 30_000)}"#,
                #"{"type":"usage.record","agentId":"agent-0","model":"OpenCode Go/deepseek-v4.1-flash","usage":{"inputOther":20,"output":7,"inputCacheRead":0,"inputCacheCreation":0},"usageScope":"turn","time":\#(nowMs - 20_000)}"#,
                #"{"type":"usage.record","agentId":"main","model":"agent-loop","usage":{"inputOther":3,"output":1,"inputCacheRead":0,"inputCacheCreation":0},"usageScope":"turn","time":\#(nowMs - 10_000)}"#,
                #"{"type":"context.append_loop_event","agentId":"main","event":{"type":"step.begin","turnId":"0","step":4},"time":\#(nowMs - 9_000)}"#,
                #"{"type":"context.append_loop_event","agentId":"main","event":{"type":"step.end","turnId":"0","step":4,"finishReason":"end_turn","usage":{"inputOther":999,"output":8,"inputCacheRead":0,"inputCacheCreation":0},"llmFirstTokenLatencyMs":500,"llmServerDecodeMs":1000},"time":\#(nowMs - 8_000)}"#,
            ].joined(separator: "\n") + "\n"
            try? Data(content.utf8).write(to: file)

            let source = LiveDailyUsageSource(reader: WireLogReader(sessionsRoot: root.path))
            let (snap, err) = sync { await source.capture(now: now) }
            check("DailySource.noError", err == nil)
            check("DailySource.snapshot", snap != nil)
            // 三条 usage.record 各带不同的 `model` 前缀（DeepSeek / OpenCode Go / 不匹配任何 Provider 的 agent-loop），
            // 全部并入同一份合计：input 10+20+3 = 33，output 5+7+1 = 13，cacheRead 90；
            // 另有一条 step.begin，只贡献 1 次请求、不贡献任何 token。
            check("DailySource.combined",
                  snap?.today == TokenStats(inputTokens: 33, outputTokens: 13, cacheReadTokens: 90, requestCount: 1))
            check("DailySource.combined.bothKnownPrefixesCounted", snap?.today.inputTokens == 10 + 20 + 3)
            check("DailySource.combined.unmatchedPrefixNotDropped", snap?.today.inputTokens != 10 + 20)
            check("DailySource.combined.notSinglePrefix", snap?.today.inputTokens != 20 + 3)
            check("DailySource.hitRate", abs((snap?.today.cacheHitRate ?? 0) - 90.0 / 123.0) < 1e-9)
            // 请求次数不随 token 走：3 条 usage.record + 1 条 step.begin → 只有 1 次请求。
            check("DailySource.requestCount", snap?.today.requestCount == 1)
            check("DailySource.requestCount.notUsageRecordCount", snap?.today.requestCount != 3)
            // step.end 的 usage 是重复记录：不能把它的 999 输入 / 8 输出并进今日 token。
            check("DailySource.stepEndDoesNotAddTokens",
                  snap?.today.inputTokens == 33 && snap?.today.outputTokens == 13)
            check("DailySource.recentPerformance", snap?.recentPerformance.sampleCount == 1)
            check("DailySource.pooledSpeed", snap?.recentPerformance.pooledTokensPerSecond == 8)
            check("DailySource.firstToken", snap?.recentPerformance.meanFirstTokenMs == 500)
        }

        // MARK: - Caffeinate / Countdown

        check("Bucket.count", CaffeinateBucket.allCases.count == 3)
        check("Bucket.thirty", CaffeinateBucket.thirtyMinutes.minutes == 30)
        check("Bucket.sixty", CaffeinateBucket.sixtyMinutes.minutes == 60)
        check("Bucket.120", CaffeinateBucket.oneTwentyMinutes.minutes == 120)
        check("Bucket.labels", CaffeinateBucket.allCases.map(\.label) == ["30 分钟", "60 分钟", "120 分钟"])
        check("Bucket.default", CaffeinateBucket.default == .sixtyMinutes)
        check("Bucket.raw30", CaffeinateBucket(rawValue: 30) == .thirtyMinutes)
        check("Bucket.invalid5", CaffeinateBucket(rawValue: 5) == nil)

        do {
            let session = CaffeinateSession(bucket: .sixtyMinutes, startedAt: now, endAt: now.addingTimeInterval(60))
            check("Session.active", session.isActive(now: now))
            check("Session.remaining", abs(session.remainingSeconds(now: now) - 60) < 1e-6)
            let expired = CaffeinateSession(bucket: .thirtyMinutes, startedAt: now.addingTimeInterval(-120), endAt: now.addingTimeInterval(-60))
            check("Session.expired", !expired.isActive(now: now))
            check("Session.expiredNegativeRemaining", expired.remainingSeconds(now: now) < 0)
        }

        check("Countdown.0", CountdownFormatter.format(remaining: 0) == "0s")
        check("Countdown.negative", CountdownFormatter.format(remaining: -5) == "0s")
        check("Countdown.0.5", CountdownFormatter.format(remaining: 0.5) == "1s")
        check("Countdown.59", CountdownFormatter.format(remaining: 59) == "59s")
        check("Countdown.60", CountdownFormatter.format(remaining: 60) == "1m")
        check("Countdown.3540", CountdownFormatter.format(remaining: 3540) == "59m")
        check("Countdown.3600", CountdownFormatter.format(remaining: 3600) == "60m")
        check("Countdown.7200", CountdownFormatter.format(remaining: 7200) == "120m")

        // MARK: - RefreshInterval 校验

        check("Interval.count", RefreshInterval.allCases.count == 3)
        check("Interval.values", RefreshInterval.allCases.map(\.rawValue) == [30, 60, 120])
        check("Interval.seconds", RefreshInterval.seconds30.seconds == 30 && RefreshInterval.seconds120.seconds == 120)
        check("Interval.default", RefreshInterval.default == .seconds60)
        check("Interval.raw30", RefreshInterval(rawValue: 30) == .seconds30)
        check("Interval.invalid999", RefreshInterval(rawValue: 999) == nil)
        // 存量值校验：0 → 未设置（不回写）；命中档位 → 采用；脏值 → 落默认并要求写回自愈。
        let unset = RefreshInterval.persisted(rawSeconds: 0)
        check("Interval.persisted.unset", unset.interval == .seconds60 && unset.needsRewrite == false)
        let valid = RefreshInterval.persisted(rawSeconds: 120)
        check("Interval.persisted.valid", valid.interval == .seconds120 && valid.needsRewrite == false)
        let dirty = RefreshInterval.persisted(rawSeconds: 45)
        check("Interval.persisted.dirty", dirty.interval == .seconds60 && dirty.needsRewrite)
        let truncated = RefreshInterval.persisted(rawSeconds: 30.7)
        check("Interval.persisted.truncates", truncated.interval == .seconds30 && truncated.needsRewrite == false)
        let negative = RefreshInterval.persisted(rawSeconds: -1)
        check("Interval.persisted.negative", negative.interval == .seconds60 && negative.needsRewrite == false)

        // MARK: - ProviderBalanceState.advanced（独立演化 / stale 保留）

        do {
            let dsOK = BalanceResult(provider: .deepseek, balance: 65.92, currency: .cny, isAvailable: true)

            // 首次成功。
            let s1 = ProviderBalanceState.advanced(provider: .deepseek, previous: nil, incoming: ProviderCapture(result: dsOK), now: now)
            check("State.firstSuccess.value", s1.result?.balance == 65.92)
            check("State.firstSuccess.notStale", s1.isStale == false && s1.failure == nil)

            // 首次即失败：只有 failure，没有 result（不凭空造钱）。
            let s2 = ProviderBalanceState.advanced(provider: .deepseek, previous: nil, incoming: ProviderCapture(failure: .credentialEmpty), now: now)
            check("State.firstFailure.noResult", s2.result == nil)
            check("State.firstFailure.failure", s2.failure == .credentialEmpty)

            // 有旧值再失败：保留旧值 + 标 stale + 记 failure。
            let s3 = ProviderBalanceState.advanced(provider: .deepseek, previous: s1, incoming: ProviderCapture(failure: .fetch("请求超时 (10 秒)")), now: now)
            check("State.stale.keepsValue", s3.result?.balance == 65.92)
            check("State.stale.isStale", s3.isStale == true)
            check("State.stale.recordsFailure", s3.failure == .fetch("请求超时 (10 秒)"))
            check("State.stale.keepsCapturedAt", s3.capturedAt == s1.capturedAt)

            // 恢复：清 failure 与 stale。
            let s4 = ProviderBalanceState.advanced(provider: .deepseek, previous: s3,
                                                  incoming: ProviderCapture(result: BalanceResult(provider: .deepseek, balance: 20, currency: .cny)),
                                                  now: now)
            check("State.recovered.value", s4.result?.balance == 20)
            check("State.recovered.notStale", s4.isStale == false && s4.failure == nil)

            check("State.emptyState", ProviderBalanceState(provider: .opencodeGo).result == nil
                && ProviderBalanceState(provider: .opencodeGo).failure == nil)
        }

        // MARK: - DeepSeekPricing（峰谷判定 / 切换点 / 文案）

        do {
            // 2026-11-18 是周三。峰时窗口左闭右开。
            check("Pricing.peak.start", DeepSeekPricing.period(at: shanghai(2026, 11, 18, 9, 0)) == .peak)
            check("Pricing.peak.beforeStart", DeepSeekPricing.period(at: shanghai(2026, 11, 18, 8, 59)) == .offPeak)
            check("Pricing.peak.beforeEnd", DeepSeekPricing.period(at: shanghai(2026, 11, 18, 11, 59)) == .peak)
            check("Pricing.midday.start", DeepSeekPricing.period(at: shanghai(2026, 11, 18, 12, 0)) == .offPeak)
            check("Pricing.midday.whole", DeepSeekPricing.period(at: shanghai(2026, 11, 18, 13, 59)) == .offPeak)
            check("Pricing.afternoon.start", DeepSeekPricing.period(at: shanghai(2026, 11, 18, 14, 0)) == .peak)
            check("Pricing.evening.end", DeepSeekPricing.period(at: shanghai(2026, 11, 18, 18, 0)) == .offPeak)
            check("Pricing.night", DeepSeekPricing.period(at: shanghai(2026, 11, 18, 23, 30)) == .offPeak)

            // 周末全天空闲；调休上班的周日（2026-01-04）也按周末算。
            check("Pricing.weekend.saturday", DeepSeekPricing.period(at: shanghai(2026, 11, 21, 10, 0)) == .offPeak)
            check("Pricing.weekend.sunday", DeepSeekPricing.period(at: shanghai(2026, 11, 22, 10, 0)) == .offPeak)
            check("Pricing.weekend.makeUpWorkday", DeepSeekPricing.period(at: shanghai(2026, 1, 4, 10, 0)) == .offPeak)

            // 法定节假日全天空闲，节后首个工作日恢复。
            check("Pricing.holiday.national", DeepSeekPricing.period(at: shanghai(2026, 10, 1, 10, 0)) == .offPeak)
            check("Pricing.holiday.springFestival", DeepSeekPricing.period(at: shanghai(2026, 2, 16, 10, 0)) == .offPeak)
            check("Pricing.holiday.resumes", DeepSeekPricing.period(at: shanghai(2026, 10, 8, 10, 0)) == .peak)
            check("Pricing.holiday.2027", DeepSeekPricing.period(at: shanghai(2027, 10, 4, 10, 0)) == .offPeak)

            // 表外年份不猜。
            check("Pricing.unknownYear", DeepSeekPricing.period(at: shanghai(2028, 1, 5, 10, 0)) == .unknown)
            check("Pricing.tableCovers", DeepSeekPricing.tableCovers(2026)
                && DeepSeekPricing.tableCovers(2027) && !DeepSeekPricing.tableCovers(2028))

            // 切换点：同日 / 明日 / 跳过周末。
            let morning = shanghai(2026, 11, 18, 10, 0)
            let midday = shanghai(2026, 11, 18, 12, 30)
            let fridayEvening = shanghai(2026, 11, 20, 18, 30)
            let t1 = DeepSeekPricing.nextTransition(after: morning)
            check("Pricing.transition.sameDay",
                  t1?.period == .offPeak && t1?.date == shanghai(2026, 11, 18, 12, 0))
            let t2 = DeepSeekPricing.nextTransition(after: midday)
            check("Pricing.transition.toPeak",
                  t2?.period == .peak && t2?.date == shanghai(2026, 11, 18, 14, 0))
            // 周五傍晚之后下一次切换在周一 09:00：周末不产生切换。
            let t3 = DeepSeekPricing.nextTransition(after: fridayEvening)
            check("Pricing.transition.skipsWeekend",
                  t3?.period == .peak && t3?.date == shanghai(2026, 11, 23, 9, 0))
            check("Pricing.transition.unknownYear",
                  DeepSeekPricing.nextTransition(after: shanghai(2028, 1, 5, 10, 0)) == nil)

            // 文案。
            check("Pricing.label", DeepSeekPricing.label(.peak) == "高峰"
                && DeepSeekPricing.label(.offPeak) == "低谷" && DeepSeekPricing.label(.unknown) == "未知")
            check("Pricing.glyph", DeepSeekPricing.glyph(.peak) == "峰"
                && DeepSeekPricing.glyph(.offPeak) == "谷" && DeepSeekPricing.glyph(.unknown) == nil)
            check("Pricing.clock.sameDay",
                  StatusBarPresenter.clockText(shanghai(2026, 11, 18, 12, 0), relativeTo: morning) == "12:00")
            check("Pricing.clock.tomorrow",
                  StatusBarPresenter.clockText(shanghai(2026, 11, 19, 9, 0), relativeTo: shanghai(2026, 11, 18, 23, 0)) == "明日 09:00")
            check("Pricing.clock.weekday",
                  StatusBarPresenter.clockText(shanghai(2026, 11, 23, 9, 0), relativeTo: fridayEvening) == "周一 09:00")

            // 标题字形：恒定一个字；失败 / 配置缺失 / 其它 provider 一律不挂。
            let dsOK = BalanceResult(provider: .deepseek, balance: 65.92, currency: .cny, isAvailable: true)
            let dsState = ProviderBalanceState(provider: .deepseek, result: dsOK, capturedAt: morning)
            let dsInputs = StatusBarPresenter.Inputs(selectedProvider: .deepseek, balances: [.deepseek: dsState])
            check("Title.pricing.peak",
                  StatusBarPresenter.renderTitle(dsInputs, now: morning).string == "\u{2009}\u{2009}¥65.92 峰")
            check("Title.pricing.offPeak",
                  StatusBarPresenter.renderTitle(dsInputs, now: midday).string == "\u{2009}\u{2009}¥65.92 谷")
            check("Title.pricing.unknownSilent",
                  StatusBarPresenter.renderTitle(dsInputs, now: shanghai(2028, 1, 5, 10, 0)).string == "\u{2009}\u{2009}¥65.92")
            let session = CaffeinateSession(bucket: .sixtyMinutes, startedAt: midday, endAt: midday.addingTimeInterval(3600))
            check("Title.pricing.beforeCoffee",
                  StatusBarPresenter.renderTitle(
                      .init(selectedProvider: .deepseek, balances: [.deepseek: dsState], caffeinateSession: session), now: midday
                  ).string == "\u{2009}\u{2009}¥65.92 谷 \u{2615}")
            let failed = ProviderBalanceState(provider: .deepseek, failure: .fetch("响应解析失败"))
            check("Title.pricing.noGlyphOnFailure",
                  StatusBarPresenter.renderTitle(.init(selectedProvider: .deepseek, balances: [.deepseek: failed]), now: midday).string
                  == "\u{2009}\u{2009}⚠︎")
            check("Title.pricing.noGlyphWhenConfigMissing",
                  StatusBarPresenter.renderTitle(.init(configMissing: true, selectedProvider: .deepseek, balances: [.deepseek: dsState]), now: midday).string
                  == "\u{2009}\u{2009}?kimi")

            // 菜单行文案：状态必在，半价只出现在低谷，切换点用绝对时钟。
            let peakRow = "余额 ¥65.92 · 高峰 · 12:00 转低谷"
            let offPeakRow = "余额 ¥65.92 · 低谷 · 半价 · 14:00 转高峰"
            let weekendRow = "余额 ¥65.92 · 低谷 · 半价 · 周一 09:00 转高峰"
            check("Menu.pricing.peakRow", StatusBarPresenter.renderMenu(dsInputs, now: morning).map(\.title).contains(peakRow))
            check("Menu.pricing.offPeakRow", StatusBarPresenter.renderMenu(dsInputs, now: midday).map(\.title).contains(offPeakRow))
            check("Menu.pricing.weekendRow", StatusBarPresenter.renderMenu(dsInputs, now: fridayEvening).map(\.title).contains(weekendRow))
            check("Menu.pricing.unknownRow",
                  StatusBarPresenter.renderMenu(dsInputs, now: shanghai(2028, 1, 5, 10, 0)).map(\.title)
                      .contains("余额 ¥65.92 · 计费时段未知（表未覆盖 2028）"))
            check("Menu.pricing.halfPriceOnlyOffPeak", !peakRow.contains("半价"))

            // 其它 provider 的余额行不受影响。
            let kimiOK = BalanceResult(provider: .kimi, balance: 49.59, currency: .cny, isAvailable: true)
            check("Menu.pricing.kimiUntouched",
                  StatusBarPresenter.renderMenu(
                      .init(balances: [.kimi: ProviderBalanceState(provider: .kimi, result: kimiOK)]), now: morning
                  ).map(\.title).contains("余额 ¥49.59"))
        }

        // MARK: - StatusBarPresenter.renderTitle（优先级链）

        do {
            // 本 block 钉死到「工作日低谷」时刻（2026-11-18 周三 12:30），
            // 否则峰谷字形断言会随墙上时钟在 `峰` / `谷` 之间翻转。
            let now = shanghai(2026, 11, 18, 12, 30)
            let dsOK = BalanceResult(provider: .deepseek, balance: 65.92, currency: .cny, isAvailable: true)
            let ocOK = BalanceResult(
                provider: .opencodeGo, balance: 16, currency: .percent, usedPercent: 16,
                quotaWindows: [QuotaWindow(id: "5h", label: "5h", usedPercent: 16, status: "ok", resetsAt: now.addingTimeInterval(3600))]
            )
            let dsState = ProviderBalanceState(provider: .deepseek, result: dsOK, capturedAt: now)
            let ocState = ProviderBalanceState(provider: .opencodeGo, result: ocOK, capturedAt: now)

            // 1) configMissing 最高优先级，压过一切可用余额；且不追加 ☕。
            let cfgMissing = StatusBarPresenter.Inputs(
                configMissing: true,
                selectedProvider: .deepseek,
                balances: [.deepseek: dsState, .opencodeGo: ocState],
                caffeinateSession: CaffeinateSession(bucket: .sixtyMinutes, startedAt: now, endAt: now.addingTimeInterval(3600))
            )
            check("Title.configMissing.dominant", StatusBarPresenter.renderTitle(cfgMissing).string == "\u{2009}\u{2009}?kimi")
            check("Title.configMissing.noCoffee", !StatusBarPresenter.renderTitle(cfgMissing).string.contains("\u{2615}"))

            // 1b) 自动解析失败：没有可信来源 → `⚠︎模型`，不借任何 provider 的读数；configMissing 仍压过它。
            let autoUnresolved = StatusBarPresenter.Inputs(
                selectedProvider: .unknown,
                balances: [.deepseek: dsState, .opencodeGo: ocState],
                autoEnabled: true,
                autoFailure: .unmatched("zenmux")
            )
            check("Title.auto.unresolved", StatusBarPresenter.renderTitle(autoUnresolved).string == "\u{2009}\u{2009}⚠︎模型")
            check("Title.auto.doesNotBorrowOther",
                  !StatusBarPresenter.renderTitle(autoUnresolved).string.contains("¥65.92")
                      && !StatusBarPresenter.renderTitle(autoUnresolved).string.contains("16%"))
            check("Title.auto.configMissingDominates",
                  StatusBarPresenter.renderTitle(
                      .init(configMissing: true, selectedProvider: .unknown,
                            autoEnabled: true, autoFailure: .missingDefaultModel)
                  ).string == "\u{2009}\u{2009}?kimi")
            let autoSession = CaffeinateSession(bucket: .sixtyMinutes, startedAt: now, endAt: now.addingTimeInterval(3600))
            check("Title.auto.noCoffee",
                  StatusBarPresenter.renderTitle(
                      .init(selectedProvider: .unknown, caffeinateSession: autoSession,
                            autoEnabled: true, autoFailure: .unmatched("x"))
                  ).string == "\u{2009}\u{2009}⚠︎模型")

            // 2) 选中 DeepSeek：CNY 2 位小数。
            let dsSelected = StatusBarPresenter.Inputs(selectedProvider: .deepseek, balances: [.deepseek: dsState, .opencodeGo: ocState])
            check("Title.deepseek", StatusBarPresenter.renderTitle(dsSelected, now: now).string == "\u{2009}\u{2009}¥65.92 谷")

            // 3) 选中 OpenCode Go：rolling 百分比、无标签。
            let ocSelected = StatusBarPresenter.Inputs(selectedProvider: .opencodeGo, balances: [.deepseek: dsState, .opencodeGo: ocState])
            check("Title.opencode.percent", StatusBarPresenter.renderTitle(ocSelected).string == "\u{2009}\u{2009}16%")
            check("Title.opencode.noLabel", !StatusBarPresenter.renderTitle(ocSelected).string.contains("5h"))

            // 3b) 选中 Kimi：CNY 2 位小数（与 DeepSeek 同形）；凭据段失败 → ⚠︎凭据。
            let kimiOK = BalanceResult(provider: .kimi, balance: 49.58894, currency: .cny, isAvailable: true)
            let kimiState = ProviderBalanceState(provider: .kimi, result: kimiOK, capturedAt: now)
            check("Title.kimi", StatusBarPresenter.renderTitle(.init(selectedProvider: .kimi, balances: [.kimi: kimiState])).string
                == "\u{2009}\u{2009}¥49.59")
            let kimiFailed = ProviderBalanceState(
                provider: .kimi,
                failure: .credentialSection("config 中未找到 services.moonshot_search 或 services.moonshot_fetch 的 api_key")
            )
            check("Title.kimi.credentialFailure",
                  StatusBarPresenter.renderTitle(.init(selectedProvider: .kimi, balances: [.kimi: kimiFailed])).string
                  == "\u{2009}\u{2009}⚠︎凭据")

            // 4) 选中 provider 失败且无旧值 → ⚠︎ + 短标签。**绝不切到另一个 provider。**
            let dsFailed = ProviderBalanceState(provider: .deepseek, failure: .credentialEmpty)
            let failedInputs = StatusBarPresenter.Inputs(selectedProvider: .deepseek, balances: [.deepseek: dsFailed, .opencodeGo: ocState])
            check("Title.selectedFailure.tag", StatusBarPresenter.renderTitle(failedInputs).string == "\u{2009}\u{2009}⚠︎凭据")
            check("Title.selectedFailure.doesNotBorrowOther", !StatusBarPresenter.renderTitle(failedInputs).string.contains("16%"))
            let dsMissingSection = ProviderBalanceState(provider: .deepseek, failure: .providerMissing)
            check("Title.selectedFailure.configTag",
                  StatusBarPresenter.renderTitle(.init(selectedProvider: .deepseek, balances: [.deepseek: dsMissingSection])).string
                  == "\u{2009}\u{2009}⚠︎配置")
            let dsFetchFail = ProviderBalanceState(provider: .deepseek, failure: .fetch("响应解析失败"))
            check("Title.selectedFailure.noTagForFetch",
                  StatusBarPresenter.renderTitle(.init(selectedProvider: .deepseek, balances: [.deepseek: dsFetchFail])).string
                  == "\u{2009}\u{2009}⚠︎")
            // 另一个 provider 挂了，不影响选中 provider 的标题。
            let otherFailed = ProviderBalanceState(provider: .opencodeGo, failure: .fetch("x"))
            check("Title.otherFailureIgnored",
                  StatusBarPresenter.renderTitle(.init(selectedProvider: .deepseek, balances: [.deepseek: dsState, .opencodeGo: otherFailed]), now: now).string
                  == "\u{2009}\u{2009}¥65.92 谷")

            // 5) 尚未采集 → "···"。
            check("Title.empty", StatusBarPresenter.renderTitle(.init()).string == "\u{2009}\u{2009}···")

            // 5b) 停用（ADR-0020）：显式选中项已停用 → 中性空态 `—`；
            // 自动解析到停用项 → `⚠︎停用`；configMissing 仍压过这两种。
            check("Title.disabledSelected.explicit",
                  StatusBarPresenter.renderTitle(
                      .init(selectedProvider: .deepseek, enabledProviders: [.kimi], balances: [.deepseek: dsState])
                  ).string == "\u{2009}\u{2009}—")
            check("Title.disabledSelected.explicitNoValue",
                  !StatusBarPresenter.renderTitle(
                      .init(selectedProvider: .deepseek, enabledProviders: [.opencodeGo], balances: [.deepseek: dsState])
                  ).string.contains("¥65.92"))
            check("Title.auto.disabledProvider",
                  StatusBarPresenter.renderTitle(
                      .init(selectedProvider: .unknown, enabledProviders: [.deepseek],
                            autoEnabled: true, autoFailure: .disabledProvider(.kimi))
                  ).string == "\u{2009}\u{2009}⚠︎停用")
            check("Title.auto.disabledNoCoffee",
                  !StatusBarPresenter.renderTitle(
                      .init(selectedProvider: .unknown, enabledProviders: [.deepseek],
                            caffeinateSession: CaffeinateSession(
                                bucket: .sixtyMinutes, startedAt: now, endAt: now.addingTimeInterval(3600)
                            ),
                            autoEnabled: true, autoFailure: .disabledProvider(.kimi))
                  ).string.contains("\u{2615}"))
            check("Title.disabled.configMissingDominates",
                  StatusBarPresenter.renderTitle(
                      .init(configMissing: true, selectedProvider: .deepseek, enabledProviders: [])
                  ).string == "\u{2009}\u{2009}?kimi")
            check("Title.notSelected.showsPlaceholder",
                  StatusBarPresenter.renderTitle(.init(selectedProvider: .opencodeGo, balances: [.deepseek: dsState])).string
                  == "\u{2009}\u{2009}···")

            // 6) caffeinate：只在末尾追加 ` ☕`，logo 与数值的间距保持不变。
            let session = CaffeinateSession(bucket: .sixtyMinutes, startedAt: now, endAt: now.addingTimeInterval(3600))
            let active = StatusBarPresenter.renderTitle(.init(selectedProvider: .deepseek, balances: [.deepseek: dsState], caffeinateSession: session), now: now)
            check("Title.active.padded", active.string == "\u{2009}\u{2009}¥65.92 谷 \u{2615}")
            check("Title.active.sameGap", active.string == StatusBarPresenter.renderTitle(dsSelected, now: now).string + " \u{2615}")
            check("Title.active.noLeadingPad", !active.string.hasPrefix("\u{2009}\u{2009} "))
            check("Title.active.coffeeAtEnd", active.string.hasSuffix(" \u{2615}"))
            if let idx = active.string.range(of: "\u{2615}")?.lowerBound {
                let offset = active.string.distance(from: active.string.startIndex, to: idx)
                check("Title.active.coffeeColor",
                      (active.attributes(at: offset, effectiveRange: nil)[.foregroundColor] as? NSColor) == StatusBarPresenter.caffeinateColor)
            } else {
                check("Title.active.coffeeColor", false)
            }
            // 失败分支也带 ☕（与 omp 的 balanceUnavailable 分支一致）。
            let activeFailure = StatusBarPresenter.renderTitle(.init(selectedProvider: .deepseek, balances: [.deepseek: dsFetchFail], caffeinateSession: session))
            check("Title.active.failureCoffee", activeFailure.string == "\u{2009}\u{2009}⚠︎ \u{2615}")
            check("Title.active.failureSameGap", activeFailure.string
                == StatusBarPresenter.renderTitle(.init(selectedProvider: .deepseek, balances: [.deepseek: dsFetchFail])).string + " \u{2615}")
        }

        // MARK: - StatusBarPresenter.renderChrome

        do {
            check("Chrome.empty", StatusBarPresenter.renderChrome(.init()) == .clear)
            let session = CaffeinateSession(bucket: .thirtyMinutes, startedAt: now, endAt: now.addingTimeInterval(1800))
            let spec = StatusBarPresenter.renderChrome(.init(caffeinateSession: session))
            check("Chrome.active.bg", spec.background == StatusBarPresenter.caffeinateColor)
            check("Chrome.active.tint", spec.contentTint == .white)
            check("Chrome.active.radius", spec.cornerRadius > 0)
            check("Chrome.metrics", StatusBarChromeMetrics.cornerRadius(buttonHeight: 18) == 9)
            check("Chrome.metrics.minimum", StatusBarChromeMetrics.cornerRadius(buttonHeight: 0) == 0.5)
        }

        // MARK: - StatusBarPresenter.renderMenu

        do {
            // 同标题 block：钉死到工作日低谷（2026-11-18 周三 12:30）。
            let now = shanghai(2026, 11, 18, 12, 30)
            let dsOK = BalanceResult(provider: .deepseek, balance: 65.92, currency: .cny, isAvailable: true)
            let windows = [
                QuotaWindow(id: "5h", label: "5h", usedPercent: 16, status: "ok", resetsAt: now.addingTimeInterval(3 * 3600 + 15 * 60)),
                QuotaWindow(id: "7d", label: "7d", usedPercent: 22, status: "ok", resetsAt: now.addingTimeInterval(5 * 86_400 + 3 * 3600)),
                QuotaWindow(id: "monthly", label: "月度", usedPercent: 13, status: "ok", resetsAt: now.addingTimeInterval(26 * 86_400)),
            ]
            let ocOK = BalanceResult(provider: .opencodeGo, balance: 16, currency: .percent, usedPercent: 16, quotaWindows: windows)
            // 用量只有合并的一份：今日 token / 请求 + 最近 3 次性能（刻意不足 10 次，验证行首写实际数）。
            let performanceSamples = (1...3).map { _ in
                StepPerformance(outputTokens: 100, decodeMs: 1000, firstTokenMs: 4400, finishReason: "end_turn")
            }
            let daily = DailyUsageSnapshot(
                today: TokenStats(inputTokens: 18_938, outputTokens: 187, cacheReadTokens: 145_024, requestCount: 137),
                recentPerformance: RecentPerformance(samples: performanceSamples),
                capturedAt: now
            )

            let kimiOK = BalanceResult(provider: .kimi, balance: 49.58894, currency: .cny, isAvailable: true)
            let inputs = StatusBarPresenter.Inputs(
                selectedProvider: .deepseek,
                balances: [
                    .deepseek: ProviderBalanceState(provider: .deepseek, result: dsOK, capturedAt: now),
                    .opencodeGo: ProviderBalanceState(provider: .opencodeGo, result: ocOK, capturedAt: now),
                    .kimi: ProviderBalanceState(provider: .kimi, result: kimiOK, capturedAt: now),
                ],
                daily: daily
            )
            let items = StatusBarPresenter.renderMenu(inputs, now: now)
            let titles = items.map(\.title)

            // 三个 provider 永远都在；section 顺序 = 选中者置顶 + 其余保持 `ProviderID.supported` 相对顺序。
            // header 只有 provider 名（不追加模型名）。
            let providerHeaders = ProviderID.supported.map(\.displayName)
            check("Menu.order.deepseekFirst", titles.first == "DeepSeek")
            check("Menu.order.selectedFirst",
                  titles.filter { providerHeaders.contains($0) }
                  == StatusBarPresenter.orderedProviders(selected: .deepseek).map(\.displayName))
            check("Menu.order.deepseekSelected",
                  StatusBarPresenter.orderedProviders(selected: .deepseek) == ProviderID.supported)
            check("Menu.order.opencodeSelected",
                  StatusBarPresenter.orderedProviders(selected: .opencodeGo) == [.opencodeGo, .deepseek, .commandCode, .kimi])
            check("Menu.order.kimiSelected",
                  StatusBarPresenter.orderedProviders(selected: .kimi) == [.kimi, .deepseek, .opencodeGo, .commandCode])
            // 选中值不在 `supported` 里（理论上自愈后不会出现）时退化为原序，不丢 section。
            check("Menu.order.unknownSelectionFallsBack",
                  StatusBarPresenter.orderedProviders(selected: .unknown) == ProviderID.supported)
            // 停用项不参与排序；选中值被停用时退化为已启用项原序。
            check("Menu.order.filtersDisabled",
                  StatusBarPresenter.orderedProviders(
                      selected: .kimi, enabled: [.deepseek, .kimi]
                  ) == [.kimi, .deepseek])
            check("Menu.order.disabledSelectionFallsBack",
                  StatusBarPresenter.orderedProviders(selected: .deepseek, enabled: [.kimi]) == [.kimi])
            // 渲染层同样跟着置顶：选 OpenCode Go 时它的 header 就是菜单第一项。
            check("Menu.order.opencodeSectionAtTop",
                  StatusBarPresenter.renderMenu(.init(selectedProvider: .opencodeGo), now: now)
                      .map(\.title).first == "OpenCode Go")
            check("Menu.order.kimiSectionAtTop",
                  StatusBarPresenter.renderMenu(.init(selectedProvider: .kimi), now: now)
                      .map(\.title).first == "Kimi")
            check("Menu.order.othersKeepRelativeOrder",
                  StatusBarPresenter.renderMenu(.init(selectedProvider: .opencodeGo), now: now)
                      .map(\.title).filter { providerHeaders.contains($0) }
                  == ["OpenCode Go", "DeepSeek", "CommandCode", "Kimi"]
                      && StatusBarPresenter.renderMenu(.init(selectedProvider: .kimi), now: now)
                      .map(\.title).filter { providerHeaders.contains($0) }
                  == ["Kimi", "DeepSeek", "OpenCode Go", "CommandCode"])
            // 置顶只换位置：不分隔线打头，也没有丢 section。
            check("Menu.order.leadingSeparatorAbsent",
                  !ProviderID.supported.contains { pid in
                      StatusBarPresenter.renderMenu(.init(selectedProvider: pid), now: now)
                          .first.map { $0.title.isEmpty } ?? true
                  })
            check("Menu.order.sectionCountStable",
                  ProviderID.supported.allSatisfy { pid in
                      StatusBarPresenter.renderMenu(.init(selectedProvider: pid), now: now)
                          .map(\.title).filter { providerHeaders.contains($0) }.count == ProviderID.supported.count
                  })
            check("Menu.hasOpencodeSection", titles.contains("OpenCode Go"))
            check("Menu.hasKimi", titles.contains("Kimi"))
            check("Menu.headerOnlyProviderName",
                  titles.firstIndex(of: "DeepSeek")! < titles.firstIndex(of: "OpenCode Go")!
                      && titles.firstIndex(of: "OpenCode Go")! < titles.firstIndex(of: "Kimi")!)
            check("Menu.headerNoModel", !titles.contains { title in
                providerHeaders.contains { title.hasPrefix("\($0) (") }
            })
            check("Menu.hasAllProvidersEvenIfNothingCaptured",
                  StatusBarPresenter.renderMenu(.init()).map(\.title).filter { providerHeaders.contains($0) }
                  == ProviderID.supported.map(\.displayName))

            // DeepSeek / Kimi 各一行余额（金额型），后者紧跟自己的 header；DeepSeek 行尾带峰谷说明。
            check("Menu.deepseek.balanceLine", titles.contains("余额 ¥65.92 · 低谷 · 半价 · 14:00 转高峰"))
            check("Menu.kimi.balanceLine", titles.contains("余额 ¥49.59"))
            if let kimiIdx = titles.firstIndex(of: "Kimi") {
                check("Menu.kimi.balanceLineFollowsHeader", titles[kimiIdx + 1] == "余额 ¥49.59")
                check("Menu.kimi.noBarRow", items[kimiIdx + 1].usageBar == nil)
            } else {
                check("Menu.kimi.sectionLocated", false)
            }
            // OpenCode Go 的 section 实际渲染出三行进度条（与 `valueItems` 的映射保持一致）。
            let ocSectionIdx = titles.firstIndex(of: "OpenCode Go") ?? 0
            let sectionBars = items[ocSectionIdx...].prefix { $0.title != "Kimi" }.compactMap(\.usageBar)
            check("Menu.opencode.sectionBars", sectionBars.count == 3)
            check("Menu.opencode.sectionLabels", sectionBars.map(\.leftText) == ["5h", "7d", "月度"])
            let bars = StatusBarPresenter.valueItems(ocOK, pid: .opencodeGo, now: now).compactMap(\.usageBar)
            check("Menu.opencode.barCount", bars.count == 3)
            check("Menu.opencode.labels", bars.map(\.leftText) == ["5h", "7d", "月度"])
            check("Menu.opencode.percentTexts", bars.map(\.percentText) == ["16%", "22%", "13%"])
            check("Menu.opencode.values", bars.map(\.value) == [16, 22, 13])
            check("Menu.opencode.allOK", bars.allSatisfy(\.isOK))
            check("Menu.opencode.resetTexts", bars.map(\.resetText) == [
                "3h15m 后重置", "5d3h 后重置", "26d 后重置",
            ])

            // CommandCode：三窗口纯百分比进度条（ADR-0019），菜单栏标题只取 5h。
            let ccWindowsForMenu = [
                QuotaWindow(id: "5h", label: "5h", usedPercent: 0.45, status: "ok", resetsAt: now.addingTimeInterval(4 * 3600 + 20 * 60)),
                QuotaWindow(id: "7d", label: "7d", usedPercent: 0.18, status: "ok", resetsAt: now.addingTimeInterval(6 * 86_400 + 23 * 3600)),
                QuotaWindow(id: "monthly", label: "月度", usedPercent: 0.09, status: "ok", resetsAt: now.addingTimeInterval(30 * 86_400 + 23 * 3600)),
            ]
            let ccOKForMenu = BalanceResult(
                provider: .commandCode,
                balance: 0.45,
                currency: .percent,
                usedPercent: 0.45,
                quotaWindows: ccWindowsForMenu
            )
            let ccBars = StatusBarPresenter.valueItems(ccOKForMenu, pid: .commandCode, now: now).compactMap(\.usageBar)
            check("Menu.commandCode.barCount", ccBars.count == 3)
            check("Menu.commandCode.labels", ccBars.map(\.leftText) == ["5h", "7d", "月度"])
            // 纯百分比：条尾只有 `N%`，不带任何美元金额。
            check("Menu.commandCode.percentTexts", ccBars.map(\.percentText) == ["0%", "0%", "0%"])
            check("Menu.commandCode.noCurrencyInRows",
                  !ccBars.contains { $0.percentText.contains("$") })
            check("Menu.commandCode.allOK", ccBars.allSatisfy(\.isOK))
            check("Menu.commandCode.monthlyCountdownUsesDays", ccBars.last?.resetText == "30d23h 后重置")
            // 菜单栏标题：5h 已用百分比（与 OpenCode Go 同形）。
            check("Title.commandCode.percent", BalanceFormatter.statusBarText(ccOKForMenu) == "0%")
            let ccInputs = StatusBarPresenter.Inputs(
                selectedProvider: .commandCode,
                balances: [.commandCode: ProviderBalanceState(provider: .commandCode, result: ccOKForMenu, capturedAt: now)]
            )
            check("Title.commandCode.rendered",
                  StatusBarPresenter.renderTitle(ccInputs, now: now).string.hasSuffix("0%"))

            // 无重置时间（`subscriptions` 失败）→ 照常画条，只是不带倒计时。
            let ccNoReset = BalanceResult(
                provider: .commandCode,
                balance: 0.45,
                currency: .percent,
                usedPercent: 0.45,
                quotaWindows: [
                    QuotaWindow(id: "5h", label: "5h", usedPercent: 0.45, status: "ok", resetsAt: nil),
                    QuotaWindow(id: "7d", label: "7d", usedPercent: 0.18, status: "ok", resetsAt: now.addingTimeInterval(86_400)),
                    QuotaWindow(id: "monthly", label: "月度", usedPercent: 0.09, status: "ok", resetsAt: nil),
                ]
            )
            let ccNoResetItems = StatusBarPresenter.valueItems(ccNoReset, pid: .commandCode, now: now)
            check("Menu.commandCode.noReset.stillBars", ccNoResetItems.compactMap(\.usageBar).count == 3)
            check("Menu.commandCode.noReset.noCountdownTexts",
                  ccNoResetItems.compactMap(\.usageBar).map(\.resetText) == [nil, "1d 后重置", nil])

            // 缺失窗口（`usage/summary` 失败）→ 三条变两条 + 一条说明行，顺序在进度条之后。
            let ccGap = BalanceResult(
                provider: .commandCode,
                balance: 0.45,
                currency: .percent,
                usedPercent: 0.45,
                quotaWindows: Array(ccWindowsForMenu.prefix(2)),
                quotaWindowGaps: [QuotaWindowGap(label: "月度", reason: "用量统计不可用")]
            )
            let ccGapItems = StatusBarPresenter.valueItems(ccGap, pid: .commandCode, now: now)
            check("Menu.commandCode.gap.twoBars", ccGapItems.compactMap(\.usageBar).count == 2)
            check("Menu.commandCode.gap.textRow", ccGapItems.last?.title == "月度 · 用量统计不可用")
            check("Menu.commandCode.gap.textRowNotBar", ccGapItems.last?.usageBar == nil)
            check("Menu.commandCode.gap.textRowDisabled", ccGapItems.last?.enabled == false)

            // exceeded 窗口 → 条转红，并把状态串带在右侧。
            let ccLimited = BalanceResult(
                provider: .commandCode,
                balance: 100,
                currency: .percent,
                usedPercent: 100,
                quotaWindows: [
                    QuotaWindow(id: "5h", label: "5h", usedPercent: 100, status: "exceeded", resetsAt: now.addingTimeInterval(3600)),
                    QuotaWindow(id: "7d", label: "7d", usedPercent: 5, status: "ok", resetsAt: now.addingTimeInterval(86_400)),
                ]
            )
            let ccLimitedItems = StatusBarPresenter.valueItems(ccLimited, pid: .commandCode, now: now)
            check("Menu.commandCode.exceeded.redBar", ccLimitedItems[0].usageBar?.isOK == false)
            check("Menu.commandCode.exceeded.statusInTrailing",
                  ccLimitedItems[0].usageBar?.resetText == "exceeded · 1h0m 后重置")
            check("Menu.commandCode.exceeded.siblingOK", ccLimitedItems[1].usageBar?.isOK == true)

            // OpenCode Go 段末尾的 session 更换项（ADR-0018）：全菜单只此一处、可点、位于段末。
            let rotationTitle = "更换 OpenCode Go session 标识"
            check("Menu.opencode.rotationItem", titles.contains(rotationTitle))
            check("Menu.opencode.rotationItemOnce",
                  items.filter { $0.action == .rotateOpenCodeSession }.count == 1)
            // 段末：从 OpenCode Go 的 header 之后数起，直到下一个 provider header 为止。
            check("Menu.opencode.rotationItemIsLastOfSection", {
                guard let start = items.firstIndex(where: { $0.title == "OpenCode Go" }) else { return false }
                let tail = items[(start + 1)...]
                let sectionEnd = tail.firstIndex { providerHeaders.contains($0.title) } ?? tail.endIndex
                return tail[..<sectionEnd].last(where: { !$0.title.isEmpty })?.action == .rotateOpenCodeSession
            }())
            check("Menu.opencode.rotationItemEnabled",
                  items.first { $0.action == .rotateOpenCodeSession }?.enabled == true)
            check("Menu.opencode.rotationNoSuffixWhenNeverRotated",
                  !titles.contains { $0.hasPrefix(rotationTitle + " · 上次更换") })
            let rotatedAt = shanghai(2026, 12, 7, 9, 44)
            check("Menu.opencode.rotationSuffixFormat",
                  StatusBarPresenter.sessionRotationSuffix(
                      rotatedAt, timeZone: TimeZone(identifier: "Asia/Shanghai")!
                  ) == " · 上次更换 12-07 09:44")
            check("Menu.opencode.rotationSuffixInMenu",
                  StatusBarPresenter.renderMenu(
                      .init(selectedProvider: .opencodeGo, lastOpenCodeSessionRotation: rotatedAt), now: now
                  ).map(\.title).contains { $0.hasPrefix(rotationTitle + " · 上次更换 ") })
            check("Menu.opencode.rotationItemStillOnceWhenSelected",
                  StatusBarPresenter.renderMenu(.init(selectedProvider: .opencodeGo), now: now)
                      .filter { $0.action == .rotateOpenCodeSession }.count == 1)

            // 用量：只有一份合并块，位于**全部** provider section 之后、「菜单栏显示」之前。
            // 第一行是今日 token / 请求；第二行是最近 N 次性能（样本不足 10 次时写实际数）。
            let todayRow = "今日 · 请求 137 · ↑18.9K · ↓187 · ⚡145.0K · 🎯88%"
            let performanceRow = "近3次 · 100 tok/s · 首字 4.4s"
            check("Menu.usage.todayRow", titles.contains(todayRow))
            check("Menu.usage.performanceRow", titles.contains(performanceRow))
            check("Menu.usage.requestsLeadTheRow", todayRow.hasPrefix("今日 · 请求 "))
            check("Menu.usage.requestsExactlyOnce", todayRow.components(separatedBy: "请求").count == 2)
            check("Menu.usage.exactlyOneTodayRow", titles.filter { $0.hasPrefix("今日") }.count == 1)
            check("Menu.usage.exactlyOnePerformanceRow", titles.filter { $0.hasPrefix("近") }.count == 1)
            // provider section 里不再有各自的用量行：全菜单只有今日 + 性能两行。
            check("Menu.usage.noPerProviderUsage",
                  titles.filter { $0.hasPrefix("今日") || $0.hasPrefix("近") }.count == 2)
            // 「其他」行彻底消失（已经没有「未匹配」这个概念）。
            check("Menu.usage.noOtherRow", !titles.contains { $0.contains("其他") })
            check("Menu.usage.noUnmatchedBucketRow", !titles.contains { $0.hasPrefix("其他 ·") })
            if let todayIdx = titles.firstIndex(of: todayRow),
               let lastProviderIdx = titles.firstIndex(of: "Kimi"),
               let barIdx = titles.firstIndex(of: "菜单栏显示") {
                check("Menu.usage.afterAllProviderSections", todayIdx > lastProviderIdx)
                check("Menu.usage.beforeMenuBarSelection", todayIdx < barIdx)
                check("Menu.usage.performanceDirectlyAfterToday", titles[todayIdx + 1] == performanceRow)
                // 用量块之后再没有进度条行 —— 用量行确实脱离了 provider section。
                check("Menu.usage.noBarsAfterUsageBlock", items[todayIdx...].allSatisfy { $0.usageBar == nil })
            } else {
                check("Menu.usage.blockLocated", false)
            }

            // 空用量：今日行照常显示全零；没有性能样本时第二行整行隐藏。
            let emptyDaily = DailyUsageSnapshot(today: TokenStats(), capturedAt: now)
            let emptyTitles = StatusBarPresenter.renderMenu(.init(daily: emptyDaily), now: now).map(\.title)
            check("Menu.usage.emptyStillRendersToday", emptyTitles.contains("今日 · 请求 0 · ↑0 · ↓0 · ⚡0 · 🎯0%"))
            check("Menu.usage.emptyHidesPerformance", !emptyTitles.contains { $0.hasPrefix("近") })

            // 满 10 个样本：行首写 `近10次`；首字 ≥10s 取整。
            let tenSamples = (1...10).map { _ in
                StepPerformance(outputTokens: 50, decodeMs: 1000, firstTokenMs: 10_000, finishReason: "end_turn")
            }
            let tenDaily = DailyUsageSnapshot(
                today: TokenStats(), recentPerformance: RecentPerformance(samples: tenSamples), capturedAt: now
            )
            let tenTitles = StatusBarPresenter.renderMenu(.init(daily: tenDaily), now: now).map(\.title)
            check("Menu.usage.tenSamples", tenTitles.contains("近10次 · 50 tok/s · 首字 10s"))

            // 缺首字延迟时只显示速度，不显示 `首字 —`。
            let speedOnlyDaily = DailyUsageSnapshot(
                today: TokenStats(),
                recentPerformance: RecentPerformance(samples: [
                    StepPerformance(outputTokens: 20, decodeMs: 1000, firstTokenMs: nil),
                ]),
                capturedAt: now
            )
            let speedOnlyTitles = StatusBarPresenter.renderMenu(.init(daily: speedOnlyDaily), now: now).map(\.title)
            check("Menu.usage.speedOnly", speedOnlyTitles.contains("近1次 · 20 tok/s"))

            // is_available: false → 仍展示金额，并追加 ⚠。
            let unavailable = BalanceResult(provider: .deepseek, balance: 65.92, currency: .cny, isAvailable: false)
            let naItems = StatusBarPresenter.renderMenu(
                .init(balances: [.deepseek: ProviderBalanceState(provider: .deepseek, result: unavailable)]),
                now: now
            )
            check("Menu.deepseek.isAvailableFalse",
                  naItems.map(\.title).contains("余额 ¥65.92 ⚠ · 低谷 · 半价 · 14:00 转高峰"))

            // 非 "ok" 窗口：进度条转红 + 行内带出原始 status 串。
            let limitedWindows = [
                QuotaWindow(id: "5h", label: "5h", usedPercent: 16, status: "ok", resetsAt: now.addingTimeInterval(3600)),
                QuotaWindow(id: "7d", label: "7d", usedPercent: 22, status: "ok", resetsAt: now.addingTimeInterval(3600)),
                QuotaWindow(id: "monthly", label: "月度", usedPercent: 13, status: "rate-limited", resetsAt: now.addingTimeInterval(3600)),
            ]
            let limited = BalanceResult(provider: .opencodeGo, balance: 16, currency: .percent, usedPercent: 16, quotaWindows: limitedWindows)
            let limitedBars = StatusBarPresenter.valueItems(limited, pid: .opencodeGo, now: now).compactMap(\.usageBar)
            check("Menu.limited.okFlags", limitedBars.map(\.isOK) == [true, true, false])
            check("Menu.limited.rawStatusVisible", limitedBars[2].resetText == "rate-limited · 1h0m 后重置")
            check("Menu.limited.okRowUnchanged", limitedBars[0].resetText == "1h0m 后重置")
            check("Menu.limited.segmentRed", UsageBarMenuItemView.segment(for: 13, isOK: false) == .red)
            check("Menu.limited.segmentWouldBeGreen", UsageBarMenuItemView.segment(for: 13, isOK: true) == .green)

            // 段色三档。
            check("Segment.green", UsageBarMenuItemView.segment(for: 0, isOK: true) == .green)
            check("Segment.greenEdge", UsageBarMenuItemView.segment(for: 69.9, isOK: true) == .green)
            check("Segment.yellowLow", UsageBarMenuItemView.segment(for: 70, isOK: true) == .yellow)
            check("Segment.yellowHigh", UsageBarMenuItemView.segment(for: 90, isOK: true) == .yellow)
            check("Segment.redEdge", UsageBarMenuItemView.segment(for: 90.1, isOK: true) == .red)
            check("Segment.red", UsageBarMenuItemView.segment(for: 100, isOK: true) == .red)

            // 进度条最短长度不变量：视图宽取 `minimumWidth` 时条长恰好落在 `minBarWidth` 上。
            let labeledFloor = UsageBarMenuItemView.minTrailingRegionWidth
            check("Menu.bar.minLength.labeled",
                  UsageBarMenuItemView.barWidth(
                      totalWidth: UsageBarMenuItemView.minimumWidth(hasLeftLabel: true, trailingWidth: labeledFloor),
                      hasLeftLabel: true,
                      trailingWidth: labeledFloor
                  ) >= UsageBarMenuItemView.minBarWidth)
            check("Menu.bar.minLength.unlabeled",
                  UsageBarMenuItemView.barWidth(
                      totalWidth: UsageBarMenuItemView.minimumWidth(hasLeftLabel: false, trailingWidth: labeledFloor),
                      hasLeftLabel: false,
                      trailingWidth: labeledFloor
                  ) >= UsageBarMenuItemView.minBarWidth)
            check("Menu.bar.minBarWidth", UsageBarMenuItemView.minBarWidth == 150)
            // 右区文本不得比其他菜单项更贴边：留白 ≥ 菜单内容缩进（分隔线 / 快捷键列停在 ~15pt）。
            check("Menu.bar.trailingRightMargin", UsageBarMenuItemView.trailingRightMargin >= 15)

            // 右区预留宽度：实测值无文本为 0；短文本落回下限；长文本（含原始 status）按实测加宽且不挤掉进度条。
            check("Menu.bar.trailingNone", UsageBarMenuItemView.trailingWidth(for: nil) == 0)
            check("Menu.bar.trailingEmpty", UsageBarMenuItemView.trailingWidth(for: "") == 0)
            check("Menu.bar.trailingFloor",
                  UsageBarMenuItemView.trailingReserveWidth(for: "1h0m 后重置") == UsageBarMenuItemView.minTrailingRegionWidth)
            // 布局侧：无文本也预留下限，否则空出来的宽度会灌给进度条（CommandCode 5h 的真实回归）。
            let noTextReserve = UsageBarMenuItemView.trailingReserveWidth(for: nil)
            let emptyReserve = UsageBarMenuItemView.trailingReserveWidth(for: "")
            check("Menu.bar.emptyTextReservesFloor", noTextReserve == UsageBarMenuItemView.minTrailingRegionWidth)
            check("Menu.bar.emptyStringReservesFloor", emptyReserve == UsageBarMenuItemView.minTrailingRegionWidth)
            check("Menu.bar.noTextSharesCountdownLength", noTextReserve == UsageBarMenuItemView.trailingReserveWidth(for: "1h0m 后重置"))
            let longTrailing = UsageBarMenuItemView.trailingReserveWidth(for: "rate-limited · 26d 后重置")
            check("Menu.bar.trailingLongWidens", longTrailing > UsageBarMenuItemView.minTrailingRegionWidth)
            check("Menu.bar.trailingLongKeepsMinBar",
                  UsageBarMenuItemView.barWidth(
                      totalWidth: UsageBarMenuItemView.minimumWidth(hasLeftLabel: true, trailingWidth: longTrailing),
                      hasLeftLabel: true,
                      trailingWidth: longTrailing
                  ) >= UsageBarMenuItemView.minBarWidth)
            // 三窗口正常形态共用下限 → 条长一致（多行对齐）。
            let normalTrailings = ["4h17m 后重置", "5d3h 后重置", "26d 后重置"].map(UsageBarMenuItemView.trailingReserveWidth(for:))
            check("Menu.bar.normalRowsShareFloor", normalTrailings.allSatisfy { $0 == UsageBarMenuItemView.minTrailingRegionWidth })

            // 失败状态：每个 provider 自己的中文文案出现在自己的 section 里；两者互不牵连。
            let ccWindows = [
                QuotaWindow(id: "5h", label: "5h", usedPercent: 0.5, status: "ok", resetsAt: now.addingTimeInterval(3600)),
                QuotaWindow(id: "7d", label: "7d", usedPercent: 0.2, status: "ok", resetsAt: now.addingTimeInterval(86_400)),
                QuotaWindow(id: "monthly", label: "月度", usedPercent: 0.1, status: "ok", resetsAt: now.addingTimeInterval(30 * 86_400)),
            ]
            let ccOK = BalanceResult(
                provider: .commandCode, balance: 0.5, currency: .percent, usedPercent: 0.5, quotaWindows: ccWindows
            )
            let mixed = StatusBarPresenter.renderMenu(
                .init(
                    selectedProvider: .kimi,
                    balances: [
                        .deepseek: ProviderBalanceState(provider: .deepseek, result: dsOK),
                        .opencodeGo: ProviderBalanceState(provider: .opencodeGo, result: ocOK),
                        .commandCode: ProviderBalanceState(provider: .commandCode, result: ccOK),
                        .kimi: ProviderBalanceState(provider: .kimi, failure: .credentialSection("services.moonshot_search 的 api_key 为空")),
                    ],
                    daily: daily
                ),
                now: now
            )
            let mixedTitles = mixed.map(\.title)
            check("Menu.independent.otherStillShown", mixedTitles.contains("余额 ¥65.92 · 低谷 · 半价 · 14:00 转高峰"))
            check("Menu.independent.kimiError", mixedTitles.contains("services.moonshot_search 的 api_key 为空"))
            check("Menu.independent.order", (mixedTitles.firstIndex(of: "services.moonshot_search 的 api_key 为空") ?? 0)
                > (mixedTitles.firstIndex(of: "Kimi") ?? 0))
            // 失败的 provider 显示自己的原因，不会退化成「尚未采集」占位。
            check("Menu.independent.noPlaceholderWhenFailed",
                  mixedTitles.filter { $0 == "余额: ···" }.count == 0)

            // 空凭据文案 + 未采集占位。
            let credEmpty = StatusBarPresenter.renderMenu(
                .init(balances: [.deepseek: ProviderBalanceState(provider: .deepseek, failure: .credentialEmpty)]),
                now: now
            ).map(\.title)
            check("Menu.credEmpty.text", credEmpty.contains("provider \"DeepSeek\" 的 api_key 为空"))
            check("Menu.pending.placeholder", StatusBarPresenter.renderMenu(.init(), now: now).map(\.title).contains("余额: ···"))

            // stale：保留旧值 + 明说「旧值」。
            let stale = StatusBarPresenter.renderMenu(
                .init(balances: [.deepseek: ProviderBalanceState(
                    provider: .deepseek, result: dsOK, failure: .fetch("请求超时 (10 秒)"), isStale: true, capturedAt: now
                )]),
                now: now
            ).map(\.title)
            check("Menu.stale.keepsValue", stale.contains("余额 ¥65.92 · 低谷 · 半价 · 14:00 转高峰"))
            check("Menu.stale.labelsOldValue", stale.contains("⚠ 旧值 · 请求超时 (10 秒)"))

            // 「菜单栏显示 ▸」子菜单：第一项「自动」，之后每个受支持 provider 一个 radio 项，选中带 ✓。
            guard let displayIdx = items.firstIndex(where: { $0.title == "菜单栏显示" }),
                  let displaySub = items[displayIdx].submenu else {
                check("Menu.menuBarSelection.exists", false)
                return finish(&failures)
            }
            check("Menu.menuBarSelection.exists", true)
            check("Menu.menuBarSelection.count", displaySub.count == ProviderID.supported.count + 1)
            check("Menu.menuBarSelection.titles",
                  displaySub.map(\.title) == ["自动（跟随默认模型）", "DeepSeek ✓", "OpenCode Go", "CommandCode", "Kimi"])
            check("Menu.menuBarSelection.actions",
                  displaySub.first?.action == .selectAuto && displaySub.dropFirst().allSatisfy { $0.action == .selectProvider })
            check("Menu.menuBarSelection.represented",
                  displaySub.map(\.representedProvider) == [nil, "deepseek", "opencode-go", "command-code", "kimi"])
            // 选中 OpenCode Go 时 ✓ 跟着走到它自己。
            let ocSelectedItems = StatusBarPresenter.renderMenu(.init(selectedProvider: .opencodeGo), now: now)
            let ocDisplaySub = ocSelectedItems.first { $0.title == "菜单栏显示" }?.submenu
            check("Menu.menuBarSelection.checkMovesToOpencode",
                  ocDisplaySub?.map(\.title) == ["自动（跟随默认模型）", "DeepSeek", "OpenCode Go ✓", "CommandCode", "Kimi"])
            let kimiSelectedItems = StatusBarPresenter.renderMenu(.init(selectedProvider: .kimi), now: now)
            let kimiDisplaySub = kimiSelectedItems.first { $0.title == "菜单栏显示" }?.submenu
            check("Menu.menuBarSelection.checkMovesToKimi",
                  kimiDisplaySub?.map(\.title) == ["自动（跟随默认模型）", "DeepSeek", "OpenCode Go", "CommandCode", "Kimi ✓"])

            // 自动模式：只有「自动」带 ✓，三个 provider 都不带；解析失败时把原因拼进自动项。
            let autoItems = StatusBarPresenter.renderMenu(
                .init(selectedProvider: .opencodeGo, autoEnabled: true), now: now
            )
            let autoSub = autoItems.first { $0.title == "菜单栏显示" }?.submenu
            check("Menu.menuBarSelection.autoChecked", autoSub?.first?.title == "自动（跟随默认模型） ✓")
            check("Menu.menuBarSelection.autoNoProviderCheck",
                  autoSub?.dropFirst().allSatisfy { !$0.title.hasSuffix(" ✓") } == true)
            let autoFailureSub = StatusBarPresenter.renderMenu(
                .init(selectedProvider: .unknown, autoEnabled: true, autoFailure: .unmatched("zenmux")), now: now
            ).first { $0.title == "菜单栏显示" }?.submenu
            check("Menu.menuBarSelection.autoFailureSuffix",
                  autoFailureSub?.first?.title == "自动（跟随默认模型 · 未匹配 \"zenmux\"） ✓")
            let autoMissingSub = StatusBarPresenter.renderMenu(
                .init(selectedProvider: .unknown, autoEnabled: true, autoFailure: .missingDefaultModel), now: now
            ).first { $0.title == "菜单栏显示" }?.submenu
            check("Menu.menuBarSelection.autoMissingSuffix",
                  autoMissingSub?.first?.title == "自动（跟随默认模型 · 未设置 default_model） ✓")
            // 显式模式下即便残留 failure 也不显示（解析失败原因只属于自动模式）。
            let explicitSub = StatusBarPresenter.renderMenu(
                .init(selectedProvider: .deepseek, autoFailure: .unmatched("x")), now: now
            ).first { $0.title == "菜单栏显示" }?.submenu
            check("Menu.menuBarSelection.failureSuffixHiddenWhenExplicit",
                  explicitSub?.first?.title == "自动（跟随默认模型）")
            // 自动解析失败时 section 回落 `ProviderID.supported` 原序。
            check("Menu.menuBarSelection.autoUnresolvedOrder",
                  StatusBarPresenter.renderMenu(
                      .init(selectedProvider: .unknown, autoEnabled: true, autoFailure: .missingDefaultModel), now: now
                  ).map(\.title).filter { providerHeaders.contains($0) } == ProviderID.supported.map(\.displayName))

            // 停用（ADR-0020）：只渲染已启用 section，子菜单同步过滤，用量块不受影响。
            let disabledMenu = StatusBarPresenter.renderMenu(
                .init(selectedProvider: .deepseek, enabledProviders: [.deepseek, .kimi], daily: daily),
                now: now
            )
            let disabledTitles = disabledMenu.map(\.title)
            check("Menu.disabled.hidesSections",
                  disabledTitles.filter { providerHeaders.contains($0) } == ["DeepSeek", "Kimi"])
            check("Menu.disabled.keepsUsage",
                  disabledTitles.contains { $0.hasPrefix("今日 · 请求 137") })
            check("Menu.disabled.submenuFiltered",
                  disabledMenu.first { $0.title == "菜单栏显示" }?.submenu?.map(\.title)
                  == ["自动（跟随默认模型）", "DeepSeek ✓", "Kimi"])
            check("Menu.disabled.submenuActionsKept",
                  disabledMenu.first { $0.title == "菜单栏显示" }?.submenu?.dropFirst().allSatisfy {
                      $0.action == .selectProvider
                  } == true)
            // 停用 OpenCode Go 时，它段末的「更换 session 标识」也一并消失。
            check("Menu.disabled.hidesSessionRotation",
                  !disabledTitles.contains { $0.hasPrefix("更换 OpenCode Go session 标识") })

            // 全停用：一行说明替代所有 section，用量块照旧；子菜单只剩「自动」。
            let allDisabledMenu = StatusBarPresenter.renderMenu(.init(enabledProviders: [], daily: daily), now: now)
            check("Menu.disabledAll.hint",
                  allDisabledMenu.map(\.title).contains("所有 provider 已停用，可在偏好设置中启用"))
            check("Menu.disabledAll.noSections",
                  !allDisabledMenu.map(\.title).contains { providerHeaders.contains($0) })
            check("Menu.disabledAll.keepsUsage",
                  allDisabledMenu.map(\.title).contains { $0.hasPrefix("今日 · 请求 137") })
            check("Menu.disabledAll.submenuOnlyAuto",
                  allDisabledMenu.first { $0.title == "菜单栏显示" }?.submenu?.map(\.title)
                  == ["自动（跟随默认模型）"])
            check("Menu.disabledAll.noLeadingSeparator",
                  allDisabledMenu.first?.title == "所有 provider 已停用，可在偏好设置中启用")

            // 自动解析到停用项：自动项后缀给出具体原因（不是「未匹配」）。
            let autoDisabledMenu = StatusBarPresenter.renderMenu(
                .init(selectedProvider: .unknown, enabledProviders: [.deepseek],
                      autoEnabled: true, autoFailure: .disabledProvider(.kimi)),
                now: now
            )
            check("Menu.autoDisabled.suffix",
                  autoDisabledMenu.first { $0.title == "菜单栏显示" }?.submenu?.first?.title
                  == "自动（跟随默认模型 · \"Kimi\" 已停用） ✓")

            // Caffeinate 子菜单 + 倒计时行 + 取消守护。
            let caffSub = items.first { $0.title == "阻止系统休眠" }?.submenu
            check("Menu.caffeinate.submenu", caffSub?.map(\.title) == ["30 分钟", "60 分钟", "120 分钟"])
            check("Menu.caffeinate.buckets", caffSub?.map(\.representedBucket) == [30, 60, 120])
            check("Menu.caffeinate.noHeaderWithoutSession", !items.contains { $0.tickable })
            check("Menu.caffeinate.noCancelWithoutSession", !items.contains { $0.action == .caffeinateCancel })
            check("Menu.countdown.notLive", StatusBarPresenter.hasLiveCountdown(items) == false)

            let session = CaffeinateSession(bucket: .sixtyMinutes, startedAt: now, endAt: now.addingTimeInterval(3600))
            let activeItems = StatusBarPresenter.renderMenu(.init(caffeinateSession: session), now: now)
            check("Menu.caffeinate.header", activeItems.contains { $0.title == "☕️ 阻止休眠 · 还剩 60m" && $0.tickable })
            check("Menu.caffeinate.checkedBucket", activeItems.first { $0.title == "阻止系统休眠" }?.submenu?.map(\.title).contains("60 分钟 ✓") == true)
            check("Menu.caffeinate.cancel", activeItems.contains { $0.action == .caffeinateCancel })
            check("Menu.countdown.liveOnlyWithSession", StatusBarPresenter.hasLiveCountdown(activeItems))

            // 底部动作与分隔线。
            check("Menu.actions.settings", items.contains { $0.action == .showSettings && $0.key == "," })
            check("Menu.actions.refresh", items.contains { $0.action == .forceRefresh && $0.key == "r" })
            check("Menu.actions.quitLast", items.last?.action == .quit && items.last?.key == "q")
            check("Menu.hasSepArators", items.contains { $0.title.isEmpty && $0.action == nil && $0.submenu == nil && $0.usageBar == nil })
            check("Menu.usageErrorWhenNoDaily",
                  StatusBarPresenter.renderMenu(.init(lastDailyError: "扫描失败"), now: now).map(\.title).contains("用量: 扫描失败"))
        }

        // MARK: - RefreshController：tick 驱动的状态迁移

        do {
            let daily = DailyUsageSnapshot(
                today: TokenStats(inputTokens: 100, outputTokens: 50, cacheReadTokens: 200),
                capturedAt: now
            )
            let dsOK = BalanceResult(provider: .deepseek, balance: 65.92, currency: .cny, isAvailable: true)
            let kimiOK = BalanceResult(provider: .kimi, balance: 49.58894, currency: .cny, isAvailable: true)

            let dsCapture = ProviderCapture(result: dsOK)
            let kimiCapture = ProviderCapture(result: kimiOK)

            let balanceSource = FakeBalanceSource(next: BalanceCapture(
                perProvider: [.deepseek: dsCapture, .kimi: kimiCapture],
                configMissing: false, defaultModel: "Kimi/k3", capturedAt: now
            ))
            let dailySource = FakeDailyUsageSource(next: (daily, nil))
            let state = AppState()
            let rc = RefreshController(balanceSource: balanceSource, dailySource: dailySource, state: state)

            sync { await rc.tick() }
            check("Refresh.tick.balanceCalls", balanceSource.callCount == 1)
            check("Refresh.tick.dailyCalls", dailySource.callCount == 1)
            check("Refresh.tick.deepseek", state.balance(for: .deepseek).result?.balance == 65.92)
            check("Refresh.tick.kimi", state.balance(for: .kimi).result?.balance == 49.58894)
            check("Refresh.tick.daily", state.daily?.today.inputTokens == 100)
            check("Refresh.tick.noConfigMissing", state.configMissing == false)
            check("Refresh.tick.selectedProviderUnchanged", state.selectedProvider == .deepseek)

            // config.toml 不可读 → 全局降级，两个都失败，但**不切换菜单栏 provider**。
            balanceSource.next = .allFailed(.configUnreadable("未找到 /x/config.toml"), now: now)
            sync { await rc.tick() }
            check("Refresh.configMissing.flag", state.configMissing == true)
            check("Refresh.configMissing.deepseek", state.balance(for: .deepseek).failure == .configUnreadable("未找到 /x/config.toml"))
            check("Refresh.configMissing.kimi", state.balance(for: .kimi).failure?.statusBarTag == "配置")
            check("Refresh.configMissing.noAutoSwitch", state.selectedProvider == .deepseek)
            // 旧值被保留并标 stale（配置读不到时仍能看到最后一次的钱，但文案说明是旧值）。
            check("Refresh.configMissing.keepsStaleValue", state.balance(for: .deepseek).result?.balance == 65.92
                && state.balance(for: .deepseek).isStale)

            // 安装新值：失败不污染另一个 provider。
            balanceSource.next = BalanceCapture(
                perProvider: [
                    .deepseek: ProviderCapture(failure: .credentialEmpty),
                    .kimi: ProviderCapture(result: BalanceResult(provider: .kimi, balance: 42, currency: .cny)),
                ],
                configMissing: false, defaultModel: nil, capturedAt: now
            )
            sync { await rc.tick() }
            check("Refresh.independent.deepseekFailure", state.balance(for: .deepseek).failure == .credentialEmpty)
            check("Refresh.independent.kimiUpdated", state.balance(for: .kimi).result?.balance == 42)
            check("Refresh.independent.kimiNoFailure", state.balance(for: .kimi).failure == nil)
            check("Refresh.independent.configRecovered", state.configMissing == false)

            // 缺键 = providerMissing（防御性）。
            balanceSource.next = BalanceCapture(
                perProvider: [.deepseek: dsCapture],
                configMissing: false, defaultModel: nil, capturedAt: now
            )
            sync { await rc.tick() }
            check("Refresh.missingKey.kimi", state.balance(for: .kimi).failure == .providerMissing)
            check("Refresh.missingKey.deepseek", state.balance(for: .deepseek).result?.balance == 65.92)

            // 用户切换菜单栏 provider：tick 不会把它改回去。
            state.setSelectedProvider(.kimi)
            balanceSource.next = BalanceCapture(
                perProvider: [.deepseek: dsCapture, .kimi: ProviderCapture(failure: .fetch("请求超时 (10 秒)"))],
                configMissing: false, defaultModel: nil, capturedAt: now
            )
            sync { await rc.tick() }
            check("Refresh.userChoicePreserved", state.selectedProvider == .kimi)
            check("Refresh.userChoice.stale", state.balance(for: .kimi).isStale)
            check("Refresh.userChoice.otherUnaffected", state.balance(for: .deepseek).result?.balance == 65.92)

            // reader / aggregator 异常走 lastDailyError，不影响余额。
            dailySource.next = (nil, .scanError("扫描失败"))
            balanceSource.next = BalanceCapture(perProvider: [.deepseek: dsCapture, .kimi: kimiCapture],
                                                configMissing: false, defaultModel: nil, capturedAt: now)
            sync { await rc.tick() }
            check("Refresh.dailyError", state.lastDailyError == "扫描失败")
            check("Refresh.dailyError.keepsBalance", state.balance(for: .deepseek).result?.balance == 65.92)
            dailySource.next = (daily, nil)
            sync { await rc.refreshDaily() }
            check("Refresh.dailyErrorCleared", state.lastDailyError == nil && state.daily != nil)

            // refreshBalance 只走余额管线。
            let dailyCallsBefore = dailySource.callCount
            sync { await rc.refreshBalance() }
            check("Refresh.refreshBalance.doesNotTouchDaily", dailySource.callCount == dailyCallsBefore)
        }

        // MARK: - RefreshController：「自动」模式跟随 default_model（ADR-0013）

        do {
            let dsOK = BalanceResult(provider: .deepseek, balance: 65.92, currency: .cny, isAvailable: true)
            let ocOK = BalanceResult(provider: .opencodeGo, balance: 16, currency: .percent, usedPercent: 16)
            func capture(_ model: String?) -> BalanceCapture {
                BalanceCapture(
                    perProvider: [
                        .deepseek: ProviderCapture(result: dsOK),
                        .opencodeGo: ProviderCapture(result: ocOK),
                        .kimi: ProviderCapture(failure: .credentialEmpty),
                    ],
                    configMissing: false, defaultModel: model, capturedAt: now
                )
            }
            let source = FakeBalanceSource(next: capture("DeepSeek/x"))
            let state = AppState()
            let rc = RefreshController(balanceSource: source, dailySource: FakeDailyUsageSource(), state: state)

            // 自动关闭：tick 不碰显式选择（既有不变量）。
            sync { await rc.tick() }
            check("Auto.off.keepsExplicit", state.selectedProvider == .deepseek && state.autoEnabled == false)

            // 开启自动：立即按最近一次可读的 default_model 解析，不必等下一个 tick。
            sync { await rc.enableAuto() }
            check("Auto.enable.resolvesImmediately", state.selectedProvider == .deepseek && state.autoEnabled)
            check("Auto.enable.noFailure", state.autoFailure == nil)

            // default_model 变化 → 下一 tick 跟着换。
            source.next = capture("OpenCode Go/x")
            sync { await rc.tick() }
            check("Auto.followsDefaultModel", state.selectedProvider == .opencodeGo)
            check("Auto.failureCleared", state.autoFailure == nil)

            // 解析出的 provider 抓取失败 → 留在它上面，不换源（ADR-0005）。
            source.next = BalanceCapture(
                perProvider: [
                    .deepseek: ProviderCapture(result: dsOK),
                    .opencodeGo: ProviderCapture(failure: .fetch("请求超时 (10 秒)")),
                ],
                configMissing: false, defaultModel: "OpenCode Go/x", capturedAt: now
            )
            sync { await rc.tick() }
            check("Auto.fetchFailureNoSwitch", state.selectedProvider == .opencodeGo)
            check("Auto.fetchFailureShowsFailure",
                  state.balance(for: .opencodeGo).failure == .fetch("请求超时 (10 秒)"))

            // 解析失败 → `.unknown` + 原因（菜单栏据此渲染 `⚠︎模型`）。
            source.next = capture("zenmux/foo")
            sync { await rc.tick() }
            check("Auto.unmatchedProvider", state.selectedProvider == .unknown)
            check("Auto.unmatchedFailure", state.autoFailure == .unmatched("zenmux"))

            // 恢复：解析成功即清空失败原因并换回该 provider。
            source.next = capture("Kimi/k3")
            sync { await rc.tick() }
            check("Auto.recovers", state.selectedProvider == .kimi && state.autoFailure == nil)

            // configMissing 的 tick 不改解析结果（此刻菜单栏由 `?kimi` 分支渲染）。
            source.next = .allFailed(.configUnreadable("未找到 /x/config.toml"), now: now)
            sync { await rc.tick() }
            check("Auto.configMissingKeepsSelection", state.selectedProvider == .kimi)
            check("Auto.configMissingKeepsFailureNil", state.autoFailure == nil)

            // 显式选择即退出自动，后续 tick 不再改写。
            sync { await rc.selectProvider(.deepseek) }
            check("Auto.explicitTurnsOff", state.autoEnabled == false)
            source.next = capture("Kimi/k3")
            sync { await rc.tick() }
            check("Auto.explicitStays", state.selectedProvider == .deepseek)
        }

        // MARK: - RefreshController：provider 停用（ADR-0020）

        do {
            let dsOK = BalanceResult(provider: .deepseek, balance: 65.92, currency: .cny, isAvailable: true)
            let ocOK = BalanceResult(provider: .opencodeGo, balance: 16, currency: .percent, usedPercent: 16)
            let kimiOK = BalanceResult(provider: .kimi, balance: 49.59, currency: .cny, isAvailable: true)
            func capture(_ model: String? = nil) -> BalanceCapture {
                BalanceCapture(
                    perProvider: [
                        .deepseek: ProviderCapture(result: dsOK),
                        .opencodeGo: ProviderCapture(result: ocOK),
                        .kimi: ProviderCapture(result: kimiOK),
                    ],
                    configMissing: false, defaultModel: model, capturedAt: now
                )
            }
            let source = FakeBalanceSource(next: capture())
            let state = AppState()
            let rc = RefreshController(balanceSource: source, dailySource: FakeDailyUsageSource(), state: state)
            var persisted: [ProviderID] = []
            rc.onSelectionChanged = { persisted.append($0) }

            sync { await rc.tick() }
            check("Disable.initialAllEnabled", state.enabledProviders == ProviderID.supported)

            // 停用当前展示项 → 改选第一个仍启用项并持久化；停用项的余额状态立即丢弃。
            MainActor.assumeIsolated {
                rc.updateEnabledProviders([.opencodeGo, .commandCode, .kimi])
            }
            check("Disable.selectedMovesToFirstEnabled", state.selectedProvider == .opencodeGo)
            check("Disable.persistedSelection", persisted.last == .opencodeGo)
            check("Disable.dropsDisabledBalance", state.balances[.deepseek] == nil)
            check("Disable.keepsEnabledBalance", state.balances[.kimi]?.result?.balance == 49.59)

            // 下一 tick 只把已启用集合交给 Source。
            sync { await rc.tick() }
            check("Disable.captureUsesEnabled",
                  source.lastEnabledProviders == [.opencodeGo, .commandCode, .kimi])

            // tick 途中被停用的 provider：即使回包里带着它，落地时也不能复活。
            source.next = capture()
            MainActor.assumeIsolated {
                rc.updateEnabledProviders([.deepseek, .kimi])
            }
            sync { await rc.tick() }
            check("Disable.inflightDropped",
                  state.balances[.opencodeGo] == nil && state.balances[.deepseek] != nil)

            // 全部停用：状态清空，标题 `—`。
            MainActor.assumeIsolated { rc.updateEnabledProviders([]) }
            check("Disable.allOff", state.enabledProviders.isEmpty && state.balances.isEmpty)
            check("Disable.allOff.title",
                  StatusBarPresenter.renderTitle(
                      .init(selectedProvider: state.selectedProvider,
                            enabledProviders: state.enabledProviders,
                            balances: state.balances)
                  ).string == "\u{2009}\u{2009}—")

            // 重新启用：立即抓一次余额（不等下个 tick），并改选刚启用的那个。
            let callsBefore = source.callCount
            MainActor.assumeIsolated { rc.updateEnabledProviders([.kimi]) }
            let deadline = Date().addingTimeInterval(1)
            while source.callCount == callsBefore && Date() < deadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
            check("Disable.reenable.fetchesImmediately", source.callCount > callsBefore)
            check("Disable.reenable.selectsNewlyEnabled", state.selectedProvider == .kimi)
            check("Disable.reenable.persisted", persisted.last == .kimi)

            // 自动模式：解析到停用项 → `.unknown` + `.disabledProvider`，重新启用即恢复。
            let autoSource = FakeBalanceSource(next: capture("Kimi/k3"))
            let autoState = AppState()
            let autoRC = RefreshController(
                balanceSource: autoSource, dailySource: FakeDailyUsageSource(), state: autoState
            )
            sync { await autoRC.tick() }
            sync { await autoRC.enableAuto() }
            check("Disable.auto.resolvesKimi", autoState.selectedProvider == .kimi && autoState.autoFailure == nil)
            MainActor.assumeIsolated {
                autoRC.updateEnabledProviders([.deepseek, .opencodeGo, .commandCode])
            }
            check("Disable.auto.disabledFailure", autoState.autoFailure == .disabledProvider(.kimi))
            check("Disable.auto.disabledSelection", autoState.selectedProvider == .unknown)
            check("Disable.auto.disabledTitle",
                  StatusBarPresenter.renderTitle(
                      .init(selectedProvider: autoState.selectedProvider,
                            enabledProviders: autoState.enabledProviders,
                            balances: autoState.balances,
                            autoEnabled: autoState.autoEnabled,
                            autoFailure: autoState.autoFailure)
                  ).string == "\u{2009}\u{2009}⚠︎停用")
            MainActor.assumeIsolated { autoRC.updateEnabledProviders(ProviderID.supported) }
            check("Disable.auto.recovers",
                  autoState.selectedProvider == .kimi && autoState.autoFailure == nil)
        }

        // MARK: - SleepGuard（FakeIOPMAssertionAdapter + RecordingSessionExpiryTimer）

        MainActor.assumeIsolated {
            do {
                let state = AppState()
                let adapter = FakeIOPMAssertionAdapter()
                let expiry = RecordingSessionExpiryTimer()
                let sleepGuard = SleepGuard(state: state, adapter: adapter, expiry: expiry)
                let session = sleepGuard.start(bucket: .sixtyMinutes)
                check("SleepGuard.start.active", sleepGuard.isActive)
                check("SleepGuard.start.stateSession", state.caffeinateSession?.bucket == .sixtyMinutes)
                check("SleepGuard.start.schedulesExpiryAtEnd", expiry.scheduledAt == session.endAt)
                check("SleepGuard.start.acquiredOnce", adapter.acquired.count == 1)
                check("SleepGuard.start.duration", abs(session.endAt.timeIntervalSince(session.startedAt) - 3600) < 1e-6)
            }
            do {
                // 到期：一次唤醒即释放，不依赖任何周期性 ticker。
                let state = AppState()
                let adapter = FakeIOPMAssertionAdapter()
                let expiry = RecordingSessionExpiryTimer()
                var clock = Date()
                let sleepGuard = SleepGuard(state: state, adapter: adapter, expiry: expiry, now: { clock })
                let session = sleepGuard.start(bucket: .thirtyMinutes)
                clock = session.endAt.addingTimeInterval(1)
                expiry.fire()
                check("SleepGuard.expiry.releases", adapter.released.count == 1)
                check("SleepGuard.expiry.inactive", sleepGuard.isActive == false)
                check("SleepGuard.expiry.stateClear", state.caffeinateSession == nil)
            }
            do {
                // 提前触发（时钟回拨）不误释放：按剩余时间重排。
                let state = AppState()
                let adapter = FakeIOPMAssertionAdapter()
                let expiry = RecordingSessionExpiryTimer()
                let clock = Date()
                let sleepGuard = SleepGuard(state: state, adapter: adapter, expiry: expiry, now: { clock })
                let session = sleepGuard.start(bucket: .thirtyMinutes)
                expiry.fire()
                check("SleepGuard.earlyFire.keepsSession", sleepGuard.isActive && state.caffeinateSession != nil)
                check("SleepGuard.earlyFire.reschedules", expiry.scheduleCount == 2 && expiry.scheduledAt == session.endAt)
                check("SleepGuard.earlyFire.noRelease", adapter.released.isEmpty)
            }
            do {
                let state = AppState()
                let adapter = FakeIOPMAssertionAdapter()
                let expiry = RecordingSessionExpiryTimer()
                let sleepGuard = SleepGuard(state: state, adapter: adapter, expiry: expiry)
                _ = sleepGuard.start(bucket: .thirtyMinutes)
                sleepGuard.cancel()
                check("SleepGuard.cancel.inactive", sleepGuard.isActive == false)
                check("SleepGuard.cancel.stateClear", state.caffeinateSession == nil)
                check("SleepGuard.cancel.noPendingExpiry", expiry.scheduledAt == nil)
                check("SleepGuard.cancel.released", adapter.released.count == 1)
            }
            do {
                // acquire 失败：不持有 assertion、不暴露 session、也不留下任何排程。
                let state = AppState()
                let adapter = FakeIOPMAssertionAdapter()
                adapter.failNext = true
                let expiry = RecordingSessionExpiryTimer()
                let sleepGuard = SleepGuard(state: state, adapter: adapter, expiry: expiry)
                _ = sleepGuard.start(bucket: .sixtyMinutes)
                check("SleepGuard.acquireFail.inactive", sleepGuard.isActive == false)
                check("SleepGuard.acquireFail.stateClear", state.caffeinateSession == nil)
                check("SleepGuard.acquireFail.noSchedule", expiry.scheduleCount == 0)
                check("SleepGuard.acquireFail.noRelease", adapter.released.isEmpty)
            }
            do {
                // 覆盖到新档位：释放旧 assertion 并按新 endAt 重排。
                let state = AppState()
                let adapter = FakeIOPMAssertionAdapter()
                let expiry = RecordingSessionExpiryTimer()
                let sleepGuard = SleepGuard(state: state, adapter: adapter, expiry: expiry)
                _ = sleepGuard.start(bucket: .thirtyMinutes)
                let firstPair = adapter.acquired.last!
                let second = sleepGuard.start(bucket: .oneTwentyMinutes)
                check("SleepGuard.restart.released", adapter.released.contains { $0.system == firstPair.system })
                check("SleepGuard.restart.acquiredTwice", adapter.acquired.count == 2)
                check("SleepGuard.restart.bucket", state.caffeinateSession?.bucket == .oneTwentyMinutes)
                check("SleepGuard.restart.reschedules", expiry.scheduleCount == 2 && expiry.scheduledAt == second.endAt)
            }
        }

        // MARK: - SessionCleanup（策略 / 大小格式化 / 文案）

        do {
            let nowMs = Int64(now.timeIntervalSince1970 * 1000)
            let dayMs: Int64 = 86_400_000
            let policy = RetentionPolicy(keepCount: 3, retentionDays: 7)

            func verdict(rank: Int, ageMs: Int64, _ policy: RetentionPolicy = policy) -> CleanupVerdict {
                SessionCleanup.verdict(rank: rank, updatedAtMs: nowMs - ageMs, nowMs: nowMs, policy: policy)
            }
            func days(_ n: Double) -> Int64 { Int64(n * Double(dayMs)) }

            // 合取策略：名额内 / 30 分钟内 / 天数内 → 保留，三条都过才删。
            check("Cleanup.policy.keepCount.newest", verdict(rank: 0, ageMs: days(100)) == .keepInKeepCount)
            check("Cleanup.policy.keepCount.lastSlot", verdict(rank: 2, ageMs: days(100)) == .keepInKeepCount)
            check("Cleanup.policy.keepCount.outOfSlot", verdict(rank: 3, ageMs: days(100)) == .delete)
            check("Cleanup.policy.protect.inside", verdict(rank: 9, ageMs: 30 * 60_000 - 1) == .keepRecentlyActive)
            // 30 分钟保护窗口的边界要用「不限天数」的策略才看得见（否则会落到保留天数内）。
            check("Cleanup.policy.protect.boundary",
                  verdict(rank: 9, ageMs: 30 * 60_000, RetentionPolicy(keepCount: 1, retentionDays: 0)) == .delete)
            check("Cleanup.policy.days.inside", verdict(rank: 9, ageMs: days(6.9)) == .keepWithinRetentionDays)
            check("Cleanup.policy.days.boundary", verdict(rank: 9, ageMs: days(7)) == .delete)
            check("Cleanup.policy.days.beyond", verdict(rank: 9, ageMs: days(7.1)) == .delete)
            // 时钟异常（updatedAt 在未来）不删。
            check("Cleanup.policy.futureStamp", verdict(rank: 9, ageMs: -days(1)) == .keepRecentlyActive)

            check("Cleanup.policy.defaults", RetentionPolicy.default == RetentionPolicy(keepCount: 3, retentionDays: 7))
            check("Cleanup.policy.protectMinutes", RetentionPolicy.protectMinutes == 30)
            check("Cleanup.policy.keepCountZeroAllowed", RetentionPolicy(keepCount: 0).keepCount == 0)
            check("Cleanup.policy.keepCountNegative", RetentionPolicy(keepCount: -5).keepCount == 0)
            check("Cleanup.policy.daysNegative", RetentionPolicy(retentionDays: -1).retentionDays == 0)
            // keepCount = 0：名额门槛消失，但 30 分钟保护与保留天数仍然生效。
            let zeroKeep = RetentionPolicy(keepCount: 0, retentionDays: 7)
            check("Cleanup.policy.zeroKeepDeletesOldest",
                  SessionCleanup.verdict(rank: 0, updatedAtMs: nowMs - days(100), nowMs: nowMs, policy: zeroKeep) == .delete)
            check("Cleanup.policy.zeroKeepStillProtectsRecent",
                  SessionCleanup.verdict(rank: 0, updatedAtMs: nowMs - 60_000, nowMs: nowMs, policy: zeroKeep) == .keepRecentlyActive)
            check("Cleanup.policy.zeroKeepStillHonorsDays",
                  SessionCleanup.verdict(rank: 0, updatedAtMs: nowMs - days(3), nowMs: nowMs, policy: zeroKeep) == .keepWithinRetentionDays)
            // retentionDays = 0 → 不限天数：老 session 照删。
            let unlimited = RetentionPolicy(keepCount: 1, retentionDays: 0)
            check("Cleanup.policy.unlimitedDeletesOld",
                  SessionCleanup.verdict(rank: 1, updatedAtMs: nowMs - days(400), nowMs: nowMs, policy: unlimited) == .delete)
            check("Cleanup.policy.unlimitedKeepsRecent",
                  SessionCleanup.verdict(rank: 1, updatedAtMs: nowMs - 60_000, nowMs: nowMs, policy: unlimited) == .keepRecentlyActive)

            // humanBytes：B 无小数，其余 1 位小数（对齐脚本 human() 语义）。
            check("Cleanup.bytes.zero", CleanupPresenter.humanBytes(0) == "0 B")
            check("Cleanup.bytes.1023", CleanupPresenter.humanBytes(1023) == "1023 B")
            check("Cleanup.bytes.1024", CleanupPresenter.humanBytes(1024) == "1.0 KB")
            check("Cleanup.bytes.kiloFloor", CleanupPresenter.humanBytes(1024 * 1024 - 1) == "1024.0 KB")
            check("Cleanup.bytes.mega", CleanupPresenter.humanBytes(1024 * 1024) == "1.0 MB")
            check("Cleanup.bytes.20.7MB", CleanupPresenter.humanBytes(21_700_000) == "20.7 MB")
            check("Cleanup.bytes.giga", CleanupPresenter.humanBytes(1024 * 1024 * 1024) == "1.0 GB")
            check("Cleanup.bytes.tera", CleanupPresenter.humanBytes(1024 * 1024 * 1024 * 1024) == "1.0 TB")
            check("Cleanup.bytes.hugeTera", CleanupPresenter.humanBytes(2000 * 1024 * 1024 * 1024 * 1024) == "2000.0 TB")

            check("Cleanup.shortId", CleanupPresenter.shortSessionId("session_10b4773e-4a3c-4158-893d-5e6a80273c84") == "session_10b4773e")
            check("Cleanup.shortId.short", CleanupPresenter.shortSessionId("session_abc") == "session_abc")
            check("Cleanup.shortId.other", CleanupPresenter.shortSessionId("not-a-session-id") == "not-a-session-id")

            check("Cleanup.shortAttachmentId",
                  CleanupPresenter.shortAttachmentId("f_529749aa-8d5d-42c1-8820-a0e01e632d8a") == "f_529749aa")
            check("Cleanup.shortAttachmentId.other", CleanupPresenter.shortAttachmentId("abc") == "abc")
        }

        // MARK: - CleanupPresenter（预览 / 诊断 / 完成文案）

        do {
            let nowMs = Int64(now.timeIntervalSince1970 * 1000)
            let dayMs: Int64 = 86_400_000
            let policy = RetentionPolicy(keepCount: 3, retentionDays: 7)

            let doomed = ChatSessionRecord(
                id: "session_10b4773e-4a3c-4158-893d-5e6a80273c84",
                directory: URL(fileURLWithPath: "/tmp/session_10b4773e"),
                workspace: "/Users/alfred/play",
                updatedAtMs: nowMs - Int64(8.3 * Double(dayMs)),
                byteSize: 21_700_000
            )
            let kept = ChatSessionRecord(
                id: "session_kept0000",
                directory: URL(fileURLWithPath: "/tmp/session_kept0000"),
                workspace: "/Users/alfred/play",
                updatedAtMs: nowMs,
                byteSize: 100
            )
            let group = WorkspaceGroup(workspace: "/Users/alfred/play", items: [
                CleanupPlanItem(record: kept, verdict: .keepInKeepCount),
                CleanupPlanItem(record: doomed, verdict: .delete),
            ])
            let sixtyTwoPointSixMB = Int((62.6 * 1024 * 1024).rounded())
            let plan = CleanupPlan(
                groups: [group],
                orphanEventJournals: [],
                fileHistoryZombieIds: [],
                totalSessionCount: 19,
                totalBytes: sixtyTwoPointSixMB,
                oldestAgeDays: 1.8,
                deletionCount: 1,
                reclaimableBytes: 21_700_000
            )

            let preview = CleanupPresenter.previewContent(
                plan: plan, policy: policy, now: now, desktopRunning: false
            )
            check("Cleanup.preview.title", preview.title == "清理 session 文件")
            check("Cleanup.preview.summary", preview.info == "将删除 1 个 session，释放 20.7 MB；保留 18 个。")
            check("Cleanup.preview.confirmable", preview.confirmable)
            check("Cleanup.preview.groupHeaderAndRow",
                  preview.detail == "── /Users/alfred/play（1 个 · 20.7 MB）\n[将删除] 8.3 天前 · 20.7 MB · session_10b4773e")
            check("Cleanup.preview.keptNotListed", preview.detail?.contains("session_kept0000") == false)
            check("Cleanup.preview.noWarningWhenIdle", !preview.info.contains("⚠"))

            let warned = CleanupPresenter.previewContent(
                plan: plan, policy: policy, now: now, desktopRunning: true
            )
            check("Cleanup.preview.runningWarning",
                  warned.info == preview.info + "\n" + CleanupPresenter.runningWarning())
            check("Cleanup.preview.runningStillConfirmable", warned.confirmable)
            check("Cleanup.preview.runningWarningText", CleanupPresenter.runningWarning().contains("Kimi Code"))

            // 0 删除：不显示「无需清理」这种空话，给策略 + 现存规模 + 最老年龄的诊断，且只给一个「好」。
            let noDeletion = CleanupPlan(
                groups: [WorkspaceGroup(workspace: "/Users/alfred/play", items: [
                    CleanupPlanItem(record: kept, verdict: .keepInKeepCount),
                ])],
                orphanEventJournals: [],
                fileHistoryZombieIds: [],
                totalSessionCount: 19,
                totalBytes: sixtyTwoPointSixMB,
                oldestAgeDays: 1.8,
                deletionCount: 0,
                reclaimableBytes: 0
            )
            let diagnostic = CleanupPresenter.previewContent(
                plan: noDeletion, policy: policy, now: now, desktopRunning: false
            )
            check("Cleanup.preview.noDeletionText",
                  diagnostic.info == "按当前策略（每工作区保留 3 个 / 早于 7 天）没有可清理的 session。"
                      + "现存 19 个，共 62.6 MB，最老的 1.8 天。")
            check("Cleanup.preview.noDeletionHasCounts",
                  diagnostic.info.contains("现存 19 个") && diagnostic.info.contains("最老的 1.8 天"))
            check("Cleanup.preview.noDeletionSingleButton", diagnostic.confirmable == false && diagnostic.detail == nil)
            check("Cleanup.preview.policyLabel", CleanupPresenter.policyLabel(policy) == "每工作区保留 3 个 / 早于 7 天")
            check("Cleanup.preview.policyLabel.unlimited",
                  CleanupPresenter.policyLabel(RetentionPolicy(keepCount: 1, retentionDays: 0)) == "每工作区保留 1 个 / 不限天数")
            check("Cleanup.preview.policyLabel.zero",
                  CleanupPresenter.policyLabel(RetentionPolicy(keepCount: 0, retentionDays: 7)) == "每工作区不保留 / 早于 7 天")

            // 空 home（一个 session 都没有）也要说清「没找到任何 session」。
            let emptyHome = CleanupPlan(
                groups: [], orphanEventJournals: [], fileHistoryZombieIds: [],
                totalSessionCount: 0, totalBytes: 0, oldestAgeDays: 0, deletionCount: 0, reclaimableBytes: 0
            )
            let emptyContent = CleanupPresenter.previewContent(
                plan: emptyHome, policy: policy, now: now, desktopRunning: false
            )
            check("Cleanup.preview.emptyHome", emptyContent.info.hasSuffix("未找到任何 session。"))

            // 只有空工作区、没有 session 可删：仍然是可确认弹窗，并单独列出工作区。
            let workspaceOnly = CleanupPlan(
                groups: [],
                orphanEventJournals: [],
                fileHistoryZombieIds: [],
                totalSessionCount: 0,
                totalBytes: 0,
                oldestAgeDays: 0,
                deletionCount: 0,
                reclaimableBytes: 0,
                workspaceRemovals: [
                    WorkspaceRemoval(id: "wd_empty_1", root: "/Users/alfred/empty", name: "empty",
                                     aliasIds: ["wd_empty_1"], rootExists: true),
                    WorkspaceRemoval(id: "wd_gone_2", root: "/Users/alfred/gone", name: "gone",
                                     aliasIds: ["wd_gone_2"], rootExists: false),
                ],
                staleBucketIds: ["wd_stale_3"]
            )
            let workspacePreview = CleanupPresenter.previewContent(
                plan: workspaceOnly, policy: policy, now: now, desktopRunning: false
            )
            check("Cleanup.preview.workspaceOnlyConfirmable", workspacePreview.confirmable)
            check("Cleanup.preview.workspaceOnlySummary",
                  workspacePreview.info.contains("没有可删除的 session")
                      && workspacePreview.info.contains("将移除 2 个空工作区")
                      && workspacePreview.info.contains("将清理 1 个已移除工作区的空目录"))
            check("Cleanup.preview.workspaceListing",
                  workspacePreview.detail?.contains("── 空工作区（2 个）") == true
                      && workspacePreview.detail?.contains("[将移除] /Users/alfred/empty") == true
                      && workspacePreview.detail?.contains("/Users/alfred/gone（目录已不存在）") == true
                      && workspacePreview.detail?.contains("[将清理] wd_stale_3") == true)
            let workspaceSkipped = CleanupPresenter.previewContent(
                plan: workspaceOnly, policy: policy, now: now, desktopRunning: true
            )
            check("Cleanup.preview.workspaceSkippedSummary",
                  workspaceSkipped.info.contains("本次跳过")
                      && workspaceSkipped.info.contains("有 2 个空工作区可移除"))
            check("Cleanup.preview.workspaceSkippedListing",
                  workspaceSkipped.detail?.contains("[本次跳过] /Users/alfred/empty") == true)
            let issuePlan = CleanupPlan(
                groups: [], orphanEventJournals: [], fileHistoryZombieIds: [],
                totalSessionCount: 0, totalBytes: 0, oldestAgeDays: 0,
                deletionCount: 0, reclaimableBytes: 0,
                workspaceCatalogIssue: "projects.json 无法解析"
            )
            check("Cleanup.preview.catalogIssue",
                  CleanupPresenter.previewContent(plan: issuePlan, policy: policy, now: now, desktopRunning: false)
                      .info.contains("工作区注册表读取失败"))

            // 附件：只有附件可回收时也是可确认弹窗；单独一节、带原名与短 id。
            let attachmentA = AttachmentRecord(
                id: "f_529749aa-8d5d-42c1-8820-a0e01e632d8a",
                file: URL(fileURLWithPath: "/tmp/f_529749aa"),
                name: "IMG_20261012_174041.heic",
                byteSize: 11_700_654,
                createdAtMs: nowMs - 40 * 60_000
            )
            let attachmentB = AttachmentRecord(
                id: "f_9f57909d-7600-402f-b68d-603c0d7fbea0",
                file: URL(fileURLWithPath: "/tmp/f_9f57909d"),
                name: nil,
                byteSize: 1024,
                createdAtMs: nowMs - 90 * 60_000
            )
            let attachmentOnly = CleanupPlan(
                groups: [], orphanEventJournals: [], fileHistoryZombieIds: [],
                totalSessionCount: 0, totalBytes: 0, oldestAgeDays: 0,
                deletionCount: 0, reclaimableBytes: 0,
                attachmentDeletions: [attachmentA, attachmentB],
                attachmentTotalCount: 2,
                attachmentTotalBytes: 11_701_678
            )
            let attachmentPreview = CleanupPresenter.previewContent(
                plan: attachmentOnly, policy: policy, now: now, desktopRunning: false
            )
            check("Cleanup.preview.attachmentOnlyConfirmable", attachmentPreview.confirmable)
            check("Cleanup.preview.attachmentSummary",
                  attachmentPreview.info.contains("没有可删除的 session")
                      && attachmentPreview.info.contains("将回收 2 个附件（11.2 MB）"))
            check("Cleanup.preview.attachmentListing",
                  attachmentPreview.detail == "── 附件（2 个 · 11.2 MB）\n"
                      + "[将回收] 11.2 MB · IMG_20261012_174041.heic（f_529749aa）\n"
                      + "[将回收] 1.0 KB · f_9f57909d")
            let attachmentSkippedPreview = CleanupPresenter.previewContent(
                plan: attachmentOnly, policy: policy, now: now, desktopRunning: true
            )
            check("Cleanup.preview.attachmentSkippedSummary",
                  attachmentSkippedPreview.info.contains("有 2 个附件可回收")
                      && attachmentSkippedPreview.info.contains("本次跳过"))
            check("Cleanup.preview.attachmentSkippedListing",
                  attachmentSkippedPreview.detail?.contains("[本次跳过] 11.2 MB") == true)

            // 附件阶段被跳过（索引损坏 / 引用读不全）：无可删项时写进诊断，不弹确认。
            let attachmentIssuePlan = CleanupPlan(
                groups: [], orphanEventJournals: [], fileHistoryZombieIds: [],
                totalSessionCount: 0, totalBytes: 0, oldestAgeDays: 0,
                deletionCount: 0, reclaimableBytes: 0,
                attachmentTotalCount: 3, attachmentTotalBytes: 1024,
                attachmentIssue: "file/index.json 不是合法的 JSON 对象"
            )
            let attachmentIssueContent = CleanupPresenter.previewContent(
                plan: attachmentIssuePlan, policy: policy, now: now, desktopRunning: false
            )
            check("Cleanup.preview.attachmentIssueDiagnostic",
                  !attachmentIssueContent.confirmable
                      && attachmentIssueContent.info.contains("附件清理已跳过：file/index.json 不是合法的 JSON 对象"))
            // 没有可回收附件、但仓库里有文件：诊断要说清「都被引用」，而不是让人以为没扫到。
            let allReferenced = CleanupPlan(
                groups: [], orphanEventJournals: [], fileHistoryZombieIds: [],
                totalSessionCount: 0, totalBytes: 0, oldestAgeDays: 0,
                deletionCount: 0, reclaimableBytes: 0,
                attachmentTotalCount: 4, attachmentTotalBytes: 2048
            )
            check("Cleanup.preview.attachmentAllReferenced",
                  CleanupPresenter.previewContent(plan: allReferenced, policy: policy, now: now, desktopRunning: false)
                      .info.contains("附件仓库现有 4 个文件（2.0 KB），均仍被现存会话引用"))

            // 完成文案：一行结果 + 一行产物计数（0 也照写）；有失败时列出前 3 条路径。
            let clean = CleanupOutcome(
                deletedSessionCount: 3, deletedEventJournalCount: 2, reclaimedBytes: 21_700_000,
                fileHistoryIdsRemoved: 1, indexRecordsRemoved: 0, failures: [],
                removedWorkspaceCount: 2, deletedEmptyBucketCount: 3,
                deletedEmptyLedgerCount: 1, skippedWorkspaceCount: 1
            )
            let done = CleanupPresenter.completionContent(clean)
            check("Cleanup.completion.title", done.title == "清理完成")
            check("Cleanup.completion.summary",
                  done.info.hasPrefix("已删除 3 个 session，释放 20.7 MB；移除 2 个空工作区；0 个操作失败"))
            check("Cleanup.completion.counters",
                  done.info.contains("session_index.jsonl 移除 0 条记录")
                      && done.info.contains("file-history 清理 1 条条目")
                      && done.info.contains("孤儿事件文件 2 个")
                      && done.info.contains("空 bucket 3 个")
                      && done.info.contains("空账本 1 个"))
            check("Cleanup.completion.skippedWorkspace",
                  done.info.contains("1 个工作区因仍有 session 未移除"))
            check("Cleanup.completion.refreshHint",
                  done.info.contains("通常会随 projects.json 自动刷新"))
            check("Cleanup.completion.singleButton", done.confirmable == false && done.detail == nil)

            let workspaceSkippedOutcome = CleanupOutcome(
                deletedSessionCount: 1, deletedEventJournalCount: 0, reclaimedBytes: 1024,
                fileHistoryIdsRemoved: 0, indexRecordsRemoved: 0, failures: [],
                workspaceActionsSkipped: true, workspaceCatalogIssue: "projects.json 无法解析"
            )
            let workspaceSkippedContent = CleanupPresenter.completionContent(workspaceSkippedOutcome)
            check("Cleanup.completion.workspaceSkip",
                  workspaceSkippedContent.info.contains("本次不会移除空工作区"))
            check("Cleanup.completion.workspaceIssue",
                  workspaceSkippedContent.info.contains("工作区注册表未改动：projects.json 无法解析"))

            let failed = CleanupOutcome(
                deletedSessionCount: 1, deletedEventJournalCount: 0, reclaimedBytes: 1024,
                fileHistoryIdsRemoved: 0, indexRecordsRemoved: 0,
                failures: ["/a（Permission denied）", "/b（x）", "/c（y）", "/d（z）"]
            )
            let failedContent = CleanupPresenter.completionContent(failed)
            check("Cleanup.completion.failureCount", failedContent.info.contains("4 个操作失败"))
            check("Cleanup.completion.failurePathsFirstThree",
                  failedContent.detail == "失败：/a（Permission denied）\n失败：/b（x）\n失败：/c（y）")

            let attachmentOutcome = CleanupOutcome(
                deletedSessionCount: 0, deletedEventJournalCount: 0, reclaimedBytes: 0,
                fileHistoryIdsRemoved: 0, indexRecordsRemoved: 0, failures: [],
                deletedAttachmentCount: 2, reclaimedAttachmentBytes: 11_701_678,
                attachmentIndexRecordsRemoved: 2
            )
            let attachmentDone = CleanupPresenter.completionContent(attachmentOutcome)
            check("Cleanup.completion.attachments",
                  attachmentDone.info.contains("附件 2 个（释放 11.2 MB）")
                      && attachmentDone.info.contains("file/index.json 移除 2 条记录"))
            let attachmentSkippedOutcome = CleanupOutcome(
                deletedSessionCount: 0, deletedEventJournalCount: 0, reclaimedBytes: 0,
                fileHistoryIdsRemoved: 0, indexRecordsRemoved: 0, failures: [],
                attachmentActionsSkipped: true,
                attachmentIssue: "无法完整读取会话对附件的引用"
            )
            let attachmentSkippedContent = CleanupPresenter.completionContent(attachmentSkippedOutcome)
            check("Cleanup.completion.attachmentSkip",
                  attachmentSkippedContent.info.contains("本次不会回收附件"))
            check("Cleanup.completion.attachmentIssue",
                  attachmentSkippedContent.info.contains("附件索引未改动：无法完整读取会话对附件的引用"))

            let missing = CleanupPresenter.missingRootContent(path: "/Users/x/.kimi-code/sessions")
            check("Cleanup.missingRoot.content",
                  missing.title == "清理 session 文件"
                      && missing.info.contains("/Users/x/.kimi-code/sessions")
                      && missing.info.contains("没有可清理的内容")
                      && missing.confirmable == false
                      && missing.detail == nil)

            // NSAlert 接线（D5）：「确定」是第一个按钮（= .alertFirstButtonReturn）、「取消」第二个；
            // 非确认形态只有一个「好」；详情区是固定高度的可滚动等宽文本区。
            MainActor.assumeIsolated {
                let confirmAlert = CleanupAlertPresenter.makeAlert(preview)
                confirmAlert.layout()
                check("Cleanup.alert.confirmButtonTitles", confirmAlert.buttons.map(\.title) == ["确定", "取消"])
                check("Cleanup.alert.firstIsReturn", confirmAlert.buttons.first?.keyEquivalent == "\r")
                // Return 键只能属于「确定」—— 这是 .alertFirstButtonReturn 的实际来源。
                check("Cleanup.alert.returnKeyOnFirstOnly",
                      confirmAlert.buttons.dropFirst().allSatisfy { $0.keyEquivalent != "\r" })
                // 非确认形态只有一个「好」，而它就是 `.alertFirstButtonReturn`：
                // 必须先看内容是否可确认，否则「看完告知点掉」会被当成「确认执行」。
                check("Cleanup.alert.tellOnlyNotConfirmed",
                      !CleanupAlertPresenter.isConfirmed(content: missing, response: .alertFirstButtonReturn))
                check("Cleanup.alert.confirmAccepted",
                      CleanupAlertPresenter.isConfirmed(content: preview, response: .alertFirstButtonReturn))
                check("Cleanup.alert.cancelRejected",
                      !CleanupAlertPresenter.isConfirmed(content: preview, response: .alertSecondButtonReturn))
                check("Cleanup.alert.informativeText", confirmAlert.informativeText == preview.info)
                check("Cleanup.alert.messageText", confirmAlert.messageText == preview.title)
                let scroll = confirmAlert.accessoryView as? NSScrollView
                check("Cleanup.alert.accessoryIsScrollView", scroll != nil)
                check("Cleanup.alert.accessoryFixedHeight", scroll?.frame.height == CleanupAlertPresenter.detailHeight)
                check("Cleanup.alert.accessoryScrollsVertically", scroll?.hasVerticalScroller == true)
                let textView = scroll?.documentView as? NSTextView
                check("Cleanup.alert.detailText", textView?.string == preview.detail)
                check("Cleanup.alert.detailMonospaced", textView?.font?.isFixedPitch == true)
                check("Cleanup.alert.detailNotEditable", textView?.isEditable == false)
                // 详情区是半透明 alert 面板里唯一默认不带 layer 的滚动子树：不开 layer 时每帧都要
                // 回窗口后备存储重绘再合成，触控板滚动发顿。这里把「走 CA 滚动路径」钉住。
                check("Cleanup.alert.detailLayerBacked", scroll?.wantsLayer == true)
                check("Cleanup.alert.detailNonContiguousLayout",
                      textView?.layoutManager?.allowsNonContiguousLayout == true)

                let singleAlert = CleanupAlertPresenter.makeAlert(diagnostic)
                singleAlert.layout()
                check("Cleanup.alert.singleButtonTitle", singleAlert.buttons.map(\.title) == ["好"])
                check("Cleanup.alert.noAccessoryWithoutDetail", singleAlert.accessoryView == nil)

                // 上屏位置：`positionWindow` 必须在 `makeKeyAndOrderFront` 之前把窗口摆好。
                // 否则窗口停在 `NSAlert` 的默认 frame 上（屏幕左上），`runModal()` 不再居中。
                let placedAlert = CleanupAlertPresenter.makeAlert(preview)
                CleanupAlertPresenter.positionWindow(placedAlert)
                let placedWindow = placedAlert.window
                let screen = placedWindow.screen ?? NSScreen.main
                check("Cleanup.alert.windowOnScreen", screen != nil)
                if let visible = screen?.visibleFrame {
                    let frame = placedWindow.frame
                    let leftGap = frame.minX - visible.minX
                    let rightGap = visible.maxX - frame.maxX
                    check("Cleanup.alert.windowHorizontallyCentered", abs(leftGap - rightGap) <= 1)
                    check(
                        "Cleanup.alert.windowWithinVisibleFrame",
                        frame.minX >= visible.minX && frame.maxX <= visible.maxX
                            && frame.minY >= visible.minY && frame.maxY <= visible.maxY
                    )
                }
            }
        }

        // MARK: - SessionCleanup（分组键 / 回退链 / 索引与账本修剪 / 端到端）

        do {
            let fm = FileManager.default
            var roots: [URL] = []
            defer { for r in roots { try? fm.removeItem(at: r) } }

            func makeRoot(_ label: String) -> URL {
                let url = fm.temporaryDirectory
                    .appendingPathComponent("kimi-companion-cleanup-\(label)-\(UUID().uuidString)", isDirectory: true)
                roots.append(url)
                return url
            }
            func write(_ root: URL, _ rel: String, _ text: String) {
                let url = root.appendingPathComponent(rel)
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(text.utf8).write(to: url)
            }
            func writeBytes(_ root: URL, _ rel: String, _ count: Int) {
                let url = root.appendingPathComponent(rel)
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(repeating: 0x61, count: count).write(to: url)
            }
            func exists(_ root: URL, _ rel: String) -> Bool {
                fm.fileExists(atPath: root.appendingPathComponent(rel).path)
            }
            func readText(_ root: URL, _ rel: String) -> String? {
                try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)
            }
            /// `state.json` 的最小形状（只放清理关心的字段）。
            func state(cwd: String? = nil, updatedAt: Int64? = nil, createdAt: Int64? = nil) -> String {
                var parts = ["\"id\":\"session_x\"", "\"version\":2"]
                if let cwd { parts.append("\"cwd\":\"\(cwd)\"") }
                if let updatedAt { parts.append("\"updatedAt\":\(updatedAt)") }
                if let createdAt { parts.append("\"createdAt\":\(createdAt)") }
                return "{" + parts.joined(separator: ",") + "}"
            }
            /// 清理不再留备份：整棵树里不该出现任何 `.bak-` 文件。
            func anyBackupFiles(_ root: URL) -> [String] {
                guard let enumerator = fm.enumerator(atPath: root.path) else { return [] }
                return enumerator.compactMap { $0 as? String }.filter { $0.contains(".bak-") }
            }

            let nowMs = Int64(now.timeIntervalSince1970 * 1000)
            let dayMs: Int64 = 86_400_000

            // 数据根路径推导：`dataHome(userHome:)` 是 app 里唯一的拼接点。
            do {
                let derived = SessionCleanup.dataHome(userHome: "/Users/example")
                check("Cleanup.paths.dataHome", derived.path == "/Users/example/.kimi-code")
                let engine = SessionCleanup(kimiCodeHome: derived)
                check("Cleanup.paths.sessionsRoot",
                      engine.sessionsRoot.path == "/Users/example/.kimi-code/sessions")
                check("Cleanup.paths.notUserHomeSessions",
                      !engine.sessionsRoot.path.hasPrefix("/Users/example/sessions"))
            }

            // 分组键：`cwd` 优先，缺失用桶名；updatedAt → createdAt → 目录 mtime。
            do {
                let root = makeRoot("group")
                write(root, "sessions/wd_one_111111111111/session_aaaa1111/state.json",
                      state(cwd: "/work/one", updatedAt: 1_700_000_000_000))
                write(root, "sessions/wd_two_222222222222/session_bbbb2222/state.json",
                      state(createdAt: 1_600_000_000_000))
                write(root, "sessions/wd_three_333333333333/session_cccc3333/agents/main/wire.jsonl", "x")

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult {
                    try await cleanup.scan(now: now, policy: RetentionPolicy())
                }.value
                check("Cleanup.group.scanSucceeded", plan != nil)
                if let plan {
                    let byWorkspace = Dictionary(uniqueKeysWithValues: plan.groups.map { ($0.workspace, $0) })
                    check("Cleanup.group.workspaceKeys",
                          Set(byWorkspace.keys) == ["/work/one", "wd_two_222222222222", "wd_three_333333333333"])
                    check("Cleanup.group.cwdPreferred",
                          byWorkspace["/work/one"]?.items.first?.record.updatedAtMs == 1_700_000_000_000)
                    check("Cleanup.group.createdAtFallback",
                          byWorkspace["wd_two_222222222222"]?.items.first?.record.updatedAtMs == 1_600_000_000_000)
                    let mtimeAge = byWorkspace["wd_three_333333333333"]?.items.first?.record.ageDays(now: now) ?? 99
                    check("Cleanup.group.mtimeFallback", abs(mtimeAge) < 0.05)
                    check("Cleanup.group.threeSessions", plan.totalSessionCount == 3)
                    // 无 state.json 的 session 也要有非零体积（wire.jsonl 1 字节）。
                    check("Cleanup.group.byteSize",
                          byWorkspace["wd_three_333333333333"]?.items.first?.record.byteSize == 1)
                }
            }

            // 端到端：2 个 workspace × 5 个 session + 索引（含墓碑行与坏行）+ 事件 + 账本。
            do {
                let root = makeRoot("e2e")
                let alpha = "sessions/wd_alpha_111111111111"
                let betaBucket = "wd_beta_222222222222"
                let beta = "sessions/\(betaBucket)"
                let alphaCwd = "/w/alpha"

                let ccccState = state(cwd: alphaCwd, updatedAt: nowMs - 60_000)
                let ddddState = state(cwd: alphaCwd, updatedAt: nowMs - 3 * dayMs)
                let aaaaState = state(cwd: alphaCwd, updatedAt: nowMs - 10 * dayMs)
                let bbbbState = state(cwd: alphaCwd, updatedAt: nowMs - 20 * dayMs)
                let eeeeState = state(updatedAt: nowMs - 30 * dayMs)

                write(root, "\(alpha)/session_cccc3333/state.json", ccccState)
                writeBytes(root, "\(alpha)/session_cccc3333/agents/main/wire.jsonl", 100)
                write(root, "\(alpha)/session_dddd4444/state.json", ddddState)
                writeBytes(root, "\(alpha)/session_dddd4444/agents/main/wire.jsonl", 200)
                write(root, "\(alpha)/session_aaaa1111/state.json", aaaaState)
                writeBytes(root, "\(alpha)/session_aaaa1111/agents/main/wire.jsonl", 2048)
                write(root, "\(alpha)/session_bbbb2222/state.json", bbbbState)
                writeBytes(root, "\(alpha)/session_bbbb2222/agents/main/wire.jsonl", 4096)
                write(root, "\(beta)/session_eeee5555/state.json", eeeeState)
                writeBytes(root, "\(beta)/session_eeee5555/agents/main/wire.jsonl", 300)

                // 铁律：`__global__.jsonl` 永不删；不匹配 `session_*.jsonl` 的文件永不入选。
                write(root, "server/events/__global__.jsonl", "{}\n")
                write(root, "server/events/session_aaaa1111.jsonl", "{}\n")
                write(root, "server/events/session_zzzz9999.jsonl", "{}\n")
                write(root, "server/events/notes.txt", "keep me\n")

                // D7：这些一律不许改；projects.json 在没有空工作区时只读不写。
                let untouched = [
                    "server/instances/01M38.json", "server.token", "mcp.json", "search-index/seg",
                    "config.toml", "workspace-trust/wd_x",
                    "sessions/.index-cache/foo", "sessions/.index-dirty/foo",
                ]
                for rel in untouched { write(root, rel, "do not touch\n") }
                let emptyCatalog = "{\"schema_version\":2,\"projects\":{},\"deleted_project_ids\":[]}"
                write(root, "projects.json", emptyCatalog)

                let deadIndex = "{\"sessionId\":\"session_aaaa1111\",\"sessionDir\":\"\(root.path)/\(alpha)/session_aaaa1111\"}"
                let liveIndex = "{\"sessionId\":\"session_cccc3333\",\"sessionDir\":\"\(root.path)/\(alpha)/session_cccc3333\",\"workDir\":\"\(alphaCwd)\"}"
                let tombstone = "{\"sessionId\":\"session_ghost0000\",\"deleted\":true}"
                let broken = "{not json"
                // 路径形态不对（相对路径 / 非字符串）的行无法判定「该目录」是否存在 → 原样保留。
                let relativeDir = "{\"sessionId\":\"session_aaaa1111\",\"sessionDir\":\"sessions/wd_alpha_111111111111/session_aaaa1111\"}"
                let nullDir = "{\"sessionId\":\"session_aaaa1111\",\"sessionDir\":null}"
                let betaIndex = "{\"sessionId\":\"session_eeee5555\",\"sessionDir\":\"\(root.path)/\(beta)/session_eeee5555\"}"
                let originalIndex = [deadIndex, liveIndex, tombstone, broken, relativeDir, nullDir, betaIndex]
                    .joined(separator: "\n") + "\n"
                write(root, "session_index.jsonl", originalIndex)

                let ledger = "{\"sessions\":[{\"id\":\"session_aaaa1111\",\"touchedAt\":1},{\"id\":\"session_ghost0000\",\"touchedAt\":2}]}"
                write(root, "file-history/wd_alpha_111111111111", ledger)
                let brokenLedger = "{\"sessions\":"
                write(root, "file-history/wd_broken_333333333333", brokenLedger)

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let policy = RetentionPolicy(keepCount: 1, retentionDays: 7)
                let plan = syncResult { try await cleanup.scan(now: now, policy: policy) }.value
                check("Cleanup.e2e.scanSucceeded", plan != nil)
                if let plan {
                    let alphaGroup = plan.groups.first { $0.workspace == alphaCwd }
                    let betaGroup = plan.groups.first { $0.workspace == betaBucket }
                    check("Cleanup.e2e.totalSessions", plan.totalSessionCount == 5)
                    check("Cleanup.e2e.groupOrder", plan.groups.first?.workspace == alphaCwd)
                    check("Cleanup.e2e.verdicts",
                          alphaGroup?.items.map(\.verdict) == [.keepInKeepCount, .keepWithinRetentionDays, .delete, .delete])
                    check("Cleanup.e2e.betaKeepsNewest", betaGroup?.items.map(\.verdict) == [.keepInKeepCount])
                    check("Cleanup.e2e.deletionCount", plan.deletionCount == 2)
                    check("Cleanup.e2e.deletionIds", plan.deletionItems.map(\.record.id) == ["session_aaaa1111", "session_bbbb2222"])
                    check("Cleanup.e2e.byteSize",
                          alphaGroup?.items.first { $0.record.id == "session_cccc3333" }?.record.byteSize
                              == ccccState.utf8.count + 100)
                    check("Cleanup.e2e.reclaimableInvariant",
                          plan.reclaimableBytes == plan.deletionItems.reduce(0) { $0 + $1.record.byteSize })
                    check("Cleanup.e2e.reclaimableSmallerThanTotal", plan.reclaimableBytes < plan.totalBytes)
                    check("Cleanup.e2e.totalBytes",
                          plan.totalBytes == plan.groups.flatMap(\.items).reduce(0) { $0 + $1.record.byteSize })
                    check("Cleanup.e2e.oldestAge", abs(plan.oldestAgeDays - 30) < 0.001)
                    // 扫描时 session_aaaa1111 还在 → 只有 zzzz 是孤儿。
                    check("Cleanup.e2e.orphansAtScan",
                          plan.orphanEventJournals.map(\.lastPathComponent) == ["session_zzzz9999.jsonl"])
                    check("Cleanup.e2e.zombiesAtScan", plan.fileHistoryZombieIds == ["session_ghost0000"])

                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.e2e.failuresEmpty", outcome.failures.isEmpty)
                    check("Cleanup.e2e.deletedSessions", outcome.deletedSessionCount == 2)
                    check("Cleanup.e2e.reclaimed", outcome.reclaimedBytes == plan.reclaimableBytes)
                    // 删完 session 目录后重新枚举：本次删掉的 aaaa 的 journal 也成了孤儿。
                    check("Cleanup.e2e.deletedJournals", outcome.deletedEventJournalCount == 2)
                    check("Cleanup.e2e.indexRemoved", outcome.indexRecordsRemoved == 1)
                    check("Cleanup.e2e.ledgerRemoved", outcome.fileHistoryIdsRemoved == 2)

                    check("Cleanup.e2e.deletedDirGone", !exists(root, "\(alpha)/session_aaaa1111"))
                    check("Cleanup.e2e.secondDeletedDirGone", !exists(root, "\(alpha)/session_bbbb2222"))
                    check("Cleanup.e2e.keptDirsRemain",
                          exists(root, "\(alpha)/session_cccc3333") && exists(root, "\(alpha)/session_dddd4444")
                              && exists(root, "\(beta)/session_eeee5555"))
                    check("Cleanup.e2e.globalJournalKept", exists(root, "server/events/__global__.jsonl"))
                    check("Cleanup.e2e.nonSessionFileKept", exists(root, "server/events/notes.txt"))
                    check("Cleanup.e2e.orphanJournalsDeleted",
                          !exists(root, "server/events/session_aaaa1111.jsonl")
                              && !exists(root, "server/events/session_zzzz9999.jsonl"))

                    // 索引：只摘掉指向已消失目录的那一行；墓碑行、坏行、路径形态不对的行逐字保留。
                    let expectedIndex = [liveIndex, tombstone, broken, relativeDir, nullDir, betaIndex]
                        .joined(separator: "\n") + "\n"
                    check("Cleanup.e2e.indexPruned", readText(root, "session_index.jsonl") == expectedIndex)
                    check("Cleanup.e2e.indexKeptTombstone",
                          readText(root, "session_index.jsonl")?.contains(tombstone) == true)
                    check("Cleanup.e2e.indexKeptBrokenLine",
                          readText(root, "session_index.jsonl")?.contains(broken) == true)
                    check("Cleanup.e2e.indexKeptNonAbsoluteDir",
                          readText(root, "session_index.jsonl")?.contains(relativeDir) == true
                              && readText(root, "session_index.jsonl")?.contains(nullDir) == true)
                    check("Cleanup.e2e.noBackup", anyBackupFiles(root).isEmpty)
                    check("Cleanup.e2e.indexTmpRemoved", !exists(root, "session_index.jsonl.tmp"))

                    // 账本：僵尸条目摘掉（含本次删掉的 aaaa）；坏文件原样不动。
                    let ledgerText = readText(root, "file-history/wd_alpha_111111111111") ?? ""
                    let ledgerJSON = (try? JSONSerialization.jsonObject(with: Data(ledgerText.utf8))) as? [String: Any]
                    check("Cleanup.e2e.ledgerEmptied", (ledgerJSON?["sessions"] as? [Any])?.isEmpty == true)
                    check("Cleanup.e2e.ledgerBrokenUntouched",
                          readText(root, "file-history/wd_broken_333333333333") == brokenLedger)
                    check("Cleanup.e2e.ledgerTmpRemoved", !exists(root, "file-history/wd_alpha_111111111111.tmp"))

                    // D7 清单：全部原封不动。
                    let untouchedSurvivors = untouched.filter { exists(root, $0) }
                    check("Cleanup.e2e.forbiddenUntouched", untouchedSurvivors.count == untouched.count)
                    check("Cleanup.e2e.projectsCatalogUntouched",
                          readText(root, "projects.json") == emptyCatalog)
                }
            }

            // 空工作区：keepCount 0 + projects.json 注销 + 空 bucket / 空账本清理。
            do {
                let keepBucket = "wd_keep_111111111111"
                let emptyBucket = "wd_empty_222222222222"
                let aliasBucket = "wd_empty_alias_333333333333"
                let goneBucket = "wd_gone_444444444444"
                let tombBucket = "wd_tomb_555555555555"
                let indexOnlyBucket = "wd_idxonly_666666666666"
                let root = makeRoot("workspaces")
                let emptyRoot = root.appendingPathComponent("workspace-empty", isDirectory: true)
                let goneRoot = root.appendingPathComponent("workspace-gone", isDirectory: true)
                try? fm.createDirectory(at: emptyRoot, withIntermediateDirectories: true)

                // keep：最近活跃，30 分钟保护下不会被删。
                write(root, "sessions/\(keepBucket)/session_keep0001/state.json",
                      state(cwd: "/w/keep", updatedAt: nowMs - 60_000))
                // empty：10 天前；keepCount 0 + retentionDays 7 → 删掉后工作区为空。
                write(root, "sessions/\(emptyBucket)/session_old00001/state.json",
                      state(cwd: emptyRoot.path + "/", updatedAt: nowMs - 10 * dayMs))
                // gone：root 不存在，也没有 bucket。
                // tomb：已注销，但磁盘上留下一个只有隐藏文件的空 bucket。
                write(root, "sessions/\(tombBucket)/.DS_Store", "x")

                let catalog = """
                {
                  "schema_version": 2,
                  "projects": {
                    "\(keepBucket)": {"root": "/w/keep", "name": "keep", "kind": "managed", "created_at": "a", "last_opened_at": "b"},
                    "\(emptyBucket)": {"root": "\(emptyRoot.path)", "name": "empty", "kind": "managed", "created_at": "a", "last_opened_at": "b"},
                    "\(aliasBucket)": {"root": "\(emptyRoot.path)/", "name": "empty-alias", "kind": "implicit", "created_at": "a", "last_opened_at": "b"},
                    "\(goneBucket)": {"root": "\(goneRoot.path)", "name": "gone", "kind": "implicit", "created_at": "a", "last_opened_at": "b"}
                  },
                  "deleted_project_ids": ["\(tombBucket)"],
                  "idempotency_keys": {"key-1": "\(keepBucket)"},
                  "migration": {"source_file": "workspaces.json", "source_version": 1, "migrated_at": "m"},
                  "extra_field": 42
                }
                """
                write(root, "projects.json", catalog)

                // index 里给 emptyRoot 一个额外的 alias bucket（目录不存在）：注销时应一起写墓碑。
                let aliasIndex = "{\"sessionId\":\"session_x\",\"sessionDir\":\"\(root.path)/sessions/\(indexOnlyBucket)/session_x\",\"workDir\":\"\(emptyRoot.path)\"}"
                write(root, "session_index.jsonl", aliasIndex + "\n")

                write(root, "file-history/\(emptyBucket)", "{\"sessions\":[{\"id\":\"session_old00001\"}]}")
                write(root, "file-history/\(tombBucket)", "{\"sessions\":[]}")
                write(root, "file-history/\(keepBucket)", "{\"sessions\":[{\"id\":\"session_keep0001\"}]}")

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let policy = RetentionPolicy(keepCount: 0, retentionDays: 7)
                let plan = syncResult { try await cleanup.scan(now: now, policy: policy) }.value
                check("Cleanup.ws.scanSucceeded", plan != nil)
                if let plan {
                    check("Cleanup.ws.catalogRead", plan.workspaceCatalogIssue == nil)
                    check("Cleanup.ws.removalCount", plan.workspaceRemovalCount == 2)
                    check("Cleanup.ws.removalRoots",
                          plan.workspaceRemovals.map(\.root).sorted() == [emptyRoot.path, goneRoot.path])
                    let emptyRemoval = plan.workspaceRemovals.first { $0.root == emptyRoot.path }
                    check("Cleanup.ws.aliasIds",
                          emptyRemoval?.aliasIds.contains(emptyBucket) == true
                              && emptyRemoval?.aliasIds.contains(aliasBucket) == true
                              && emptyRemoval?.aliasIds.contains(indexOnlyBucket) == true)
                    check("Cleanup.ws.rootExists",
                          emptyRemoval?.rootExists == true
                              && plan.workspaceRemovals.first { $0.root == goneRoot.path }?.rootExists == false)
                    check("Cleanup.ws.keepNotRemoved",
                          !plan.workspaceRemovals.contains { $0.root == "/w/keep" })
                    check("Cleanup.ws.staleBucket", plan.staleBucketIds == [tombBucket])
                    check("Cleanup.ws.zeroKeepDeletes",
                          plan.deletionItems.map(\.record.id) == ["session_old00001"])

                    // 桌面端运行中：session 照删，工作区级动作全部跳过。
                    let skipped = sync {
                        await cleanup.apply(plan: plan, now: now, allowWorkspaceRemoval: false)
                    }
                    check("Cleanup.ws.skipSessionsDeleted", skipped.deletedSessionCount == 1)
                    check("Cleanup.ws.skipFlag", skipped.workspaceActionsSkipped)
                    check("Cleanup.ws.skipNoRemoval", skipped.removedWorkspaceCount == 0)
                    check("Cleanup.ws.skipCatalogUntouched", readText(root, "projects.json") == catalog)
                    check("Cleanup.ws.skipBucketKept", exists(root, "sessions/\(emptyBucket)"))

                    // 第二次允许工作区动作：按当前磁盘状态重新读取、重新校验后执行。
                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.ws.applyFailures", outcome.failures.isEmpty)
                    check("Cleanup.ws.applyRemoved", outcome.removedWorkspaceCount == 2)
                    check("Cleanup.ws.applyBuckets", outcome.deletedEmptyBucketCount == 2)
                    check("Cleanup.ws.applyLedgers", outcome.deletedEmptyLedgerCount == 2)
                    check("Cleanup.ws.applyNoSkip", outcome.skippedWorkspaceCount == 0)
                    check("Cleanup.ws.applyIssueNil", outcome.workspaceCatalogIssue == nil)

                    let data = try? Data(contentsOf: root.appendingPathComponent("projects.json"))
                    let json = data.flatMap {
                        (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any]
                    }
                    let projects = json?["projects"] as? [String: Any]
                    let tombstones = json?["deleted_project_ids"] as? [String]
                    let migration = json?["migration"] as? [String: Any]
                    let idempotency = json?["idempotency_keys"] as? [String: String]
                    check("Cleanup.ws.registryKept", Set((projects ?? [:]).keys) == [keepBucket])
                    check("Cleanup.ws.registryTombstones",
                          Set(tombstones ?? []) == [emptyBucket, aliasBucket, goneBucket, tombBucket, indexOnlyBucket])
                    check("Cleanup.ws.registryPreserved",
                          (json?["schema_version"] as? Int) == 2 && (json?["extra_field"] as? Int) == 42)
                    check("Cleanup.ws.migrationPreserved",
                          (migration?["source_file"] as? String) == "workspaces.json"
                              && (migration?["migrated_at"] as? String) == "m")
                    check("Cleanup.ws.idempotencyPreserved", idempotency?["key-1"] == keepBucket)
                    check("Cleanup.ws.noBackup", anyBackupFiles(root).isEmpty)
                    check("Cleanup.ws.emptyBucketGone", !exists(root, "sessions/\(emptyBucket)"))
                    check("Cleanup.ws.tombBucketGone", !exists(root, "sessions/\(tombBucket)"))
                    check("Cleanup.ws.keepBucketKept", exists(root, "sessions/\(keepBucket)/session_keep0001"))
                    check("Cleanup.ws.emptyLedgerGone", !exists(root, "file-history/\(emptyBucket)"))
                    check("Cleanup.ws.tombLedgerGone", !exists(root, "file-history/\(tombBucket)"))
                    check("Cleanup.ws.keepLedgerKept", exists(root, "file-history/\(keepBucket)"))
                    check("Cleanup.ws.tmpRemoved", !exists(root, "projects.json.tmp"))
                }
            }

            // 预览之后工作区又出现 session：apply 复审必须跳过，不注销。
            do {
                let bucket = "wd_again_111111111111"
                let root = makeRoot("wsrevalidate")
                let original = "{\"schema_version\":2,\"projects\":{\"\(bucket)\":{\"root\":\"/w/again\",\"name\":\"again\",\"kind\":\"implicit\",\"created_at\":\"a\",\"last_opened_at\":\"b\"}},\"deleted_project_ids\":[]}"
                write(root, "projects.json", original)
                try? fm.createDirectory(at: root.appendingPathComponent("sessions"), withIntermediateDirectories: true)

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult {
                    try await cleanup.scan(now: now, policy: RetentionPolicy(keepCount: 0, retentionDays: 0))
                }.value
                check("Cleanup.ws.revalidate.planned", plan?.workspaceRemovalCount == 1)

                // 扫描之后、确认之前，桌面端新建了一个 session。
                write(root, "sessions/\(bucket)/session_new0001/state.json",
                      state(cwd: "/w/again", updatedAt: nowMs))

                if let plan {
                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.ws.revalidate.skipped", outcome.skippedWorkspaceCount == 1)
                    check("Cleanup.ws.revalidate.notRemoved", outcome.removedWorkspaceCount == 0)
                    check("Cleanup.ws.revalidate.catalogUntouched",
                          readText(root, "projects.json") == original)
                    check("Cleanup.ws.revalidate.bucketKept", exists(root, "sessions/\(bucket)"))
                }
            }

            // projects.json 损坏：扫描只报 issue，apply 不覆盖文件。
            do {
                let root = makeRoot("wsbad")
                write(root, "projects.json", "{not json")
                try? fm.createDirectory(at: root.appendingPathComponent("sessions"), withIntermediateDirectories: true)

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult {
                    try await cleanup.scan(now: now, policy: RetentionPolicy())
                }.value
                check("Cleanup.ws.badCatalog.issue", plan?.workspaceCatalogIssue != nil)
                check("Cleanup.ws.badCatalog.noRemoval", plan?.workspaceRemovalCount == 0)
                if let plan {
                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.ws.badCatalog.outcomeIssue", outcome.workspaceCatalogIssue != nil)
                    check("Cleanup.ws.badCatalog.untouched", readText(root, "projects.json") == "{not json")
                    check("Cleanup.ws.badCatalog.noBackup", anyBackupFiles(root).isEmpty)
                }
            }

            // projects.json 的 schema_version 高于支持版本：整轮跳过，文件原样保留。
            do {
                let root = makeRoot("wsfuture")
                let bucket = "wm_future_111111111111"
                let original = "{\"schema_version\":3,\"projects\":{\"\(bucket)\":{\"root\":\"/w/future\",\"name\":\"future\",\"kind\":\"managed\",\"created_at\":\"a\",\"last_opened_at\":\"b\"}},\"deleted_project_ids\":[]}"
                write(root, "projects.json", original)
                try? fm.createDirectory(at: root.appendingPathComponent("sessions"), withIntermediateDirectories: true)

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult {
                    try await cleanup.scan(now: now, policy: RetentionPolicy(keepCount: 0, retentionDays: 0))
                }.value
                check("Cleanup.ws.futureSchema.issue",
                      plan?.workspaceCatalogIssue?.contains("不是支持的 2") == true)
                check("Cleanup.ws.futureSchema.noRemoval", plan?.workspaceRemovalCount == 0)
                if let plan {
                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.ws.futureSchema.outcomeIssue", outcome.workspaceCatalogIssue != nil)
                    check("Cleanup.ws.futureSchema.untouched", readText(root, "projects.json") == original)
                }

                // deleted_project_ids 形状不对同样只报 issue，不尝试写入。
                let malformed = "{\"schema_version\":2,\"projects\":{},\"deleted_project_ids\":\"oops\"}"
                write(root, "projects.json", malformed)
                let badPlan = syncResult {
                    try await cleanup.scan(now: now, policy: RetentionPolicy(keepCount: 0, retentionDays: 0))
                }.value
                check("Cleanup.ws.badTombstones.issue", badPlan?.workspaceCatalogIssue != nil)
                check("Cleanup.ws.badTombstones.untouched", readText(root, "projects.json") == malformed)

                // schema v1 没有定义过 projects 形状：不猜语义，整轮跳过。
                let legacyShape = "{\"schema_version\":1,\"projects\":{},\"deleted_project_ids\":[]}"
                write(root, "projects.json", legacyShape)
                let legacyPlan = syncResult {
                    try await cleanup.scan(now: now, policy: RetentionPolicy(keepCount: 0, retentionDays: 0))
                }.value
                check("Cleanup.ws.schemaV1.issue", legacyPlan?.workspaceCatalogIssue != nil)
                check("Cleanup.ws.schemaV1.untouched", readText(root, "projects.json") == legacyShape)
            }

            // additional_dirs 里仍有 session 时不得判空：宁可少删，也不误注销项目。
            do {
                let root = makeRoot("wsadditional")
                let project = "wm_empty_111111111111"
                let extraBucket = "wd_extra_222222222222"
                let extraDir = root.appendingPathComponent("extra", isDirectory: true)
                let original = """
                {"schema_version":2,"projects":{"\(project)":{"root":"/w/primary","name":"empty","kind":"managed","created_at":"a","last_opened_at":"b","additional_dirs":["\(extraDir.path)"]}},"deleted_project_ids":[]}
                """
                write(root, "projects.json", original)
                write(root, "sessions/\(extraBucket)/session_live0/state.json",
                      state(cwd: extraDir.path, updatedAt: nowMs - 60_000))

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult {
                    try await cleanup.scan(now: now, policy: RetentionPolicy(keepCount: 1, retentionDays: 7))
                }.value
                check("Cleanup.ws.additionalDirs.notRemoved", plan?.workspaceRemovalCount == 0)
                check("Cleanup.ws.additionalDirs.sessionKept", plan?.deletionCount == 0)
                if let plan {
                    _ = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.ws.additionalDirs.untouched", readText(root, "projects.json") == original)
                    check("Cleanup.ws.additionalDirs.noBackup", anyBackupFiles(root).isEmpty)
                }
            }

            // additional_dirs 全空：项目照常注销，但附加目录的 bucket id 不得进墓碑。
            do {
                let root = makeRoot("wsextraempty")
                let project = "wm_empty_111111111111"
                let extraBucket = "wd_extra_222222222222"
                let extraDir = root.appendingPathComponent("extra", isDirectory: true)
                let original = """
                {"schema_version":2,"projects":{"\(project)":{"root":"/w/primary","name":"empty","kind":"managed","created_at":"a","last_opened_at":"b","additional_dirs":["\(extraDir.path)"]}},"deleted_project_ids":[]}
                """
                write(root, "projects.json", original)
                try? fm.createDirectory(at: root.appendingPathComponent("sessions"), withIntermediateDirectories: true)
                // 附加目录在 index 里留有 bucket（目录已不存在）：它只该影响判空，不该被墓碑。
                let indexLine = "{\"sessionId\":\"session_x\",\"sessionDir\":\"\(root.path)/sessions/\(extraBucket)/session_x\",\"workDir\":\"\(extraDir.path)\"}"
                write(root, "session_index.jsonl", indexLine + "\n")

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult {
                    try await cleanup.scan(now: now, policy: RetentionPolicy(keepCount: 0, retentionDays: 0))
                }.value
                check("Cleanup.ws.extraEmpty.removed", plan?.workspaceRemovalCount == 1)
                check("Cleanup.ws.extraEmpty.aliasExcludesAdditional",
                      plan?.workspaceRemovals.first?.aliasIds.contains(extraBucket) == false)
                if let plan {
                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    let data = try? Data(contentsOf: root.appendingPathComponent("projects.json"))
                    let json = data.flatMap {
                        (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any]
                    }
                    let tombstones = json?["deleted_project_ids"] as? [String] ?? []
                    check("Cleanup.ws.extraEmpty.tombstoned", tombstones == [project])
                    check("Cleanup.ws.extraEmpty.additionalNotTombstoned", !tombstones.contains(extraBucket))
                    check("Cleanup.ws.extraEmpty.applied", outcome.removedWorkspaceCount == 1)
                }
            }

            // 无改动 → 不写文件、不留备份、不删任何东西。
            do {
                let root = makeRoot("nochange")
                let bucket = "wd_one_111111111111"
                write(root, "sessions/\(bucket)/session_live1/state.json",
                      state(cwd: "/w/one", updatedAt: nowMs - 3_600_000))
                write(root, "server/events/__global__.jsonl", "{}\n")
                write(root, "server/events/session_live1.jsonl", "{}\n")
                let indexLine = "{\"sessionId\":\"session_live1\",\"sessionDir\":\"\(root.path)/sessions/\(bucket)/session_live1\"}"
                let indexText = indexLine + "\n" + "{\"sessionId\":\"session_tomb\",\"deleted\":true}\n"
                write(root, "session_index.jsonl", indexText)
                let ledgerText = "{\"sessions\":[{\"id\":\"session_live1\",\"touchedAt\":1}]}"
                write(root, "file-history/\(bucket)", ledgerText)

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult { try await cleanup.scan(now: now, policy: RetentionPolicy()) }.value
                check("Cleanup.noChange.planEmpty", plan?.deletionCount == 0 && plan?.totalSessionCount == 1)
                check("Cleanup.noChange.noOrphans", plan?.orphanEventJournals.isEmpty == true)
                check("Cleanup.noChange.noZombies", plan?.fileHistoryZombieIds.isEmpty == true)

                if let plan {
                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.noChange.outcomeZero",
                          outcome.deletedSessionCount == 0 && outcome.deletedEventJournalCount == 0
                              && outcome.reclaimedBytes == 0 && outcome.indexRecordsRemoved == 0
                              && outcome.fileHistoryIdsRemoved == 0 && outcome.failures.isEmpty)
                    check("Cleanup.noChange.indexUntouched", readText(root, "session_index.jsonl") == indexText)
                    check("Cleanup.noChange.noBackup", anyBackupFiles(root).isEmpty)
                    check("Cleanup.noChange.ledgerUntouched", readText(root, "file-history/\(bucket)") == ledgerText)
                    check("Cleanup.noChange.keptSession", exists(root, "sessions/\(bucket)/session_live1"))
                    check("Cleanup.noChange.keptJournal", exists(root, "server/events/session_live1.jsonl"))
                }
            }

            // 附件仓库：无主 blob 回收 + 索引修剪 + 30 分钟保护 + 被删会话的引用不算主人。
            do {
                let root = makeRoot("attachments")
                let bucket = "wd_att_111111111111"
                let recentRef = "f_11111111-1111-4111-8111-111111111111"
                let orphan = "f_22222222-2222-4222-8222-222222222222"
                let fresh = "f_33333333-3333-4333-8333-333333333333"
                let doomedRef = "f_44444444-4444-4444-8444-444444444444"

                write(root, "sessions/\(bucket)/session_recent1/state.json",
                      state(cwd: "/w/att", updatedAt: nowMs - 60_000))
                write(root, "sessions/\(bucket)/session_recent1/agents/main/wire.jsonl",
                      "{\"type\":\"message\",\"file\":\"\(recentRef)\"}\n")
                write(root, "sessions/\(bucket)/session_old0001/state.json",
                      state(cwd: "/w/att", updatedAt: nowMs - 30 * dayMs))
                write(root, "sessions/\(bucket)/session_old0001/agents/main/wire.jsonl",
                      "{\"type\":\"message\",\"file\":\"\(doomedRef)\"}\n")

                writeBytes(root, "files/\(recentRef)", 100)
                writeBytes(root, "files/\(orphan)", 200)
                writeBytes(root, "files/\(fresh)", 300)
                writeBytes(root, "files/\(doomedRef)", 400)

                let iso = ISO8601DateFormatter()
                iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let oldStamp = "2020-01-01T00:00:00.000Z"
                let freshStamp = iso.string(from: Date(timeIntervalSince1970: Double(nowMs - 60_000) / 1000))
                let indexFiles = [
                    "{\"id\":\"\(recentRef)\",\"name\":\"screenshot.png\",\"media_type\":\"image/png\",\"size\":100,\"created_at\":\"\(oldStamp)\"}",
                    "{\"id\":\"\(orphan)\",\"name\":\"image.png\",\"media_type\":\"image/png\",\"size\":200,\"created_at\":\"\(oldStamp)\"}",
                    "{\"id\":\"\(fresh)\",\"name\":\"shot.png\",\"media_type\":\"image/png\",\"size\":300,\"created_at\":\"\(freshStamp)\"}",
                    "{\"id\":\"\(doomedRef)\",\"name\":\"IMG_0001.heic\",\"media_type\":\"image/heic\",\"size\":400,\"created_at\":\"\(oldStamp)\"}",
                ]
                let originalAttachmentIndex = "{\"version\":1,\"extra_field\":\"keep\",\"files\":["
                    + indexFiles.joined(separator: ",") + "]}"
                write(root, "file/index.json", originalAttachmentIndex)
                write(root, "projects.json", "{\"schema_version\":2,\"projects\":{},\"deleted_project_ids\":[]}")

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let policy = RetentionPolicy(keepCount: 1, retentionDays: 7)
                let plan = syncResult { try await cleanup.scan(now: now, policy: policy) }.value
                check("Cleanup.att.scanSucceeded", plan != nil)
                if let plan {
                    check("Cleanup.att.issueNil", plan.attachmentIssue == nil)
                    check("Cleanup.att.totals",
                          plan.attachmentTotalCount == 4 && plan.attachmentTotalBytes == 1000)
                    // 排序按 id 字典序；fresh 在 30 分钟保护内，recent 的引用来自存活会话。
                    check("Cleanup.att.deletions", plan.attachmentDeletions.map(\.id) == [orphan, doomedRef])
                    check("Cleanup.att.reclaimable", plan.reclaimableAttachmentBytes == 600)
                    check("Cleanup.att.nameFromIndex",
                          plan.attachmentDeletions.first?.name == "image.png")
                    check("Cleanup.att.sessionDeletion", plan.deletionItems.map(\.record.id) == ["session_old0001"])

                    // 桌面端运行中：附件阶段整体跳过，blob 与索引都不动。
                    let skipped = sync {
                        await cleanup.apply(plan: plan, now: now, allowAttachmentCleanup: false)
                    }
                    check("Cleanup.att.skipFlag", skipped.attachmentActionsSkipped)
                    check("Cleanup.att.skipNothingDeleted",
                          skipped.deletedAttachmentCount == 0 && skipped.attachmentIndexRecordsRemoved == 0)
                    check("Cleanup.att.skipBlobsKept",
                          exists(root, "files/\(orphan)") && exists(root, "files/\(doomedRef)"))
                    check("Cleanup.att.skipIndexUntouched",
                          readText(root, "file/index.json") == originalAttachmentIndex)

                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.att.failuresEmpty", outcome.failures.isEmpty)
                    check("Cleanup.att.deleted", outcome.deletedAttachmentCount == 2)
                    check("Cleanup.att.reclaimed", outcome.reclaimedAttachmentBytes == 600)
                    check("Cleanup.att.indexRemoved", outcome.attachmentIndexRecordsRemoved == 2)
                    check("Cleanup.att.notSkipped", !outcome.attachmentActionsSkipped)
                    check("Cleanup.att.orphanGone", !exists(root, "files/\(orphan)"))
                    check("Cleanup.att.doomedRefGone", !exists(root, "files/\(doomedRef)"))
                    check("Cleanup.att.referencedKept", exists(root, "files/\(recentRef)"))
                    check("Cleanup.att.freshKept", exists(root, "files/\(fresh)"))

                    let indexText = readText(root, "file/index.json") ?? ""
                    let indexJSON = (try? JSONSerialization.jsonObject(with: Data(indexText.utf8))) as? [String: Any]
                    let remaining = (indexJSON?["files"] as? [[String: Any]])?.compactMap { $0["id"] as? String }
                    check("Cleanup.att.indexKeptReferenced",
                          Set(remaining ?? []) == [recentRef, fresh])
                    check("Cleanup.att.indexPreserved",
                          (indexJSON?["version"] as? Int) == 1 && (indexJSON?["extra_field"] as? String) == "keep")
                    check("Cleanup.att.noBackup", anyBackupFiles(root).isEmpty)
                    check("Cleanup.att.indexTmpRemoved", !exists(root, "file/index.json.tmp"))
                }
            }

            // 附件索引缺失 / 损坏：整轮跳过附件阶段，blob 与索引原样不动。
            do {
                let root = makeRoot("attachbad")
                let bucket = "wd_attbad_111111111111"
                let blob = "f_dddddddd-dddd-4ddd-8ddd-dddddddddddd"
                write(root, "sessions/\(bucket)/session_live1/state.json",
                      state(cwd: "/w/bad", updatedAt: nowMs - 60_000))
                writeBytes(root, "files/\(blob)", 64)
                write(root, "file/index.json", "{not json")

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult { try await cleanup.scan(now: now, policy: RetentionPolicy()) }.value
                check("Cleanup.att.badIndex.issue", plan?.attachmentIssue != nil)
                check("Cleanup.att.badIndex.noDeletions", plan?.attachmentDeletions.isEmpty == true)
                check("Cleanup.att.badIndex.totals",
                      plan?.attachmentTotalCount == 1 && plan?.attachmentTotalBytes == 64)
                if let plan {
                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.att.badIndex.outcomeIssue", outcome.attachmentIssue != nil)
                    check("Cleanup.att.badIndex.nothingDeleted", outcome.deletedAttachmentCount == 0)
                    check("Cleanup.att.badIndex.indexUntouched", readText(root, "file/index.json") == "{not json")
                    check("Cleanup.att.badIndex.blobKept", exists(root, "files/\(blob)"))
                }
            }

            // 索引缺失（只有 files/）：同样整轮跳过，不凭目录内容瞎删。
            do {
                let root = makeRoot("attachnoindex")
                let bucket = "wd_attnoidx_111111111111"
                write(root, "sessions/\(bucket)/session_live1/state.json",
                      state(cwd: "/w/noidx", updatedAt: nowMs - 60_000))
                writeBytes(root, "files/f_eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee", 16)

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult { try await cleanup.scan(now: now, policy: RetentionPolicy()) }.value
                check("Cleanup.att.noIndex.issue", plan?.attachmentIssue?.contains("未找到") == true)
                check("Cleanup.att.noIndex.noDeletions", plan?.attachmentDeletions.isEmpty == true)
            }

            // sessions 根目录不存在：抛出的错误能被调用方区分出来。
            do {
                let root = makeRoot("missing")
                try? fm.createDirectory(at: root, withIntermediateDirectories: true)
                let cleanup = SessionCleanup(kimiCodeHome: root.appendingPathComponent("nope", isDirectory: true))
                let result = syncResult { try await cleanup.scan(now: now, policy: RetentionPolicy()) }
                var missingPath: String?
                if case .failure(let error) = result,
                   let cleanupError = error as? SessionCleanupError,
                   case .sessionsRootMissing(let path) = cleanupError {
                    missingPath = path
                }
                check("Cleanup.missingRoot.distinguishable", missingPath?.hasSuffix("/nope/sessions") == true)
                check("Cleanup.missingRoot.noPlan", result.value == nil)
                check("Cleanup.missingRoot.message",
                      missingPath.map { SessionCleanupError.sessionsRootMissing($0).message.contains($0) } == true)
            }
        }

        // MARK: - 清理的菜单项与偏好默认值

        do {
            let items = StatusBarPresenter.renderMenu(.init(), now: now)
            let titles = items.map(\.title)
            let refreshIdx = titles.firstIndex(of: "立即刷新")
            let cleanupIdx = titles.firstIndex(of: "清理 session 文件…")
            let quitIdx = titles.firstIndex(of: "退出")
            let cleanupItem = items.first { $0.title == "清理 session 文件…" }

            check("Menu.cleanup.exists", cleanupIdx != nil)
            check("Menu.cleanup.afterRefresh", (refreshIdx ?? -1) < (cleanupIdx ?? -1))
            check("Menu.cleanup.beforeQuit", (cleanupIdx ?? Int.max) < (quitIdx ?? Int.min))
            check("Menu.cleanup.enabled", cleanupItem?.enabled == true)
            check("Menu.cleanup.noKeyEquivalent", cleanupItem?.key.isEmpty == true)
            check("Menu.cleanup.action", cleanupItem?.action == .cleanupSessions)
            // 独立成组：前后各一条分隔线。
            let beforeIsSeparator = cleanupIdx.map {
                $0 > 0 && items[$0 - 1].title.isEmpty && items[$0 - 1].action == nil && items[$0 - 1].submenu == nil
            } ?? false
            let afterIsSeparator = cleanupIdx.map {
                $0 + 1 < items.count && items[$0 + 1].title.isEmpty
                    && items[$0 + 1].action == nil && items[$0 + 1].submenu == nil
            } ?? false
            check("Menu.cleanup.ownGroup", beforeIsSeparator && afterIsSeparator)
            // 每次打开菜单都重建：不依赖任何状态（空 Inputs 下也在）。
            check("Menu.cleanup.stateIndependent",
                  StatusBarPresenter.renderMenu(.init(configMissing: true), now: now)
                      .map(\.title).contains("清理 session 文件…"))
        }

        do {
            let suiteName = "kimi-companion-selfcheck-\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suiteName) else {
                check("Settings.cleanup.suiteAvailable", false)
                return finish(&failures)
            }
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let store = SettingsStore(defaults: defaults)
            check("Settings.cleanup.defaults", store.cleanupKeepCount == 3 && store.cleanupRetentionDays == 7)
            check("Settings.cleanup.defaultConstants",
                  SettingsStore.defaultCleanupKeepCount == 3 && SettingsStore.defaultCleanupRetentionDays == 7)
            check("Settings.cleanup.noWriteOnInit",
                  defaults.object(forKey: SettingsStore.cleanupKeepCountKey) == nil
                      && defaults.object(forKey: SettingsStore.cleanupRetentionDaysKey) == nil)

            store.cleanupKeepCount = 5
            store.cleanupRetentionDays = 30
            check("Settings.cleanup.persistsKeepCount", defaults.integer(forKey: SettingsStore.cleanupKeepCountKey) == 5)
            check("Settings.cleanup.persistsRetentionDays",
                  defaults.object(forKey: SettingsStore.cleanupRetentionDaysKey) as? Int == 30)

            let restored = SettingsStore(defaults: defaults)
            check("Settings.cleanup.restores", restored.cleanupKeepCount == 5 && restored.cleanupRetentionDays == 30)

            // 0 是保留天数的合法值（不限天数），必须与「从未设置」区分开。
            store.cleanupRetentionDays = 0
            check("Settings.cleanup.persistsUnlimitedDays",
                  defaults.object(forKey: SettingsStore.cleanupRetentionDaysKey) as? Int == 0)
            check("Settings.cleanup.restoresUnlimitedDays",
                  SettingsStore(defaults: defaults).cleanupRetentionDays == 0)

            // 0 是 Keep Count 的合法值，必须与「从未设置」区分开（不能回退到默认 3）。
            defaults.set(0, forKey: SettingsStore.cleanupKeepCountKey)
            let zeroKeep = SettingsStore(defaults: defaults)
            check("Settings.cleanup.persistsZeroKeep", zeroKeep.cleanupKeepCount == 0)

            defaults.set(999, forKey: SettingsStore.cleanupKeepCountKey)
            defaults.set(-3, forKey: SettingsStore.cleanupRetentionDaysKey)
            let clamped = SettingsStore(defaults: defaults)
            check("Settings.cleanup.clampsHigh", clamped.cleanupKeepCount == 10)
            check("Settings.cleanup.clampsLow", clamped.cleanupRetentionDays == 0)
            check("Settings.cleanup.clampHelpers",
                  SettingsStore.clampKeepCount(-5) == 0 && SettingsStore.clampKeepCount(999) == 10
                      && SettingsStore.clampRetentionDays(-1) == 0 && SettingsStore.clampRetentionDays(999) == 30)
            check("Settings.cleanup.retentionSnapsToOptions",
                  SettingsStore.clampRetentionDays(0) == 0 && SettingsStore.clampRetentionDays(4) == 3
                      && SettingsStore.clampRetentionDays(6) == 5 && SettingsStore.clampRetentionDays(8) == 7
                      && SettingsStore.clampRetentionDays(20) == 30)
            check("Settings.cleanup.options",
                  SettingsStore.cleanupKeepCountRange == 0...10
                      && SettingsStore.cleanupRetentionDaysOptions == [0, 3, 5, 7, 30])

            // 存量菜单栏 provider 值：未知 → 一次性自愈写回，键从未存在时不写盘；
            // 已启用的 `opencode-go` 原样保留。
            defaults.set("opencode-go", forKey: SettingsStore.providerKey)
            let keptOpencode = SettingsStore(defaults: defaults, fallbackProvider: .kimi)
            check("Settings.provider.opencodeRestored", keptOpencode.selectedProvider == .opencodeGo)
            check("Settings.provider.opencodeNotHealed",
                  defaults.string(forKey: SettingsStore.providerKey) == "opencode-go")

            defaults.set("zenmux", forKey: SettingsStore.providerKey)
            let healedUnknown = SettingsStore(defaults: defaults, fallbackProvider: .deepseek)
            check("Settings.provider.unknownFallsBack", healedUnknown.selectedProvider == .deepseek)
            check("Settings.provider.unknownHealsStored",
                  defaults.string(forKey: SettingsStore.providerKey) == "deepseek")

            defaults.set("deepseek", forKey: SettingsStore.providerKey)
            check("Settings.provider.validRestored",
                  SettingsStore(defaults: defaults).selectedProvider == .deepseek)

            defaults.removeObject(forKey: SettingsStore.providerKey)
            _ = SettingsStore(defaults: defaults)
            check("Settings.provider.noWriteWhenAbsent",
                  defaults.object(forKey: SettingsStore.providerKey) == nil)

            // 「自动」开关：默认关闭、键不存在时不写盘、持久化可恢复（ADR-0013）。
            defaults.removeObject(forKey: SettingsStore.autoKey)
            let fresh = SettingsStore(defaults: defaults)
            check("Settings.auto.defaultOff", fresh.autoEnabled == false)
            check("Settings.auto.noWriteOnInit", defaults.object(forKey: SettingsStore.autoKey) == nil)
            fresh.autoEnabled = true
            check("Settings.auto.persists", defaults.bool(forKey: SettingsStore.autoKey))
            check("Settings.auto.restores", SettingsStore(defaults: defaults).autoEnabled)
            fresh.autoEnabled = false
            check("Settings.auto.persistsOff", defaults.bool(forKey: SettingsStore.autoKey) == false)
            // 自动开关与显式选择正交：开关不改写 selectedProvider 键。
            check("Settings.auto.keepsExplicitProvider", defaults.string(forKey: SettingsStore.providerKey) == nil)

            // Provider 停用开关（ADR-0020）：默认全启用、键不存在不写盘、持久化可恢复。
            defaults.removeObject(forKey: SettingsStore.disabledProvidersKey)
            let toggleStore = SettingsStore(defaults: defaults)
            check("Settings.providers.defaultAllEnabled",
                  toggleStore.enabledProviders == ProviderID.supported)
            check("Settings.providers.defaultNotPersisted",
                  defaults.object(forKey: SettingsStore.disabledProvidersKey) == nil)

            toggleStore.setEnabled(false, for: .opencodeGo)
            toggleStore.setEnabled(false, for: .deepseek)
            check("Settings.providers.enabledOrder",
                  toggleStore.enabledProviders == [.commandCode, .kimi])
            check("Settings.providers.isEnabled",
                  toggleStore.isEnabled(.kimi) && !toggleStore.isEnabled(.deepseek))
            check("Settings.providers.persistSorted",
                  defaults.stringArray(forKey: SettingsStore.disabledProvidersKey)
                  == ["deepseek", "opencode-go"])
            check("Settings.providers.restores",
                  SettingsStore(defaults: defaults).disabledProviders == [.deepseek, .opencodeGo])
            toggleStore.setEnabled(true, for: .deepseek)
            check("Settings.providers.reenable",
                  toggleStore.isEnabled(.deepseek) && !toggleStore.isEnabled(.opencodeGo))

            // 非法 rawValue 读取时忽略，但初始化不自愈写盘（沿用既有纪律）。
            defaults.set(["zenmux", "deepseek"], forKey: SettingsStore.disabledProvidersKey)
            let dirtyToggle = SettingsStore(defaults: defaults)
            check("Settings.providers.ignoresUnknown", dirtyToggle.disabledProviders == [.deepseek])
            check("Settings.providers.noHealOnInit",
                  defaults.stringArray(forKey: SettingsStore.disabledProvidersKey)
                  == ["zenmux", "deepseek"])

            // CommandCode 本地代理开关默认关闭、键不存在不写盘、可持久化（ADR-0021）。
            defaults.removeObject(forKey: SettingsStore.commandCodeProxyEnabledKey)
            defaults.removeObject(forKey: SettingsStore.commandCodeProxyUpstreamKey)
            let freshProxy = SettingsStore(defaults: defaults)
            check("Settings.proxy.defaultOff", freshProxy.commandCodeProxyEnabled == false)
            check("Settings.proxy.noWriteOnInit",
                  defaults.object(forKey: SettingsStore.commandCodeProxyEnabledKey) == nil
                      && defaults.object(forKey: SettingsStore.commandCodeProxyUpstreamKey) == nil)
            check("Settings.proxy.upstreamNilByDefault", freshProxy.commandCodeProxyUpstreamBaseURL == nil)
            freshProxy.commandCodeProxyEnabled = true
            freshProxy.commandCodeProxyUpstreamBaseURL = "https://api.commandcode.ai/provider/v1"
            check("Settings.proxy.persistsEnabled", defaults.bool(forKey: SettingsStore.commandCodeProxyEnabledKey))
            let restoredProxy = SettingsStore(defaults: defaults)
            check("Settings.proxy.restores",
                  restoredProxy.commandCodeProxyEnabled
                      && restoredProxy.commandCodeProxyUpstreamBaseURL == "https://api.commandcode.ai/provider/v1")
            restoredProxy.commandCodeProxyUpstreamBaseURL = nil
            check("Settings.proxy.clearsUpstream",
                  defaults.object(forKey: SettingsStore.commandCodeProxyUpstreamKey) == nil)

            // 配额抓取 / 代理转发的代理上游解析：关闭 → nil；开启无记录 → 官方默认；开启有记录 → 记录值。
            defaults.set(false, forKey: SettingsStore.commandCodeProxyEnabledKey)
            defaults.set("https://custom.example/provider/v1", forKey: SettingsStore.commandCodeProxyUpstreamKey)
            check("Settings.proxy.overrideDisabledNil",
                  SettingsStore.commandCodeUpstreamOverride(in: defaults) == nil)
            defaults.set(true, forKey: SettingsStore.commandCodeProxyEnabledKey)
            check("Settings.proxy.overrideUsesStored",
                  SettingsStore.commandCodeUpstreamOverride(in: defaults)
                  == "https://custom.example/provider/v1")
            defaults.removeObject(forKey: SettingsStore.commandCodeProxyUpstreamKey)
            check("Settings.proxy.overrideFallsBackDefault",
                  SettingsStore.commandCodeUpstreamOverride(in: defaults)
                  == CommandCodeProxyConfigurator.defaultUpstreamBaseURL)
            defaults.set("   ", forKey: SettingsStore.commandCodeProxyUpstreamKey)
            check("Settings.proxy.overrideBlankFallsBackDefault",
                  SettingsStore.commandCodeUpstreamOverride(in: defaults)
                  == CommandCodeProxyConfigurator.defaultUpstreamBaseURL)
        }

        // MARK: - LogoCatalog / 落地资源

        do {
            let repoRoot = FileManager.default.currentDirectoryPath
            let needed: [(ProviderID, String)] = [
                (.deepseek, "Resources/provider_deepseek@2x.png"),
                (.deepseek, "Resources/provider_deepseek@3x.png"),
                (.opencodeGo, "Resources/provider_opencode_go@2x.png"),
                (.opencodeGo, "Resources/provider_opencode_go@3x.png"),
                (.kimi, "Resources/provider_kimi@2x.png"),
                (.kimi, "Resources/provider_kimi@3x.png"),
            ]
            let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            for (pid, name) in needed {
                let url = URL(fileURLWithPath: "\(repoRoot)/\(name)")
                guard let data = try? Data(contentsOf: url), data.count >= 8 else {
                    check("Logo.present.\(pid.rawValue).\(name)", false)
                    continue
                }
                check("Logo.signature.\(name)", [UInt8](data.prefix(8)) == png)
                let img = NSImage(contentsOf: url)
                check("Logo.nsimage.\(name)", img != nil)
                if let img {
                    img.setValue(true, forKey: "template")
                    // 注意：NSImage 的 KVC key 是 'template' 而不是 'isTemplate'（ObjC property 名）。
                    check("Logo.template.\(name)", img.isTemplate)
                }
            }
            // 未匹配 provider → nil（宁可只显示文字，也不借用别家 logo）。
            check("Logo.baseName.deepseek", LogoCatalog.assetBaseName(for: .deepseek) == "provider_deepseek")
            check("Logo.baseName.opencodeGo", LogoCatalog.assetBaseName(for: .opencodeGo) == "provider_opencode_go")
            check("Logo.baseName.kimi", LogoCatalog.assetBaseName(for: .kimi) == "provider_kimi")
            check("Logo.baseName.unknownNil", LogoCatalog.assetBaseName(for: .unknown) == nil)
            check("Logo.image.unknownNil", LogoCatalog.image(for: .unknown) == nil)
            // 每个受支持 provider 都必须有落地 logo（含 Kimi）—— 缺一个就会在菜单栏退化成纯文字。
            // 每个受支持 provider 都必须有落地 logo —— 缺一个就会在菜单栏退化成纯文字。
            check("Logo.baseName.allSupported",
                  ProviderID.supported.allSatisfy { LogoCatalog.assetBaseName(for: $0) != nil })
            // CommandCode 的 logo 由 `Tools/make-provider-logo.swift` 从官方 favicon 提取白线生成。
            check("Logo.baseName.commandCode",
                  LogoCatalog.assetBaseName(for: .commandCode) == "provider_commandcode")
            // CommandCode 的 logo 必须是「白色线条 + 透明底」：直接拷官方 favicon 会是
            // 不透明圆角方块，template 渲染下糊成实心矩形。
            let logoPath = FileManager.default.currentDirectoryPath + "/Resources/provider_commandcode@2x.png"
            if let img = NSImage(contentsOfFile: logoPath),
               let rep = NSBitmapImageRep(data: img.tiffRepresentation!) {
                check("Logo.commandCode.size", rep.pixelsWide == 32 && rep.pixelsHigh == 32)
                // 四角必须透明（没有底色方块）。
                let corners = [(0, 0), (31, 0), (0, 31), (31, 31)]
                check("Logo.commandCode.cornersTransparent",
                      corners.allSatisfy { rep.colorAt(x: $0.0, y: $0.1)?.alphaComponent ?? 1 < 0.1 })
                var opaquePixels = 0
                for y in 0..<rep.pixelsHigh {
                    for x in 0..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 {
                        opaquePixels += 1
                    }
                }
                // 线条应占约三成面积：太少 = 提取失败，太多 = 底色没去掉。
                let ratio = Double(opaquePixels) / Double(rep.pixelsWide * rep.pixelsHigh)
                check("Logo.commandCode.strokeRatio", ratio > 0.15 && ratio < 0.55)
            } else {
                check("Logo.commandCode.loadable", false)
            }

            // 无 Resources 的裸二进制（swift run）下不应崩，且未知 provider 仍为 nil。
            let availability = LogoCatalog.debugAssertsAvailable(bundle: .main)
            check("Logo.debugAsserts.keys", Set(availability.keys) == Set(ProviderID.allCases.map { String(describing: $0) }))
        }

        // MARK: - CommandCode 本地代理（ADR-0021）：session 标识抽取与校验

        do {
            let identity = CommandCodeSessionIdentity.self
            check("Proxy.Identity.validAscii", identity.isValid("abc-123_XYZ"))
            check("Proxy.Identity.accept256", identity.isValid(String(repeating: "a", count: 256)))
            check("Proxy.Identity.rejectEmpty", !identity.isValid(""))
            check("Proxy.Identity.rejectNull", !identity.isValid("null") && !identity.isValid("undefined"))
            check("Proxy.Identity.rejectNonAscii", !identity.isValid("会话") && !identity.isValid("abc\n"))
            check("Proxy.Identity.rejectOver256", !identity.isValid(String(repeating: "a", count: 257)))

            let bothBody = Data(#"{"prompt_cache_key":"sess-abc","metadata":{"user_id":"anth-1"}}"#.utf8)
            check("Proxy.Identity.prefersPromptCacheKey",
                  identity.extractBodySessionID(from: bothBody) == "sess-abc")
            let metadataOnly = Data(#"{"metadata":{"user_id":"sess-anth"}}"#.utf8)
            check("Proxy.Identity.fallsBackMetadata",
                  identity.extractBodySessionID(from: metadataOnly) == "sess-anth")
            let invalidPrompt = Data(#"{"prompt_cache_key":"null","metadata":{"user_id":"ok"}}"#.utf8)
            check("Proxy.Identity.invalidPromptFallsBack",
                  identity.extractBodySessionID(from: invalidPrompt) == "ok")
            check("Proxy.Identity.missing", identity.extractBodySessionID(from: Data(#"{"model":"x"}"#.utf8)) == nil)
            check("Proxy.Identity.notObject", identity.extractBodySessionID(from: Data(#"[1,2]"#.utf8)) == nil)
            check("Proxy.Identity.notJSON", identity.extractBodySessionID(from: Data("not json".utf8)) == nil)

            check("Proxy.Inject.none",
                  identity.resolve(existingHeader: nil, body: Data(#"{}"#.utf8)) == .none)
            check("Proxy.Inject.fromBody",
                  identity.resolve(existingHeader: nil, body: bothBody) == .inject("sess-abc"))
            check("Proxy.Inject.emptyExisting",
                  identity.resolve(existingHeader: "", body: bothBody) == .inject("sess-abc"))
            check("Proxy.Inject.keepExisting",
                  identity.resolve(existingHeader: "manual-id", body: bothBody) == .keepExisting("manual-id"))
        }

        // MARK: - CommandCode 本地代理（ADR-0021）：base_url 文本手术与配置托管

        do {
            let editor = CommandCodeBaseURLEditor.self
            let sample = """
            # top
            default_model = "CommandCode/deepseek/deepseek-v4.1-flash"

            [providers.CommandCode]
            type = "openai_responses"
            api_key = "sk-test"
            base_url = "https://api.commandcode.ai/provider/v1" # keep me

            [providers.Kimi]
            base_url = "https://api.moonshot.cn/v1"
            """
            check("Proxy.Editor.replaces",
                  editor.replacingBaseURL(in: sample, with: "http://127.0.0.1:48620/provider/v1")
                    == .success(sample.replacingOccurrences(
                        of: "https://api.commandcode.ai/provider/v1",
                        with: "http://127.0.0.1:48620/provider/v1"
                    )))
            check("Proxy.Editor.current",
                  editor.baseURL(in: sample) == .success("https://api.commandcode.ai/provider/v1"))

            let quotedSection = """
            [providers."CommandCode"]
            api_key = "sk-test"
            base_url = 'https://api.commandcode.ai/provider/v1'
            """
            check("Proxy.Editor.quotedSection",
                  editor.baseURL(in: quotedSection) == .success("https://api.commandcode.ai/provider/v1"))
            check("Proxy.Editor.singleQuoteReplace",
                  editor.replacingBaseURL(in: quotedSection, with: "http://127.0.0.1:48620/provider/v1")
                    == .success(quotedSection.replacingOccurrences(
                        of: "https://api.commandcode.ai/provider/v1",
                        with: "http://127.0.0.1:48620/provider/v1"
                    )))
            check("Proxy.Editor.missingSection",
                  editor.baseURL(in: "[providers.Kimi]\nbase_url = \"x\"\n") == .failure(.providerSectionMissing))
            check("Proxy.Editor.missingKey",
                  editor.baseURL(in: "[providers.CommandCode]\ntype = \"x\"\n") == .failure(.baseURLMissing))
            check("Proxy.Editor.unquotedValue",
                  editor.baseURL(in: "[providers.CommandCode]\nbase_url = 123\n") == .failure(.unsupportedValueShape))

            check("Proxy.Config.localBaseURL",
                  CommandCodeProxyConfigurator.localBaseURL(
                    forUpstream: "https://api.commandcode.ai/provider/v1", port: 48620
                  ) == "http://127.0.0.1:48620/provider/v1")
            check("Proxy.Config.localBaseURLTrimsSlash",
                  CommandCodeProxyConfigurator.localBaseURL(
                    forUpstream: "https://api.commandcode.ai/provider/v1/", port: 48620
                  ) == "http://127.0.0.1:48620/provider/v1")
            check("Proxy.Config.localBaseURLRejectsHTTP",
                  CommandCodeProxyConfigurator.localBaseURL(
                    forUpstream: "http://api.commandcode.ai/provider/v1", port: 48620
                  ) == nil)

            let fm = FileManager.default
            let dir = fm.temporaryDirectory
                .appendingPathComponent("kimi-companion-proxy-\(UUID().uuidString)", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: dir) }
            let file = dir.appendingPathComponent("config.toml")
            let upstream = "https://api.commandcode.ai/provider/v1"
            let local = "http://127.0.0.1:48620/provider/v1"
            let port: UInt16 = 48620
            let configurator = CommandCodeProxyConfigurator(configPath: file, port: port)

            try? Data(sample.utf8).write(to: file)
            let plan = configurator.planEnable(storedUpstream: nil)
            check("Proxy.Config.plan", plan == .success(.init(
                upstream: upstream, currentBaseURL: upstream, localBaseURL: local, needsRewrite: true
            )))
            let enableResult = plan.value.map { configurator.applyEnable($0) }
            check("Proxy.Config.enableResult",
                  enableResult == .success(.rewritten(upstream: upstream, newBaseURL: local)))
            let afterEnable = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            check("Proxy.Config.enableRewroteBaseURL",
                  CommandCodeBaseURLEditor.baseURL(in: afterEnable) == .success(local))
            check("Proxy.Config.enablePreservedRest",
                  afterEnable.contains("default_model = \"CommandCode/deepseek/deepseek-v4.1-flash\"")
                      && afterEnable.contains("base_url = \"https://api.moonshot.cn/v1\"")
                      && afterEnable.contains("# keep me"))
            check("Proxy.Config.noBackups",
                  ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() == ["config.toml"])
            check("Proxy.Config.alreadyLocalPlan",
                  configurator.planEnable(storedUpstream: upstream) == .success(.init(
                      upstream: upstream, currentBaseURL: local, localBaseURL: local, needsRewrite: false
                  )))
            check("Proxy.Config.disableRestores",
                  configurator.disable(storedUpstream: upstream) == .success(.restored(upstream: upstream)))
            let afterDisable = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            check("Proxy.Config.disableRestoredBaseURL",
                  CommandCodeBaseURLEditor.baseURL(in: afterDisable) == .success(upstream))
            check("Proxy.Config.disableAlreadyUpstream",
                  configurator.disable(storedUpstream: upstream) == .success(.alreadyUpstream(upstream: upstream)))

            let driftedText = "[providers.CommandCode]\nbase_url = \"https://custom.example/provider/v1\"\n"
            try? Data(driftedText.utf8).write(to: file)
            check("Proxy.Config.planDrift",
                  configurator.planEnable(storedUpstream: upstream) == .failure(.drifted(current: "https://custom.example/provider/v1")))
            check("Proxy.Config.disableLeftUntouched",
                  configurator.disable(storedUpstream: upstream)
                    == .success(.leftUntouched(current: "https://custom.example/provider/v1")))
            check("Proxy.Config.driftFileUntouched",
                  (try? String(contentsOf: file, encoding: .utf8)) == driftedText)

            let otherLocalText = "[providers.CommandCode]\nbase_url = \"http://127.0.0.1:48620/other\"\n"
            try? Data(otherLocalText.utf8).write(to: file)
            check("Proxy.Config.disableOtherLocalLeftUntouched",
                  configurator.disable(storedUpstream: upstream)
                    == .success(.leftUntouched(current: "http://127.0.0.1:48620/other")))
            check("Proxy.Config.otherLocalFileUntouched",
                  (try? String(contentsOf: file, encoding: .utf8)) == otherLocalText)

            let missingKeyText = "[providers.CommandCode]\ntype = \"openai_responses\"\n"
            try? Data(missingKeyText.utf8).write(to: file)
            check("Proxy.Config.planMissingKeyFails",
                  configurator.planEnable(storedUpstream: nil) == .failure(.edit(.baseURLMissing)))
            check("Proxy.Config.missingKeyFileUntouched",
                  (try? String(contentsOf: file, encoding: .utf8)) == missingKeyText)

            let missingFile = CommandCodeProxyConfigurator(
                configPath: dir.appendingPathComponent("gone.toml"), port: port
            )
            check("Proxy.Config.missingFileFails",
                  missingFile.planEnable(storedUpstream: nil) == .failure(.configMissing))
            check("Proxy.Config.messages",
                  [CommandCodeProxyConfigurator.Failure.configMissing,
                   .unreadable,
                   .edit(.providerSectionMissing),
                   .edit(.baseURLMissing),
                   .edit(.unsupportedValueShape),
                   .concurrentlyModified,
                   .writeFailed,
                   .unsupportedUpstream("http://x"),
                   .drifted(current: "https://x"),
                   .unexpectedLocalBaseURL("http://127.0.0.1:48620/provider/v1")]
                    .allSatisfy { !CommandCodeProxyConfigurator.message(for: $0).isEmpty })
        }

        // MARK: - CommandCode 本地代理（ADR-0021）：HTTP 服务器端到端（本地回环 + fake 上游）

        do {
            struct CallResult: @unchecked Sendable {
                let status: Int
                let body: Data
                let contentType: String?
            }

            final class FakeUpstream: ProxyUpstreamClient, @unchecked Sendable {
                private let lock = NSLock()
                private var recorded: [ProxyUpstreamRequest] = []
                var head = ProxyUpstreamResponseHead(statusCode: 200, headers: [])
                var chunks: [Data] = []
                var failure: Error?
                var bodyOverride: ProxyUpstreamBody?

                func configure(
                    head: ProxyUpstreamResponseHead,
                    chunks: [Data],
                    failure: Error? = nil
                ) {
                    lock.lock()
                    self.head = head
                    self.chunks = chunks
                    self.failure = failure
                    self.bodyOverride = nil
                    lock.unlock()
                }

                func setBodyOverride(_ body: ProxyUpstreamBody?) {
                    lock.lock()
                    self.bodyOverride = body
                    lock.unlock()
                }

                func resetRequests() {
                    lock.lock()
                    recorded = []
                    lock.unlock()
                }

                func requests() -> [ProxyUpstreamRequest] {
                    lock.lock()
                    defer { lock.unlock() }
                    return recorded
                }

                func send(_ request: ProxyUpstreamRequest) async throws -> ProxyUpstreamResponse {
                    let snapshot: (
                        head: ProxyUpstreamResponseHead,
                        chunks: [Data],
                        failure: Error?,
                        override: ProxyUpstreamBody?
                    ) = lock.withLock {
                        recorded.append(request)
                        return (self.head, self.chunks, self.failure, self.bodyOverride)
                    }
                    let head = snapshot.head
                    let chunks = snapshot.chunks
                    if let failure = snapshot.failure { throw failure }
                    if let override = snapshot.override {
                        return ProxyUpstreamResponse(head: head, body: override)
                    }
                    return ProxyUpstreamResponse(
                        head: head,
                        body: ProxyUpstreamBody(chunks: chunks, cancel: {})
                    )
                }
            }

            func upstreamHeader(_ request: ProxyUpstreamRequest, _ name: String) -> String? {
                request.headers.filter { $0.name.lowercased() == name.lowercased() }.map(\.value).last
            }

            let fake = FakeUpstream()
            let server = try? CommandCodeProxyServer(
                port: 0,
                upstreamBaseURL: "https://upstream.test/provider/v1",
                upstreamClient: fake
            )
            check("Proxy.Server.init", server != nil)
            if let server {
                let started = server.start(timeout: 3)
                check("Proxy.Server.start", started.value != nil)
                if let port = started.value {
                    let session = URLSession(configuration: URLSessionHTTPClient.ephemeralConfiguration())

                    func call(_ request: URLRequest) -> Result<CallResult, Error> {
                        syncResult {
                            let (data, response) = try await session.data(for: request)
                            guard let http = response as? HTTPURLResponse else {
                                throw URLError(.badServerResponse)
                            }
                            return CallResult(
                                status: http.statusCode,
                                body: data,
                                contentType: http.value(forHTTPHeaderField: "Content-Type")
                            )
                        }
                    }

                    func makeRequest(
                        path: String,
                        method: String = "POST",
                        headers: [String: String] = [:],
                        body: Data? = nil
                    ) -> URLRequest {
                        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
                        request.httpMethod = method
                        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
                        request.httpBody = body
                        return request
                    }

                    // 1. 流式响应 + 从 prompt_cache_key 注入 header + 头/体/查询串透传。
                    let promptBody = Data(#"{"model":"deepseek/deepseek-v4.1-flash","input":"hi","prompt_cache_key":"sess-A"}"#.utf8)
                    fake.configure(
                        head: ProxyUpstreamResponseHead(statusCode: 200, headers: [
                            ProxyHeader(name: "Content-Type", value: "text/event-stream"),
                            ProxyHeader(name: "X-Upstream", value: "yes"),
                        ]),
                        chunks: [Data("data: 1\n\n".utf8), Data("data: 2\n\n".utf8)]
                    )
                    let ok = call(makeRequest(
                        path: "/provider/v1/responses?x=1",
                        headers: [
                            "Authorization": "Bearer key",
                            "Content-Type": "application/json",
                            "x-cmd-zdr": "1",
                        ],
                        body: promptBody
                    ))
                    check("Proxy.Server.okStatus", ok.value?.status == 200)
                    check("Proxy.Server.streamedBody",
                          ok.value?.body == Data("data: 1\n\ndata: 2\n\n".utf8))
                    check("Proxy.Server.contentType", ok.value?.contentType == "text/event-stream")
                    let firstRequest = fake.requests().first
                    check("Proxy.Server.forwardedOnce", fake.requests().count == 1)
                    check("Proxy.Server.upstreamURL",
                          firstRequest?.url.absoluteString == "https://upstream.test/provider/v1/responses?x=1")
                    check("Proxy.Server.method", firstRequest?.method == "POST")
                    check("Proxy.Server.injectedPromptKey",
                          firstRequest.map { upstreamHeader($0, "CommandCode-Session-Id") == "sess-A" } == true)
                    check("Proxy.Server.authPassed",
                          firstRequest.map { upstreamHeader($0, "Authorization") == "Bearer key" } == true)
                    check("Proxy.Server.zdrPassed",
                          firstRequest.map { upstreamHeader($0, "x-cmd-zdr") == "1" } == true)
                    check("Proxy.Server.contentTypePassed",
                          firstRequest.map { upstreamHeader($0, "Content-Type") == "application/json" } == true)
                    check("Proxy.Server.bodyUntouched", firstRequest?.body == promptBody)
                    check("Proxy.Server.noHostHeader",
                          firstRequest.map { upstreamHeader($0, "Host") == nil } == true)
                    check("Proxy.Server.stripsAcceptEncoding",
                          firstRequest.map { upstreamHeader($0, "Accept-Encoding") == nil } == true)

                    // 2. 已有 header 原样保留，不覆盖。
                    fake.resetRequests()
                    _ = call(makeRequest(
                        path: "/provider/v1/responses",
                        headers: ["CommandCode-Session-Id": "manual-id"],
                        body: promptBody
                    ))
                    check("Proxy.Server.keepsExistingHeader",
                          fake.requests().first.map { upstreamHeader($0, "CommandCode-Session-Id") == "manual-id" } == true)
                    check("Proxy.Server.existingHeaderNotDuplicated",
                          fake.requests().first.map {
                              $0.headers.filter { $0.name.lowercased() == "commandcode-session-id" }.count == 1
                          } == true)

                    // 3. 取不到合法标识 → 不补 header，原样转发。
                    fake.resetRequests()
                    _ = call(makeRequest(
                        path: "/provider/v1/responses",
                        headers: ["Content-Type": "application/json"],
                        body: Data(#"{"model":"x"}"#.utf8)
                    ))
                    check("Proxy.Server.noHeaderWhenMissing",
                          fake.requests().first.map { upstreamHeader($0, "CommandCode-Session-Id") == nil } == true)

                    // 4. /messages 的 metadata.user_id。
                    fake.resetRequests()
                    _ = call(makeRequest(
                        path: "/provider/v1/messages",
                        headers: ["Content-Type": "application/json"],
                        body: Data(#"{"metadata":{"user_id":"sess-anth"}}"#.utf8)
                    ))
                    check("Proxy.Server.anthropicMetadata",
                          fake.requests().first.map { upstreamHeader($0, "CommandCode-Session-Id") == "sess-anth" } == true)

                    // 5. /models 透传（无 body 不补 header）。
                    fake.configure(
                        head: ProxyUpstreamResponseHead(statusCode: 200, headers: [
                            ProxyHeader(name: "Content-Type", value: "application/json"),
                        ]),
                        chunks: [Data(#"{"data":[]}"#.utf8)]
                    )
                    fake.resetRequests()
                    let models = call(makeRequest(path: "/provider/v1/models", method: "GET"))
                    check("Proxy.Server.modelsStatus", models.value?.status == 200)
                    check("Proxy.Server.modelsBody", models.value?.body == Data(#"{"data":[]}"#.utf8))
                    check("Proxy.Server.modelsMethod", fake.requests().first?.method == "GET")
                    check("Proxy.Server.modelsNoSession",
                          fake.requests().first.map { upstreamHeader($0, "CommandCode-Session-Id") == nil } == true)

                    // 6. 前缀之外 404，且不打上游；路径穿越（含百分号编码）同样拒绝。
                    fake.resetRequests()
                    let outside = call(makeRequest(path: "/alpha/billing/credits", method: "GET"))
                    check("Proxy.Server.outsideStatus", outside.value?.status == 404)
                    check("Proxy.Server.outsideNoUpstream", fake.requests().isEmpty)
                    fake.resetRequests()
                    let traversal = call(makeRequest(
                        path: "/provider/v1/../alpha/billing/credits", method: "GET"
                    ))
                    check("Proxy.Server.traversalRejected", traversal.value?.status == 400)
                    check("Proxy.Server.traversalNoUpstream", fake.requests().isEmpty)
                    let encodedTraversal = call(makeRequest(
                        path: "/provider/v1/%2e%2e/alpha/billing/credits", method: "GET"
                    ))
                    check("Proxy.Server.encodedTraversalRejected", encodedTraversal.value?.status == 400)
                    check("Proxy.Server.encodedTraversalNoUpstream", fake.requests().isEmpty)

                    // 7. 上游 4xx 状态码与错误体原样透传。
                    fake.configure(
                        head: ProxyUpstreamResponseHead(statusCode: 400, headers: [
                            ProxyHeader(name: "Content-Type", value: "application/json"),
                        ]),
                        chunks: [Data(#"{"error":{"code":"session_id_required"}}"#.utf8)]
                    )
                    let upstreamError = call(makeRequest(
                        path: "/provider/v1/responses",
                        headers: ["Content-Type": "application/json"],
                        body: promptBody
                    ))
                    check("Proxy.Server.upstreamStatusPassed", upstreamError.value?.status == 400)
                    check("Proxy.Server.upstreamBodyPassed",
                          upstreamError.value?.body == Data(#"{"error":{"code":"session_id_required"}}"#.utf8))

                    // 8. 代理自身连不上上游：502 / 504 合成错误信封。
                    fake.configure(
                        head: ProxyUpstreamResponseHead(statusCode: 200, headers: []),
                        chunks: [],
                        failure: URLError(.timedOut)
                    )
                    let timeout = call(makeRequest(
                        path: "/provider/v1/responses",
                        headers: ["Content-Type": "application/json"],
                        body: promptBody
                    ))
                    check("Proxy.Server.timeoutStatus", timeout.value?.status == 504)
                    if let data = timeout.value?.body,
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let error = json["error"] as? [String: Any] {
                        check("Proxy.Server.timeoutEnvelope",
                              error["code"] as? String == "proxy_upstream_timeout"
                                  && error["type"] as? String == "server_error"
                                  && (error["message"] as? String)?.isEmpty == false)
                    } else { check("Proxy.Server.timeoutEnvelope", false) }
                    let timeoutAnthropic = call(makeRequest(
                        path: "/provider/v1/messages",
                        headers: ["Content-Type": "application/json"],
                        body: Data(#"{"metadata":{"user_id":"sess-anth"}}"#.utf8)
                    ))
                    check("Proxy.Server.timeoutAnthropicStatus", timeoutAnthropic.value?.status == 504)
                    if let data = timeoutAnthropic.value?.body,
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let error = json["error"] as? [String: Any] {
                        check("Proxy.Server.timeoutAnthropicEnvelope",
                              json["type"] as? String == "error" && error["type"] as? String == "api_error")
                    } else { check("Proxy.Server.timeoutAnthropicEnvelope", false) }

                    fake.configure(
                        head: ProxyUpstreamResponseHead(statusCode: 200, headers: []),
                        chunks: [],
                        failure: URLError(.cannotConnectToHost)
                    )
                    let refused = call(makeRequest(
                        path: "/provider/v1/responses",
                        headers: ["Content-Type": "application/json"],
                        body: promptBody
                    ))
                    check("Proxy.Server.refusedStatus", refused.value?.status == 502)
                    if let data = refused.value?.body,
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let error = json["error"] as? [String: Any] {
                        check("Proxy.Server.refusedEnvelope", error["code"] as? String == "proxy_upstream_unreachable")
                    } else { check("Proxy.Server.refusedEnvelope", false) }

                    // 9. 客户端在流式中途断开 → 立刻取消上游（不让上游空跑 / 计费）。
                    final class BlockingBodyState: @unchecked Sendable {
                        private let lock = NSLock()
                        private var waiter: CheckedContinuation<Data?, Error>?
                        private var cancelled = false

                        func next() async throws -> Data? {
                            try await withCheckedThrowingContinuation { continuation in
                                lock.lock()
                                if cancelled {
                                    lock.unlock()
                                    continuation.resume(returning: nil)
                                } else {
                                    waiter = continuation
                                    lock.unlock()
                                }
                            }
                        }

                        func cancel() {
                            lock.lock()
                            cancelled = true
                            let pending = waiter
                            waiter = nil
                            lock.unlock()
                            pending?.resume(returning: nil)
                        }

                        func waitCancelled(timeout: TimeInterval) -> Bool {
                            let deadline = Date().addingTimeInterval(timeout)
                            while Date() < deadline {
                                lock.lock()
                                let value = cancelled
                                lock.unlock()
                                if value { return true }
                                usleep(5_000)
                            }
                            lock.lock()
                            let value = cancelled
                            lock.unlock()
                            return value
                        }
                    }

                    let blocker = BlockingBodyState()
                    fake.configure(
                        head: ProxyUpstreamResponseHead(statusCode: 200, headers: [
                            ProxyHeader(name: "Content-Type", value: "text/event-stream"),
                        ]),
                        chunks: []
                    )
                    fake.setBodyOverride(ProxyUpstreamBody(
                        next: { try await blocker.next() },
                        cancel: { blocker.cancel() }
                    ))
                    fake.resetRequests()
                    let rawQueue = DispatchQueue(label: "kimi-companion-selfcheck-proxy-client")
                    let rawClient = NWConnection(
                        host: "127.0.0.1",
                        port: NWEndpoint.Port(rawValue: port)!,
                        using: .tcp
                    )
                    let readySema = DispatchSemaphore(value: 0)
                    rawClient.stateUpdateHandler = { state in
                        if case .ready = state { readySema.signal() }
                    }
                    rawClient.start(queue: rawQueue)
                    let rawReady = readySema.wait(timeout: .now() + 2) == .success
                    check("Proxy.Server.rawClientReady", rawReady)
                    let rawBody = Data(#"{"prompt_cache_key":"sess-raw"}"#.utf8)
                    let rawHead = "POST /provider/v1/responses HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: \(rawBody.count)\r\n\r\n"
                    var rawPayload = Data(rawHead.utf8)
                    rawPayload.append(rawBody)
                    let rawSendSema = DispatchSemaphore(value: 0)
                    rawClient.send(content: rawPayload, completion: .contentProcessed { _ in rawSendSema.signal() })
                    _ = rawSendSema.wait(timeout: .now() + 2)
                    let waitDeadline = Date().addingTimeInterval(2)
                    while fake.requests().isEmpty && Date() < waitDeadline { usleep(5_000) }
                    check("Proxy.Server.disconnectUpstreamCalled", fake.requests().count == 1)
                    rawClient.cancel()
                    check("Proxy.Server.disconnectCancelsUpstream", blocker.waitCancelled(timeout: 2))
                    fake.resetRequests()

                    // 10. 端口被占用时第二次 start 失败。
                    let second = try? CommandCodeProxyServer(
                        port: port,
                        upstreamBaseURL: "https://upstream.test/provider/v1",
                        upstreamClient: fake
                    )
                    if let second {
                        check("Proxy.Server.portBusyFails", second.start(timeout: 1).value == nil)
                        second.stop()
                    } else { check("Proxy.Server.secondInit", false) }
                }
                server.stop()
            }

            // 固定端口（非 0）也必须能用 requiredLocalEndpoint 正常监听。
            var fixedPortStarted = false
            for candidate in UInt16(49200)..<UInt16(49220) {
                guard let fixed = try? CommandCodeProxyServer(
                    port: candidate,
                    upstreamBaseURL: "https://upstream.test/provider/v1"
                ) else { continue }
                if case .success(let bound) = fixed.start(timeout: 1) {
                    fixedPortStarted = bound == candidate
                    fixed.stop()
                    break
                }
                fixed.stop()
            }
            check("Proxy.Server.fixedPortStarts", fixedPortStarted)
        }

        // MARK: - CommandCode 本地代理：真实 URLSession 上游客户端（URLProtocol 替身）

        do {
            struct UpstreamTrip: @unchecked Sendable {
                let status: Int
                let headers: [ProxyHeader]
                let body: Data
                let chunkCount: Int
                let sentAuthorization: String?
                let sentSession: String?
                let sentMethod: String?
                let sentURL: String?
            }

            let responseBody = Data("data: one\n\ndata: two\n\n".utf8)
            MockProxyUpstreamURLProtocol.configure(
                statusCode: 200,
                headers: ["Content-Type": "text/event-stream", "X-Mock": "1"],
                body: responseBody
            )
            let config = URLSessionHTTPClient.ephemeralConfiguration()
            config.protocolClasses = [MockProxyUpstreamURLProtocol.self]
            let upstreamClient = URLSessionProxyUpstreamClient(configuration: config)
            let upstreamRequest = ProxyUpstreamRequest(
                method: "POST",
                url: URL(string: "https://mock.example/provider/v1/responses")!,
                headers: [
                    ProxyHeader(name: "Authorization", value: "Bearer test"),
                    ProxyHeader(name: "CommandCode-Session-Id", value: "sess-1"),
                    ProxyHeader(name: "Content-Type", value: "application/json"),
                ],
                body: Data(#"{"prompt_cache_key":"sess-1"}"#.utf8)
            )
            let trip = syncResult { () -> UpstreamTrip in
                let response = try await upstreamClient.send(upstreamRequest)
                var body = Data()
                var chunks = 0
                while let chunk = try await response.body.next() {
                    body.append(chunk)
                    chunks += 1
                }
                let captured = MockProxyUpstreamURLProtocol.lastRequest()
                let headers = captured?.allHTTPHeaderFields ?? [:]
                return UpstreamTrip(
                    status: response.head.statusCode,
                    headers: response.head.headers,
                    body: body,
                    chunkCount: chunks,
                    sentAuthorization: headers["Authorization"],
                    sentSession: headers["CommandCode-Session-Id"],
                    sentMethod: captured?.httpMethod,
                    sentURL: captured?.url?.absoluteString
                )
            }
            let value = trip.value
            check("Proxy.Client.status", value?.status == 200)
            check("Proxy.Client.body", value?.body == responseBody)
            check("Proxy.Client.streamedChunks", (value?.chunkCount ?? 0) > 1)
            check("Proxy.Client.contentType",
                  value?.headers.contains { $0.name.lowercased() == "content-type" && $0.value == "text/event-stream" } == true)
            check("Proxy.Client.forwardedAuth", value?.sentAuthorization == "Bearer test")
            check("Proxy.Client.forwardedSession", value?.sentSession == "sess-1")
            check("Proxy.Client.method", value?.sentMethod == "POST")
            check("Proxy.Client.url", value?.sentURL == "https://mock.example/provider/v1/responses")
        }

        // MARK: - CommandCode 本地代理：配额抓取走代理上游（不读被改写的 localhost base_url）

        do {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory
                .appendingPathComponent("kimi-companion-proxy-balance-\(UUID().uuidString)", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: dir) }
            let configPath = dir.appendingPathComponent("config.toml").path
            let text = """
            default_model = "CommandCode/deepseek/deepseek-v4.1-flash"

            [providers.CommandCode]
            type = "openai_responses"
            api_key = "sk-commandcode"
            base_url = "http://127.0.0.1:48620/provider/v1"
            """
            try? Data(text.utf8).write(to: URL(fileURLWithPath: configPath))
            let http = RoutingHTTP(bodies: [
                "/alpha/billing/credits":
                    #"{"credits":{"monthlyCredits":69.9},"windowLimits":{"fiveHour":{"used":1,"cap":14,"exceeded":false,"resetAt":1796719801412},"weekly":{"used":1,"cap":35,"exceeded":false,"resetAt":1797306601412}}}"#,
                "/alpha/billing/subscriptions":
                    #"{"success":true,"data":{"planId":"individual-goat","currentPeriodEnd":"2027-01-08T03:44:48.000Z"}}"#,
                "/alpha/usage/summary":
                    #"{"totalMonthlyCredits":0.1}"#,
            ])
            let customUpstream = "https://custom.example/provider/v1"
            let source = LiveBalanceSource(
                config: KimiConfigSource(configPath: configPath),
                http: http,
                commandCodeUpstreamOverride: { customUpstream }
            )
            let capture = sync { await source.capture(now: now, enabledProviders: [.commandCode]) }
            check("Proxy.Balance.result", capture.capture(for: .commandCode).result != nil)
            check("Proxy.Balance.requestedThree", http.requestedURLs.count == 3)
            check("Proxy.Balance.usesStoredUpstream",
                  !http.requestedURLs.isEmpty
                      && http.requestedURLs.allSatisfy { $0.hasPrefix("https://custom.example/alpha/") })
            check("Proxy.Balance.notLocalhost",
                  http.requestedURLs.allSatisfy { !$0.contains("127.0.0.1") })
            check("Proxy.Balance.authPassed",
                  http.requestedHeaders["Authorization"] == "Bearer sk-commandcode")
        }

        // MARK: - CommandCode 本地代理：协调器开关 / 启动对账 / fail-safe

        do {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory
                .appendingPathComponent("kimi-companion-proxy-coord-\(UUID().uuidString)", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: dir) }
            let file = dir.appendingPathComponent("config.toml")
            let upstream = "https://api.commandcode.ai/provider/v1"
            let local = "http://127.0.0.1:0/provider/v1"
            let baseConfig = """
            default_model = "CommandCode/deepseek/deepseek-v4.1-flash"

            [providers.CommandCode]
            type = "openai_responses"
            api_key = "sk-test"
            base_url = "\(upstream)"
            """
            try? Data(baseConfig.utf8).write(to: file)

            let suite = "kimi-companion-proxy-coord-\(UUID().uuidString)"
            if let defaults = UserDefaults(suiteName: suite) {
                defer { defaults.removePersistentDomain(forName: suite) }
                MainActor.assumeIsolated {
                let store = SettingsStore(defaults: defaults)
                let coordinator = CommandCodeProxyCoordinator(store: store, port: 0, configPath: file)

                let enableAlert = coordinator.enableFromUI()
                check("Proxy.Coord.enableAlert", enableAlert?.title == "CommandCode 本地代理已开启")
                check("Proxy.Coord.enabled", store.commandCodeProxyEnabled)
                check("Proxy.Coord.upstreamStored", store.commandCodeProxyUpstreamBaseURL == upstream)
                check("Proxy.Coord.statusRunning", store.commandCodeProxyStatus?.contains("运行中") == true)
                check("Proxy.Coord.rewroteConfig",
                      (try? String(contentsOf: file, encoding: .utf8))
                        .map { CommandCodeBaseURLEditor.baseURL(in: $0) } == .success(local))

                let disableAlert = coordinator.disableFromUI()
                check("Proxy.Coord.disableAlert", disableAlert?.title == "已关闭 CommandCode 本地代理")
                check("Proxy.Coord.disabled",
                      !store.commandCodeProxyEnabled
                          && store.commandCodeProxyUpstreamBaseURL == nil
                          && store.commandCodeProxyStatus == nil)
                check("Proxy.Coord.restoredConfig",
                      (try? String(contentsOf: file, encoding: .utf8))
                        .map { CommandCodeBaseURLEditor.baseURL(in: $0) } == .success(upstream))

                // 启动对账：开关持久化开启且配置仍是原上游 → 自动重新改写并起监听，不弹窗。
                defaults.set(true, forKey: SettingsStore.commandCodeProxyEnabledKey)
                defaults.set(upstream, forKey: SettingsStore.commandCodeProxyUpstreamKey)
                let launchStore = SettingsStore(defaults: defaults)
                let launchCoordinator = CommandCodeProxyCoordinator(store: launchStore, port: 0, configPath: file)
                let startupAlert = launchCoordinator.reconcileOnLaunch()
                check("Proxy.Coord.launchReconcileNoAlert", startupAlert == nil)
                check("Proxy.Coord.launchReconcileEnabled", launchStore.commandCodeProxyEnabled)
                check("Proxy.Coord.launchReconcileRewrote",
                      (try? String(contentsOf: file, encoding: .utf8))
                        .map { CommandCodeBaseURLEditor.baseURL(in: $0) } == .success(local))
                _ = launchCoordinator.disableFromUI()
                check("Proxy.Coord.launchRecleaned",
                      (try? String(contentsOf: file, encoding: .utf8))
                        .map { CommandCodeBaseURLEditor.baseURL(in: $0) } == .success(upstream))

                // 配置漂移：启动对账按失败处理、不改文件、开关落回关闭。
                let driftText = "[providers.CommandCode]\nbase_url = \"https://custom.example/provider/v1\"\n"
                try? Data(driftText.utf8).write(to: file)
                defaults.set(true, forKey: SettingsStore.commandCodeProxyEnabledKey)
                defaults.set(upstream, forKey: SettingsStore.commandCodeProxyUpstreamKey)
                let driftStore = SettingsStore(defaults: defaults)
                let driftCoordinator = CommandCodeProxyCoordinator(store: driftStore, port: 0, configPath: file)
                let driftAlert = driftCoordinator.reconcileOnLaunch()
                check("Proxy.Coord.driftAlert", driftAlert?.title == "CommandCode 本地代理未启动")
                check("Proxy.Coord.driftDisables", !driftStore.commandCodeProxyEnabled)
                check("Proxy.Coord.driftClearsUpstream", driftStore.commandCodeProxyUpstreamBaseURL == nil)
                check("Proxy.Coord.driftKeepsConfig",
                      (try? String(contentsOf: file, encoding: .utf8)) == driftText)

                // 还原失败：fail-safe 保留代理上游记录、明确提示「还原失败」，不静默吞掉。
                let readOnlyDir = dir.appendingPathComponent("ro-\(UUID().uuidString)", isDirectory: true)
                try? fm.createDirectory(at: readOnlyDir, withIntermediateDirectories: true)
                let roFile = readOnlyDir.appendingPathComponent("config.toml")
                let localText = "[providers.CommandCode]\nbase_url = \"\(local)\"\n"
                try? Data(localText.utf8).write(to: roFile)
                try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlyDir.path)
                defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlyDir.path) }
                defaults.set(true, forKey: SettingsStore.commandCodeProxyEnabledKey)
                defaults.set(upstream, forKey: SettingsStore.commandCodeProxyUpstreamKey)
                let restoreFailStore = SettingsStore(defaults: defaults)
                let restoreFailCoordinator = CommandCodeProxyCoordinator(
                    store: restoreFailStore,
                    port: 0,
                    configPath: roFile,
                    makeServer: { _, _ in nil }
                )
                let restoreFailAlert = restoreFailCoordinator.reconcileOnLaunch()
                check("Proxy.Coord.restoreFailAlert",
                      restoreFailAlert?.info.contains("还原 base_url 失败") == true)
                check("Proxy.Coord.restoreFailDisabled", !restoreFailStore.commandCodeProxyEnabled)
                check("Proxy.Coord.restoreFailKeepsRecord",
                      restoreFailStore.commandCodeProxyUpstreamBaseURL == upstream)
                check("Proxy.Coord.restoreFailConfigStillLocal",
                      (try? String(contentsOf: roFile, encoding: .utf8)) == localText)
                }
            } else {
                check("Proxy.Coord.suiteAvailable", false)
            }
        }

        // MARK: - App 图标（Resources/AppIcon.icns + Info.plist 的 CFBundleIconFile）

        do {
            let repoRoot = FileManager.default.currentDirectoryPath
            let icnsPath = "\(repoRoot)/Resources/AppIcon.icns"
            let data = try? Data(contentsOf: URL(fileURLWithPath: icnsPath))
            check("AppIcon.present", (data?.count ?? 0) > 8)
            check("AppIcon.signature", data.map { [UInt8]($0.prefix(4)) == Array("icns".utf8) } ?? false)

            // Info.plist 声明的图标名必须与实际落地的 .icns 同名：Finder / NSAlert 只认这个键。
            var declared: String?
            if let plistData = try? Data(contentsOf: URL(fileURLWithPath: "\(repoRoot)/Resources/Info.plist")),
               let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil),
               let dict = plist as? [String: Any] {
                declared = dict["CFBundleIconFile"] as? String
            }
            check("AppIcon.declared", declared == "AppIcon")
            check("AppIcon.declaredFilePresent",
                  declared.map { FileManager.default.fileExists(atPath: "\(repoRoot)/Resources/\($0).icns") } ?? false)

            // 尺寸必须成组齐全（16…1024），缺档会在 Finder / 弹窗里被放大糊掉。
            let img = NSImage(contentsOfFile: icnsPath)
            check("AppIcon.nsimage", img != nil)
            let pixelSides = Set((img?.representations ?? []).compactMap { rep -> Int? in
                let side = rep.pixelsWide
                return side > 0 && side == rep.pixelsHigh ? side : nil
            })
            check("AppIcon.sizes", Set([16, 32, 64, 128, 256, 512, 1024]).isSubset(of: pixelSides))
        }

        return finish(&failures)
    }

    /// 统一收尾：0 = 全部通过，1 = 有失败。
    private static func finish(_ failures: inout [String]) -> Int {
        if failures.isEmpty {
            print("[self-check] OK (全部通过)")
            return 0
        }
        print("[self-check] FAIL (\(failures.count)):")
        for f in failures { print("  - \(f)") }
        return 1
    }
}

/// SelfCheck 用 URLProtocol 替身：验证生产 `URLSessionProxyUpstreamClient` 的流式解码。
private final class MockProxyUpstreamURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var statusCode = 200
    private static var responseHeaders: [String: String] = [:]
    private static var responseBody = Data()
    private static var requests: [URLRequest] = []

    static func configure(statusCode: Int, headers: [String: String], body: Data) {
        lock.withLock {
            Self.statusCode = statusCode
            Self.responseHeaders = headers
            Self.responseBody = body
            Self.requests = []
        }
    }

    static func lastRequest() -> URLRequest? {
        lock.withLock { requests.last }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "mock.example"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let snapshot: (Int, [String: String], Data) = Self.lock.withLock {
            Self.requests.append(request)
            return (Self.statusCode, Self.responseHeaders, Self.responseBody)
        }
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: snapshot.0,
                httpVersion: "HTTP/1.1",
                headerFields: snapshot.1
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if snapshot.2.count > 1 {
            let mid = snapshot.2.count / 2
            client?.urlProtocol(self, didLoad: snapshot.2.subdata(in: 0..<mid))
            client?.urlProtocol(self, didLoad: snapshot.2.subdata(in: mid..<snapshot.2.count))
        } else {
            client?.urlProtocol(self, didLoad: snapshot.2)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// SelfCheck 内 async 桥接用的单槽盒子。
private final class UncheckedSendableBox<T>: @unchecked Sendable {
    private var v: T?
    private let lock = NSLock()
    init(_ initial: T?) { self.v = initial }
    func set(_ x: T) { lock.lock(); v = x; lock.unlock() }
    func get() -> T? { lock.lock(); defer { lock.unlock() }; return v }
}

private extension Result {
    /// 成功时的值（`check` 断言用）。
    var value: Success? {
        if case .success(let v) = self { return v }
        return nil
    }

    /// 失败时的 `HTTPError`（断言网络 / 解码失败用）；成功或非 HTTP 错误时为 nil。
    var failure: HTTPError? {
        if case .failure(let e) = self { return e as? HTTPError }
        return nil
    }
}
