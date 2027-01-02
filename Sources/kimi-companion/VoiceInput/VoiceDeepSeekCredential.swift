import Foundation

/// 语音输入独立凭据解析失败的原因（可直接展示的中文说明）。
public enum VoiceCredentialIssue: Error, Equatable, Sendable {
    case apiKeyMissing
    case invalidBaseURL

    public var message: String {
        switch self {
        case .apiKeyMissing: return "未配置独立 DeepSeek API Key"
        case .invalidBaseURL: return "接口地址不是有效的 HTTPS 地址"
        }
    }
}

/// 语音输入使用的独立 DeepSeek 凭据：只读偏好设置里的独立 API Key 与接口地址，
/// 不读 `config.toml`，与余额侧凭据互不影响（ADR-0025）。
public struct VoiceDeepSeekCredential: Equatable, Sendable {
    public static let defaultBaseURL = "https://api.deepseek.com"

    public let apiKey: String
    /// 规范化后的 base URL（去尾部 `/`，不含默认值回填）。
    public let baseURL: String

    public init(apiKey: String, baseURL: String = VoiceDeepSeekCredential.defaultBaseURL) {
        self.apiKey = apiKey
        self.baseURL = baseURL
    }

    /// `POST <base_url>/v1/tools/asr`。
    public var asrURL: URL {
        URL(string: baseURL + "/v1/tools/asr")!
    }

    /// `POST <base_url>/responses`（与 `type = "openai_responses"` 一致）。
    public var responsesURL: URL {
        URL(string: baseURL + "/responses")!
    }

    /// 从偏好设置读取独立 API Key 与接口地址。与 Provider 启用 / 停用开关无关（ADR-0020 / 0025）。
    public static func load(from store: SettingsStore) -> Result<VoiceDeepSeekCredential, VoiceCredentialIssue> {
        resolve(apiKey: store.voiceInputAPIKey, baseURL: store.voiceInputBaseURL)
    }

    /// 独立 API Key 为空 / 全空白即「未配置」，任何情况下都不回退共用凭据；
    /// 接口地址留空回退官方默认，非空须为有效 HTTPS 地址。
    public static func resolve(
        apiKey rawKey: String?,
        baseURL rawBase: String?
    ) -> Result<VoiceDeepSeekCredential, VoiceCredentialIssue> {
        let key = rawKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty else { return .failure(.apiKeyMissing) }
        let trimmedBase = rawBase?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let baseURL: String
        if trimmedBase.isEmpty {
            baseURL = defaultBaseURL
        } else {
            var normalized = trimmedBase
            while normalized.hasSuffix("/") { normalized.removeLast() }
            guard let url = URL(string: normalized),
                  url.scheme == "https",
                  let host = url.host,
                  !host.isEmpty
            else {
                return .failure(.invalidBaseURL)
            }
            baseURL = normalized
        }
        return .success(VoiceDeepSeekCredential(apiKey: key, baseURL: baseURL))
    }

    /// 供协调者与偏好设置判断当前是否可用。
    public static func availability(from store: SettingsStore) -> VoiceCredentialAvailability {
        switch load(from: store) {
        case .success:
            return .available
        case .failure(let issue):
            return .unavailable(issue.message)
        }
    }
}
