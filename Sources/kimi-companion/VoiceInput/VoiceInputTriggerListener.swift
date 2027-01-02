import AppKit

/// 全局触发键监听：只观察修饰键与按键，不吞事件，组合键照常传给系统。
/// 全局监听需要辅助功能授权；未授权时收不到键盘事件（启用开关已被权限门禁挡住）。
final class VoiceInputTriggerListener {
    private let currentKey: () -> VoiceTriggerKey
    private let onDown: () -> Void
    private let onUp: () -> Void
    private let onOtherKey: () -> Void
    private let onEscape: () -> Void
    private var monitors: [Any] = []
    private var triggerHeld = false
    private(set) var isListening = false

    init(
        currentKey: @escaping () -> VoiceTriggerKey,
        onDown: @escaping () -> Void,
        onUp: @escaping () -> Void,
        onOtherKey: @escaping () -> Void,
        onEscape: @escaping () -> Void
    ) {
        self.currentKey = currentKey
        self.onDown = onDown
        self.onUp = onUp
        self.onOtherKey = onOtherKey
        self.onEscape = onEscape
    }

    deinit {
        stop()
    }

    func start() {
        guard !isListening else { return }
        isListening = true
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown]
        // 全局监听（其他 app 聚焦时）与本地监听（本 app 窗口聚焦时）互补：
        // 全局监听收不到发给本 app 的事件。
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            self?.handle(event)
        }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            self?.handle(event)
            return event
        }) {
            monitors.append(local)
        }
    }

    func stop() {
        guard isListening else { return }
        isListening = false
        for monitor in monitors {
            NSEvent.removeMonitor(monitor)
        }
        monitors.removeAll()
        triggerHeld = false
    }

    private func handle(_ event: NSEvent) {
        guard isListening else { return }
        switch event.type {
        case .flagsChanged:
            let key = currentKey()
            let triggerFlag = Self.flag(for: key)
            guard event.keyCode == Self.keyCode(for: key) else {
                // 触发键按住期间其他修饰键变化：仍在按触发键则算组合键；
                // 触发键已不在按下状态（例如设置里改了触发键）则补一次松开。
                if triggerHeld && !event.modifierFlags.contains(triggerFlag) {
                    triggerHeld = false
                    onUp()
                } else if triggerHeld {
                    onOtherKey()
                }
                return
            }
            let pressed = event.modifierFlags.contains(triggerFlag)
            if pressed && !triggerHeld {
                triggerHeld = true
                onDown()
                // 按下触发键时已有其他修饰键按住（如先按住左 Command 再按右 Command）→ 视为组合键。
                let others: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
                if !event.modifierFlags.intersection(others).subtracting(triggerFlag).isEmpty {
                    onOtherKey()
                }
            } else if !pressed && triggerHeld {
                triggerHeld = false
                onUp()
            }
        case .keyDown:
            if event.keyCode == Self.escapeKeyCode {
                onEscape()
            } else if triggerHeld {
                onOtherKey()
            }
        default:
            break
        }
    }

    static let escapeKeyCode: UInt16 = 53

    static func keyCode(for key: VoiceTriggerKey) -> UInt16 {
        switch key {
        case .leftCommand: return 55
        case .rightCommand: return 54
        case .leftOption: return 58
        case .rightOption: return 61
        case .leftControl: return 59
        case .rightControl: return 62
        case .leftShift: return 56
        case .rightShift: return 60
        }
    }

    static func flag(for key: VoiceTriggerKey) -> NSEvent.ModifierFlags {
        switch key {
        case .leftCommand, .rightCommand: return .command
        case .leftOption, .rightOption: return .option
        case .leftControl, .rightControl: return .control
        case .leftShift, .rightShift: return .shift
        }
    }
}
