import Foundation

/// 「更换 OpenCode Go session 标识」：只改 `~/.kimi-code/config.toml` 里的
/// `[providers."OpenCode Go".custom_headers].x-opencode-session` 一个键。
///
/// 刻意不重新序列化整个 TOML（会丢注释与键顺序），而是在原文上做外科手术：
/// 定位子表 / 键所在行，只替换引号里的值；子表缺失时在文件末尾追加。
/// 写盘用 `.tmp` + 原子替换，保留原文件权限位，**不生成备份**（ADR-0017 / 0018）。
public enum OpenCodeSessionHeader {

    public static let key = "x-opencode-session"

    /// 换出的新值：UUID v4，大写（与 kimi-code 里手工配置的风格一致）。
    public static func newValue() -> String {
        UUID().uuidString
    }

    public enum EditError: Error, Equatable, Sendable {
        /// 配置里没有 `[providers."OpenCode Go"]` 段。
        case providerSectionMissing
        /// `custom_headers` 是内联表，无法安全地只改一个键。
        case inlineCustomHeaders
        /// 值不是带引号的字符串。
        case unsupportedValueShape
    }

    /// 把 `text` 里的 session 值换成 `value`，其余文本逐字保留。
    public static func replacingValue(in text: String, with value: String) -> Result<String, EditError> {
        var lines = text.components(separatedBy: "\n")
        let location: Location
        switch locate(in: lines) {
        case .success(let found): location = found
        case .failure(let error): return .failure(error)
        }

        switch location {
        case .keyLine(let index):
            guard let replaced = replacingQuotedValue(in: lines[index], with: value) else {
                return .failure(.unsupportedValueShape)
            }
            lines[index] = replaced
            return .success(lines.joined(separator: "\n"))

        case .subtableWithoutKey(let headerIndex):
            let cr = lines[headerIndex].hasSuffix("\r") ? "\r" : ""
            lines.insert("\(key) = \"\(value)\"\(cr)", at: headerIndex + 1)
            return .success(lines.joined(separator: "\n"))

        case .absent:
            var out = text
            if !out.hasSuffix("\n") { out += "\n" }
            out += "\n[providers.\"OpenCode Go\".custom_headers]\n\(key) = \"\(value)\"\n"
            return .success(out)
        }
    }

    /// 当前值；段 / 子表 / 键任一缺失都返回 nil。
    public static func currentValue(in text: String) -> String? {
        let lines = text.components(separatedBy: "\n")
        guard case .success(.keyLine(let index)) = locate(in: lines) else { return nil }
        return quotedValue(in: lines[index])
    }

    // MARK: - 定位

    private enum Location {
        /// 键所在行（子表内，或 provider 段内的点号键）。
        case keyLine(Int)
        /// 子表存在但还没有这个键：新行插在子表头之后。
        case subtableWithoutKey(header: Int)
        /// 没有子表也没有点号键：在文件末尾追加。
        case absent
    }

    private static let providerPath = ["providers", "OpenCode Go"]
    private static let headerPath = providerPath + ["custom_headers"]

    private static func locate(in lines: [String]) -> Result<Location, EditError> {
        // 子表头本身就隐含了父表，允许配置里只写子表。
        if let headerIndex = lines.firstIndex(where: { sectionPath($0) == headerPath }) {
            let end = sectionEnd(after: headerIndex, in: lines)
            if let index = lines[(headerIndex + 1)..<end].firstIndex(where: { isKeyLine($0, key: key) }) {
                return .success(.keyLine(index))
            }
            return .success(.subtableWithoutKey(header: headerIndex))
        }
        guard let providerIndex = lines.firstIndex(where: { sectionPath($0) == providerPath }) else {
            return .failure(.providerSectionMissing)
        }
        // 没有子表：检查 provider 段内的内联表 / 点号键形式。
        let end = sectionEnd(after: providerIndex, in: lines)
        for index in (providerIndex + 1)..<end {
            if isInlineCustomHeaders(lines[index]) { return .failure(.inlineCustomHeaders) }
            if isDottedKeyLine(lines[index]) { return .success(.keyLine(index)) }
        }
        return .success(.absent)
    }

    /// 下一个 `[...]` / `[[...]]` 表头的位置；没有则到文件末尾。
    private static func sectionEnd(after index: Int, in lines: [String]) -> Int {
        var i = index + 1
        while i < lines.count {
            if isTableHeader(lines[i]) { return i }
            i += 1
        }
        return lines.count
    }

    private static func isTableHeader(_ line: String) -> Bool {
        let trimmed = trimmingCR(line).trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("[")
    }

