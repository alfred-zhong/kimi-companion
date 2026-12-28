import Foundation

/// **全量扫描**使用的历史扫描器：流式读全部 `agents/*/wire.jsonl`，复用 `WireLineParser`，
/// 按事件 epoch 毫秒的**本机时区自然日**汇总完整 `TokenStats`（合并口径，不按 provider / 模型拆分）。
///
/// 与 `WireLogReader` 完全独立：不碰保留窗口 / Read Cursor / mtime 剪枝契约（ADR-0004），
/// 只读本地文件、不写任何日志。单行解析失败跳过，不整轮失败。
public struct DailyHistoryScanner: Sendable {
    public let sessionsRoot: String
    public let parser: WireLineParser

    public init(sessionsRoot: String, parser: WireLineParser = WireLineParser()) {
        self.sessionsRoot = sessionsRoot
        self.parser = parser
    }

    /// 成功返回「`yyyy-MM-dd` → TokenStats」；根目录缺失 / 不可读返回 `.scanError(中文原因)`。
    /// 阻塞式本地 I/O：调用方负责放到后台执行（`UsageHeatmapCoordinator` 用 `Task.detached`）。
    public func scan() async -> ([String: TokenStats]?, SnapshotError?) {
        if let failure = SessionDirectoryCheck.failure(for: sessionsRoot) {
            return (nil, failure)
        }
        return (scanBlocking(), nil)
    }

    private func scanBlocking() -> [String: TokenStats] {
        let fm = FileManager.default
        var totals: [String: TokenStats] = [:]
        let rootURL = URL(fileURLWithPath: sessionsRoot)
        let rootPrefix = sessionsRoot.hasSuffix("/") ? sessionsRoot : sessionsRoot + "/"
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return totals
        }
        for case let url as URL in enumerator {
            guard url.lastPathComponent == "wire.jsonl" else { continue }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let relPath = url.path.hasPrefix(rootPrefix)
                ? String(url.path.dropFirst(rootPrefix.count))
                : url.lastPathComponent
            scanFile(at: url, relPath: relPath, into: &totals)
        }
        return totals
    }

    /// 流式逐行读一个文件（256 KB 分块），维护行首字节偏移供 parser 生成稳定去重键。
    private func scanFile(at url: URL, relPath: String, into totals: inout [String: TokenStats]) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        var lineOffset: UInt64 = 0
        var carry = Data()
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 256 * 1024)
            } catch {
                return
            }
            guard let chunk, !chunk.isEmpty else { break }
            var buffer = carry
            buffer.append(chunk)
            var start = buffer.startIndex
            while let newline = buffer[start...].firstIndex(of: 0x0a) {
                let lineBytes = buffer.distance(from: start, to: newline)
                if lineBytes > 0 {
                    ingest(
                        line: buffer[start..<newline],
                        relPath: relPath,
                        lineOffset: lineOffset,
                        into: &totals
                    )
                }
                lineOffset += UInt64(lineBytes) + 1
                start = buffer.index(after: newline)
            }
            carry = start < buffer.endIndex ? Data(buffer[start...]) : Data()
        }
        if !carry.isEmpty {
            ingest(line: carry[...], relPath: relPath, lineOffset: lineOffset, into: &totals)
        }
    }

    private func ingest(
        line: Data.SubSequence,
        relPath: String,
        lineOffset: UInt64,
        into totals: inout [String: TokenStats]
    ) {
        guard WireLineParser.mayContainUsageEvent(line) else { return }
        let lineData = Data(line)
        guard let text = String(data: lineData, encoding: .utf8) else { return }
        guard let event = parser.parse(line: text, relPath: relPath, lineOffset: lineOffset) else { return }
        let stats = event.stats
        guard !stats.isEmpty else { return }
        let key = UsageHeatmapModel.dayKey(epochMs: event.tsMs)
        var day = totals[key] ?? TokenStats()
        day += stats
        totals[key] = day
    }
}

/// 全量扫描的扫描缝（`UsageHeatmapCoordinator` 依赖它，SelfCheck 用假扫描器替换）。
public protocol DailyHistoryScanning: Sendable {
    func scan() async -> ([String: TokenStats]?, SnapshotError?)
}

extension DailyHistoryScanner: DailyHistoryScanning {}
