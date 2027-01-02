import Foundation

/// 读取 `[providers.DeepSeek]` 凭据失败的原因（可直接展示的中文说明）。
public enum VoiceCredentialIssue: Error, Equatable, Sendable {
    case configUnreadable
    case configMalformed
    case sectionMissing
    case apiKeyEmpty
    case usesAPIKeyEnv
    case invalidBaseURL

    public var message: String {
        switch self {
        case .configUnreadable: return "config.toml 无法读取"
        case .configMalformed: return "config.toml 解析失败"
        case .sectionMissing: return "config.toml 缺少 [providers.DeepSeek]"
        case .apiKeyEmpty: return "[providers.DeepSeek].api_key 为空"
        case .usesAPIKeyEnv: return "[providers.DeepSeek] 使用 api_key_env，本 app 只读内联 api_key"
        case .invalidBaseURL: return "[providers.DeepSeek].base_url 不是有效的 HTTPS 地址"
        }
    }
}

/// 语音输入使用的 DeepSeek 凭据：只读 `[providers.DeepSeek]` 的 `base_url` 与内联 `api_key`（ADR-0024）。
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

    /// 从 config.toml 读取。与偏好里 DeepSeek 的启用 / 停用开关无关（ADR-0020 / 0024）。
    public static func load(from source: KimiConfigSource) -> Result<VoiceDeepSeekCredential, VoiceCredentialIssue> {
        resolve(source.load())
    }

    public static func resolve(_ load: KimiConfigLoad) -> Result<VoiceDeepSeekCredential, VoiceCredentialIssue> {
        switch load {
        case .unreadable:
            return .failure(.configUnreadable)
        case .malformed:
            return .failure(.configMalformed)
        case .loaded(let config):
            return resolve(config: config)
        }
    }

    public static func resolve(config: KimiConfig) -> Result<VoiceDeepSeekCredential, VoiceCredentialIssue> {
        guard let entry = config.provider("DeepSeek") else {
            return .failure(.sectionMissing)
        }
        guard let key = entry.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            return .failure(entry.usesAPIKeyEnv ? .usesAPIKeyEnv : .apiKeyEmpty)
        }
        let trimmedBase = entry.baseURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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
    public static func availability(from source: KimiConfigSource) -> VoiceCredentialAvailability {
        switch load(from: source) {
        case .success:
            return .available
        case .failure(let issue):
            return .unavailable(issue.message)
        }
    }
}
