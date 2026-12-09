import AppKit
import Foundation

/// StatusBar 展示层：把 `AppState` 转成 `NSAttributedString` / `ChromeSpec` / `[MenuItemSpec]`。
///
/// interface 收敛为三个纯函数，`StatusBarController` 只剩 Timer、Combine 订阅、转发到 `NSStatusItem`。
/// `SelfCheck` 因此可以完全不碰真实 UI 地断言全部渲染逻辑。
/// - `renderTitle` 处理菜单栏标题优先级链
/// - `renderChrome` 输出胶囊外观参数
/// - `renderMenu` 重建弹出菜单（每个受支持 provider 一个 section + 合并用量块 + 菜单栏选择 + caffeinate）
public enum StatusBarPresenter {

    // MARK: - Inputs

    /// 状态栏 / 菜单渲染所需的状态聚合。Controller 负责从 `AppState` 拉平后传入。
    public struct Inputs: Sendable {
        public let configMissing: Bool
        /// 菜单栏展示哪个 provider 的值：显式选择，或「自动」模式下解析出的 provider；
        /// 自动解析失败时为 `.unknown`（渲染成 `⚠︎模型` / `⚠︎停用`）。
        public let selectedProvider: ProviderID
        /// 参与展示的已启用 provider（ADR-0020）。缺省为全部受支持 = 与开关引入前的行为一致。
        public let enabledProviders: [ProviderID]
        /// provider → 余额状态；缺键按「尚未采集」处理。
        public let balances: [ProviderID: ProviderBalanceState]
        public let daily: DailyUsageSnapshot?
        public let lastDailyError: String?
        public let caffeinateSession: CaffeinateSession?
        /// 菜单栏是否处于「自动」模式（ADR-0013）。
        public let autoEnabled: Bool
        /// 自动解析失败的原因；只在自动模式下参与子菜单文案。
        public let autoFailure: MenuBarAutoFailure?
        /// 上一次「更换 OpenCode Go session 标识」的时间（ADR-0018）；nil 表示从未换过。
        public let lastOpenCodeSessionRotation: Date?

        public init(
            configMissing: Bool = false,
            selectedProvider: ProviderID = .deepseek,
            enabledProviders: [ProviderID] = ProviderID.supported,
            balances: [ProviderID: ProviderBalanceState] = [:],
            daily: DailyUsageSnapshot? = nil,
            lastDailyError: String? = nil,
            caffeinateSession: CaffeinateSession? = nil,
            autoEnabled: Bool = false,
            autoFailure: MenuBarAutoFailure? = nil,
            lastOpenCodeSessionRotation: Date? = nil
        ) {
            self.configMissing = configMissing
            self.selectedProvider = selectedProvider
            // 归一化为「supported 相对顺序 + 只含受支持项」，渲染层不必再防重 / 防 `.unknown`。
            self.enabledProviders = ProviderID.supported.filter { enabledProviders.contains($0) }
            self.balances = balances
            self.daily = daily
            self.lastDailyError = lastDailyError
            self.caffeinateSession = caffeinateSession
            self.autoEnabled = autoEnabled
            self.autoFailure = autoFailure
            self.lastOpenCodeSessionRotation = lastOpenCodeSessionRotation
        }

        /// 单个 provider 的状态（缺键 → 空态）。
        public func balance(for provider: ProviderID) -> ProviderBalanceState {
            balances[provider] ?? ProviderBalanceState(provider: provider)
        }
    }

    // MARK: - ChromeSpec

    /// 状态栏 button 的视觉参数。Controller 负责套到 `NSButton` 上，Presenter 不知道 `NSButton` 的存在。
    public struct ChromeSpec: Equatable, Sendable {
        public let background: NSColor
        public let cornerRadius: CGFloat
        public let contentTint: NSColor?

        public static let clear = ChromeSpec(background: .clear, cornerRadius: 0, contentTint: nil)
    }

    // MARK: - MenuSpec

