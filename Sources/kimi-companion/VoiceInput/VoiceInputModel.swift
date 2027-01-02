import Foundation

/// 触发键：八个单侧修饰键单选；默认右 Command（ADR-0024）。
public enum VoiceTriggerKey: String, CaseIterable, Sendable, Equatable {
    case leftCommand = "left-command"
    case rightCommand = "right-command"
    case leftOption = "left-option"
    case rightOption = "right-option"
    case leftControl = "left-control"
    case rightControl = "right-control"
    case leftShift = "left-shift"
    case rightShift = "right-shift"

    public static let defaultKey: VoiceTriggerKey = .rightCommand

    public var displayName: String {
        switch self {
        case .leftCommand: return "左 Command"
        case .rightCommand: return "右 Command"
        case .leftOption: return "左 Option"
        case .rightOption: return "右 Option"
        case .leftControl: return "左 Control"
        case .rightControl: return "右 Control"
        case .leftShift: return "左 Shift"
        case .rightShift: return "右 Shift"
        }
    }

    /// 持久化 rawValue 的解析：缺失或非法值回退默认（右 Command）。
    public static func resolved(_ raw: String?) -> VoiceTriggerKey {
        guard let raw, let key = VoiceTriggerKey(rawValue: raw) else { return .defaultKey }
        return key
    }
}

/// 语音输入失败的中文短句终态。
public enum VoiceInputFailure: String, Error, Equatable, Sendable {
    case credentialUnavailable
    case network
    case timeout
    case unauthorized
    case invalidAudio
    case audioTooLarge
    case rateLimited
    case serviceBusy
    case uploadTimeout
    case transcriptionFailed
    case emptyTranscription
    case microphoneUnavailable
    case microphonePermission
    case accessibilityPermission
    case recordingFailed

    public var message: String {
        switch self {
        case .credentialUnavailable: return "凭据不可用"
        case .network: return "网络不可用"
        case .timeout: return "识别超时"
        case .unauthorized: return "鉴权失败"
        case .invalidAudio: return "音频无效"
        case .audioTooLarge: return "音频过大"
        case .rateLimited: return "请求过多"
        case .serviceBusy: return "服务繁忙"
        case .uploadTimeout: return "上传超时"
        case .transcriptionFailed: return "转写失败"
        case .emptyTranscription: return "未识别到文字"
        case .microphoneUnavailable: return "麦克风不可用"
        case .microphonePermission: return "缺少麦克风权限"
        case .accessibilityPermission: return "缺少辅助功能权限"
        case .recordingFailed: return "录音失败"
        }
    }
}

/// 触发录音前的凭据可用性。
public enum VoiceCredentialAvailability: Equatable, Sendable {
    case available
    case unavailable(String)
}

/// 录音浮层阶段。
public enum VoiceInputStage: Equatable, Sendable {
    case recording
    case transcribing
    case organizing
    case inserted
    case failed(VoiceInputFailure)
}

/// 录音浮层状态；`startedAt` 只在录音中非空，用于计时。
public struct VoiceOverlayState: Equatable, Sendable {
    public let stage: VoiceInputStage
    public let startedAt: Date?

    public init(stage: VoiceInputStage, startedAt: Date? = nil) {
        self.stage = stage
        self.startedAt = startedAt
    }
}

/// 录音浮层展示模型（纯函数）。
public enum VoiceOverlayPresentation {
    public static func title(for stage: VoiceInputStage) -> String {
        switch stage {
        case .recording: return "录音中"
        case .transcribing: return "转写中"
        case .organizing: return "整理中"
        case .inserted: return "已上屏"
        case .failed(let failure): return failure.message
        }
    }

    public static func showsTimer(for stage: VoiceInputStage) -> Bool {
        if case .recording = stage { return true }
        return false
    }

    /// `m:ss`（向上取整到秒之前的截断：0 -> 0:00，7 -> 0:07，119 -> 1:59，120 -> 2:00），上限 120 秒。
    public static func timerText(elapsed: TimeInterval) -> String {
        let clamped = max(0, elapsed)
        let seconds = min(Int(clamped), 120)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// 菜单栏图标状态：idle 时恢复常规图标，录音中 / 处理中换成对应状态图标。
public enum VoiceMenuBarState: Equatable, Sendable {
    case idle
    case recording
    case processing
}

public enum VoiceMenuBarPresentation {
    public static func state(for stage: VoiceInputStage?) -> VoiceMenuBarState {
        switch stage {
        case .none: return .idle
        case .some(.recording): return .recording
        case .some(.transcribing), .some(.organizing), .some(.inserted), .some(.failed): return .processing
        }
    }

    public static func symbolName(for state: VoiceMenuBarState) -> String? {
        switch state {
        case .idle: return nil
        case .recording: return "mic.fill"
        case .processing: return "waveform"
        }
    }
}
