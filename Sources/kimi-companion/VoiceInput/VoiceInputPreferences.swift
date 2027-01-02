import Foundation

/// 语音输入依赖的系统权限种类。
public enum VoicePermissionKind: Hashable, Sendable {
    case microphone
    case accessibility
}

/// 当前两项权限的授权快照。
public struct VoiceInputPermissionSnapshot: Equatable, Sendable {
    public let microphoneGranted: Bool
    public let accessibilityGranted: Bool

    public init(microphoneGranted: Bool = false, accessibilityGranted: Bool = false) {
        self.microphoneGranted = microphoneGranted
        self.accessibilityGranted = accessibilityGranted
    }
}

/// 偏好设置里的一行权限状态；缺失时带「去开启」动作。
public struct VoicePermissionItem: Equatable, Sendable {
    public let kind: VoicePermissionKind
    public let title: String
    public let granted: Bool
    public let actionTitle: String?
    public let action: VoicePermissionKind?
}

/// 用户尝试打开「启用语音输入」时的判定结果。
public enum VoiceInputEnableDecision: Equatable, Sendable {
    case allow
    case block(reason: String, requestMicrophone: Bool, openAccessibilitySettings: Bool)
}

/// 「语音输入」偏好 section 的展示 / 判定模型（纯函数）。
public enum VoiceInputPreferencesModel {
    public static let microphoneTitle = "麦克风"
    public static let accessibilityTitle = "辅助功能"
    public static let enableActionTitle = "去开启"

    public static func permissionItems(_ snapshot: VoiceInputPermissionSnapshot) -> [VoicePermissionItem] {
        [
            VoicePermissionItem(
                kind: .microphone,
                title: microphoneTitle,
                granted: snapshot.microphoneGranted,
                actionTitle: snapshot.microphoneGranted ? nil : enableActionTitle,
                action: snapshot.microphoneGranted ? nil : .microphone
            ),
            VoicePermissionItem(
                kind: .accessibility,
                title: accessibilityTitle,
                granted: snapshot.accessibilityGranted,
                actionTitle: snapshot.accessibilityGranted ? nil : enableActionTitle,
                action: snapshot.accessibilityGranted ? nil : .accessibility
            ),
        ]
    }

    /// 启用开关能否打开：缺权限或 DeepSeek 凭据不可用时一律挡住并说明原因；
    /// 缺权限时同时给出应触发的系统动作（请求麦克风授权 / 打开辅助功能设置页）。
    public static func enableDecision(
        permissions: VoiceInputPermissionSnapshot,
        credential: VoiceCredentialAvailability
    ) -> VoiceInputEnableDecision {
        var missing: [String] = []
        if !permissions.microphoneGranted { missing.append("\(microphoneTitle)权限") }
        if !permissions.accessibilityGranted { missing.append("\(accessibilityTitle)权限") }
        let requestMicrophone = !permissions.microphoneGranted
        let openAccessibility = !permissions.accessibilityGranted

        var reasons: [String] = []
        if !missing.isEmpty {
            reasons.append("缺少" + missing.joined(separator: "与"))
        }
        if case .unavailable(let detail) = credential {
            reasons.append(detail)
        }
        guard !reasons.isEmpty else { return .allow }
        return .block(
            reason: reasons.joined(separator: "；"),
            requestMicrophone: requestMicrophone,
            openAccessibilitySettings: openAccessibility
        )
    }
}