    /// 渲染菜单项：含可挂回调的钩子，Controller 用来 in-place 刷新倒计时文字。
    public struct MenuItemSpec {
        public let title: String
        public let enabled: Bool
        public let key: String
        /// 是否需要 in-place tick；Controller 会把这个 item 存为 `caffeinateHeaderItem` 并每 tick 调一次。
        public let tickable: Bool
        /// `representedObject == CaffeinateBucket.rawValue` 时勾选。
        public let representedBucket: Int?
        /// `representedObject == ProviderID.rawValue` 时用于「菜单栏显示」子菜单。
        public let representedProvider: String?
        public let submenu: [MenuItemSpec]?
        /// 用量进度条（自定义 view）：非 nil 时 Controller 用 `UsageBarMenuItemView` 渲染，取代纯文本百分比行。
        public let usageBar: UsageBarSpec?

        public enum MenuAction: Equatable, Sendable {
            case forceRefresh
            case quit
            case showSettings
            /// 「清理 session 文件…」：扫描 → 预览 → 确认后删除。
            case cleanupSessions
            /// 「更换 OpenCode Go session 标识」：只改 config.toml 的一个 header 值（ADR-0018）。
            case rotateOpenCodeSession
            /// 「菜单栏显示 ▸」里选中某个 provider。
            case selectProvider
            /// 「菜单栏显示 ▸」里选中「自动」（跟随 `default_model`，ADR-0013）。
            case selectAuto
            case caffeinateBucket
            case caffeinateCancel
        }

        /// `title` 为空且无 action / submenu / usageBar 时 Controller 装成分隔线。
        public let action: MenuAction?

        public static let separator = MenuItemSpec(
            title: "", enabled: true, key: "", action: nil, tickable: false,
            representedBucket: nil, representedProvider: nil, submenu: nil, usageBar: nil
        )

        public init(
            title: String,
            enabled: Bool = true,
            key: String = "",
            action: MenuAction? = nil,
            tickable: Bool = false,
            representedBucket: Int? = nil,
            representedProvider: String? = nil,
            submenu: [MenuItemSpec]? = nil,
            usageBar: UsageBarSpec? = nil
        ) {
            self.title = title
            self.enabled = enabled
            self.key = key
            self.action = action
            self.tickable = tickable
            self.representedBucket = representedBucket
            self.representedProvider = representedProvider
            self.submenu = submenu
            self.usageBar = usageBar
        }

        /// 用量进度条菜单项：`leftText` 为窗口标签（`5h` / `7d` / `月度`），
        /// `value` 为已用百分比（0...100），`percentText` 紧贴条尾，`resetText` 为条右侧左对齐的说明。
        /// `isOK == false` 时进度条强制红色（与已用百分比无关）。
        public static func usageBar(
            leftText: String? = nil,
            value: Double,
            percentText: String,
            resetText: String? = nil,
            isOK: Bool = true
        ) -> MenuItemSpec {
            MenuItemSpec(
                title: "",
                enabled: false,
                usageBar: UsageBarSpec(
                    leftText: leftText,
                    value: value,
                    percentText: percentText,
                    resetText: resetText,
                    isOK: isOK
                )
            )
        }
    }

    /// 用量进度条数据。`value` 为已用百分比（调用方已 clamp）；`isOK == false` → 强制红条。
    public struct UsageBarSpec: Sendable {
        public let leftText: String?
        public let value: Double
        public let percentText: String
        public let resetText: String?
        public let isOK: Bool

        public init(leftText: String?, value: Double, percentText: String, resetText: String?, isOK: Bool) {
            self.leftText = leftText
            self.value = value
            self.percentText = percentText
            self.resetText = resetText
            self.isOK = isOK
        }
    }

    // MARK: - Constants

    /// 咖啡色近似值（#8B5A2B），与 macOS Control Center 模块同色系。
    public static let caffeinateColor = NSColor(
        calibratedRed: 0x8B / 255.0,
        green: 0x5A / 255.0,
        blue: 0x2B / 255.0,
        alpha: 1.0
    )

