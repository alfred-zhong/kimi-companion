import Foundation

/// 只改 `[providers.CommandCode].base_url` 一个键的文本外科手术（ADR-0021）。
/// 通用实现在 `TOMLBaseURLEditor`；这里保留原入口与错误名，避免改动既有调用方与自检。
public enum CommandCodeBaseURLEditor {

    public typealias EditError = LegacyEditError

    public enum LegacyEditError: Error, Equatable, Sendable {
        case providerSectionMissing
        case baseURLMissing
        case unsupportedValueShape
    }

    private static let sectionPath = ["providers", "CommandCode"]

    public static func baseURL(in text: String) -> Result<String, EditError> {
        TOMLBaseURLEditor.baseURL(in: text, sectionPath: sectionPath).mapError(map)
    }

    public static func replacingBaseURL(in text: String, with value: String) -> Result<String, EditError> {
        TOMLBaseURLEditor.replacingBaseURL(in: text, sectionPath: sectionPath, with: value)
            .mapError(map)
    }

    private static func map(_ error: TOMLBaseURLEditor.EditError) -> EditError {
        switch error {
        case .sectionMissing: return .providerSectionMissing
        case .baseURLMissing: return .baseURLMissing
        case .unsupportedValueShape: return .unsupportedValueShape
        }
    }
}
