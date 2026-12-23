import Foundation

/// kimi-code 会话记录增量读取：`sessions/<workspace>/<session>/agents/<agent>/wire.jsonl`。
///
/// **契约**：`events(now:)` 返回「保留窗口内的 usage 事件集合」，等价于
/// 「按当前文件系统状态完整重扫一遍得到的同一集合」。
/// 保留窗口 = `tsMs >= 本机时区当日零点`，与 mtime 剪枝边界同值。
///
/// **实现**：进程内持有每个文件的 Read Cursor（已消费偏移 + 指纹 + 未成行的尾部字节），
/// 每次调用只读取自上次以来被追加的字节；窗口内事件与去重键随 `now` 前进淘汰。不落盘。
///
/// 目录发现有**目录项缓存**（ADR-0004 Amendment）：每个目录记住上次列目录时的 mtime，
/// mtime 未变就不重新 `contentsOfDirectory`，只 stat 该目录下已知的 `wire.jsonl`。
/// 新增 / 删除目录项必然更新父目录 mtime，因此发现能力等价于全量 walk；
/// 另每 `fullWalkEvery` 次调用强制重新列一次，兜住文件系统 mtime 漏报的边角情况。
///
/// **为什么必须遍历全部 `agents/*/wire.jsonl`**：每个 agent 的文件完全独立、跨文件零重复
/// （实测 600 条记录 600 个不同签名，0 条出现在多个文件里）。只读 `main` 会严重漏计
/// （实测某 session 的 output：main 48k，全部 agent 合计 123k）。
///
/// 同步阻塞 I/O：调用方保证不在主线程上直接调用。
/// 线程安全：整个 `events(now:)` 由内部 `NSLock` 串行化 —— 60s timer tick 与菜单「立即刷新」
/// 可能产生两个重叠的 `Task`。
public final class WireLogReader: @unchecked Sendable {
    public let sessionsRoot: String
    public let parser: WireLineParser
    /// `session_index.jsonl` 的路径：只作为「新增了哪些会话目录」的加速提示，缺失 / 损坏时
    /// 自动回退为全树 walk。`nil` = 不用提示（SelfCheck 的既有 fixture）。
    public let sessionIndexPath: String?

    private let lock = NSLock()
    /// 每文件读取状态，键为相对 sessions 根的 POSIX 路径。
    private var cursors: [String: FileCursor] = [:]
    /// 保留窗口内的事件（插入序；`retainedHead` 之前的部分已淘汰、等待压缩）。
    private var retained: [UsageEvent] = []
    private var retainedHead = 0
    /// `retained` 内事件去重键的索引。文件失效重读时防止同一事件被重复计入。
    private var seenKeys: Set<String> = []
    /// 上一次的窗口边界；用于识别时钟回拨。
    private var lastBoundaryMs: Int64?
    /// 目录项缓存：相对路径 → 该目录上次列目录时的 mtime 与结构。
    private var dirCache: [String: CachedDir] = [:]
    /// 距上一次强制重新列目录的调用次数。
    private var ticksSinceFullWalk = 0
    /// 强制重新列目录的周期（调用次数）：60s 档下约每 30 分钟一次全量 walk。
    private static let fullWalkEvery = 30
    /// 索引缓存：文件 (mtime, size) 未变就不重新解析。
    private var indexCache: IndexCache?
    /// 索引会话的 `agents/` 目录 mtime：未变就不重新列目录找新 agent。
    private var agentsCache: [String: Date] = [:]
    /// 最近一次看到的会话结构见证：`""` = `sessionsRoot`，其余键 = 直接子目录（workspace bucket）。
    private var structureMtimes: [String: Date]?

    private struct IndexCache {
        var mtime: Date
        var size: UInt64
        /// 位于 `sessionsRoot` 之下的会话相对路径。
        var sessionDirs: [String]
    }

    public init(
        sessionsRoot: String,
        parser: WireLineParser = WireLineParser(),
        sessionIndexPath: String? = nil
    ) {
        self.sessionsRoot = sessionsRoot
        self.parser = parser
        self.sessionIndexPath = sessionIndexPath
    }

    /// 本机时区当日零点（ms）。
    public func todayStartMs(now: Date) -> Int64 {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        let comps = cal.dateComponents([.year, .month, .day], from: now)
        let startOfDay = cal.date(from: comps) ?? now
        return Int64(startOfDay.timeIntervalSince1970 * 1000)
    }

