import AppKit

/// 录音浮层：不抢焦点、覆盖全屏与所有桌面、不接收鼠标事件的底部居中面板（ADR-0024）。
final class VoiceInputOverlayPresenter {
    private static let size = NSSize(width: 172, height: 44)

    private let panel: VoiceInputOverlayPanel
    private let titleLabel: NSTextField
    private let timerLabel: NSTextField
    private var state: VoiceOverlayState?
    private var timer: Timer?

    init() {
        let rect = NSRect(origin: .zero, size: Self.size)
        let panel = VoiceInputOverlayPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        self.panel = panel

        let container = NSView(frame: rect)
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        container.layer?.cornerRadius = 22
        container.layer?.masksToBounds = true
        panel.contentView = container

        let title = NSTextField(labelWithString: "")
        title.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        title.textColor = .white
        title.alignment = .center
        title.lineBreakMode = .byTruncatingTail
        container.addSubview(title)
        self.titleLabel = title

        let timerLabel = NSTextField(labelWithString: "")
        timerLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        timerLabel.textColor = NSColor.white.withAlphaComponent(0.85)
        timerLabel.alignment = .right
        container.addSubview(timerLabel)
        self.timerLabel = timerLabel
    }

    deinit {
        timer?.invalidate()
    }

    func show(_ newState: VoiceOverlayState?) {
        state = newState
        guard let newState else {
            hide()
            return
        }
        titleLabel.stringValue = VoiceOverlayPresentation.title(for: newState.stage)
        let showsTimer = VoiceOverlayPresentation.showsTimer(for: newState.stage)
        timerLabel.isHidden = !showsTimer
        if showsTimer {
            timerLabel.stringValue = VoiceOverlayPresentation.timerText(elapsed: 0)
        }
        updateTimer()
        layoutLabels(showsTimer: showsTimer)
        positionPanel()
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
        if showsTimer {
            startTimer()
        } else {
            stopTimer()
        }
    }

    private func layoutLabels(showsTimer: Bool) {
        let titleWidth = ceil(titleLabel.cell?.cellSize.width ?? 0)
        let height = ceil(max(titleLabel.cell?.cellSize.height ?? 0, timerLabel.cell?.cellSize.height ?? 0))
        let y = (Self.size.height - height) / 2
        guard showsTimer else {
            titleLabel.frame = NSRect(x: 12, y: y, width: Self.size.width - 24, height: height)
            return
        }
        let spacing: CGFloat = 4
        let timerWidth = ceil(timerLabel.cell?.cellSize.width ?? 0)
        let startX = (Self.size.width - titleWidth - spacing - timerWidth) / 2
        titleLabel.frame = NSRect(x: startX, y: y, width: titleWidth, height: height)
        timerLabel.frame = NSRect(x: startX + titleWidth + spacing, y: y, width: timerWidth, height: height)
    }

    private func positionPanel() {
        guard let screen = NSScreen.screens.first ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let origin = NSPoint(
            x: visible.midX - Self.size.width / 2,
            y: visible.minY + 36
        )
        panel.setFrameOrigin(origin)
    }

    private func startTimer() {
        guard timer == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.updateTimer()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func updateTimer() {
        guard let state,
              VoiceOverlayPresentation.showsTimer(for: state.stage),
              let startedAt = state.startedAt else { return }
        let elapsed = Date().timeIntervalSince(startedAt)
        timerLabel.stringValue = VoiceOverlayPresentation.timerText(elapsed: elapsed)
    }

    private func hide() {
        stopTimer()
        panel.orderOut(nil)
    }
}

private final class VoiceInputOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
