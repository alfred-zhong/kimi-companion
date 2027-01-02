import AppKit
import Foundation

@main
public enum KimiCompanion {
    public static func main() {
        if CommandLine.arguments.contains("--self-check") {
            exit(Int32(SelfCheck.run()))
        }
        let delegate = AppDelegate()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)   // 关键：无 Dock 图标
        app.delegate = delegate
        app.run()
    }
}

public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusBar: StatusBarController?
    private var settingsController: SettingsWindowController?
    private var heatmapController: UsageHeatmapWindowController?
    private let state = AppState()
    private var refreshController: RefreshController?
    private var sleepGuard: SleepGuard?
    private var settingsStore: SettingsStore?
    private var proxyCoordinator: CommandCodeProxyCoordinator?
    private var webToolsProxyCoordinator: WebToolsProxyCoordinator?
    private var voiceInputRuntime: VoiceInputRuntime?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        let home = NSHomeDirectory()
        // kimi-code 数据根目录：app 里唯一的拼接点，清理器与会话日志读取都从它派生。
        let kimiCodeHome = SessionCleanup.dataHome(userHome: home)

        // config.toml 是唯一凭据来源；启动时读一次：推导首启 provider + 给「自动」模式做首次解析。
        let configSource = KimiConfigSource(homeDir: home)
        let initialConfig = configSource.load()
        let fallbackProvider = MenuBarSelection.deriveDefault(fromDefaultModel: initialConfig.config?.defaultModel)
        let settings = SettingsStore(fallbackProvider: fallbackProvider)
        self.settingsStore = settings
        let startupProxyAlert = MainActor.assumeIsolated { () -> CommandCodeProxyCoordinator.Alert? in
            let coordinator = CommandCodeProxyCoordinator(store: settings)
            self.proxyCoordinator = coordinator
            coordinator.onRuntimeAlert = { alert in
                CommandCodeProxyAlertPresenter.present(alert)
            }
            return coordinator.reconcileOnLaunch()
        }
        let startupWebToolsAlert = MainActor.assumeIsolated { () -> WebToolsProxyCoordinator.Alert? in
            let coordinator = WebToolsProxyCoordinator(store: settings)
            self.webToolsProxyCoordinator = coordinator
            coordinator.onRuntimeAlert = { alert in
                CommandCodeProxyAlertPresenter.present(alert)
            }
            return coordinator.reconcileOnLaunch()
        }
        // 停用集合先落进 AppState（首 tick 的抓取集合与首次渲染都读它）；
        // 显式模式下若持久化的选择已被停用，自愈到第一个仍启用的 provider（ADR-0020）。
        state.setEnabledProviders(settings.enabledProviders)
        var initialSelection = settings.selectedProvider
        if !settings.autoEnabled,
           !settings.enabledProviders.contains(initialSelection),
           let firstEnabled = settings.enabledProviders.first {
            initialSelection = firstEnabled
            settings.selectedProvider = firstEnabled
        }
        state.setSelectedProvider(initialSelection)
        // 自动模式：只有真读到 config 才解析；读不到就等第一次 tick 落 `?kimi`，避免闪一下 `⚠︎模型`。
        if case .loaded(let cfg) = initialConfig {
            state.setAutoEnabled(settings.autoEnabled, defaultModel: cfg.defaultModel)
        } else {
            state.setAutoEnabled(settings.autoEnabled)
        }

        let sessionsRoot = kimiCodeHome.appendingPathComponent("sessions", isDirectory: true).path
        let reader = WireLogReader(
            sessionsRoot: sessionsRoot,
            sessionIndexPath: kimiCodeHome.appendingPathComponent("session_index.jsonl").path
        )
        let balanceSource = LiveBalanceSource(
            config: configSource,
            commandCodeUpstreamOverride: {
                SettingsStore.commandCodeUpstreamOverride(in: .standard)
            }
        )
        let dailySource = LiveDailyUsageSource(reader: reader)
        let archive = DailyUsageArchive()
        let historyScanner = DailyHistoryScanner(sessionsRoot: sessionsRoot)
        let heatmapCoordinator = UsageHeatmapCoordinator(archive: archive, scanner: historyScanner)
        let controller = RefreshController(
            balanceSource: balanceSource,
            dailySource: dailySource,
            state: state,
            intervalSeconds: settings.intervalSeconds.seconds
        )
        self.refreshController = controller
        // 菜单显式选择与「停用当前展示项」的自愈改选都经这里落盘（ADR-0020）。
        controller.onSelectionChanged = { [weak settings] pid in
            settings?.selectedProvider = pid
        }
        // 每个 tick 的今日用量并入每日用量存档（逐字段取 max，清理后不缩水）。
        controller.onDailyCaptured = { snap in
            archive.recordToday(snap.today, now: snap.capturedAt)
        }
        let heatmapCtrl = UsageHeatmapWindowController(archive: archive, coordinator: heatmapCoordinator)
        self.heatmapController = heatmapCtrl

        let guard_ = SleepGuard(state: state)
        self.sleepGuard = guard_

        // 语音输入：触发监听、录音器、上屏器、录音浮层与协调者；菜单栏图标状态稍后接入。
        let voiceRuntime = VoiceInputRuntime(settings: settings, configSource: configSource)
        self.voiceInputRuntime = voiceRuntime

        let settingsCtrl = SettingsWindowController(
            onIntervalChange: { [weak controller] newInterval in
                controller?.intervalSeconds = newInterval.seconds
            },
            onProvidersChange: { [weak settings, weak controller] in
                // SwiftUI 的 toggle action 在主线程；这里不引入额外跳转，保证标题/菜单立即重绘。
                MainActor.assumeIsolated {
                    guard let settings else { return }
                    controller?.updateEnabledProviders(settings.enabledProviders)
                }
            },
            onCommandCodeProxyToggle: { [weak proxyCoordinator] enabled in
                MainActor.assumeIsolated {
                    let alert = enabled
                        ? proxyCoordinator?.enableFromUI()
                        : proxyCoordinator?.disableFromUI()
                    if let alert {
                        CommandCodeProxyAlertPresenter.present(alert)
                    }
                }
            },
            onWebToolsProxyToggle: { [weak webToolsProxyCoordinator] enabled in
                MainActor.assumeIsolated {
                    let alert = enabled
                        ? webToolsProxyCoordinator?.enableFromUI()
                        : webToolsProxyCoordinator?.disableFromUI()
                    if let alert {
                        CommandCodeProxyAlertPresenter.present(alert)
                    }
                }
            },
            onVoiceInputToggle: { [weak voiceRuntime] enabled in
                voiceRuntime?.handleEnableToggle(enabled)
            },
            onVoiceInputPermissionAction: { [weak voiceRuntime] kind in
                voiceRuntime?.handlePermissionAction(kind)
            },
            onVoiceInputRefresh: { [weak voiceRuntime] in
                voiceRuntime?.refreshState()
            }
        )
        self.settingsController = settingsCtrl

        let bar = StatusBarController(
            controller: controller,
            state: state,
            sleepGuard: guard_,
            onShowSettings: { [weak settingsCtrl, weak settings] in
                guard let settings else { return }
                settingsCtrl?.show(store: settings)
            },
            onSelectProvider: { [weak settings, weak controller] pid in
                // 显式选择即退出「自动」（ADR-0013）；选中值由 controller 统一落盘。
                settings?.autoEnabled = false
                controller?.selectProvider(pid)
            },
            onSelectAuto: { [weak settings, weak controller] in
                settings?.autoEnabled = true
                controller?.enableAuto()
            },
            onShowUsageHeatmap: { [weak heatmapCtrl] in
                heatmapCtrl?.show()
            },
            cleanup: SessionCleanup(kimiCodeHome: kimiCodeHome),
            // 清理策略每次点击时现取（偏好面板随时可改）。
            currentPolicy: { [weak settings] in
                RetentionPolicy(
                    keepCount: settings?.cleanupKeepCount ?? SettingsStore.defaultCleanupKeepCount,
                    retentionDays: settings?.cleanupRetentionDays ?? SettingsStore.defaultCleanupRetentionDays
                )
            }
        )
        settingsCtrl.attachStatusBar(bar)
        self.statusBar = bar
        voiceRuntime.attachStatusBar(bar)
        voiceRuntime.start()
        if let startupProxyAlert {
            MainActor.assumeIsolated {
                CommandCodeProxyAlertPresenter.present(startupProxyAlert)
            }
        }
        if let startupWebToolsAlert {
            MainActor.assumeIsolated {
                CommandCodeProxyAlertPresenter.present(startupWebToolsAlert)
            }
        }
    }

    /// 菜单栏 accessory 应用无默认主菜单：装一个最小 Edit 菜单，让偏好窗口能响应
    /// Cmd+A / Cmd+C / Cmd+V 等编辑快捷键（经 `paste:` 等路由到 first responder）。
    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "关于 kimi-companion", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 kimi-companion", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "编辑")
        editItem.submenu = editMenu
        editMenu.addItem(NSMenuItem(title: "剪切", action: #selector(NSTextView.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "复制", action: #selector(NSTextView.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "粘贴", action: #selector(NSTextView.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "全选", action: #selector(NSTextView.selectAll(_:)), keyEquivalent: "a"))

        NSApp.mainMenu = mainMenu
    }

    public func applicationWillTerminate(_ notification: Notification) {
        // 退出时静默 release；SleepGuard.deinit 也会兜底。
        sleepGuard?.cancel()
    }
}
