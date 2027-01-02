import AppKit
import Combine
import Foundation
import Network

extension SelfCheck {
    // MARK: - WireLogReader：增量契约 == 全量重扫
    static func section18(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            let fm = FileManager.default
            let root = fm.temporaryDirectory
                .appendingPathComponent("kimi-companion-reader-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: root) }

            let nowMs = Int64(now.timeIntervalSince1970 * 1000)
            let boundary = WireLogReader(sessionsRoot: root.path).boundaryMs(now: now)
            check("Reader.boundaryIsTodayStart",
                  boundary == WireLogReader(sessionsRoot: root.path).todayStartMs(now: now))

            func line(_ model: String, _ tsMs: Int64, output: Int = 1) -> String {
                #"{"type":"usage.record","agentId":"main","model":"\#(model)","usage":{"inputOther":10,"output":\#(output),"inputCacheRead":0,"inputCacheCreation":0},"usageScope":"turn","time":\#(tsMs)}"# + "\n"
            }
            func stepBeginLine(_ tsMs: Int64) -> String {
                #"{"type":"context.append_loop_event","agentId":"main","event":{"type":"step.begin","turnId":"0","step":1},"time":\#(tsMs)}"# + "\n"
            }
            func stepEndLine(_ tsMs: Int64) -> String {
                #"{"type":"context.append_loop_event","agentId":"main","event":{"type":"step.end","turnId":"0","step":1,"finishReason":"end_turn","usage":{"inputOther":999,"output":8,"inputCacheRead":0,"inputCacheCreation":0},"llmFirstTokenLatencyMs":500,"llmServerDecodeMs":1000},"time":\#(tsMs)}"# + "\n"
            }
            func write(_ rel: String, _ content: String, mtime: Date = now) {
                let url = root.appendingPathComponent(rel)
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(content.utf8).write(to: url)
                try? fm.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
            }
            func append(_ rel: String, _ content: String) {
                guard let handle = try? FileHandle(forWritingTo: root.appendingPathComponent(rel)) else { return }
                defer { try? handle.close() }
                handle.seekToEndOfFile()
                handle.write(Data(content.utf8))
            }
            func keys(_ events: [UsageEvent]) -> Set<String> { Set(events.map(\.dedupeKey)) }
            /// 期望值：同一份文件状态，换一个全新 reader 全量读取。
            func oracle(_ rel: String, now: Date = now) -> Set<String> {
                keys(WireLogReader(sessionsRoot: root.appendingPathComponent(rel).path).events(now: now))
            }

            // 真实路径形状：sessions/<workspace>/<session>/agents/<agent>/wire.jsonl
            write("incremental/wd_x_aaaaaaaaaaaa/session_1/agents/main/wire.jsonl",
                  line("DeepSeek/deepseek-flash", nowMs - 120_000) + line("DeepSeek/deepseek-flash", nowMs - 60_000))
            write("incremental/wd_x_aaaaaaaaaaaa/session_1/agents/agent-3/wire.jsonl",
                  line("OpenCode Go/deepseek-v4.1-flash", nowMs - 30_000))
            // 只有 wire.jsonl 会被读取；同目录下的其它 .jsonl 忽略。
            write("incremental/wd_x_aaaaaaaaaaaa/session_1/agents/main/other.jsonl",
                  line("DeepSeek/deepseek-flash", nowMs - 10_000))
            let reader = WireLogReader(sessionsRoot: root.appendingPathComponent("incremental").path)
            let first = reader.events(now: now)
            check("Reader.initialCount", first.count == 3)
            check("Reader.initialParity", keys(first) == oracle("incremental"))
            // 每个 agent 的文件都必须被读到（跨文件零重复；只读 main 会严重漏计）。
            check("Reader.multiAgentFiles",
                  first.contains { $0.dedupeKey.hasPrefix("wd_x_aaaaaaaaaaaa/session_1/agents/agent-3/wire.jsonl:") }
                  && first.contains { $0.dedupeKey.hasPrefix("wd_x_aaaaaaaaaaaa/session_1/agents/main/wire.jsonl:") })

            // 增量：第二次读取是「窗口内全量」而不是「本轮新增」，且与全量结果一致。
            append("incremental/wd_x_aaaaaaaaaaaa/session_1/agents/main/wire.jsonl",
                   line("DeepSeek/deepseek-flash", nowMs - 10_000) + line("DeepSeek/deepseek-flash", nowMs - 5_000))
            let second = reader.events(now: now)
            check("Reader.incrementalCount", second.count == 5)
            check("Reader.incrementalParity", keys(second) == oracle("incremental"))

            // 写入中的半行：不补齐就不计入，补上换行后恰好计一次。
            append("incremental/wd_x_aaaaaaaaaaaa/session_1/agents/main/wire.jsonl",
                   String(line("DeepSeek/deepseek-flash", nowMs - 2_000).dropLast()))
            let pending = reader.events(now: now)
            check("Reader.partialLinePending", pending.count == 5 && keys(pending) == oracle("incremental"))
            append("incremental/wd_x_aaaaaaaaaaaa/session_1/agents/main/wire.jsonl", "\n")
            let completed = reader.events(now: now)
            check("Reader.partialLineCompleted", completed.count == 6 && keys(completed) == oracle("incremental"))

            // 截断：已计入的事件随重读一起作废，结果仍等于全量。
            write("rewrite/wd_y_bbbbbbbbbbbb/session_2/agents/main/wire.jsonl",
                  line("DeepSeek/deepseek-flash", nowMs - 180_000) + line("DeepSeek/deepseek-flash", nowMs - 120_000))
            let rewriting = WireLogReader(sessionsRoot: root.appendingPathComponent("rewrite").path)
            check("Reader.rewriteBefore", rewriting.events(now: now).count == 2)
            write("rewrite/wd_y_bbbbbbbbbbbb/session_2/agents/main/wire.jsonl",
                  line("DeepSeek/deepseek-flash", nowMs - 60_000))
            let rewritten = rewriting.events(now: now)
            check("Reader.truncationCount", rewritten.count == 1)
            check("Reader.truncationParity", keys(rewritten) == oracle("rewrite"))

            // 删除：游标退休，不再贡献事件。
            write("deletion/wd_z_cccccccccccc/session_3/agents/main/wire.jsonl", line("DeepSeek/deepseek-flash", nowMs - 30_000))
            let deleting = WireLogReader(sessionsRoot: root.appendingPathComponent("deletion").path)
            check("Reader.deleteBefore", deleting.events(now: now).count == 1)
            try? fm.removeItem(at: root.appendingPathComponent("deletion/wd_z_cccccccccccc/session_3/agents/main/wire.jsonl"))
            let deleted = deleting.events(now: now)
            check("Reader.deletionParity", deleted.isEmpty && oracle("deletion").isEmpty)

            // mtime 剪枝：文件 mtime 早于边界时，再新的事件也不计（记录按时间序追加）。
            write("prune/wd_p_dddddddddddd/session_4/agents/main/wire.jsonl",
                  line("DeepSeek/deepseek-flash", nowMs - 30_000),
                  mtime: Date(timeIntervalSince1970: Double(boundary) / 1000 - 3600))
            let pruned = WireLogReader(sessionsRoot: root.appendingPathComponent("prune").path).events(now: now)
            check("Reader.mtimePrune", pruned.isEmpty && oracle("prune").isEmpty)

            // 窗口过滤 + 时钟回拨：两者都必须仍与全量一致。
            write("window/wd_w_eeeeeeeeeeee/session_5/agents/main/wire.jsonl",
                  line("DeepSeek/deepseek-flash", boundary - 60_000, output: 100) + line("OpenCode Go/x", nowMs - 30_000, output: 200))
            let rolling = WireLogReader(sessionsRoot: root.appendingPathComponent("window").path)
            let windowed = rolling.events(now: now)
            check("Reader.windowEviction", windowed.count == 1)
            check("Reader.windowEviction.content", windowed.first?.output == 200)
            check("Reader.windowParity", keys(windowed) == oracle("window"))
            let earlier = Date(timeIntervalSince1970: TimeInterval(nowMs - 3_600_000) / 1000)
            let rolledBack = rolling.events(now: earlier)
            check("Reader.clockRollbackParity", keys(rolledBack) == oracle("window", now: earlier))

            // 不存在的 sessions 根目录：返回空，不崩。
            check("Reader.missingRoot", WireLogReader(sessionsRoot: "\(root.path)/nope").events(now: now).isEmpty)

            // 空行不该让游标偏移错位（去重键稳定性）：同一文件里插空行后仍与全量一致。
            write("blank/wd_b_ffffffffffff/session_6/agents/main/wire.jsonl", "\n\n" + line("DeepSeek/x", nowMs - 20_000) + "\n")
            let blankReader = WireLogReader(sessionsRoot: root.appendingPathComponent("blank").path)
            check("Reader.blankLines.count", blankReader.events(now: now).count == 1)
            check("Reader.blankLines.parity", keys(blankReader.events(now: now)) == oracle("blank"))

            // 三种事件行混在同一文件里：增量读取、去重、窗口淘汰对 `step.begin` / `step.end`
            // 一视同仁，且 token 仍只来自 usage.record 行。
            write("mixed/wd_m_111122223333/session_8/agents/main/wire.jsonl",
                  line("DeepSeek/deepseek-flash", nowMs - 30_000)
                      + stepBeginLine(nowMs - 25_000)
                      + stepEndLine(nowMs - 20_000))
            let mixedReader = WireLogReader(sessionsRoot: root.appendingPathComponent("mixed").path)
            let mixedEvents = mixedReader.events(now: now)
            check("Reader.mixedKinds.count", mixedEvents.count == 3)
            check("Reader.mixedKinds.parity", keys(mixedEvents) == oracle("mixed"))
            check("Reader.mixedKinds.requestsSummed", mixedEvents.reduce(0) { $0 + $1.requestCount } == 1)
            check("Reader.mixedKinds.performanceKept", mixedEvents.compactMap(\.performance).count == 1)
            check("Reader.mixedKinds.tokensUnaffected",
                  mixedEvents.reduce(0) { $0 + $1.stats.inputTokens } == 10
                      && mixedEvents.reduce(0) { $0 + $1.stats.outputTokens } == 1)
        }

    }