    /// 保留窗口下界（ms）= 本机时区当日零点；同时是 mtime 剪枝边界。
    public func boundaryMs(now: Date) -> Int64 {
        todayStartMs(now: now)
    }

    /// 推进所有游标，返回保留窗口内的事件。返回顺序未定义。
    public func events(now: Date = Date()) -> [UsageEvent] {
        withEvents(now: now) { Array($0) }
    }

    /// 与 `events(now:)` 同一份读取，但在持有内部锁期间把事件切片交给 `body`，
    /// 避免每个 tick 把整份今日事件数组复制一次。`body` 执行期间不得重入 `WireLogReader`。
    public func withEvents<R>(now: Date = Date(), _ body: (ArraySlice<UsageEvent>) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        let slice = advanceLocked(now: now)
        return try body(slice)
    }

    /// 调用方必须已持有 `lock`。返回 `retained` 的窗口切片（延迟拷贝）。
    private func advanceLocked(now: Date) -> ArraySlice<UsageEvent> {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sessionsRoot) else {
            resetAll()
            return retained[retainedHead...]
        }

        let boundary = boundaryMs(now: now)
        // 淘汰的正确性依赖边界单调不减；倒退说明时钟被改过，游标与窗口都不可信 → 全量重来一次。
        if let last = lastBoundaryMs, boundary < last {
            resetAll()
        }
        lastBoundaryMs = boundary

        ticksSinceFullWalk += 1
        let forceFullWalk = ticksSinceFullWalk >= Self.fullWalkEvery
        let structureChanged = sessionStructureDidChange()
        let fullWalk = forceFullWalk || structureChanged

        var touched: Set<String> = []
        var visitedDirs: Set<String> = []
        let indexed = fullWalk ? nil : indexedSessionDirs()
        if let indexed, !indexed.isEmpty {
            steadyScan(boundaryMs: boundary, sessionDirs: indexed, touched: &touched)
        } else {
            collect(
                dir: sessionsRoot,
                relPath: "",
                boundaryMs: boundary,
                forceRelist: forceFullWalk,
                touched: &touched,
                visitedDirs: &visitedDirs
            )

            // 本轮没走到的目录（已删除 / 被替换）：目录项缓存一并作废。
            if dirCache.count != visitedDirs.count
                || dirCache.contains(where: { !visitedDirs.contains($0.key) }) {
                dirCache = dirCache.filter { visitedDirs.contains($0.key) }
            }
            ticksSinceFullWalk = 0
        }

        // walk 没见到的文件：已删除，或 mtime 已滑出剪枝边界（后者的事件必然也已滑出窗口）。
        let stale = cursors.keys.filter { !touched.contains($0) }
        for key in stale {
            cursors.removeValue(forKey: key)
            purgeRetained(path: key)
        }

