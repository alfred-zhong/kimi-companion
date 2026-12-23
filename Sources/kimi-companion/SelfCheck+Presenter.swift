import AppKit
import Combine
import Foundation
import Network

extension SelfCheck {
    // MARK: - ProviderBalanceState.advanced（独立演化 / stale 保留）
    static func section26(_ support: SelfCheckSupport) {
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

    }

    // MARK: - DeepSeekPricing（峰谷判定 / 切换点 / 文案）
    static func section27(_ support: SelfCheckSupport) {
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

    }

    // MARK: - StatusBarPresenter.renderTitle（优先级链）
    static func section28(_ support: SelfCheckSupport) {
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

    }

    // MARK: - StatusBarPresenter.renderChrome
    static func section29(_ support: SelfCheckSupport) {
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
            check("Chrome.empty", StatusBarPresenter.renderChrome(.init()) == .clear)
            let session = CaffeinateSession(bucket: .thirtyMinutes, startedAt: now, endAt: now.addingTimeInterval(1800))
            let spec = StatusBarPresenter.renderChrome(.init(caffeinateSession: session))
            check("Chrome.active.bg", spec.background == StatusBarPresenter.caffeinateColor)
            check("Chrome.active.tint", spec.contentTint == .white)
            check("Chrome.active.radius", spec.cornerRadius > 0)
            check("Chrome.metrics", StatusBarChromeMetrics.cornerRadius(buttonHeight: 18) == 9)
            check("Chrome.metrics.minimum", StatusBarChromeMetrics.cornerRadius(buttonHeight: 0) == 0.5)
        }

    }

    // MARK: - StatusBarPresenter.renderMenu
    static func section30(_ support: SelfCheckSupport) {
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
                return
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

    }

    // MARK: - RefreshController：tick 驱动的状态迁移
    static func section31(_ support: SelfCheckSupport) {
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

    }

    // MARK: - RefreshController：「自动」模式跟随 default_model（ADR-0013）
    static func section32(_ support: SelfCheckSupport) {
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

    }

    // MARK: - RefreshController：provider 停用（ADR-0020）
    static func section33(_ support: SelfCheckSupport) {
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

    }

    // MARK: - SleepGuard（FakeIOPMAssertionAdapter + RecordingSessionExpiryTimer）
    static func section34(_ support: SelfCheckSupport) {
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

    }
}
