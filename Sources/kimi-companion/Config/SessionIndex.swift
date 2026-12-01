import Foundation

/// `~/.kimi-code/session_index.jsonl` 的只读视图。
///
/// 这个文件由 kimi-code 自己维护：每行一个 session，`deleted: true` 是不带 `sessionDir`
/// 的墓碑行。本 app 只在「清理时摘掉指向已消失目录的行」这一条路径上写它，读取方有两处：
/// 清理器（补齐 alias id、修剪死行）与 `WireLogReader`（把会话目录当作目录监视集的加速提示）。
///
/// 解析纪律与修剪路径一致：能识别的只有「可解析 + `sessionDir` 是非空绝对路径」的行；
/// 其余行（墓碑、坏 JSON、路径形态不对）照样占一个位置，`raw` 逐字保留，供修剪时原样写回。
public struct SessionIndex: Sendable, Equatable {
    public struct Line: Sendable, Equatable {
        /// 文件里的原始行（不含换行符）。
        public let raw: String
        /// 非空绝对路径的 `sessionDir`；墓碑行 / 不可解析 / 形态不对时为 nil。
        public let sessionDir: String?
        /// 非空白的 `workDir`；缺失或全空白时为 nil。
        public let workDir: String?

        public init(raw: String, sessionDir: String?, workDir: String?) {
            self.raw = raw
            self.sessionDir = sessionDir
            self.workDir = workDir
        }
    }

    public let lines: [Line]
    /// 原文是否以换行结尾；修剪写回时逐字还原这个细节。
    public let hadTrailingNewline: Bool

    /// 现存会话目录（绝对路径），跳过墓碑与形态不对的行。
    public var sessionDirs: [String] { lines.compactMap(\.sessionDir) }

    public init(lines: [Line], hadTrailingNewline: Bool) {
        self.lines = lines
        self.hadTrailingNewline = hadTrailingNewline
    }

    /// 按 `\n` 切行，丢掉末尾那个空行（与清理器修剪时的行拆分一致）。
    public static func parse(_ text: String) -> SessionIndex {
        var rawLines = text.components(separatedBy: "\n")
        if rawLines.last == "" { rawLines.removeLast() }
        let lines = rawLines.map { raw -> Line in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return Line(raw: raw, sessionDir: nil, workDir: nil) }
            let sessionDir = (object["sessionDir"] as? String).flatMap { $0.hasPrefix("/") ? $0 : nil }
            let workDir = (object["workDir"] as? String).flatMap {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
            }
            return Line(raw: raw, sessionDir: sessionDir, workDir: workDir)
        }
        return SessionIndex(lines: lines, hadTrailingNewline: text.hasSuffix("\n"))
    }

    /// 读不到（不存在 / 无权限 / 非 UTF-8）时返回 nil，由调用方决定回退方式。
    public static func read(at url: URL) -> SessionIndex? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return parse(text)
    }
}
