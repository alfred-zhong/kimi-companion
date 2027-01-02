import Foundation

/// 可取消的调度任务。
public protocol VoiceInputCancellable: AnyObject {
    func cancel()
}

/// 可注入的调度器：生产用 `Timer`，自检用可控替身。
public protocol VoiceInputScheduling: AnyObject {
    func after(_ seconds: TimeInterval, _ action: @escaping () -> Void) -> VoiceInputCancellable
}

/// 录音器端口：采到的 16 kHz 单声道 16 位 PCM WAV 数据只在内存里。
/// 启动 / 停止异步完成并回到主线程；取消按录音器内部控制队列顺序生效。
public protocol VoiceAudioRecording: AnyObject {
    func start(completion: @escaping (Result<Void, Error>) -> Void)
    func stop(completion: @escaping (Data?) -> Void)
    func cancel()
}

/// 语音输入协调者：唯一编排入口，持有阶段状态机（ADR-0024）。
///
/// 主线程独占（触发监听、录音回调、网络完成回调都切回主线程），因此标 `@unchecked Sendable`。
public final class VoiceInputCoordinator: @unchecked Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case buffering(startedAt: Date)
        case recording(startedAt: Date)
        case transcribing
        case organizing
        case inserted
        case failed(VoiceInputFailure)
    }

    public struct Ports {
        public var recorder: VoiceAudioRecording
        public var transcribe: (Data, @escaping (Result<String, VoiceInputFailure>) -> Void) -> Void
        public var organize: (String, @escaping (Result<String, VoiceInputFailure>) -> Void) -> Void
        public var insertText: (String) -> Void
        public var restoreClipboard: () -> Void
        public var playStartTone: () -> Void
        public var playEndTone: () -> Void
        public var muteOutput: () -> Void
        public var restoreOutput: () -> Void
        public var isMuteOutputEnabled: () -> Bool
        public var overlay: (VoiceOverlayState?) -> Void
        public var permissions: () -> VoiceInputPermissionSnapshot
        public var credentialAvailability: () -> VoiceCredentialAvailability
        public var isEnabled: () -> Bool
        public var isOrganizeEnabled: () -> Bool
        public var scheduler: VoiceInputScheduling
        public var now: () -> Date
    }

    public static let confirmDelay: TimeInterval = 0.2
    public static let maxRecordingDuration: TimeInterval = 120
    public static let clipboardRestoreDelay: TimeInterval = 0.15
    public static let resultDisplayDuration: TimeInterval = 1.0

    private let ports: Ports
    public private(set) var phase: Phase = .idle

    private var confirmTask: VoiceInputCancellable?
    private var maxDurationTask: VoiceInputCancellable?
    private var muteTask: VoiceInputCancellable?
    private var restoreTask: VoiceInputCancellable?
    private var dismissTask: VoiceInputCancellable?

    private var roundToken = 0
    private var confirmElapsed = false
    private var startOutcome: Result<Void, VoiceInputFailure>?
    private var isFinishing = false

    public init(ports: Ports) {
        self.ports = ports
    }

    // MARK: - 触发事件

    /// 触发键按下：立刻开始计 200ms 缓冲并并行启动录音器，两者都就绪且未按其他键才确认进入录音中。
    /// 转写 / 整理 / 录音进行中忽略；结果展示的 1 秒内可按新的一轮。
    public func triggerDown() {
        guard ports.isEnabled() else { return }
        switch phase {
        case .idle:
            break
        case .inserted, .failed:
            dismissTask?.cancel()
            dismissTask = nil
            phase = .idle
            publish()
        default:
            return
        }
        let permissions = ports.permissions()
        guard permissions.microphoneGranted else {
            beginFailure(.microphonePermission)
            return
        }
        guard permissions.accessibilityGranted else {
            beginFailure(.accessibilityPermission)
            return
        }
        if case .unavailable = ports.credentialAvailability() {
            beginFailure(.credentialUnavailable)
            return
        }
        roundToken += 1
        let token = roundToken
        isFinishing = false
        confirmElapsed = false
        startOutcome = nil
        phase = .buffering(startedAt: ports.now())
        confirmTask = ports.scheduler.after(Self.confirmDelay) { [weak self] in
            self?.confirmTimerFired(token: token)
        }
        ports.recorder.start { [weak self] result in
            self?.recorderStartFinished(token: token, result: result)
        }
    }

    private func confirmTimerFired(token: Int) {
        guard token == roundToken, case .buffering = phase else { return }
        confirmTask = nil
        confirmElapsed = true
        resolveBuffering()
    }

    private func recorderStartFinished(token: Int, result: Result<Void, Error>) {
        guard token == roundToken, case .buffering = phase else { return }
        switch result {
        case .success:
            startOutcome = .success(())
        case .failure:
            startOutcome = .failure(.microphoneUnavailable)
        }
        resolveBuffering()
    }

    private func resolveBuffering() {
        guard case .buffering = phase, confirmElapsed, let startOutcome else { return }
        switch startOutcome {
        case .success:
            confirmRecording()
        case .failure(let failure):
            beginFailure(failure)
        }
    }

    /// 触发键松开：缓冲不足 200ms 视为误触；录音中则结束录音并转写。
    public func triggerUp() {
        switch phase {
        case .buffering:
            discardBuffering()
        case .recording:
            finishRecording()
        default:
            break
        }
    }

    /// 按住触发键期间按了其他键（成为组合键）：取消并丢弃本轮，按普通修饰键处理。
    public func otherKeyDown() {
        guard case .buffering = phase else { return }
        discardBuffering()
    }

    /// 录音中按 Esc：取消并丢弃本轮，静默回 idle。
    public func escape() {
        switch phase {
        case .buffering:
            discardBuffering()
        case .recording:
            guard !isFinishing else { return }
            confirmTask?.cancel()
            confirmTask = nil
            maxDurationTask?.cancel()
            maxDurationTask = nil
            muteTask?.cancel()
            muteTask = nil
            ports.restoreOutput()
            ports.recorder.cancel()
            phase = .idle
            publish()
        default:
            break
        }
    }

    // MARK: - 状态流转

    private func discardBuffering() {
        confirmTask?.cancel()
        confirmTask = nil
        confirmElapsed = false
        startOutcome = nil
        ports.recorder.cancel()
        phase = .idle
    }

    private func confirmRecording() {
        guard case .buffering(let startedAt) = phase else { return }
        confirmTask = nil
        confirmElapsed = false
        startOutcome = nil
        phase = .recording(startedAt: startedAt)
        ports.playStartTone()
        if ports.isMuteOutputEnabled() {
            muteTask = ports.scheduler.after(VoiceAudio.startToneDuration) { [weak self] in
                guard let self, case .recording = self.phase else { return }
                self.muteTask = nil
                self.ports.muteOutput()
            }
        }
        publish()
        maxDurationTask = ports.scheduler.after(Self.maxRecordingDuration) { [weak self] in
            self?.finishRecording()
        }
    }

    private func finishRecording() {
        guard case .recording = phase, !isFinishing else { return }
        isFinishing = true
        maxDurationTask?.cancel()
        maxDurationTask = nil
        muteTask?.cancel()
        muteTask = nil
        ports.restoreOutput()
        ports.playEndTone()
        let token = roundToken
        ports.recorder.stop { [weak self] wav in
            self?.recorderStopFinished(token: token, wav: wav)
        }
    }

    private func recorderStopFinished(token: Int, wav: Data?) {
        guard token == roundToken, isFinishing, case .recording = phase else { return }
        isFinishing = false
        guard let wav, !wav.isEmpty else {
            beginFailure(.recordingFailed)
            return
        }
        phase = .transcribing
        publish()
        ports.transcribe(wav) { [weak self] result in
            self?.handleTranscription(result)
        }
    }

    private func handleTranscription(_ result: Result<String, VoiceInputFailure>) {
        switch result {
        case .failure(let failure):
            beginFailure(failure)
        case .success(let raw):
            let text = Self.finalizedText(raw)
            guard !text.isEmpty else {
                beginFailure(.emptyTranscription)
                return
            }
            if ports.isOrganizeEnabled() {
                phase = .organizing
                publish()
                ports.organize(text) { [weak self] organizeResult in
                    guard let self else { return }
                    let finalText: String
                    switch organizeResult {
                    case .success(let organized):
                        let finalized = Self.finalizedText(organized)
                        finalText = finalized.isEmpty ? text : finalized
                    case .failure:
                        finalText = text
                    }
                    self.completeInsertion(finalText)
                }
            } else {
                completeInsertion(text)
            }
        }
    }

    /// 上屏前收尾：去首尾空白并去掉句末标点（含末尾闭合引号/括号内的句末标点，保留句中与引号内非末尾标点）。
    static func finalizedText(_ text: String) -> String {
        var chars = Array(text.trimmingCharacters(in: .whitespacesAndNewlines))
        var closing: [Character] = []
        while true {
            while let last = chars.last, last.isWhitespace {
                chars.removeLast()
            }
            guard let last = chars.last else { break }
            if trailingClosers.contains(last) {
                closing.append(chars.removeLast())
            } else if trailingPunctuation.contains(last) {
                chars.removeLast()
            } else {
                break
            }
        }
        return String(chars) + String(closing.reversed())
    }

    private static let trailingPunctuation: Set<Character> = [
        "。", "．", ".", "！", "!", "？", "?", "；", ";", "，", ",", "、", "：", ":", "…"
    ]

    private static let trailingClosers: Set<Character> = [
        "”", "’", "」", "』", "）", ")", "】", "》", "〉", "]", "\""
    ]

    private func completeInsertion(_ text: String) {
        ports.insertText(text)
        phase = .inserted
        publish()
        restoreTask?.cancel()
        restoreTask = ports.scheduler.after(Self.clipboardRestoreDelay) { [weak self] in
            guard let self else { return }
            self.restoreTask = nil
            self.ports.restoreClipboard()
        }
        scheduleDismiss()
    }

    private func beginFailure(_ failure: VoiceInputFailure) {
        phase = .failed(failure)
        publish()
        scheduleDismiss()
    }

    private func scheduleDismiss() {
        dismissTask?.cancel()
        dismissTask = ports.scheduler.after(Self.resultDisplayDuration) { [weak self] in
            self?.returnToIdle()
        }
    }

    private func returnToIdle() {
        dismissTask?.cancel()
        dismissTask = nil
        restoreTask?.cancel()
        restoreTask = nil
        phase = .idle
        publish()
    }

    // MARK: - 展示

    private var overlayState: VoiceOverlayState? {
        switch phase {
        case .idle, .buffering:
            return nil
        case .recording(let startedAt):
            return VoiceOverlayState(stage: .recording, startedAt: startedAt)
        case .transcribing:
            return VoiceOverlayState(stage: .transcribing)
        case .organizing:
            return VoiceOverlayState(stage: .organizing)
        case .inserted:
            return VoiceOverlayState(stage: .inserted)
        case .failed(let failure):
            return VoiceOverlayState(stage: .failed(failure))
        }
    }

    private func publish() {
        ports.overlay(overlayState)
    }
}