    /// 所有分支统一在头部补两个 Thin Space（≈0.5pt），拉开 logo 与文字的间距。
    private static let logoTextGap: String = "\u{2009}\u{2009}"
    private static let caffeinateSuffix: String = " \u{2615}"

    // MARK: - renderTitle

    /// 菜单栏标题优先级链：
    /// `configMissing("?kimi") > 自动解析失败(⚠︎模型 / ⚠︎停用) > 显式选中项不可用("—") >
    /// 选中 provider 的余额 > 选中 provider 的失败(⚠︎<短标签>) > "···"`（ADR-0020 增加 `—` 与 `⚠︎停用`）。
    ///
    /// **只看选中 provider**：另一个 provider 的状态再糟也不影响菜单栏，网络抖动更不会把菜单栏
    /// 自动切到另一个 provider（ADR-0005）。「自动」解析失败时选中值是 `.unknown`（ADR-0013），
    /// 此时没有任何可信来源，显示 `⚠︎模型` 而不是借某个 provider 的读数。
    ///
    /// 守护激活时只在余额右侧追加 ` ☕`（咖啡色），不改变 `logoTextGap` ——
    /// 激活前后 logo 与数值的间距必须完全一致。`?kimi` / `⚠︎模型` 两个「无 provider」分支不追加 ☕。
    ///
    /// 选中 DeepSeek 且余额有值时，金额右侧追加峰谷字形（` 峰` / ` 谷`，ADR-0011）：
    /// 恒定一个字形，跨越 09:00 / 18:00 时菜单栏宽度不抖。节假日表未覆盖的年份不追加字形。
    public static func renderTitle(_ inputs: Inputs, now: Date = Date()) -> NSAttributedString {
        let active = inputs.caffeinateSession != nil

        if inputs.configMissing {
            // 与 omp-companion 一致：配置缺失分支不追加 ☕（此时连 provider 都没得谈）。
            return NSAttributedString(string: "\(logoTextGap)?kimi")
        }

        if inputs.selectedProvider == .unknown {
            // 「自动」解析失败：没有 provider 可展示，也不借用任何一家的读数 / logo。
            // 已停用是具体的失败原因，与「模型认不出」分开标注（ADR-0020）。
            if case .disabledProvider(_)? = inputs.autoFailure {
                return NSAttributedString(string: "\(logoTextGap)⚠︎停用")
            }
            return NSAttributedString(string: "\(logoTextGap)⚠︎模型")
        }

        // 显式模式下没有任何可展示的已启用 provider（全停用）：中性空态，不借别家的读数。
        guard inputs.enabledProviders.contains(inputs.selectedProvider) else {
            return NSAttributedString(string: "\(logoTextGap)—")
        }

        let state = inputs.balance(for: inputs.selectedProvider)
        if let result = state.result {
            let text = BalanceFormatter.statusBarText(result) + periodGlyph(inputs.selectedProvider, now: now)
            return compose(body: text, caffeinateActive: active)
        }
        if let failure = state.failure {
            return compose(body: "⚠︎\(failure.statusBarTag)", caffeinateActive: active)
        }
        return NSAttributedString(string: "\(logoTextGap)···")
    }

    // MARK: - 峰谷（ADR-0011）

    /// 菜单栏峰谷字形（含前导空格）。非 DeepSeek、未知年份、失败 / 配置缺失分支都返回空串。
    private static func periodGlyph(_ pid: ProviderID, now: Date) -> String {
        guard pid == .deepseek,
              let glyph = DeepSeekPricing.glyph(DeepSeekPricing.period(at: now))
        else { return "" }
        return " \(glyph)"
    }

    /// 下一个切换点的说明（前导 ` · `）：同日只写时钟，次日 `明日 HH:mm`，更远 `周X HH:mm`。
    /// 表外年份或不存在的切换点返回空串。
    private static func transitionSuffix(_ now: Date) -> String {
        guard let next = DeepSeekPricing.nextTransition(after: now), next.period != .unknown else {
            return ""
        }
        return " · \(clockText(next.date, relativeTo: now)) 转\(DeepSeekPricing.label(next.period))"
    }