    /// `[providers."OpenCode Go".custom_headers]` → `["providers", "OpenCode Go", "custom_headers"]`。
    /// 返回 nil 表示这不是表头（或是 `[[数组]]` 这类不需要解析的形态）。
    private static func sectionPath(_ line: String) -> [String]? {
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

    private static func isKeyLine(_ line: String, key: String) -> Bool {
        let trimmed = trimmingCR(line).trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix(key) else { return false }
        let rest = trimmed.dropFirst(key.count).drop(while: { $0 == " " || $0 == "\t" })
        return rest.hasPrefix("=")
    }

    private static func isDottedKeyLine(_ line: String) -> Bool {
        let trimmed = trimmingCR(line).trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("custom_headers") else { return false }
        var rest = trimmed.dropFirst("custom_headers".count).drop(while: { $0 == " " || $0 == "\t" })
        guard rest.hasPrefix(".") else { return false }
        rest = rest.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
        guard rest.hasPrefix(key) else { return false }
        let after = rest.dropFirst(key.count).drop(while: { $0 == " " || $0 == "\t" })
        return after.hasPrefix("=")
    }

    private static func isInlineCustomHeaders(_ line: String) -> Bool {
        let trimmed = trimmingCR(line).trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("custom_headers") else { return false }
        var rest = trimmed.dropFirst("custom_headers".count).drop(while: { $0 == " " || $0 == "\t" })
        guard rest.hasPrefix("=") else { return false }
        rest = rest.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
        return rest.hasPrefix("{")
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

    /// 第一个 `=` 之后被引号包住的那段文本（不含引号）。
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

/// 一次「更换 session 标识」的结果：成功只带回新旧值，失败带回可直接展示的中文原因。
public enum OpenCodeSessionRotationResult: Equatable, Sendable {
    case rotated(old: String?, new: String)
    case failed(String)
}

/// 文件层：读 / 改 / 原子写回，带一次并发校验。
public struct OpenCodeSessionRotator: Sendable {
    public struct Outcome: Equatable, Sendable {
        public let oldValue: String?
        public let newValue: String
    }

    public enum Failure: Error, Equatable, Sendable {
        case configMissing
        case unreadable
        case edit(OpenCodeSessionHeader.EditError)
        case concurrentlyModified
        case writeFailed
    }

    public let configPath: URL

    public init(configPath: URL = OpenCodeSessionRotator.defaultConfigPath) {
        self.configPath = configPath
    }

    public static var defaultConfigPath: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".kimi-code", isDirectory: true)
            .appendingPathComponent("config.toml", isDirectory: false)
    }

    /// 读 → 改 → 确认没被别人动过 → 写。重试耗尽仍不一致就放弃，原文件不动。
    public func rotate(
        newValue: String = OpenCodeSessionHeader.newValue(),
        maxAttempts: Int = 3
    ) -> Result<Outcome, Failure> {
        let fm = FileManager.default
        guard fm.fileExists(atPath: configPath.path) else { return .failure(.configMissing) }

        for _ in 0..<max(1, maxAttempts) {
            guard let before = try? Data(contentsOf: configPath) else { return .failure(.unreadable) }
            guard let text = String(data: before, encoding: .utf8) else { return .failure(.unreadable) }

            let updated: String
            switch OpenCodeSessionHeader.replacingValue(in: text, with: newValue) {
            case .success(let value): updated = value
            case .failure(let error): return .failure(.edit(error))
            }

            // 写入前再读一次：与读到的字节完全一致才动手，否则视为被别人改过，重来。
            guard let current = try? Data(contentsOf: configPath), current == before else { continue }

            do {
                try write(updated)
            } catch {
                return .failure(.writeFailed)
            }
            return .success(Outcome(
                oldValue: OpenCodeSessionHeader.currentValue(in: text),
                newValue: newValue
            ))
        }
        return .failure(.concurrentlyModified)
    }

    private func write(_ text: String) throws {
        let fm = FileManager.default
        let directory = configPath.deletingLastPathComponent()
        let tmp = directory.appendingPathComponent(
            "\(configPath.lastPathComponent).tmp-\(UUID().uuidString)"
        )
        defer { try? fm.removeItem(at: tmp) }

        try Data(text.utf8).write(to: tmp)
        if let permissions = try? fm.attributesOfItem(atPath: configPath.path)[.posixPermissions] as? NSNumber {
            try? fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: tmp.path)
        }
        _ = try fm.replaceItemAt(configPath, withItemAt: tmp)
    }

    /// 失败原因 → 用户可见的中文；每条都明确「未做任何修改」。
    public static func message(for failure: Failure) -> String {
        switch failure {
        case .configMissing:
            return "找不到 ~/.kimi-code/config.toml，未做任何修改。"
        case .unreadable:
            return "config.toml 读取失败（可能不是 UTF-8 文本），未做任何修改。"
        case .edit(.providerSectionMissing):
            return "配置里没有 [providers.\"OpenCode Go\"] 段，未做任何修改。"
        case .edit(.inlineCustomHeaders):
            return "custom_headers 写成了内联表，无法安全替换。请改成 [providers.\"OpenCode Go\".custom_headers] 子表后重试；未做任何修改。"
        case .edit(.unsupportedValueShape):
            return "x-opencode-session 的值不是带引号的字符串，未做任何修改。"
        case .concurrentlyModified:
            return "config.toml 正在被其他程序修改，未做任何修改，请稍后重试。"
        case .writeFailed:
            return "写入 config.toml 失败（权限或磁盘问题），未做任何修改。"
        }
    }
}
