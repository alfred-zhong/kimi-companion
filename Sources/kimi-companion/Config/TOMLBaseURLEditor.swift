import Foundation

/// 只改某个 TOML 段里 `base_url` 一个键的文本外科手术（ADR-0021 / 0023）。
/// 不重新序列化 TOML，保留注释、键顺序、其他段与 CRLF。
public enum TOMLBaseURLEditor {

    public static let key = "base_url"

    public enum EditError: Error, Equatable, Sendable {
        case sectionMissing
        case baseURLMissing
        case unsupportedValueShape
    }

    public static func baseURL(in text: String, sectionPath: [String]) -> Result<String, EditError> {
        let lines = text.components(separatedBy: "\n")
        switch locate(in: lines, sectionPath: sectionPath) {
        case .failure(let error): return .failure(error)
        case .success(let index):
            guard let value = quotedValue(in: lines[index]) else {
                return .failure(.unsupportedValueShape)
            }
            return .success(value)
        }
    }

    public static func replacingBaseURL(
        in text: String,
        sectionPath: [String],
        with value: String
    ) -> Result<String, EditError> {
        var lines = text.components(separatedBy: "\n")
        let index: Int
        switch locate(in: lines, sectionPath: sectionPath) {
        case .failure(let error): return .failure(error)
        case .success(let found): index = found
        }
        guard let replaced = replacingQuotedValue(in: lines[index], with: value) else {
            return .failure(.unsupportedValueShape)
        }
        lines[index] = replaced
        return .success(lines.joined(separator: "\n"))
    }

    // MARK: - 定位

    private static func locate(in lines: [String], sectionPath: [String]) -> Result<Int, EditError> {
        guard let headerIndex = lines.firstIndex(where: { parseSectionPath($0) == sectionPath }) else {
            return .failure(.sectionMissing)
        }
        let end = sectionEnd(after: headerIndex, in: lines)
        if let index = lines[(headerIndex + 1)..<end].firstIndex(where: { isBaseURLKeyLine($0) }) {
            return .success(index)
        }
        return .failure(.baseURLMissing)
    }

    private static func sectionEnd(after index: Int, in lines: [String]) -> Int {
        var i = index + 1
        while i < lines.count {
            if isTableHeader(lines[i]) { return i }
            i += 1
        }
        return lines.count
    }

    private static func isTableHeader(_ line: String) -> Bool {
        trimmingCR(line).trimmingCharacters(in: .whitespaces).hasPrefix("[")
    }

    private static func parseSectionPath(_ line: String) -> [String]? {
        let trimmed = trimmingCR(line).trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("[") else { return nil }

        var inBasic = false
        var inLiteral = false
        var escaped = false
        var closing: String.Index?
        var idx = trimmed.index(after: trimmed.startIndex)
        while idx < trimmed.endIndex {
            let c = trimmed[idx]
            if inBasic {
                if escaped {
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == "\"" {
                    inBasic = false
                }
            } else if inLiteral {
                if c == "'" { inLiteral = false }
            } else if c == "\"" {
                inBasic = true
            } else if c == "'" {
                inLiteral = true
            } else if c == "]" {
                closing = idx
                break
            }
            idx = trimmed.index(after: idx)
        }
        guard let close = closing else { return nil }

        var content = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
        if content.hasPrefix("[") { content.removeFirst() }
        return splitDottedKey(content)
    }

    private static func splitDottedKey(_ content: String) -> [String]? {
        var parts: [String] = []
        var current = ""
        var inBasic = false
        var inLiteral = false
        var escaped = false
        for c in content {
            if inBasic {
                current.append(c)
                if escaped {
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == "\"" {
                    inBasic = false
                }
                continue
            }
            if inLiteral {
                current.append(c)
                if c == "'" { inLiteral = false }
                continue
            }
            switch c {
            case "\"":
                inBasic = true
                current.append(c)
            case "'":
                inLiteral = true
                current.append(c)
            case ".":
                parts.append(current)
                current = ""
            default:
                current.append(c)
            }
        }
        parts.append(current)
        let keys = parts.map { unquote($0.trimmingCharacters(in: .whitespaces)) }
        return keys.allSatisfy { !$0.isEmpty } ? keys : nil
    }

    private static func unquote(_ s: String) -> String {
        guard s.count >= 2, let first = s.first, let last = s.last else { return s }
        if (first == "\"" && last == "\"") || (first == "'" && last == "'") {
            return String(s.dropFirst().dropLast())
        }
        return s
    }

    private static func isBaseURLKeyLine(_ line: String) -> Bool {
        let trimmed = trimmingCR(line).trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix(key) else { return false }
        let rest = trimmed.dropFirst(key.count).drop(while: { $0 == " " || $0 == "\t" })
        return rest.hasPrefix("=")
    }

    // MARK: - 值

    private static func quotedValue(in line: String) -> String? {
        guard let range = quotedValueRange(in: line) else { return nil }
        return String(line[range])
    }

    private static func replacingQuotedValue(in line: String, with value: String) -> String? {
        guard let range = quotedValueRange(in: line) else { return nil }
        let opening = line.index(before: range.lowerBound)
        return String(line[...opening]) + value + String(line[range.upperBound...])
    }

    private static func quotedValueRange(in line: String) -> Range<String.Index>? {
        guard let eq = line.firstIndex(of: "=") else { return nil }
        var idx = line.index(after: eq)
        while idx < line.endIndex, line[idx] == " " || line[idx] == "\t" {
            idx = line.index(after: idx)
        }
        guard idx < line.endIndex, line[idx] == "\"" || line[idx] == "'" else { return nil }
        let quote = line[idx]
        let start = line.index(after: idx)
        guard let end = line[start...].firstIndex(of: quote) else { return nil }
        return start..<end
    }

    private static func trimmingCR(_ line: String) -> String {
        line.hasSuffix("\r") ? String(line.dropLast()) : line
    }
}
