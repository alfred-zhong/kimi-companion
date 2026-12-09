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
    /// 上一次「更换 OpenCode Go session 标识」的时间（ADR-0018）；
    /// 只用于菜单项后缀，不参与任何判定。
    static let lastOpenCodeSessionRotationKey = "opencodeSessionLastRotated"

    /// 工作区保留数的默认值与合法范围；`0` 表示这个工作区不保留任何 session。
    public static let defaultCleanupKeepCount = 3
    public static let cleanupKeepCountRange = 0...20
    /// 保留天数的默认值与合法范围；`0` 表示「不限天数」。
    public static let defaultCleanupRetentionDays = 7
    public static let cleanupRetentionDaysRange = 0...365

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

    /// 「上次更换」时间。刻意不是 `@Published`：菜单每次打开都重建，不需要变更通知。
    public var lastOpenCodeSessionRotation: Date? {
        get { defaults.object(forKey: Self.lastOpenCodeSessionRotationKey) as? Date }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Self.lastOpenCodeSessionRotationKey)
            } else {
                defaults.removeObject(forKey: Self.lastOpenCodeSessionRotationKey)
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

        // 停用集合：缺省为空 = 全启用；未知 rawValue / 已不在 supported 里的值读取时忽略，
        // 但初始化不写盘——沿用「键不存在时不自愈」的纪律，等用户动开关时再收敛。
        let disabledRaw = defaults.stringArray(forKey: Self.disabledProvidersKey) ?? []
        self.disabledProviders = Set(
            disabledRaw
                .compactMap(ProviderID.init(rawValue:))
                .filter { ProviderID.supported.contains($0) }
        )

        // `integer(forKey:)` 对「从未设置」与「显式存 0」返回同一个 0，而 0 是保留天数的合法值
        // （不限天数）—— 因此必须区分「键不存在」与「值是 0」。
        let keep = defaults.object(forKey: Self.cleanupKeepCountKey) as? Int
        self.cleanupKeepCount = Self.clampKeepCount(keep ?? Self.defaultCleanupKeepCount)
        let days = defaults.object(forKey: Self.cleanupRetentionDaysKey) as? Int
        self.cleanupRetentionDays = Self.clampRetentionDays(days ?? Self.defaultCleanupRetentionDays)
    }

    /// 越界值夹回 `cleanupKeepCountRange`（下限 0 = 不保留名额；30 分钟保护与保留天数仍生效）。
    public static func clampKeepCount(_ value: Int) -> Int {
        min(max(value, cleanupKeepCountRange.lowerBound), cleanupKeepCountRange.upperBound)
    }

    /// 越界值夹回 `cleanupRetentionDaysRange`（下限 0 = 不限天数）。
    public static func clampRetentionDays(_ value: Int) -> Int {
        min(max(value, cleanupRetentionDaysRange.lowerBound), cleanupRetentionDaysRange.upperBound)
    }
}

/// 偏好窗口控制器。窗口内容：刷新间隔 + 清理策略两项。
public final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let onIntervalChange: (RefreshInterval) -> Void
    private let onProvidersChange: () -> Void
    private weak var statusBar: StatusBarController?

    public init(
        onIntervalChange: @escaping (RefreshInterval) -> Void,
        onProvidersChange: @escaping () -> Void = {}
    ) {
        self.onIntervalChange = onIntervalChange
        self.onProvidersChange = onProvidersChange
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
            }
        )
        let host = NSHostingController(rootView: view)
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        w.contentViewController = host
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
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("刷新间隔")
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
            VStack(alignment: .leading, spacing: 6) {
                Text("Provider").font(.headline)
                ForEach(ProviderID.supported, id: \.self) { provider in
                    Toggle(provider.displayName, isOn: enabledBinding(for: provider))
                        .toggleStyle(.switch)
                }
            }
            Text("关闭后不再抓取该 provider 的余额 / 配额，也不再出现在下拉菜单与「菜单栏显示」里。今日用量是合并口径，不受影响。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("工作区保留数").frame(width: 96, alignment: .leading)
                Stepper(
                    value: $store.cleanupKeepCount,
                    in: SettingsStore.cleanupKeepCountRange
                ) {
                    Text(store.cleanupKeepCount == 0 ? "不保留" : "\(store.cleanupKeepCount) 个")
                        .monospacedDigit()
                        .frame(width: 56, alignment: .leading)
                }
            }
            HStack {
                Text("保留天数").frame(width: 96, alignment: .leading)
                Stepper(
                    value: $store.cleanupRetentionDays,
                    in: SettingsStore.cleanupRetentionDaysRange
                ) {
                    Text(store.cleanupRetentionDays == 0 ? "不限" : "\(store.cleanupRetentionDays) 天")
                        .monospacedDigit()
                        .frame(width: 56, alignment: .leading)
                }
            }
            Text("清理 session 文件时，每个工作区保留最近 N 个；填 0 表示不保留名额（30 分钟活跃保护与保留天数仍然生效）。只有最后更新早于保留天数的 session 才会被删；保留天数填 0 表示不限天数。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 420, height: 420, alignment: .topLeading)
    }
}
