import AppKit
import SwiftUI

/// 偏好设置的持久化镜像（UserDefaults）：刷新间隔 + 菜单栏展示的 provider + 清理策略。
public final class SettingsStore: ObservableObject, @unchecked Sendable {
    static let intervalKey = "intervalSeconds"
    static let providerKey = "selectedProvider"
    /// 「自动」模式开关（ADR-0013）；与 `selectedProvider` 正交：后者始终存最后一次显式选择。
    static let autoKey = "menuBarAuto"
    static let cleanupKeepCountKey = "cleanupKeepCount"
    static let cleanupRetentionDaysKey = "cleanupRetentionDays"
    /// 被停用的 provider（rawValue 数组）。键不存在 / 空数组 = 全部启用（ADR-0020）。
    static let disabledProvidersKey = "disabledProviders"
    /// CommandCode 本地代理开关与原上游记录（ADR-0021）。
    static let commandCodeProxyEnabledKey = "commandCodeProxyEnabled"
    static let commandCodeProxyUpstreamKey = "commandCodeProxyUpstreamBaseURL"
    /// Web 工具本地代理开关与原服务地址记录（ADR-0023）。
    static let webToolsProxyEnabledKey = "webToolsProxyEnabled"
    static let webToolsProxyUpstreamsKey = "webToolsProxyUpstreams"
    /// 语音输入偏好：启用开关、触发键、识别后整理开关（ADR-0024）；
    /// 独立凭据：专用 DeepSeek API Key 与接口地址，存 UserDefaults、明文（ADR-0025）。
    static let voiceInputEnabledKey = "voiceInputEnabled"
    static let voiceInputTriggerKeyName = "voiceInputTriggerKey"
    static let voiceInputOrganizeEnabledKey = "voiceInputOrganizeEnabled"
    static let voiceInputAPIKeyName = "voiceInputAPIKey"
    static let voiceInputBaseURLName = "voiceInputBaseURL"

    /// 工作区保留数的默认值与合法范围；`0` 表示这个工作区不保留任何 session。
    public static let defaultCleanupKeepCount = 3
    public static let cleanupKeepCountRange = 0...10
    /// 保留天数的默认值与可选档位；`0` 表示「不限天数」。
    public static let defaultCleanupRetentionDays = 7
    public static let cleanupRetentionDaysOptions = [0, 3, 5, 7, 30]

    @Published public var intervalSeconds: RefreshInterval {
        didSet { defaults.set(intervalSeconds.rawValue, forKey: Self.intervalKey) }
    }

    /// 菜单栏展示哪个 provider 的值。用户在这里 / 菜单里显式选择，失败时不自动切换。
    /// 「自动」模式下这里仍保留**最后一次显式选择**，菜单栏实际展示由 `default_model` 解析决定。
    @Published public var selectedProvider: ProviderID {
        didSet { defaults.set(selectedProvider.rawValue, forKey: Self.providerKey) }
    }

    /// 菜单栏是否跟随 config.toml 的 `default_model`（「菜单栏显示 ▸」里的「自动」，ADR-0013）。
    /// 默认关闭；新装仍走「按 `default_model` 推导一次的显式选择」。
    @Published public var autoEnabled: Bool {
        didSet { defaults.set(autoEnabled, forKey: Self.autoKey) }
    }

    /// 被停用的 provider（ADR-0020）。停用 = 不抓取、不出现在菜单与「菜单栏显示」里；
    /// 默认全启用，键不存在时不凭空写盘。
    @Published public var disabledProviders: Set<ProviderID> {
        didSet {
            defaults.set(disabledProviders.map(\.rawValue).sorted(), forKey: Self.disabledProvidersKey)
        }
    }

    /// 参与抓取与展示的已启用 provider（按 `ProviderID.supported` 相对顺序）。
    public var enabledProviders: [ProviderID] {
        ProviderID.supported.filter { !disabledProviders.contains($0) }
    }

    public func isEnabled(_ provider: ProviderID) -> Bool {
        !disabledProviders.contains(provider)
    }

