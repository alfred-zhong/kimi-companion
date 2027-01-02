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
    private let permissions = VoiceInputPermissions()
    private let scheduler = VoiceTimerScheduler()
    private let overlay = VoiceInputOverlayPresenter()
    private let tonePlayer = VoiceInputTonePlayer()
    private let outputMuter = VoiceOutputMuter()
    private let inserter = VoiceInputTextInserter()
    private let recorder = VoiceInputRecorder()
    private let transcriptionClient = VoiceTranscriptionClient()
    private let organizeClient = VoiceOrganizeClient()
    private var listener: VoiceInputTriggerListener?
    private var activationObserver: NSObjectProtocol?
    private var terminationObserver: NSObjectProtocol?
    private(set) var coordinator: VoiceInputCoordinator!

    init(settings: SettingsStore) {
        self.settings = settings

        let ports = VoiceInputCoordinator.Ports(
            recorder: recorder,
            transcribe: { [weak self] wav, completion in
                guard let self else { return }
                let client = self.transcriptionClient
                self.runWithCredential({ credential in
                    await client.transcribe(wav: wav, credential: credential)
                }, completion: completion)
            },
            organize: { [weak self] text, completion in
                guard let self else { return }
                let client = self.organizeClient
                self.runWithCredential({ credential in
                    await client.organize(text: text, credential: credential)
                }, completion: completion)
            },
            insertText: { [weak self] text in
                self?.inserter.insert(text)
            },
            restoreClipboard: { [weak self] in
                self?.inserter.restoreClipboard()
            },
            playStartTone: { [weak self] in
                self?.tonePlayer.playStart()
            },
            playEndTone: { [weak self] in
                self?.tonePlayer.playEnd()
            },
            muteOutput: { [weak self] in
                self?.outputMuter.beginMuting()
            },
            restoreOutput: { [weak self] in
                self?.outputMuter.endMuting()
            },
            isMuteOutputEnabled: { [weak settings] in
                settings?.voiceInputMuteOutputEnabled ?? true
            },
            overlay: { [weak self] state in
                self?.overlay.show(state)
            },
            permissions: { [permissions] in permissions.snapshot() },
            credentialAvailability: { [weak settings] in
                guard let settings else { return .unavailable(VoiceCredentialIssue.apiKeyMissing.message) }
                return VoiceDeepSeekCredential.availability(from: settings)
            },
            isEnabled: { [weak settings] in settings?.voiceInputEnabled ?? false },
            isOrganizeEnabled: { [weak settings] in settings?.voiceInputOrganizeEnabled ?? false },
            scheduler: scheduler,
            now: { Date() }
        )
        self.coordinator = VoiceInputCoordinator(ports: ports)
    }

    /// 网络请求前现读独立 DeepSeek 凭据，并在主线程回调结果（每次读取最新设置项）。
    private func runWithCredential<T: Sendable>(
        _ work: @escaping (VoiceDeepSeekCredential) async -> Result<T, VoiceInputFailure>,
        completion: @escaping (Result<T, VoiceInputFailure>) -> Void
    ) {
        let store = settings
        Task { @MainActor in
            let result: Result<T, VoiceInputFailure>
            switch VoiceDeepSeekCredential.load(from: store) {
            case .success(let credential):
                result = await work(credential)
            case .failure:
                result = .failure(.credentialUnavailable)
            }
            completion(result)
        }
    }

    deinit {
        listener?.stop()
        outputMuter.endMuting()
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
        }
        if let terminationObserver {
            NotificationCenter.default.removeObserver(terminationObserver)
        }
    }

    /// 启动语音输入运行时：持久化开关为启用才安装触发监听；否则只刷新权限状态。
    func start() {
        outputMuter.recoverResidual()
        guard listener == nil else { return }
        let coordinator = self.coordinator!
        let triggerListener = VoiceInputTriggerListener(
            currentKey: { [weak settings] in settings?.voiceInputTriggerKey ?? .rightCommand },
            onDown: { coordinator.triggerDown() },
            onUp: { coordinator.triggerUp() },
            onOtherKey: { coordinator.otherKeyDown() },
            onEscape: { coordinator.escape() }
        )
        listener = triggerListener
        if settings.voiceInputEnabled {
            // 升级后旧的共用凭据不再计入：独立 Key 不可用时撤下持久化的启用开关，
            // 避免每次按键都只能弹「凭据不可用」；偏好面板会显示具体原因。
            if case .available = VoiceDeepSeekCredential.availability(from: settings) {
                triggerListener.start()
            } else {
                settings.voiceInputEnabled = false
            }
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshState()
        }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.outputMuter.endMuting()
        }
        refreshState()
    }

    // MARK: - 偏好 section 的动作

    func refreshState() {
        _ = updatePermissionState()
    }

    /// 刷新权限快照与不能启用的原因，并返回本次判定。
    private func updatePermissionState() -> VoiceInputEnableDecision {
        let snapshot = permissions.snapshot()
        settings.voiceInputMicrophoneGranted = snapshot.microphoneGranted
        settings.voiceInputAccessibilityGranted = snapshot.accessibilityGranted
        let credential = VoiceDeepSeekCredential.availability(from: settings)
        let decision = VoiceInputPreferencesModel.enableDecision(permissions: snapshot, credential: credential)
        switch decision {
        case .allow:
            settings.voiceInputNotice = nil
        case .block(let reason, _, _):
            settings.voiceInputNotice = reason
        }
        return decision
    }

    func handleEnableToggle(_ enabled: Bool) {
        guard enabled else {
            if settings.voiceInputEnabled {
                settings.voiceInputEnabled = false
            }
            listener?.stop()
            refreshState()
            return
        }
        switch updatePermissionState() {
        case .allow:
            settings.voiceInputEnabled = true
            listener?.start()
        case .block(_, let requestMicrophone, let openAccessibility):
            if settings.voiceInputEnabled {
                settings.voiceInputEnabled = false
            }
            listener?.stop()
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