    // MARK: - WireLogReader：目录项缓存失效后仍等价全量（ADR-0004 Amendment）
    static func section19(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            let fm = FileManager.default
            let root = fm.temporaryDirectory
                .appendingPathComponent("kimi-companion-dircache-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: root) }
            let nowMs = Int64(now.timeIntervalSince1970 * 1000)

            func line(_ tsMs: Int64, output: Int = 1) -> String {
                #"{"type":"usage.record","agentId":"main","model":"DeepSeek/x","usage":{"inputOther":10,"output":\#(output),"inputCacheRead":0,"inputCacheCreation":0},"usageScope":"turn","time":\#(tsMs)}"# + "\n"
            }
            func write(_ rel: String, _ content: String) {
                let url = root.appendingPathComponent(rel)
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(content.utf8).write(to: url)
            }
            func append(_ rel: String, _ content: String) {
                guard let handle = try? FileHandle(forWritingTo: root.appendingPathComponent(rel)) else { return }
                defer { try? handle.close() }
                handle.seekToEndOfFile()
                handle.write(Data(content.utf8))
            }
            func keys(_ events: [UsageEvent]) -> Set<String> { Set(events.map(\.dedupeKey)) }
            /// 期望值：同一份文件状态，换一个全新 reader 全量读取。
            func oracle() -> Set<String> {
                keys(WireLogReader(sessionsRoot: root.path).events(now: now))
            }

            let reader = WireLogReader(sessionsRoot: root.path)
            write("wd_a/session_1/agents/main/wire.jsonl", line(nowMs - 50_000))
            check("DirCache.initial", reader.events(now: now).count == 1)

            // 新 agent 目录：父目录 mtime 变化 → 缓存必须重列，新文件被读到。
            write("wd_a/session_1/agents/agent-2/wire.jsonl", line(nowMs - 40_000))
            let newAgent = reader.events(now: now)
            check("DirCache.newSiblingDir", newAgent.count == 2 && keys(newAgent) == oracle())

            // 新 workspace / session：顶层目录 mtime 变化 → 逐层发现。
            write("wd_b/session_2/agents/main/wire.jsonl", line(nowMs - 30_000))
            let newWorkspace = reader.events(now: now)
            check("DirCache.newWorkspace", newWorkspace.count == 3 && keys(newWorkspace) == oracle())

            // 缓存命中路径上的追加：目录 mtime 不变，新行仍要被读出来。
            append("wd_a/session_1/agents/main/wire.jsonl", line(nowMs - 20_000))
            let appended = reader.events(now: now)
            check("DirCache.appendWithoutDirChange", appended.count == 4 && keys(appended) == oracle())

            // 同目录下的其它 .jsonl 不改变结论。
            write("wd_a/session_1/agents/agent-2/other.jsonl", line(nowMs - 10_000))
            let others = reader.events(now: now)
            check("DirCache.ignoresOtherFiles", others.count == 4 && keys(others) == oracle())

            // 目录删除：缓存条目与它贡献的事件一起退休。
            try? fm.removeItem(at: root.appendingPathComponent("wd_b"))
            let removed = reader.events(now: now)
            check("DirCache.removedWorkspace", removed.count == 3 && keys(removed) == oracle())

            // 缓存命中路径上的截断：目录 mtime 不变，文件变短 → 旧事件作废并重读。
            write("wd_a/session_1/agents/main/wire.jsonl", line(nowMs - 5_000))
            let truncated = reader.events(now: now)
            check("DirCache.truncationOnCacheHit", truncated.count == 2 && keys(truncated) == oracle())

            // mtime 剪枝：新目录里 mtime 早于边界的文件既不进入结果，也不污染缓存。
            let boundary = reader.boundaryMs(now: now)
            let stale = root.appendingPathComponent("wd_c/session_3/agents/main/wire.jsonl")
            try? fm.createDirectory(at: stale.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(line(nowMs - 30_000).utf8).write(to: stale)
            try? fm.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: Double(boundary) / 1000 - 3600)],
                ofItemAtPath: stale.path
            )
            let pruned = reader.events(now: now)
            check("DirCache.pruneUnaffected", pruned.count == 2 && keys(pruned) == oracle())
        }

    }

    // MARK: - SessionIndex：只读解析
    static func section20(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            let text = [
                #"{"sessionId":"a","sessionDir":"/x/sessions/wd_a/s1","workDir":"/repo/a"}"#,
                #"{"sessionId":"b","deleted":true}"#,
                "not json",
                #"{"sessionId":"c","sessionDir":"relative/path","workDir":"  "}"#,
            ].joined(separator: "\n") + "\n"
            let index = SessionIndex.parse(text)
            check("SessionIndex.lineCount", index.lines.count == 4)
            check("SessionIndex.sessionDirs", index.sessionDirs == ["/x/sessions/wd_a/s1"])
            check("SessionIndex.workDir", index.lines[0].workDir == "/repo/a")
            check("SessionIndex.tombstoneIgnored", index.lines[1].sessionDir == nil)
            check("SessionIndex.garbageIgnored", index.lines[2].sessionDir == nil)
            check("SessionIndex.relativeRejected", index.lines[3].sessionDir == nil)
            check("SessionIndex.blankWorkDirNil", index.lines[3].workDir == nil)
            check("SessionIndex.rawPreserved", index.lines[2].raw == "not json")
            check("SessionIndex.trailingNewline", index.hadTrailingNewline)
            check("SessionIndex.noTrailingNewline", !SessionIndex.parse("{}").hadTrailingNewline)
            check("SessionIndex.missingFile", SessionIndex.read(at: URL(fileURLWithPath: "/nonexistent/x.jsonl")) == nil)
        }

    }

    // MARK: - WireLogReader：索引提示（只加不减 + 缺失回退 + 全量兜底）
    static func section21(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            let fm = FileManager.default
            let root = fm.temporaryDirectory
                .appendingPathComponent("kimi-companion-index-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: root) }
            let sessionsRoot = root.appendingPathComponent("sessions").path
            let indexURL = root.appendingPathComponent("session_index.jsonl")
            let nowMs = Int64(now.timeIntervalSince1970 * 1000)

            func line(_ tsMs: Int64, output: Int = 1) -> String {
                #"{"type":"usage.record","agentId":"main","model":"DeepSeek/x","usage":{"inputOther":10,"output":\#(output),"inputCacheRead":0,"inputCacheCreation":0},"usageScope":"turn","time":\#(tsMs)}"# + "\n"
            }
            func write(_ rel: String, _ content: String) {
                let url = root.appendingPathComponent("sessions/" + rel)
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(content.utf8).write(to: url)
            }
            func append(_ rel: String, _ content: String) {
                guard let handle = try? FileHandle(forWritingTo: root.appendingPathComponent("sessions/" + rel)) else { return }
                defer { try? handle.close() }
                handle.seekToEndOfFile()
                handle.write(Data(content.utf8))
            }
            var indexWrites = 0
            /// 每次写入都推进 mtime，确保 reader 的 (mtime, size) 缓存一定失效。
            func setIndex(_ sessionDirs: [String]) {
                indexWrites += 1
                let text = sessionDirs
                    .map { #"{"sessionId":"s","sessionDir":"\#($0)","workDir":"/repo"}"# }
                    .joined(separator: "\n") + "\n"
                try? Data(text.utf8).write(to: indexURL)
                try? fm.setAttributes(
                    [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(indexWrites))],
                    ofItemAtPath: indexURL.path
                )
            }

            write("wd_a/s1/agents/main/wire.jsonl", line(nowMs - 50_000))
            setIndex(["\(sessionsRoot)/wd_a/s1"])
            let reader = WireLogReader(sessionsRoot: sessionsRoot, sessionIndexPath: indexURL.path)

            check("IndexReader.initial", reader.events(now: now).count == 1)

            // 索引没变、目录 mtime 没变：追加仍要读到（已知 wire 每 tick 都 stat）。
            append("wd_a/s1/agents/main/wire.jsonl", line(nowMs - 40_000))
            check("IndexReader.append", reader.events(now: now).count == 2)

            // 同一会话新建 agent：`agents/` 目录 mtime 变化 → 重新列目录发现。
            write("wd_a/s1/agents/agent-2/wire.jsonl", line(nowMs - 30_000))
            check("IndexReader.newAgent", reader.events(now: now).count == 3)

            // 新会话没进索引：bucket 目录 mtime 变化会触发一次全树发现，当次 tick 即可见。
            write("wd_b/s2/agents/main/wire.jsonl", line(nowMs - 20_000))
            check("IndexReader.unindexedDiscoveredImmediately", reader.events(now: now).count == 4)

            // 新会话进入索引：结果保持不变，兜底周期也无需等待。
            setIndex(["\(sessionsRoot)/wd_a/s1", "\(sessionsRoot)/wd_b/s2"])
            check("IndexReader.indexedImmediately", reader.events(now: now).count == 4)

            // 会话从索引消失但目录还在：已知 wire 照旧 stat，计数不闪断。
            setIndex(["\(sessionsRoot)/wd_b/s2"])
            check("IndexReader.removedFromIndexStillCounted", reader.events(now: now).count == 4)

            // 目录真删了：游标退休。
            try? fm.removeItem(at: root.appendingPathComponent("sessions/wd_a"))
            check("IndexReader.directoryDeleted", reader.events(now: now).count == 1)

            // 索引整个消失：回退全树 walk，结果与全量一致。
            try? fm.removeItem(at: indexURL)
            write("wd_c/s3/agents/main/wire.jsonl", line(nowMs - 10_000))
            check("IndexReader.missingIndexFallsBack", reader.events(now: now).count == 2)

            // 未入索引的新会话同样由目录结构变化立即发现；周期兜底保留，结果稳定不多计。
            write("wd_d/s4/agents/main/wire.jsonl", line(nowMs - 5_000))
            setIndex(["\(sessionsRoot)/wd_b/s2"])
            check("IndexReader.unindexedDiscovered", reader.events(now: now).count == 3)
            for _ in 0..<28 { _ = reader.events(now: now) }
            check("IndexReader.backstopStable", reader.events(now: now).count == 3)
        }


        do {
            let configuration = URLSessionHTTPClient.ephemeralConfiguration()
            check("HTTP.noURLCache", configuration.urlCache == nil)
            check("HTTP.reloadIgnoringCache", configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
            check("HTTP.noCookieStorage", configuration.httpCookieStorage == nil)
            check("HTTP.noCredentialStorage", configuration.urlCredentialStorage == nil)
        }

    }

    // MARK: - 能耗：状态值未变不 publish
    static func section22(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            let state = AppState()
            var dailyEmissions = 0
            var balanceEmissions = 0
            var errorEmissions = 0
            let dailySink = state.$daily.dropFirst().sink { _ in dailyEmissions += 1 }
            let balanceSink = state.$balances.dropFirst().sink { _ in balanceEmissions += 1 }
            let errorSink = state.$lastDailyError.dropFirst().sink { _ in errorEmissions += 1 }

            let snap = DailyUsageSnapshot(
                today: TokenStats(inputTokens: 1, outputTokens: 2),
                capturedAt: now
            )
            state.setDaily(snap)
            state.setDaily(snap)
            check("State.daily.dedupedPublish", dailyEmissions == 1)

            let sameValueNewTime = DailyUsageSnapshot(
                today: TokenStats(inputTokens: 1, outputTokens: 2),
                capturedAt: now.addingTimeInterval(60)
            )
            state.setDaily(sameValueNewTime)
            check("State.daily.ignoresCapturedAt", dailyEmissions == 1)

            let balanceOutcome = ProviderBalanceState(
                provider: .deepseek,
                result: BalanceResult(provider: .deepseek, balance: 1, currency: .cny),
                capturedAt: now
            )
            let balanceOutcomeLater = ProviderBalanceState(
                provider: .deepseek,
                result: BalanceResult(provider: .deepseek, balance: 1, currency: .cny),
                capturedAt: now.addingTimeInterval(60)
            )
            check("State.balance.ignoresCapturedAt", balanceOutcome == balanceOutcomeLater)

            state.setDailyError("扫描失败")
            state.setDailyError("扫描失败")
            check("State.dailyError.dedupedPublish", errorEmissions == 1)

            let outcome = BalanceRefreshOutcome(
                balances: [.deepseek: ProviderBalanceState(provider: .deepseek)],
                configMissing: false,
                defaultModel: nil
            )
            state.applyBalance(outcome)
            state.applyBalance(outcome)
            check("State.balances.dedupedPublish", balanceEmissions == 1)
            check("State.balances.applied", state.balances[.deepseek]?.provider == .deepseek)

            dailySink.cancel()
            balanceSink.cancel()
            errorSink.cancel()
        }

    }

    // MARK: - LiveDailyUsageSource（reader + aggregator 串起来）
    static func section23(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent("kimi-companion-daily-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: root) }
            let nowMs = Int64(now.timeIntervalSince1970 * 1000)
            let file = root.appendingPathComponent("wd_d_111111111111/session_7/agents/main/wire.jsonl")
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let content = [
                #"{"type":"usage.record","agentId":"main","model":"DeepSeek/deepseek-flash","usage":{"inputOther":10,"output":5,"inputCacheRead":90,"inputCacheCreation":0},"usageScope":"turn","time":\#(nowMs - 30_000)}"#,
                #"{"type":"usage.record","agentId":"agent-0","model":"OpenCode Go/deepseek-v4.1-flash","usage":{"inputOther":20,"output":7,"inputCacheRead":0,"inputCacheCreation":0},"usageScope":"turn","time":\#(nowMs - 20_000)}"#,
                #"{"type":"usage.record","agentId":"main","model":"agent-loop","usage":{"inputOther":3,"output":1,"inputCacheRead":0,"inputCacheCreation":0},"usageScope":"turn","time":\#(nowMs - 10_000)}"#,
                #"{"type":"context.append_loop_event","agentId":"main","event":{"type":"step.begin","turnId":"0","step":4},"time":\#(nowMs - 9_000)}"#,
                #"{"type":"context.append_loop_event","agentId":"main","event":{"type":"step.end","turnId":"0","step":4,"finishReason":"end_turn","usage":{"inputOther":999,"output":8,"inputCacheRead":0,"inputCacheCreation":0},"llmFirstTokenLatencyMs":500,"llmServerDecodeMs":1000},"time":\#(nowMs - 8_000)}"#,
            ].joined(separator: "\n") + "\n"
            try? Data(content.utf8).write(to: file)

            let source = LiveDailyUsageSource(reader: WireLogReader(sessionsRoot: root.path))
            let (snap, err) = sync { await source.capture(now: now) }
            check("DailySource.noError", err == nil)
            check("DailySource.snapshot", snap != nil)
            // 三条 usage.record 各带不同的 `model` 前缀（DeepSeek / OpenCode Go / 不匹配任何 Provider 的 agent-loop），
            // 全部并入同一份合计：input 10+20+3 = 33，output 5+7+1 = 13，cacheRead 90；
            // 另有一条 step.begin，只贡献 1 次请求、不贡献任何 token。
            check("DailySource.combined",
                  snap?.today == TokenStats(inputTokens: 33, outputTokens: 13, cacheReadTokens: 90, requestCount: 1))
            check("DailySource.combined.bothKnownPrefixesCounted", snap?.today.inputTokens == 10 + 20 + 3)
            check("DailySource.combined.unmatchedPrefixNotDropped", snap?.today.inputTokens != 10 + 20)
            check("DailySource.combined.notSinglePrefix", snap?.today.inputTokens != 20 + 3)
            check("DailySource.hitRate", abs((snap?.today.cacheHitRate ?? 0) - 90.0 / 123.0) < 1e-9)
            // 请求次数不随 token 走：3 条 usage.record + 1 条 step.begin → 只有 1 次请求。
            check("DailySource.requestCount", snap?.today.requestCount == 1)
            check("DailySource.requestCount.notUsageRecordCount", snap?.today.requestCount != 3)
            // step.end 的 usage 是重复记录：不能把它的 999 输入 / 8 输出并进今日 token。
            check("DailySource.stepEndDoesNotAddTokens",
                  snap?.today.inputTokens == 33 && snap?.today.outputTokens == 13)
            check("DailySource.recentPerformance", snap?.recentPerformance.sampleCount == 1)
            check("DailySource.pooledSpeed", snap?.recentPerformance.pooledTokensPerSecond == 8)
            check("DailySource.firstToken", snap?.recentPerformance.meanFirstTokenMs == 500)

            // sessions 根目录缺失 / 不可用时必须显式报 scanError，不能静默显示今日 0。
            let missingRoot = root.appendingPathComponent("nope").path
            let missingSource = LiveDailyUsageSource(reader: WireLogReader(sessionsRoot: missingRoot))
            let (missingSnap, missingErr) = sync { await missingSource.capture(now: now) }
            check("DailySource.missingRoot.snapshotNil", missingSnap == nil)
            if case .scanError(let reason) = missingErr {
                check("DailySource.missingRoot.error", reason.contains("未找到 session 目录"))
            } else {
                check("DailySource.missingRoot.error", false)
            }
        }

    }

    // MARK: - Caffeinate / Countdown
    static func section24(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        check("Bucket.count", CaffeinateBucket.allCases.count == 3)
        check("Bucket.thirty", CaffeinateBucket.thirtyMinutes.minutes == 30)
        check("Bucket.sixty", CaffeinateBucket.sixtyMinutes.minutes == 60)
        check("Bucket.120", CaffeinateBucket.oneTwentyMinutes.minutes == 120)
        check("Bucket.labels", CaffeinateBucket.allCases.map(\.label) == ["30 分钟", "60 分钟", "120 分钟"])
        check("Bucket.default", CaffeinateBucket.default == .sixtyMinutes)
        check("Bucket.raw30", CaffeinateBucket(rawValue: 30) == .thirtyMinutes)
        check("Bucket.invalid5", CaffeinateBucket(rawValue: 5) == nil)

        do {
            let session = CaffeinateSession(bucket: .sixtyMinutes, startedAt: now, endAt: now.addingTimeInterval(60))
            check("Session.active", session.isActive(now: now))
            check("Session.remaining", abs(session.remainingSeconds(now: now) - 60) < 1e-6)
            let expired = CaffeinateSession(bucket: .thirtyMinutes, startedAt: now.addingTimeInterval(-120), endAt: now.addingTimeInterval(-60))
            check("Session.expired", !expired.isActive(now: now))
            check("Session.expiredNegativeRemaining", expired.remainingSeconds(now: now) < 0)
        }

        check("Countdown.0", CountdownFormatter.format(remaining: 0) == "0s")
        check("Countdown.negative", CountdownFormatter.format(remaining: -5) == "0s")
        check("Countdown.0.5", CountdownFormatter.format(remaining: 0.5) == "1s")
        check("Countdown.59", CountdownFormatter.format(remaining: 59) == "59s")
        check("Countdown.60", CountdownFormatter.format(remaining: 60) == "1m")
        check("Countdown.3540", CountdownFormatter.format(remaining: 3540) == "59m")
        check("Countdown.3600", CountdownFormatter.format(remaining: 3600) == "60m")
        check("Countdown.7200", CountdownFormatter.format(remaining: 7200) == "120m")

    }

    // MARK: - RefreshInterval 校验
    static func section25(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        check("Interval.count", RefreshInterval.allCases.count == 3)
        check("Interval.values", RefreshInterval.allCases.map(\.rawValue) == [30, 60, 120])
        check("Interval.seconds", RefreshInterval.seconds30.seconds == 30 && RefreshInterval.seconds120.seconds == 120)
        check("Interval.default", RefreshInterval.default == .seconds60)
        check("Interval.raw30", RefreshInterval(rawValue: 30) == .seconds30)
        check("Interval.invalid999", RefreshInterval(rawValue: 999) == nil)
        // 存量值校验：0 → 未设置（不回写）；命中档位 → 采用；脏值 → 落默认并要求写回自愈。
        let unset = RefreshInterval.persisted(rawSeconds: 0)
        check("Interval.persisted.unset", unset.interval == .seconds60 && unset.needsRewrite == false)
        let valid = RefreshInterval.persisted(rawSeconds: 120)
        check("Interval.persisted.valid", valid.interval == .seconds120 && valid.needsRewrite == false)
        let dirty = RefreshInterval.persisted(rawSeconds: 45)
        check("Interval.persisted.dirty", dirty.interval == .seconds60 && dirty.needsRewrite)
        let truncated = RefreshInterval.persisted(rawSeconds: 30.7)
        check("Interval.persisted.truncates", truncated.interval == .seconds30 && truncated.needsRewrite == false)
        let negative = RefreshInterval.persisted(rawSeconds: -1)
        check("Interval.persisted.negative", negative.interval == .seconds60 && negative.needsRewrite == false)

    }
}