    /// CommandCode 本地代理开启时，配额抓取 / 代理转发的**代理上游**地址；
    /// 开关关闭返回 nil；开启但记录缺失时按 ADR-0021 回退官方默认上游。
    public static func commandCodeUpstreamOverride(in defaults: UserDefaults = .standard) -> String? {
        guard defaults.bool(forKey: commandCodeProxyEnabledKey) else { return nil }
        let stored = defaults.string(forKey: commandCodeProxyUpstreamKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let stored, !stored.isEmpty { return stored }
        return CommandCodeProxyConfigurator.defaultUpstreamBaseURL
    }

    /// 偏好面板开关的唯一写入口。
    public func setEnabled(_ enabled: Bool, for provider: ProviderID) {
        if enabled {
            disabledProviders.remove(provider)
        } else {
            disabledProviders.insert(provider)
        }
    }

    /// 每个工作区保留最近 N 个 session（清理用）。
    @Published public var cleanupKeepCount: Int {
        didSet { defaults.set(cleanupKeepCount, forKey: Self.cleanupKeepCountKey) }
    }

    /// 只删除最后更新早于 N 天的 session；`0` = 不限天数。
    @Published public var cleanupRetentionDays: Int {
        didSet { defaults.set(cleanupRetentionDays, forKey: Self.cleanupRetentionDaysKey) }
    }

    /// CommandCode 本地代理开关（ADR-0021）；默认关闭，键不存在时不写盘。
    @Published public var commandCodeProxyEnabled: Bool {
        didSet { defaults.set(commandCodeProxyEnabled, forKey: Self.commandCodeProxyEnabledKey) }
    }

    /// 偏好面板里开关旁的运行状态 / 失败说明；不持久化。
    @Published public var commandCodeProxyStatus: String?

    /// Web 工具本地代理开关（ADR-0023）；默认关闭，键不存在时不写盘。
    @Published public var webToolsProxyEnabled: Bool {
        didSet { defaults.set(webToolsProxyEnabled, forKey: Self.webToolsProxyEnabledKey) }
    }

    /// 偏好面板里 Web 工具本地代理开关旁的运行状态 / 失败说明；不持久化。
    @Published public var webToolsProxyStatus: String?

    /// 语音输入是否启用（ADR-0024）；默认关闭，键不存在时不写盘。
    @Published public var voiceInputEnabled: Bool {
        didSet { defaults.set(voiceInputEnabled, forKey: Self.voiceInputEnabledKey) }
    }

    /// 按住说话用的触发键；默认右 ⌘，非法或已下线的存量值回退默认。
    @Published public var voiceInputTriggerKey: VoiceTriggerKey {
        didSet { defaults.set(voiceInputTriggerKey.rawValue, forKey: Self.voiceInputTriggerKeyName) }
    }

    /// 识别后是否整理文本；默认关闭，键不存在时不写盘。
    @Published public var voiceInputOrganizeEnabled: Bool {
        didSet { defaults.set(voiceInputOrganizeEnabled, forKey: Self.voiceInputOrganizeEnabledKey) }
    }

    /// 语音输入专用的 DeepSeek API Key（ADR-0025）。键不存在时为空字符串且不写盘；
    /// 提交空白即清除该项，下次读取回退为空 = 未配置。
    @Published public var voiceInputAPIKey: String {
        didSet {
            let trimmed = voiceInputAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if voiceInputAPIKey != trimmed { voiceInputAPIKey = trimmed }
            if trimmed.isEmpty {
                defaults.removeObject(forKey: Self.voiceInputAPIKeyName)
            } else {
                defaults.set(trimmed, forKey: Self.voiceInputAPIKeyName)
            }
        }
    }

    /// 语音输入专用的 DeepSeek 接口地址（ADR-0025）。留空即使用官方默认地址；
    /// 提交空白即清除该项，下次读取回退为空字符串。
    @Published public var voiceInputBaseURL: String {
        didSet {
            let trimmed = voiceInputBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if voiceInputBaseURL != trimmed { voiceInputBaseURL = trimmed }
            if trimmed.isEmpty {
                defaults.removeObject(forKey: Self.voiceInputBaseURLName)
            } else {
                defaults.set(trimmed, forKey: Self.voiceInputBaseURLName)
            }
        }
    }

    /// 「语音输入」section 的运行期状态（不持久化）：权限快照与不能启用的原因说明。
    @Published public var voiceInputMicrophoneGranted: Bool = false
    @Published public var voiceInputAccessibilityGranted: Bool = false
    @Published public var voiceInputNotice: String?

    /// 开启代理时记录的原 search / fetch 服务地址（ADR-0023）。刻意不是 `@Published`。
    public var webToolsProxyUpstreams: WebToolsProxyConfigurator.Upstreams? {
        get {
            guard let search = defaults.string(forKey: Self.webToolsProxyUpstreamsKey + ".search"),
                  let fetch = defaults.string(forKey: Self.webToolsProxyUpstreamsKey + ".fetch")
            else { return nil }
            return .init(search: search, fetch: fetch)
        }
        set {
            if let newValue {
                defaults.set(newValue.search, forKey: Self.webToolsProxyUpstreamsKey + ".search")
                defaults.set(newValue.fetch, forKey: Self.webToolsProxyUpstreamsKey + ".fetch")
            } else {
                defaults.removeObject(forKey: Self.webToolsProxyUpstreamsKey + ".search")
                defaults.removeObject(forKey: Self.webToolsProxyUpstreamsKey + ".fetch")
            }
        }
    }

    /// 开启代理时记录的**代理上游**（ADR-0021）。刻意不是 `@Published`：
    /// 只在开启 / 关闭与 LiveBalanceSource 读取时使用。
    public var commandCodeProxyUpstreamBaseURL: String? {
        get { defaults.string(forKey: Self.commandCodeProxyUpstreamKey) }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Self.commandCodeProxyUpstreamKey)
            } else {
                defaults.removeObject(forKey: Self.commandCodeProxyUpstreamKey)
            }
        }
    }

    private let defaults: UserDefaults

    /// - Parameter fallbackProvider: 首次运行（UserDefaults 无有效记录）时的菜单栏 provider。
    ///   由调用方从 config.toml 的 `default_model` 前缀推导后注入（见 `MenuBarSelection`）。
    public init(defaults: UserDefaults = .standard, fallbackProvider: ProviderID = .deepseek) {
        self.defaults = defaults
        let restored = RefreshInterval.persisted(rawSeconds: defaults.double(forKey: Self.intervalKey))
        if restored.needsRewrite {
            // 存量脏值（例如手改过 plist）落回默认档并写回自愈。
            defaults.set(restored.interval.rawValue, forKey: Self.intervalKey)
        }
        self.intervalSeconds = restored.interval

        let storedRaw = defaults.string(forKey: Self.providerKey)
        let stored = storedRaw.flatMap(ProviderID.init(rawValue:))
        let resolved = stored.flatMap { ProviderID.supported.contains($0) ? $0 : nil } ?? fallbackProvider
        // 存量脏值（未知 rawValue，或已从 `supported` 摘掉的 provider）落回可用值并写回自愈；
        // 键不存在时不凭空创建。
        if let storedRaw, storedRaw != resolved.rawValue {
            defaults.set(resolved.rawValue, forKey: Self.providerKey)
        }
        self.selectedProvider = resolved

        // 键不存在时默认关闭自动，且不凭空写盘（与 provider 键同款纪律）。
        self.autoEnabled = defaults.bool(forKey: Self.autoKey)
        self.commandCodeProxyEnabled = defaults.bool(forKey: Self.commandCodeProxyEnabledKey)
        self.webToolsProxyEnabled = defaults.bool(forKey: Self.webToolsProxyEnabledKey)
        self.voiceInputEnabled = defaults.bool(forKey: Self.voiceInputEnabledKey)
        self.voiceInputOrganizeEnabled = defaults.bool(forKey: Self.voiceInputOrganizeEnabledKey)
        let storedTriggerRaw = defaults.string(forKey: Self.voiceInputTriggerKeyName)
        let trigger = VoiceTriggerKey.resolved(storedTriggerRaw)
        // 非法或已下线的存量值落回右 ⌘ 并写回自愈；键不存在时不凭空创建。
        if let storedTriggerRaw, storedTriggerRaw != trigger.rawValue {
            defaults.set(trigger.rawValue, forKey: Self.voiceInputTriggerKeyName)
        }
        self.voiceInputTriggerKey = trigger
        // 独立凭据：键不存在时读为空字符串且不凭空写盘；读取时去首尾空白。
        self.voiceInputAPIKey = (defaults.string(forKey: Self.voiceInputAPIKeyName) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.voiceInputBaseURL = (defaults.string(forKey: Self.voiceInputBaseURLName) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 停用集合：缺省为空 = 全启用；未知 rawValue / 已不在 supported 里的值读取时忽略，
        // 但初始化不写盘——沿用「键不存在时不自愈」的纪律，等用户动开关时再收敛。
        let disabledRaw = defaults.stringArray(forKey: Self.disabledProvidersKey) ?? []
        self.disabledProviders = Set(
            disabledRaw
                .compactMap(ProviderID.init(rawValue:))
                .filter { ProviderID.supported.contains($0) }
        )

        // `integer(forKey:)` 对「从未设置」与「显式存 0」返回同一个 0，而 0 是保留数的合法值
        // （不保留名额）—— 因此必须用 `object(forKey:)` 区分「键不存在」与「值是 0」。
        let keep = defaults.object(forKey: Self.cleanupKeepCountKey) as? Int
        self.cleanupKeepCount = Self.clampKeepCount(keep ?? Self.defaultCleanupKeepCount)
        // 保留天数的存量值收敛到合法档位（`0` = 不限 原样保留；越界 / 表外值落到最接近的档位）。
        let days = defaults.object(forKey: Self.cleanupRetentionDaysKey) as? Int
        self.cleanupRetentionDays = Self.clampRetentionDays(days ?? Self.defaultCleanupRetentionDays)
    }

    /// 越界值夹回 `cleanupKeepCountRange`（下限 0 = 不保留名额；30 分钟保护与保留天数仍生效）。
    public static func clampKeepCount(_ value: Int) -> Int {
        min(max(value, cleanupKeepCountRange.lowerBound), cleanupKeepCountRange.upperBound)
    }

    /// 落到 `cleanupRetentionDaysOptions` 里的合法档位：`0`（不限）原样保留；其余越界 / 表外值
    /// 夹回 0…30 后取最接近的正数档位（距离相同时取较小档）。
    public static func clampRetentionDays(_ value: Int) -> Int {
        let upper = cleanupRetentionDaysOptions.max() ?? defaultCleanupRetentionDays
        let clamped = min(max(value, 0), upper)
        if cleanupRetentionDaysOptions.contains(clamped) { return clamped }
        return cleanupRetentionDaysOptions.filter { $0 > 0 }.min { lhs, rhs in
            let lhsDistance = abs(lhs - clamped)
            let rhsDistance = abs(rhs - clamped)
            return lhsDistance == rhsDistance ? lhs < rhs : lhsDistance < rhsDistance
        } ?? defaultCleanupRetentionDays
    }
}

/// 偏好窗口控制器。窗口内容：刷新间隔、Provider 启用开关、清理策略三组设置。
public final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let defaultSize = NSSize(width: 520, height: 560)
    static let minimumSize = NSSize(width: 460, height: 420)
    private var window: NSWindow?
    private let onIntervalChange: (RefreshInterval) -> Void
    private let onProvidersChange: () -> Void
    private let onCommandCodeProxyToggle: (Bool) -> Void
    private let onWebToolsProxyToggle: (Bool) -> Void
    private let onVoiceInputToggle: (Bool) -> Void
    private let onVoiceInputPermissionAction: (VoicePermissionKind) -> Void
    private let onVoiceInputRefresh: () -> Void
    private weak var statusBar: StatusBarController?

    public init(
        onIntervalChange: @escaping (RefreshInterval) -> Void,
        onProvidersChange: @escaping () -> Void = {},
        onCommandCodeProxyToggle: @escaping (Bool) -> Void = { _ in },
        onWebToolsProxyToggle: @escaping (Bool) -> Void = { _ in },
        onVoiceInputToggle: @escaping (Bool) -> Void = { _ in },
        onVoiceInputPermissionAction: @escaping (VoicePermissionKind) -> Void = { _ in },
        onVoiceInputRefresh: @escaping () -> Void = {}
    ) {
        self.onIntervalChange = onIntervalChange
        self.onProvidersChange = onProvidersChange
        self.onCommandCodeProxyToggle = onCommandCodeProxyToggle
        self.onWebToolsProxyToggle = onWebToolsProxyToggle
        self.onVoiceInputToggle = onVoiceInputToggle
        self.onVoiceInputPermissionAction = onVoiceInputPermissionAction
        self.onVoiceInputRefresh = onVoiceInputRefresh
    }

    public func attachStatusBar(_ bar: StatusBarController) {
        self.statusBar = bar
    }

    public func show(store: SettingsStore) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = SettingsView(
            store: store,
            onIntervalChange: { [weak self] interval in
                self?.onIntervalChange(interval)
                self?.statusBar?.restartTimer()
            },
            onProvidersChange: { [weak self] in
                self?.onProvidersChange()
            },
            onCommandCodeProxyToggle: { [weak self] enabled in
                self?.onCommandCodeProxyToggle(enabled)
            },
            onWebToolsProxyToggle: { [weak self] enabled in
                self?.onWebToolsProxyToggle(enabled)
            },
            onVoiceInputToggle: { [weak self] enabled in
                self?.onVoiceInputToggle(enabled)
            },
            onVoiceInputPermissionAction: { [weak self] kind in
                self?.onVoiceInputPermissionAction(kind)
            },
            onVoiceInputRefresh: { [weak self] in
                self?.onVoiceInputRefresh()
            }
        )
        let host = NSHostingController(rootView: view)
        let w = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        w.contentViewController = host
        w.contentMinSize = Self.minimumSize
        w.setContentSize(Self.defaultSize)
        w.title = "kimi-companion 偏好"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

/// 偏好面板内容。
///
/// 刻意不用 `@State`：macOS 27 SDK 把 `@State` 变成宏展开，其插件（`libSwiftUIMacros.dylib`）
/// 只随 Xcode 提供，CommandLineTools-only 环境编不过（本仓库既定构建环境，实测报错
/// `plugin for module 'SwiftUIMacros' not found`）。`@ObservedObject` 是普通 property wrapper，不受影响。
private struct SettingsView: View {
    @ObservedObject var store: SettingsStore
    let onIntervalChange: (RefreshInterval) -> Void
    let onProvidersChange: () -> Void
    let onCommandCodeProxyToggle: (Bool) -> Void
    let onWebToolsProxyToggle: (Bool) -> Void
    let onVoiceInputToggle: (Bool) -> Void
    let onVoiceInputPermissionAction: (VoicePermissionKind) -> Void
    let onVoiceInputRefresh: () -> Void

    private func voiceInputEnabledBinding() -> Binding<Bool> {
        Binding(
            get: { store.voiceInputEnabled },
            set: { newValue in onVoiceInputToggle(newValue) }
        )
    }

    private var voiceInputPermissionSnapshot: VoiceInputPermissionSnapshot {
        VoiceInputPermissionSnapshot(
            microphoneGranted: store.voiceInputMicrophoneGranted,
            accessibilityGranted: store.voiceInputAccessibilityGranted
        )
    }

    private var voiceInputPermissionItems: [VoicePermissionItem] {
        VoiceInputPreferencesModel.permissionItems(voiceInputPermissionSnapshot)
    }

    private func permissionRow(_ item: VoicePermissionItem) -> some View {
        HStack {
            Text(item.title)
            Spacer()
            Text(item.granted ? "已授权" : "未授权")
                .font(.callout)
                .foregroundStyle(item.granted ? Color.secondary : Color.orange)
            if let actionTitle = item.actionTitle {
                Button(actionTitle) {
                    onVoiceInputPermissionAction(item.kind)
                }
            }
        }
    }

    private func commandCodeProxyBinding() -> Binding<Bool> {
        Binding(
            get: { store.commandCodeProxyEnabled },
            set: { newValue in onCommandCodeProxyToggle(newValue) }
        )
    }

    private func webToolsProxyBinding() -> Binding<Bool> {
        Binding(
            get: { store.webToolsProxyEnabled },
            set: { newValue in onWebToolsProxyToggle(newValue) }
        )
    }

    private func enabledBinding(for provider: ProviderID) -> Binding<Bool> {
        Binding(
            get: { store.isEnabled(provider) },
            set: { newValue in
                store.setEnabled(newValue, for: provider)
                onProvidersChange()
            }
        )
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("刷新间隔") {
                    Picker("刷新间隔", selection: $store.intervalSeconds) {
                        ForEach(RefreshInterval.allCases, id: \.self) { option in
                            Text("\(option.rawValue)s").tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .onChange(of: store.intervalSeconds) { newValue in
                        onIntervalChange(newValue)
                    }
                }
            } header: {
                SettingsSectionHeader(
                    title: "刷新间隔",
                    description: "余额、配额与今日用量的刷新频率。"
                )
            }
            Section {
                ForEach(ProviderID.supported, id: \.self) { provider in
                    LabeledContent {
                        Toggle(provider.displayName, isOn: enabledBinding(for: provider))
                            .toggleStyle(.switch)
                            .labelsHidden()
                    } label: {
                        HStack(spacing: 8) {
                            ProviderLogo(provider: provider)
                            Text(provider.displayName)
                        }
                    }
                }
            } header: {
                SettingsSectionHeader(
                    title: "Provider",
                    description: "关闭后不再抓取该 provider 的余额 / 配额，也不再出现在下拉菜单与「菜单栏显示」里。今日用量是合并口径，不受影响。"
                )
            }
            Section {
                ForEach(voiceInputPermissionItems, id: \.kind) { item in
                    permissionRow(item)
                }
                LabeledContent {
                    SettingsTextField(
                        placeholder: "未配置",
                        isSecure: true,
                        value: store.voiceInputAPIKey,
                        onCommit: { text in
                            store.voiceInputAPIKey = text
                            onVoiceInputRefresh()
                        }
                    )
                    .frame(width: 260)
                } label: {
                    Text("独立 API Key")
                }
                LabeledContent {
                    SettingsTextField(
                        placeholder: VoiceDeepSeekCredential.defaultBaseURL,
                        isSecure: false,
                        value: store.voiceInputBaseURL,
                        onCommit: { text in
                            store.voiceInputBaseURL = text
                            onVoiceInputRefresh()
                        }
                    )
                    .frame(width: 260)
                } label: {
                    Text("接口地址")
                }
                Text("两项只用于语音输入，不读取 config.toml，与余额侧共用凭据及上方 DeepSeek 启用开关互不影响。API Key 回车或失焦时保存，留空即清除；接口地址留空使用官方默认地址。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                LabeledContent {
                    Toggle("启用语音输入", isOn: voiceInputEnabledBinding())
                        .toggleStyle(.switch)
                        .labelsHidden()
                } label: {
                    Text("启用语音输入")
                }
                Picker("触发键", selection: $store.voiceInputTriggerKey) {
                    ForEach(VoiceTriggerKey.allCases, id: \.self) { key in
                        Text(key.displayName).tag(key)
                    }
                }
                .pickerStyle(.menu)
                LabeledContent {
                    Toggle("识别后整理文本", isOn: $store.voiceInputOrganizeEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                } label: {
                    Text("识别后整理文本")
                }
                if let notice = store.voiceInputNotice, !notice.isEmpty {
                    Text(notice)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                SettingsSectionHeader(
                    title: "语音输入",
                    description: "按住触发键说话，松开后用 DeepSeek 转写并写入当前输入框。需要麦克风与辅助功能权限；凭据为下方独立的 DeepSeek API Key 与接口地址。开启「识别后整理文本」后会先经 deepseek-flash 去掉口语词、纠错与断句。录音与文本只在内存，不保存历史。"
                )
            }
            Section {
                LabeledContent {
                    Toggle("启用 CommandCode 本地代理", isOn: commandCodeProxyBinding())
                        .toggleStyle(.switch)
                        .labelsHidden()
                } label: {
                    Text("启用 CommandCode 本地代理")
                }
                if let status = store.commandCodeProxyStatus, !status.isEmpty {
                    Text(status)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                SettingsSectionHeader(
                    title: "CommandCode 本地代理",
                    description: "在 127.0.0.1:48620 运行本地反向代理，为发往 CommandCode 的请求补上每对话的 CommandCode-Session-Id，并托管 config.toml 的 base_url。开启期间请保持 kimi-companion 运行；关闭会把 base_url 还原；若 Kimi Code 未生效请重启 Kimi Code。"
                )
            }
            Section {
                LabeledContent {
                    Toggle("启用 Web 工具本地代理", isOn: webToolsProxyBinding())
                        .toggleStyle(.switch)
                        .labelsHidden()
                } label: {
                    Text("启用 Web 工具本地代理")
                }
                if let status = store.webToolsProxyStatus, !status.isEmpty {
                    Text(status)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                SettingsSectionHeader(
                    title: "Web 工具本地代理",
                    description: "在 127.0.0.1:48621 运行本地代理，把 kimi-code 的 WebSearch / FetchURL 请求翻译成 DeepSeek Search / Fetch API，并托管 config.toml 的 [services.moonshot_search] 与 [services.moonshot_fetch] 的 base_url。开启期间请保持 kimi-companion 运行；服务端凭据取自这两个段的 api_key；关闭会把 base_url 还原；若 Kimi Code 未生效请重启 Kimi Code。"
                )
            }
            Section {
                Picker("工作区保留数", selection: $store.cleanupKeepCount) {
                    ForEach(SettingsStore.cleanupKeepCountRange, id: \.self) { count in
                        Text(count == 0 ? "不保留" : "\(count) 个").tag(count)
                    }
                }
                .pickerStyle(.menu)
                Picker("保留天数", selection: $store.cleanupRetentionDays) {
                    ForEach(SettingsStore.cleanupRetentionDaysOptions, id: \.self) { days in
                        Text(days == 0 ? "不限" : "\(days) 天").tag(days)
                    }
                }
                .pickerStyle(.menu)
            } header: {
                SettingsSectionHeader(
                    title: "清理策略",
                    description: "清理 session 文件时，每个工作区保留最近 N 个（填 0 表示不保留名额）；只删除最后更新早于保留天数的 session（填 0 表示不限天数）。30 分钟活跃保护始终生效。"
                )
            }
        }
        .formStyle(.grouped)
        .onAppear {
            onVoiceInputRefresh()
        }
        .frame(
            minWidth: SettingsWindowController.minimumSize.width,
            maxWidth: .infinity,
            minHeight: SettingsWindowController.minimumSize.height,
            maxHeight: .infinity,
            alignment: .topLeading
        )
    }
}

/// 偏好面板的单行输入框（AppKit `NSTextField` / `NSSecureTextField`）：回车或失焦提交，
/// 提交值去首尾空白；空 / 纯空白由调用方理解为清除。刻意不用 `@State`（CLT 环境限制）。
private struct SettingsTextField: NSViewRepresentable {
    let placeholder: String
    let isSecure: Bool
    let value: String
    let onCommit: (String) -> Void

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var onCommit: ((String) -> Void)?
        weak var field: NSTextField?
        var isEditing = false

        func controlTextDidBeginEditing(_ obj: Notification) {
            isEditing = true
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard isEditing else { return }
            commit()
        }

        func commit() {
            isEditing = false
            guard let field else { return }
            let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if field.stringValue != trimmed { field.stringValue = trimmed }
            onCommit?(trimmed)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.insertNewline(_:)) else { return false }
            // 结束编辑；若系统没有随之发出失焦通知则直接提交。
            control.window?.makeFirstResponder(nil)
            if isEditing { commit() }
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTextField {
        let field = isSecure ? NSSecureTextField() : NSTextField()
        field.delegate = context.coordinator
        field.placeholderString = placeholder
        field.stringValue = value
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        context.coordinator.field = field
        context.coordinator.onCommit = onCommit
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.onCommit = onCommit
        field.placeholderString = placeholder
        // 编辑中（以窗口的 field editor 为准）不被外部刷新覆盖；提交后由 store 回灌去空白后的值。
        if field.currentEditor() == nil, field.stringValue != value {
            field.stringValue = value
        }
    }
}

/// 偏好面板的 Provider 行图标：复用项目已备好的 provider logo（`LogoCatalog`，template 图，
/// 自动跟随明暗着色）；资源缺失时退回 SF Symbol，不留空位。
private struct ProviderLogo: View {
    let provider: ProviderID

    private static let images: [ProviderID: NSImage] = {
        var result: [ProviderID: NSImage] = [:]
        for id in ProviderID.supported {
            if let image = LogoCatalog.image(for: id) { result[id] = image }
        }
        return result
    }()

    private func fallbackSymbol() -> String {
        switch provider {
        case .deepseek: return "sparkles"
        case .opencodeGo: return "chevron.left.forwardslash.chevron.right"
        case .commandCode: return "terminal"
        case .kimi: return "moon.stars"
        case .unknown: return "questionmark.circle"
        }
    }

    var body: some View {
        if let image = Self.images[provider] {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: 16, height: 16)
        } else {
            Image(systemName: fallbackSymbol())
                .frame(width: 16, height: 16)
        }
    }
}

/// 分组标题 + 灰色描述句，对应图 1 右侧「后台 App 活动 / 这些 App 可…」的节奏。
private struct SettingsSectionHeader: View {
    let title: String
    let description: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.primary)
            Text(description)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .textCase(nil)
        .padding(.bottom, 4)
    }
}
