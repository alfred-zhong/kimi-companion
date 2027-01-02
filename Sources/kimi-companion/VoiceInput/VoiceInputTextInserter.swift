import AppKit

/// 上屏器：保存剪贴板 → 写入最终文本 → 模拟 ⌘V；稍后由协调者调用 `restoreClipboard` 恢复原内容
/// （ADR-0024）。需要辅助功能授权才能把合成键盘事件发到当前聚焦应用。
final class VoiceInputTextInserter {
    private let pasteboard: NSPasteboard
    private var pendingRestore: [NSPasteboardItem]?

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    func insert(_ text: String) {
        pendingRestore = snapshot()
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        postCommandV()
    }

    func restoreClipboard() {
        guard let saved = pendingRestore else { return }
        pendingRestore = nil
        pasteboard.clearContents()
        if !saved.isEmpty {
            pasteboard.writeObjects(saved)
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