        evict(below: boundary)
        return retained[retainedHead...]
    }

    /// 会话结构变化见证：只看 `sessionsRoot` 与其直接子目录（workspace bucket）的 mtime。
    /// 新建 / 删除 session 目录必然改变所属 bucket 的 mtime，新建 / 删除 bucket 会改变根目录
    /// 的 mtime；因此索引提示还没收录的新会话可在当次 tick 触发一次全树发现，不必等每
    /// `fullWalkEvery` 次的兜底。未变化的稳态 tick 只多 1 次列目录 + 少量 stat。
    private func sessionStructureDidChange() -> Bool {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: sessionsRoot)
        var current: [String: Date] = [:]
        if let rootMtime = try? rootURL.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate {
            current[""] = rootMtime
        }
        if let buckets = try? fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for bucket in buckets {
                guard let values = try? bucket.resourceValues(
                    forKeys: [.contentModificationDateKey, .isDirectoryKey]
                ), values.isDirectory == true,
                let mtime = values.contentModificationDate else { continue }
                current[bucket.lastPathComponent] = mtime
            }
        }
        defer { structureMtimes = current }
        guard let previous = structureMtimes else { return false }
        return previous != current
    }

    // MARK: - 文件状态

    /// 单文件读取游标。`offset` 始终停在某个完整行之后；`carry` 持有其后已读入但尚未成行的字节。
    private struct FileCursor {
        var offset: UInt64 = 0
        var size: UInt64 = 0
        var mtimeMs: Int64 = 0
        /// 文件身份（APFS inode）；文件被替换时它与旧值不等。
        var identity: NSObject?
        var carry = Data()
    }

    private static let scanKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .contentModificationDateKey, .fileSizeKey, .fileResourceIdentifierKey,
    ]

    /// 缓存命中时只需 stat 文件本身（目录结构已缓存）。
    private static let fileKeys: Set<URLResourceKey> = [
        .contentModificationDateKey, .fileSizeKey, .fileResourceIdentifierKey,
    ]

    /// 目录项缓存的条目：列出该目录时它的 mtime，以及当时的直接子项分类。
    private struct CachedDir {
        var mtime: Date
        var childDirs: [String]
        var wireFiles: [String]
    }

    /// 索引提示：读 `session_index.jsonl`（按 mtime + size 缓存），返回位于 `sessionsRoot`
    /// 之下的会话相对路径。读不到 / 解析不出任何合法路径时返回 nil，调用方回退为全树 walk。
    private func indexedSessionDirs() -> [String]? {
        guard let path = sessionIndexPath else { return nil }
        let url = URL(fileURLWithPath: path)
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let mtime = values.contentModificationDate
        else { return nil }
        let size = UInt64(max(values.fileSize ?? 0, 0))
        if let cached = indexCache, cached.mtime == mtime, cached.size == size {
            return cached.sessionDirs
        }
        guard let index = SessionIndex.read(at: url) else { return nil }
        let prefix = sessionsRoot.hasSuffix("/") ? sessionsRoot : sessionsRoot + "/"
        let dirs = index.sessionDirs.compactMap { dir -> String? in
            guard dir.hasPrefix(prefix) else { return nil }
            let rel = String(dir.dropFirst(prefix.count))
            return rel.isEmpty ? nil : rel
        }
        indexCache = IndexCache(mtime: mtime, size: size, sessionDirs: dirs)
        return dirs
    }

    /// 索引提示的每 tick 扫描（替代全树 walk）：
    /// 1. 已知 `wire.jsonl` 全部 stat 一遍 —— 索引里没有的会话也照旧推进，不让它们闪断；
    /// 2. 索引会话的 `agents/` 目录 mtime 变化时重新列一次，补扫新出现的 agent。
    ///
    /// 唯一不覆盖的是「索引里没有的新会话」与「布局外的 `wire.jsonl`」：这两类由
    /// `fullWalkEvery` 次调用后的全树 walk 兜底。
    private func steadyScan(boundaryMs: Int64, sessionDirs: [String], touched: inout Set<String>) {
        func statWire(_ relPath: String) {
            let abs = sessionsRoot + "/" + relPath
            guard let values = try? URL(fileURLWithPath: abs)
                .resourceValues(forKeys: Self.fileKeys) else { return }
            let mtimeMs = Int64((values.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
            // mtime 剪枝：早于边界的文件，其全部记录按时间序也必然在窗口之外。
            guard mtimeMs >= boundaryMs else { return }
            touched.insert(relPath)
            processFile(
                path: abs,
                relPath: relPath,
                size: UInt64(max(values.fileSize ?? 0, 0)),
                mtimeMs: mtimeMs,
                identity: values.fileResourceIdentifier as? NSObject,
                boundaryMs: boundaryMs
            )
        }

        for relPath in Array(cursors.keys) {
            statWire(relPath)
        }

        var visited: Set<String> = []
        for rel in sessionDirs {
            let agentsRel = rel + "/agents"
            let agentsAbs = sessionsRoot + "/" + agentsRel
            guard let mtime = (try? URL(fileURLWithPath: agentsAbs)
                .resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            else { continue }
            visited.insert(rel)
            if agentsCache[rel] == mtime { continue }
            agentsCache[rel] = mtime
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: URL(fileURLWithPath: agentsAbs),
                includingPropertiesForKeys: Array(Self.scanKeys),
                options: [.skipsHiddenFiles]
            ) else { continue }
            for entry in entries {
                guard (try? entry.resourceValues(forKeys: Self.scanKeys))?.isDirectory == true else { continue }
                let wireRel = agentsRel + "/" + entry.lastPathComponent + "/wire.jsonl"
                if !touched.contains(wireRel) { statWire(wireRel) }
            }
        }
        if agentsCache.count != visited.count {
            agentsCache = agentsCache.filter { visited.contains($0.key) }
        }
    }

    private func collect(
        dir: String,
        relPath: String,
        boundaryMs: Int64,
        forceRelist: Bool,
        touched: inout Set<String>,
        visitedDirs: inout Set<String>
    ) {
        visitedDirs.insert(relPath)
        let dirURL = URL(fileURLWithPath: dir)
        let dirMtime = try? dirURL.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate

        // 命中缓存：目录结构未变，只 stat 已知的 wire 文件，再递归已缓存的子目录。
        if !forceRelist,
           let cached = dirCache[relPath],
           let dirMtime,
           cached.mtime == dirMtime {
            for name in cached.wireFiles {
                guard let values = try? URL(fileURLWithPath: dir + "/" + name)
                    .resourceValues(forKeys: Self.fileKeys) else { continue }
                let childRel = relPath.isEmpty ? name : "\(relPath)/\(name)"
                let mtimeMs = Int64((values.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
                // mtime 剪枝：早于边界的文件，其全部记录按时间序也必然在窗口之外。
                guard mtimeMs >= boundaryMs else { continue }
                touched.insert(childRel)
                processFile(
                    path: dir + "/" + name,
                    relPath: childRel,
                    size: UInt64(max(values.fileSize ?? 0, 0)),
                    mtimeMs: mtimeMs,
                    identity: values.fileResourceIdentifier as? NSObject,
                    boundaryMs: boundaryMs
                )
            }
            for name in cached.childDirs {
                let childRel = relPath.isEmpty ? name : "\(relPath)/\(name)"
                collect(
                    dir: dir + "/" + name,
                    relPath: childRel,
                    boundaryMs: boundaryMs,
                    forceRelist: forceRelist,
                    touched: &touched,
                    visitedDirs: &visitedDirs
                )
            }
            return
        }

        // 首次 / 目录 mtime 变化 / 定期强制：重新列目录。
        let fm = FileManager.default
        // 一次性预取本 tick 需要的全部属性，下面每次 resourceValues 都是缓存命中（不再走 syscall）。
        guard let entries = try? fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: Array(Self.scanKeys),
            options: [.skipsHiddenFiles]
        ) else {
            dirCache.removeValue(forKey: relPath)
            return
        }

        var childDirs: [String] = []
        var wireFiles: [String] = []
        for entry in entries {
            let name = entry.lastPathComponent
            guard let values = try? entry.resourceValues(forKeys: Self.scanKeys) else { continue }
            if values.isDirectory == true {
                childDirs.append(name)
                let childRel = relPath.isEmpty ? name : "\(relPath)/\(name)"
                collect(
                    dir: entry.path,
                    relPath: childRel,
                    boundaryMs: boundaryMs,
                    forceRelist: forceRelist,
                    touched: &touched,
                    visitedDirs: &visitedDirs
                )
                continue
            }
            guard name == "wire.jsonl" else { continue }
            wireFiles.append(name)
            let childRel = relPath.isEmpty ? name : "\(relPath)/\(name)"
            let mtimeMs = Int64((values.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
            // mtime 剪枝：早于边界的文件，其全部记录按时间序也必然在窗口之外，整file跳过。
            guard mtimeMs >= boundaryMs else { continue }
            touched.insert(childRel)
            processFile(
                path: entry.path,
                relPath: childRel,
                size: UInt64(max(values.fileSize ?? 0, 0)),
                mtimeMs: mtimeMs,
                identity: values.fileResourceIdentifier as? NSObject,
                boundaryMs: boundaryMs
            )
        }
        // 结构在本次列举之后可能又变过：那时 mtime 也会变，下一次调用自然重列。
        dirCache[relPath] = CachedDir(
            mtime: dirMtime ?? .distantPast,
            childDirs: childDirs,
            wireFiles: wireFiles
        )
    }

    private func processFile(
        path: String,
        relPath: String,
        size: UInt64,
        mtimeMs: Int64,
        identity: NSObject?,
        boundaryMs: Int64
    ) {
        let existing = cursors[relPath]
        var cursor = existing ?? FileCursor()

        if let e = existing {
            let readPoint = e.offset + UInt64(e.carry.count)
            if let prev = e.identity, let now = identity, !prev.isEqual(now) {
                // 文件被替换：旧 inode 的内容整体作废。
                purgeRetained(path: relPath)
                cursor = FileCursor()
            } else if size < readPoint {
                // 被截断：已读位置之后的内容作废。
                purgeRetained(path: relPath)
                cursor = FileCursor()
            } else if size == readPoint && mtimeMs > e.mtimeMs {
                // 长度不变而 mtime 前进 = 原地改写（追加必然改变长度）。
                purgeRetained(path: relPath)
                cursor = FileCursor()
            }
        }

        cursor.size = size
        cursor.mtimeMs = mtimeMs
        cursor.identity = identity

        let readFrom = cursor.offset + UInt64(cursor.carry.count)
        if size > readFrom, let chunk = read(path: path, from: readFrom, maxBytes: size - readFrom) {
            ingest(chunk, relPath: relPath, cursor: &cursor, boundaryMs: boundaryMs)
        }
        cursors[relPath] = cursor
    }

    private func read(path: String, from offset: UInt64, maxBytes: UInt64) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil else { return nil }
        // 只读 stat 时点之前的那一段：期间新追加的字节留给下一次调用。
        return (try? handle.read(upToCount: Int(maxBytes))) ?? nil
    }

    /// 消费一段新读入的字节：补上未成行的 carry，按行解析，把剩下的尾部留作新的 carry。
    private func ingest(_ chunk: Data, relPath: String, cursor: inout FileCursor, boundaryMs: Int64) {
        var buffer = cursor.carry
        buffer.append(chunk)
        cursor.carry = Data()

        // 游标只推进到最后一个完整换行：写入中的半行留到下一次拼接，否则那行会被永久跳过。
        guard let lastNewline = buffer.lastIndex(of: 0x0a) else {
            cursor.carry = buffer
            return
        }
        let complete = buffer[buffer.startIndex...lastNewline]
        if lastNewline < buffer.index(before: buffer.endIndex) {
            cursor.carry = Data(buffer[buffer.index(after: lastNewline)...])
        }

        var lineStart = complete.startIndex
        for index in complete.indices where complete[index] == 0x0a {
            let lineBytes = complete.distance(from: lineStart, to: index)
            if lineBytes > 0 {
                ingestLine(
                    Data(complete[lineStart..<index]),
                    relPath: relPath,
                    lineOffset: cursor.offset,
                    boundaryMs: boundaryMs
                )
            }
            // 空行也推进游标，否则偏移会与真实行首位置错位（进而让去重键不稳定）。
            cursor.offset += UInt64(lineBytes) + 1
            lineStart = complete.index(after: index)
        }
    }

    private func ingestLine(_ line: Data, relPath: String, lineOffset: UInt64, boundaryMs: Int64) {
        guard let text = String(data: line, encoding: .utf8) else { return }
        guard let event = parser.parse(line: text, relPath: relPath, lineOffset: lineOffset) else { return }
        guard event.tsMs >= boundaryMs else { return }
        guard seenKeys.insert(event.dedupeKey).inserted else { return }
        retained.append(event)
    }

    // MARK: - 窗口淘汰

    private func evict(below boundaryMs: Int64) {
        while retainedHead < retained.count, retained[retainedHead].tsMs < boundaryMs {
            seenKeys.remove(retained[retainedHead].dedupeKey)
            retainedHead += 1
        }
        // 头部空洞过大时压缩，避免数组无限增长。
        if retainedHead >= 1024, retainedHead * 2 >= retained.count {
            retained.removeFirst(retainedHead)
            retainedHead = 0
        }
    }

    /// 丢弃某个文件贡献的全部保留事件（文件被截断 / 替换 / 删除 / mtime 剪掉时）。
    private func purgeRetained(path: String) {
        if retainedHead > 0 {
            retained.removeFirst(retainedHead)
            retainedHead = 0
        }
        guard !retained.isEmpty else { return }
        let prefix = "\(path):"
        var kept: [UsageEvent] = []
        kept.reserveCapacity(retained.count)
        for event in retained {
            if event.dedupeKey.hasPrefix(prefix) {
                seenKeys.remove(event.dedupeKey)
            } else {
                kept.append(event)
            }
        }
        retained = kept
    }

    private func resetAll() {
        cursors.removeAll()
        retained.removeAll()
        retainedHead = 0
        seenKeys.removeAll()
        lastBoundaryMs = nil
        dirCache.removeAll()
        ticksSinceFullWalk = 0
        indexCache = nil
        agentsCache.removeAll()
        structureMtimes = nil
    }
}