    /// 绝对时钟文案（`HH:mm`，必要时带 `明日` / `周X`）。用绝对时间而不是倒计时：
    /// 菜单只在打开时重建，倒计时会立刻过期，而绝对时间不会。
    static func clockText(_ date: Date, relativeTo now: Date) -> String {
        let calendar = DeepSeekPricing.calendar
        let parts = calendar.dateComponents([.hour, .minute, .weekday], from: date)
        let clock = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        let dayGap = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: now),
            to: calendar.startOfDay(for: date)
        ).day ?? 0
        switch dayGap {
        case ...0: return clock
        case 1: return "明日 \(clock)"
        default:
            let names = ["日", "一", "二", "三", "四", "五", "六"]
            return "周\(names[((parts.weekday ?? 1) - 1) % 7]) \(clock)"
        }
    }

    /// DeepSeek 余额行尾的峰谷说明（前导 ` · `）；其它 provider 返回 nil。
    static func pricingSuffix(_ pid: ProviderID, now: Date) -> String? {
        guard pid == .deepseek else { return nil }
        let period = DeepSeekPricing.period(at: now)
        switch period {
        case .unknown:
            return " · 计费时段未知（表未覆盖 \(DeepSeekPricing.year(at: now))）"
        case .peak, .offPeak:
            let halfPrice = period == .offPeak ? " · 半价" : ""
            return " · \(DeepSeekPricing.label(period))\(halfPrice)\(transitionSuffix(now))"
        }
    }

    private static func compose(body: String, caffeinateActive: Bool) -> NSAttributedString {
        let result = NSMutableAttributedString(string: "\(logoTextGap)\(body)")
        guard caffeinateActive else { return result }
        result.append(NSAttributedString(
            string: caffeinateSuffix,
            attributes: [.foregroundColor: caffeinateColor]
        ))
        return result
    }

    // MARK: - renderChrome

    /// 状态栏 button 胶囊参数。`active = caffeinateSession != nil`。
    public static func renderChrome(_ inputs: Inputs) -> ChromeSpec {
        if inputs.caffeinateSession != nil {
            return ChromeSpec(
                background: caffeinateColor,
                cornerRadius: StatusBarChromeMetrics.cornerRadius(buttonHeight: 18),
                contentTint: .white
            )
        }
        return .clear
    }

    // MARK: - renderMenu

    /// 弹出菜单。
    ///
    /// 结构（只渲染**已启用** provider 的 section，选中者置顶；全停用时用一行说明替代；
    /// 用量只有**一份合并**的，不按 provider 分，ADR-0020）：
    /// ```
    /// DeepSeek                 ← 菜单栏显示的那个
    ///   余额 ¥65.92 [⚠]
    /// ──────
    /// OpenCode Go
    ///   5h / 7d / 月度 进度条
    ///   更换 OpenCode Go session 标识（ADR-0018）
    /// ──────
    /// Kimi
    ///   余额 ¥49.59 [⚠]
    /// ──────
    /// 今日 · 请求 … · ↑… · ↓… · ⚡… · 🎯…%
    /// 近10次 · … tok/s · 首字 …s
    /// ──────
    /// 菜单栏显示 ▸ (自动 / DeepSeek / OpenCode Go / Kimi，选中打 ✓，顺序固定)
    /// ──────
    /// 阻止系统休眠 ▸ (30 / 60 / 120 分钟) + 倒计时行 + 取消守护
    /// ──────
    /// 偏好… / 立即刷新
    /// ──────
    /// 清理 session 文件…
    /// ──────
    /// 退出
    /// ```
    /// provider section 的顺序见 `orderedProviders(selected:)`；「菜单栏显示」子菜单刻意保持
    /// 固定顺序（置顶的选择器会让条目在每次点击后跳位）。自动解析失败时选中值是 `.unknown`，
    /// 此时 section 回落到 `ProviderID.supported` 原序（ADR-0013）。
    /// 三窗口进度条也由同一个 `valueItems` 渲染。
    public static func renderMenu(_ inputs: Inputs, now: Date = Date()) -> [MenuItemSpec] {
        var items: [MenuItemSpec] = []

        if inputs.enabledProviders.isEmpty {
            // 全停用：不渲染任何 provider section，用一行说明替代（仍保留合并用量块）。
            items.append(MenuItemSpec(title: "所有 provider 已停用，可在偏好设置中启用", enabled: false))
        } else {
            for (index, pid) in orderedProviders(
                selected: inputs.selectedProvider, enabled: inputs.enabledProviders
            ).enumerated() {
                if index > 0 { items.append(.separator) }
                items.append(contentsOf: providerSection(pid, inputs, now: now))
            }
        }

        // 全部 provider section 之后、菜单栏选择之前：一份合并的用量块。
        let usage = usageItems(inputs)
        if !usage.isEmpty {
            items.append(.separator)
            items.append(contentsOf: usage)
        }

        items.append(.separator)

        // 子菜单固定顺序（自动 + `ProviderID.supported`）：置顶的选择器会让条目在每次点击后跳位。
        // 自动模式下只有「自动」带 ✓，三个 provider 都不带 —— 两个 ✓ 会互相稀释。
        // 解析失败时把原因拼在自动项里（`· 未匹配 "zenmux"` / `· 未设置 default_model`）。
        let autoSuffix = inputs.autoEnabled ? (inputs.autoFailure?.menuSuffix ?? "") : ""
        var sub = [MenuItemSpec(
            title: "自动（跟随默认模型\(autoSuffix)）\(inputs.autoEnabled ? " ✓" : "")",
            action: .selectAuto
        )]
        // 停用的 provider 不出现在选择器里：选一个不可能展示的项只会制造隐性状态（ADR-0020）。
        sub += inputs.enabledProviders.map { pid in
            MenuItemSpec(
                title: "\(pid.displayName)\(!inputs.autoEnabled && inputs.selectedProvider == pid ? " ✓" : "")",
                action: .selectProvider,
                representedProvider: pid.rawValue
            )
        }
        items.append(MenuItemSpec(title: "菜单栏显示", submenu: sub))

        items.append(.separator)
        items.append(contentsOf: caffeinateItems(inputs, now: now))

        items.append(.separator)
        items.append(MenuItemSpec(title: "偏好…", key: ",", action: .showSettings))
        items.append(MenuItemSpec(title: "立即刷新", key: "r", action: .forceRefresh))
        items.append(.separator)
        // 清理不依赖任何状态（不显示进度 / 计数），因此每次打开菜单都重建为「可用」即可。
        items.append(MenuItemSpec(title: "清理 session 文件…", action: .cleanupSessions))
        items.append(.separator)
        items.append(MenuItemSpec(title: "退出", key: "q", action: .quit))
        return items
    }

    /// provider section 的展示顺序：选中的置顶，其余保持 `ProviderID.supported` 的相对顺序。
    /// 只排已启用项；选中值不在已启用集合里（全停用 / 自动失败）时退化为已启用项原序。
    static func orderedProviders(
        selected: ProviderID,
        enabled: [ProviderID] = ProviderID.supported
    ) -> [ProviderID] {
        let order = ProviderID.supported.filter { enabled.contains($0) }
        guard order.contains(selected) else { return order }
        return [selected] + order.filter { $0 != selected }
    }

    /// 单个 provider 的 section：header（只有 provider 名，不带模型名）+ 余额 / 配额行。
    /// 用量行不在这里 —— 用量是全局合并的一份，见 `usageItems`。
    /// 唯一例外：OpenCode Go 段末尾的「更换 OpenCode Go session 标识」（ADR-0018）。
    private static func providerSection(_ pid: ProviderID, _ inputs: Inputs, now: Date) -> [MenuItemSpec] {
        var items: [MenuItemSpec] = [MenuItemSpec(title: pid.displayName, enabled: false)]
        let state = inputs.balance(for: pid)

        if let result = state.result {
            items.append(contentsOf: valueItems(result, pid: pid, now: now))
        } else if state.failure == nil {
            items.append(MenuItemSpec(title: "余额: ···", enabled: false))
        }

        if let failure = state.failure {
            // 有旧值（stale）时把「这是旧值」说清楚，否则用户会以为抓取成功了。
            let text = failure.menuText(provider: pid)
            items.append(MenuItemSpec(
                title: state.isStale ? "⚠ 旧值 · \(text)" : text,
                enabled: false
            ))
        }

        if pid == .opencodeGo {
            items.append(MenuItemSpec(
                title: "更换 OpenCode Go session 标识" + sessionRotationSuffix(inputs.lastOpenCodeSessionRotation),
                action: .rotateOpenCodeSession
            ))
        }

        return items
    }

    /// 菜单项后缀：` · 上次更换 12-07 09:44`；从未换过不带后缀。
    static func sessionRotationSuffix(_ date: Date?, timeZone: TimeZone = .current) -> String {
        guard let date else { return "" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "MM-dd HH:mm"
        return " · 上次更换 \(formatter.string(from: date))"
    }

    /// 合并用量块：今日 token / 请求 + 最近 10 次性能，不区分 provider / model。
    /// 性能行只在有可用样本时出现；快照缺失时退化为错误行。
    private static func usageItems(_ inputs: Inputs) -> [MenuItemSpec] {
        if let daily = inputs.daily {
            var items = [MenuItemSpec(title: dailyLine(prefix: "今日", stats: daily.today), enabled: false)]
            if let performance = performanceLine(daily.recentPerformance) {
                items.append(MenuItemSpec(title: performance, enabled: false))
            }
            return items
        }
        if let err = inputs.lastDailyError {
            return [MenuItemSpec(title: "用量: \(err)", enabled: false)]
        }
        return []
    }

    /// `近10次 · 107 tok/s · 首字 4.4s`；不足 10 次写实际数，速度 / 首字缺失时只留可用的那段。
    private static func performanceLine(_ performance: RecentPerformance) -> String? {
        guard !performance.isEmpty else { return nil }
        var parts = ["近\(performance.sampleCount)次"]
        if let speed = performance.pooledTokensPerSecond {
            parts.append("\(Int(speed.rounded())) tok/s")
        }
        if let firstToken = performance.meanFirstTokenMs {
            parts.append("首字 \(secondsText(firstToken))")
        }
        guard parts.count > 1 else { return nil }
        return parts.joined(separator: " · ")
    }

    private static func secondsText(_ ms: Double) -> String {
        let seconds = ms / 1000
        if seconds < 10 { return String(format: "%.1fs", seconds) }
        return String(format: "%.0fs", seconds)
    }

    /// 余额 / 配额的数值行。
    ///
    /// `internal`（而非 `private`）只为 `SelfCheck` 直接覆盖 percent 路径（ADR-0010）。
    /// 金额型 provider 的余额行尾由 `pricingSuffix` 追加峰谷说明（只有 DeepSeek 有）。
    static func valueItems(_ result: BalanceResult, pid: ProviderID, now: Date) -> [MenuItemSpec] {
        switch result.currency {
        case .cny, .usd:
            // `is_available: false` 时金额仍是真数据，但要能看出当前不可用。
            var text = "余额 \(BalanceFormatter.menuBarText(result))"
            if result.isAvailable == false { text += " ⚠" }
            if let pricingSuffix = pricingSuffix(pid, now: now) { text += pricingSuffix }
            return [MenuItemSpec(title: text, enabled: false)]
        case .percent:
            guard let windows = result.quotaWindows, !windows.isEmpty else {
                // 无窗口明细（不应发生）：回退纯文本用量行。
                return [MenuItemSpec(title: percentFallbackRow(result), enabled: false)]
            }
            // 结构上应有、这次拿不到的窗口跟在进度条之后：静默少一行会被读成「额度已用完」。
            // 只有 `CommandCode` 会产生 gap（ADR-0019）。
            return windows.map { windowItem($0, now: now) } + result.quotaWindowGaps.map { gapItem($0) }
        }
    }

    /// 缺失窗口的说明行：`月度 · 用量统计不可用`。与同一 section 里的其它说明行一样不可点。
    private static func gapItem(_ gap: QuotaWindowGap) -> MenuItemSpec {
        MenuItemSpec(title: "\(gap.label) · \(gap.reason)", enabled: false)
    }

    private static func percentFallbackRow(_ result: BalanceResult) -> String {
        var s = "已用 \(BalanceFormatter.menuBarText(result))"
        if let reset = result.resetRemaining, reset > 0 {
            s += " · \(BalanceFormatter.formatDuration(reset)) 后重置"
        }
        return s
    }

    private static func windowItem(_ w: QuotaWindow, now: Date) -> MenuItemSpec {
        // `resetsAt` 为 nil 时只是不画倒计时（`CommandCode` 的月度窗可能拿不到账期结束时间）。
        let remain = w.resetsAt.map { $0.timeIntervalSince(now) } ?? 0
        let countdown = remain > 0 ? "\(BalanceFormatter.formatDuration(remain)) 后重置" : nil
        // 非 "ok"：进度条转红，并把服务端**原始** status 串带在行内 ——
        // 否则用户只会看到一个无法解释的红条。
        let resetText: String?
        if w.isOK {
            resetText = countdown
        } else {
            resetText = [w.status, countdown].compactMap { $0 }.joined(separator: " · ")
        }
        return .usageBar(
            leftText: w.label,
            value: w.usedPercent,
            percentText: "\(Int(w.usedPercent.rounded()))%",
            resetText: resetText,
            isOK: w.isOK
        )
    }

    /// `今日 · 请求 N · ↑in · ↓out · ⚡cacheRead · 🎯hit%`
    private static func dailyLine(prefix: String, stats: TokenStats) -> String {
        let hit = CompactFormatter.format(Int((stats.cacheHitRate * 100).rounded()))
        return "\(prefix) · 请求 \(CompactFormatter.format(stats.requestCount))"
            + " · ↑\(CompactFormatter.format(stats.inputTokens))"
            + " · ↓\(CompactFormatter.format(stats.outputTokens))"
            + " · ⚡\(CompactFormatter.format(stats.cacheReadTokens))"
            + " · 🎯\(hit)%"
    }

    /// 菜单里是否存在「活着」的倒计时行。Controller 据此决定是否启动 1Hz 刷新：
    /// 倒计时的生命周期 = 菜单的生命周期，菜单关闭时 0 次唤醒。
    public static func hasLiveCountdown(_ items: [MenuItemSpec]) -> Bool {
        items.contains { $0.tickable }
    }

    private static func caffeinateItems(_ inputs: Inputs, now: Date) -> [MenuItemSpec] {
        var items: [MenuItemSpec] = []
        if let session = inputs.caffeinateSession {
            let remaining = session.remainingSeconds(now: now)
            items.append(MenuItemSpec(
                title: "☕️ 阻止休眠 · 还剩 \(CountdownFormatter.format(remaining: remaining))",
                enabled: false,
                tickable: true
            ))
        }
        let activeBucket = inputs.caffeinateSession?.bucket
        let sub = CaffeinateBucket.allCases.map { bucket in
            MenuItemSpec(
                title: "\(bucket.label)\(activeBucket == bucket ? " ✓" : "")",
                action: .caffeinateBucket,
                representedBucket: bucket.rawValue
            )
        }
        items.append(MenuItemSpec(title: "阻止系统休眠", submenu: sub))
        if inputs.caffeinateSession != nil {
            items.append(MenuItemSpec(title: "取消守护", action: .caffeinateCancel))
        }
        return items
    }
}

/// 胶囊圆角：取 button 当前高度一半。
public enum StatusBarChromeMetrics {
    public static func cornerRadius(buttonHeight: CGFloat) -> CGFloat {
        max(buttonHeight, 1) / 2
    }
}
