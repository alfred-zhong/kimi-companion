import Foundation

/// CommandCode Session 标识：CommandCode Provider API 的每对话稳定值（ADR-0021）。
public enum CommandCodeSessionIdentity {

    public static let headerName = "CommandCode-Session-Id"

    /// 请求头已存在时的处理方式。
    public enum Injection: Equatable, Sendable {
        case keepExisting(String)
        case inject(String)
        case none
    }

    /// 合法值：1...256 个可打印 ASCII 字符，且不是字面量 `null` / `undefined`。
    public static func isValid(_ value: String) -> Bool {
        guard !value.isEmpty, value.unicodeScalars.count <= 256 else { return false }
        guard value != "null", value != "undefined" else { return false }
        return value.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }
    }

    /// 从请求体取 kimi-code 的对话标识：优先 `prompt_cache_key`，其次 `metadata.user_id`。
    public static func extractBodySessionID(from body: Data) -> String? {
        guard !body.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return nil }

        if let raw = object["prompt_cache_key"] as? String, isValid(raw) {
            return raw
        }
        if let metadata = object["metadata"] as? [String: Any],
           let raw = metadata["user_id"] as? String,
           isValid(raw) {
            return raw
        }
        return nil
    }

    public static func resolve(existingHeader: String?, body: Data) -> Injection {
        if let existing = existingHeader, !existing.isEmpty {
            return .keepExisting(existing)
        }
        if let extracted = extractBodySessionID(from: body) {
            return .inject(extracted)
        }
        return .none
    }
}
