import AppKit
import ApplicationServices
import AVFoundation
import Foundation

/// 基于 `Timer` 的真实调度器（主 run loop）。
final class VoiceTimerScheduler: VoiceInputScheduling {
    private final class Token: VoiceInputCancellable {
        var timer: Timer?
        func cancel() {
            timer?.invalidate()
            timer = nil
        }
    }

    func after(_ seconds: TimeInterval, _ action: @escaping () -> Void) -> VoiceInputCancellable {
        let token = Token()
        let timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            action()
        }
        RunLoop.main.add(timer, forMode: .common)
        token.timer = timer
        return token
    }
}

/// 系统权限适配器：麦克风（AVFoundation）与辅助功能（AXIsProcessTrusted）。
final class VoiceInputPermissions {
    func snapshot() -> VoiceInputPermissionSnapshot {
        VoiceInputPermissionSnapshot(
            microphoneGranted: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            accessibilityGranted: AXIsProcessTrusted()
        )
    }

    /// 未决定时弹系统麦克风授权框；已拒绝时打开系统设置的麦克风隐私页。
    func requestMicrophoneAccess(_ completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in completion(granted) }
            }
        case .authorized:
            completion(true)
        default:
            openMicrophoneSettings()
            completion(false)
        }
    }

    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// 语音输入的真实组装：把协调者与系统适配器接在一起（ADR-0024）。
/// 主线程独占；`AppDelegate` 启动时创建并保持存活。
final class VoiceInputRuntime {
    private let settings: SettingsStore
    private let configSource: KimiConfigSource
    private let permissions = VoiceInputPermissions()
    private let scheduler = VoiceTimerScheduler()
    private let overlay = VoiceInputOverlayPresenter()
    private let tonePlayer = VoiceInputTonePlayer()
    private let inserter: VoiceInputTextInserter
    private let recorder = VoiceInputRecorder()
    private let transcriptionClient = VoiceTranscriptionClient()
    private let organizeClient = VoiceOrganizeClient()
    private var listener: VoiceInputTriggerListener?
    private var activationObserver: NSObjectProtocol?
    private var menuBarStateHandler: ((VoiceMenuBarState) -> Void)?
    private(set) var coordinator: VoiceInputCoordinator!

    init(settings: SettingsStore, configSource: KimiConfigSource) {
        self.settings = settings
        self.configSource = configSource
        self.inserter = VoiceInputTextInserter(scheduler: scheduler)

        let ports = VoiceInputCoordinator.Ports(
            recorder: recorder,
            transcribe: { [weak self] wav, completion in
                guard let self else { return }
                let source = self.configSource
                let client = self.transcriptionClient
                Task {
                    let result: Result<String, VoiceInputFailure>
                    switch VoiceDeepSeekCredential.load(from: source) {
                    case .success(let credential):
                        result = await client.transcribe(wav: wav, credential: credential)
                    case .failure:
                        result = .failure(.credentialUnavailable)
                    }
                    Task { @MainActor in completion(result) }
                }
            },
            organize: { [weak self] text, completion in
                guard let self else { return }
                let source = self.configSource
                let client = self.organizeClient
                Task {
                    let result: Result<String, VoiceInputFailure>
                    switch VoiceDeepSeekCredential.load(from: source) {
                    case .success(let credential):
                        result = await client.organize(text: text, credential: credential)
                    case .failure:
                        result = .failure(.credentialUnavailable)
                    }
                    Task { @MainActor in completion(result) }
                }
            },
            insertText: { [weak self] text in
                self?.inserter.insert(text)
            },
            playStartTone: { [weak self] in
                self?.tonePlayer.playStart()
            },
            playEndTone: { [weak self] in
                self?.tonePlayer.playEnd()
            },
            overlay: { [weak self] state in
                self?.overlay.show(state)
            },
            menuBar: { [weak self] state in
                self?.menuBarStateHandler?(state)
            },
            credentialAvailability: { [configSource] in
                VoiceDeepSeekCredential.availability(from: configSource)
            },
            isEnabled: { [weak settings] in settings?.voiceInputEnabled ?? false },
            isOrganizeEnabled: { [weak settings] in settings?.voiceInputOrganizeEnabled ?? false },
            scheduler: scheduler,
            now: { Date() }
        )
        self.coordinator = VoiceInputCoordinator(ports: ports)
    }

    deinit {
        listener?.stop()
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
        }
    }

    /// 启动触发监听并刷新一次权限 / 凭据状态（在状态栏创建之后调用）。
    func start() {
        guard listener == nil else { return }
        let coordinator = self.coordinator!
        let triggerListener = VoiceInputTriggerListener(
            currentKey: { [weak settings] in settings?.voiceInputTriggerKey ?? .rightCommand },
            onDown: { coordinator.triggerDown() },
            onUp: { coordinator.triggerUp() },
            onOtherKey: { coordinator.otherKeyDown() },
            onEscape: { coordinator.escape() }
        )
        triggerListener.start()
        listener = triggerListener
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshState()
        }
        refreshState()
    }

    func attachStatusBar(_ bar: StatusBarController) {
        menuBarStateHandler = { [weak bar] state in
            bar?.setVoiceInputState(state)
        }
        bar.setVoiceInputState(.idle)
    }

    // MARK: - 偏好 section 的动作

    func refreshState() {
        let snapshot = permissions.snapshot()
        settings.voiceInputMicrophoneGranted = snapshot.microphoneGranted
        settings.voiceInputAccessibilityGranted = snapshot.accessibilityGranted
        let credential = VoiceDeepSeekCredential.availability(from: configSource)
        switch VoiceInputPreferencesModel.enableDecision(permissions: snapshot, credential: credential) {
        case .allow:
            settings.voiceInputNotice = nil
        case .block(let reason, _, _):
            settings.voiceInputNotice = reason
        }
    }

    func handleEnableToggle(_ enabled: Bool) {
        guard enabled else {
            if settings.voiceInputEnabled {
                settings.voiceInputEnabled = false
            }
            refreshState()
            return
        }
        let snapshot = permissions.snapshot()
        let credential = VoiceDeepSeekCredential.availability(from: configSource)
        switch VoiceInputPreferencesModel.enableDecision(permissions: snapshot, credential: credential) {
        case .allow:
            settings.voiceInputNotice = nil
            settings.voiceInputEnabled = true
        case .block(let reason, let requestMicrophone, let openAccessibility):
            if settings.voiceInputEnabled {
                settings.voiceInputEnabled = false
            }
            settings.voiceInputMicrophoneGranted = snapshot.microphoneGranted
            settings.voiceInputAccessibilityGranted = snapshot.accessibilityGranted
            settings.voiceInputNotice = reason
            if requestMicrophone {
                permissions.requestMicrophoneAccess { [weak self] _ in
                    self?.refreshState()
                }
            }
            if openAccessibility {
                permissions.openAccessibilitySettings()
            }
        }
    }

    func handlePermissionAction(_ kind: VoicePermissionKind) {
        switch kind {
        case .microphone:
            permissions.requestMicrophoneAccess { [weak self] _ in
                self?.refreshState()
            }
        case .accessibility:
            permissions.openAccessibilitySettings()
        }
    }
}
