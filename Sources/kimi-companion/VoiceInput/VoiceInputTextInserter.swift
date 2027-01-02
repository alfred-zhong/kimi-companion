import AppKit

/// 上屏器：保存剪贴板 → 写入最终文本 → 模拟 ⌘V → 延迟恢复剪贴板原内容（ADR-0024）。
/// 需要辅助功能授权才能把合成键盘事件发到当前聚焦应用。
final class VoiceInputTextInserter {
    private let pasteboard: NSPasteboard
    private let scheduler: VoiceInputScheduling
    private let restoreDelay: TimeInterval

    init(
        pasteboard: NSPasteboard = .general,
        scheduler: VoiceInputScheduling,
        restoreDelay: TimeInterval = 0.15
    ) {
        self.pasteboard = pasteboard
        self.scheduler = scheduler
        self.restoreDelay = restoreDelay
    }

    func insert(_ text: String) {
        let saved = snapshot()
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        postCommandV()
        _ = scheduler.after(restoreDelay) { [weak self] in
            self?.restore(saved)
        }
    }

    private func snapshot() -> [NSPasteboardItem] {
        (pasteboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        }
    }

    private func restore(_ items: [NSPasteboardItem]) {
        pasteboard.clearContents()
        if !items.isEmpty {
            pasteboard.writeObjects(items)
        }
    }

    private func postCommandV() {
        let source = CGEventSource(stateID: .hidSystemState)
        let keyV: CGKeyCode = 9
        if let down = CGEvent(keyboardEventSource: source, virtualKey: keyV, keyDown: true) {
            down.flags = .maskCommand
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(keyboardEventSource: source, virtualKey: keyV, keyDown: false) {
            up.flags = .maskCommand
            up.post(tap: .cghidEventTap)
        }
    }
}
