import AppKit

/// CommandCode 本地代理开关 / 启动对账的结果弹窗（LSUIElement 下自己抢焦点）。
@MainActor
enum CommandCodeProxyAlertPresenter {
    static func present(_ content: CommandCodeProxyCoordinator.Alert) {
        let alert = NSAlert()
        alert.messageText = content.title
        alert.informativeText = content.info
        alert.alertStyle = .informational
        alert.addButton(withTitle: "好")
        CleanupAlertPresenter.positionWindow(alert)
        NSApp.activate(ignoringOtherApps: true)
        _ = NSRunningApplication.current.activate(options: [.activateAllWindows])
        alert.window.makeKeyAndOrderFront(nil)
        _ = alert.runModal()
    }
}
