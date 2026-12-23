import Foundation

extension SessionCleanup {
    // MARK: - 附件仓库（files/ + file/index.json）

    struct AttachmentIndexEntry {
        let id: String
        let name: String?
        let createdAtMs: Int64?
    }

    struct AttachmentCatalog {
        var raw: [String: Any]
        var entries: [AttachmentIndexEntry]
    }

    struct AttachmentScanResult {
        let deletions: [AttachmentRecord]
        let totalCount: Int
        let totalBytes: Int
        let issue: String?
    }

    /// 读 `file/index.json`；缺失 / 损坏 / 形状不对都返回 issue（调用方跳过整个附件阶段）。
    func readAttachmentCatalog() -> (catalog: AttachmentCatalog?, issue: String?) {
        guard FileManager.default.fileExists(atPath: attachmentIndexURL.path) else {
            return (nil, "未找到 \(attachmentIndexURL.path)")
        }
        guard let data = try? Data(contentsOf: attachmentIndexURL) else {
            return (nil, "无法读取 \(attachmentIndexURL.path)")
        }
        guard let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return (nil, "\(attachmentIndexURL.path) 不是合法的 JSON 对象")
        }
        guard let files = raw["files"] as? [Any] else {
            return (nil, "\(attachmentIndexURL.path) 缺少 files 字段")
        }
        let entries: [AttachmentIndexEntry] = files.compactMap { item in
            guard let entry = item as? [String: Any],
                  let id = entry["id"] as? String, !id.isEmpty
            else { return nil }
            return AttachmentIndexEntry(
                id: id,
                name: entry["name"] as? String,
                createdAtMs: Self.epochMs(entry["created_at"])
            )
        }
        return (AttachmentCatalog(raw: raw, entries: entries), nil)
    }

    /// 扫描附件：`files/` 里**没有任何现存会话引用**、且 `created_at` 已过 30 分钟保护的 blob。
    ///
    /// - Parameter sessions: 本次删除计划执行后仍存活的会话；被删会话的引用不算主人。
    func scanAttachments(now: Date, sessions: [ChatSessionRecord]) -> AttachmentScanResult {
        let fm = FileManager.default
        let blobs = ((try? fm.contentsOfDirectory(
            at: attachmentsDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("f_") && isRegularFile($0) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let totalCount = blobs.count
        let totalBytes = blobs.reduce(0) { $0 + Self.fileSize($1) }

        let loaded = readAttachmentCatalog()
        guard let catalog = loaded.catalog else {
            return AttachmentScanResult(deletions: [], totalCount: totalCount, totalBytes: totalBytes, issue: loaded.issue)
        }
        let references = referencedAttachmentIds(in: sessions)
        guard references.complete else {
            return AttachmentScanResult(
                deletions: [], totalCount: totalCount, totalBytes: totalBytes,
                issue: "无法完整读取会话对附件的引用，本次跳过附件回收"
            )
        }

        var byId: [String: AttachmentIndexEntry] = [:]
        for entry in catalog.entries where byId[entry.id] == nil { byId[entry.id] = entry }
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let protectMs = Int64(RetentionPolicy.protectMinutes) * 60_000

        var deletions: [AttachmentRecord] = []
        for url in blobs {
            let id = url.lastPathComponent
            guard !references.ids.contains(id) else { continue }
            let entry = byId[id]
            // 拿不到创建时间就无法证明它「早于保护窗口」：宁可留着。
            guard let createdAtMs = entry?.createdAtMs ?? Self.mtimeMs(url),
                  nowMs - createdAtMs >= protectMs
            else { continue }
            deletions.append(AttachmentRecord(
                id: id,
                file: url,
                name: entry?.name,
                byteSize: Self.fileSize(url),
                createdAtMs: createdAtMs
            ))
        }
        return AttachmentScanResult(
            deletions: deletions,
            totalCount: totalCount,
            totalBytes: totalBytes,
            issue: nil
        )
    }

    /// 现存会话对附件的引用。
    ///
    /// 会话里存的是 `f_<id>` 字符串，因此要扫文本：`wire.jsonl` / `media/meta/*.json` /
    /// `tasks/*/output.log` 等；以 blob id 命名的文件（`media/f_<id>.png`）看文件名即可。
    /// 任一文本读不全就返回 `complete = false` —— 「少认一条引用」意味着多删一个附件，
    /// 所以这里宁可整轮跳过。
    func referencedAttachmentIds(
        in sessions: [ChatSessionRecord]
    ) -> (ids: Set<String>, complete: Bool) {
        let fm = FileManager.default
        let textExtensions: Set<String> = ["json", "jsonl", "log", "txt", "md", "ndjson"]
        var ids = Set<String>()
        for record in sessions {
            var walkFailed = false
            guard let walker = fm.enumerator(
                at: record.directory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles],
                errorHandler: { _, _ in
                    walkFailed = true
                    return true
                }
            ) else { return (ids, false) }
            for case let url as URL in walker {
                if url.lastPathComponent.hasPrefix("f_") {
                    ids.insert(url.deletingPathExtension().lastPathComponent)
                }
                guard textExtensions.contains(url.pathExtension.lowercased()),
                      (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
                else { continue }
                guard let data = try? Data(contentsOf: url) else { return (ids, false) }
                ids.formUnion(Self.attachmentIds(in: data))
            }
            if walkFailed { return (ids, false) }
        }
        return (ids, true)
    }

    /// 从字节流里抽 `f_` 开头的 id token（`f_` + ≥8 个十六进制 / 连字符）。
    ///
    /// 走字节而不是 `String.range(of:)`：一次清理要扫上百 MB 的 `wire.jsonl`，
    /// 逐 id 做 `contains` 会退化成 O(候选数 × 日志体积)。
    static func attachmentIds(in data: Data) -> Set<String> {
        var out = Set<String>()
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let count = raw.count
            guard count > 10 else { return }
            var i = 0
            while i + 1 < count {
                guard raw[i] == 0x66, raw[i + 1] == 0x5F else {  // "f_"
                    i += 1
                    continue
                }
                var j = i + 2
                while j < count {
                    let b = raw[j]
                    let isHex = (b >= 0x30 && b <= 0x39)      // 0-9
                        || (b >= 0x61 && b <= 0x66)           // a-f
                        || (b >= 0x41 && b <= 0x46)           // A-F
                    guard isHex || b == 0x2D else { break }   // "-"
                    j += 1
                }
                if j - (i + 2) >= 8 {
                    out.insert(String(decoding: UnsafeRawBufferPointer(rebasing: raw[i..<j]), as: UTF8.self))
                }
                i = max(j, i + 2)
            }
        }
        return out
    }

    // MARK: - 附件阶段

    struct AttachmentApplyResult {
        var deleted = 0
        var reclaimed = 0
        var recordsRemoved = 0
        var skipped = false
        var issue: String?
    }

    /// 回收无主附件。
    ///
    /// 顺序是**先改索引、再删 blob**：索引写失败就整轮放弃，宁可这一轮不清理，
    /// 也不留下「索引里有、磁盘上没有」的条目（那正是 desktop UI 里点了就报错的那种）。
    /// 反过来 blob 删失败只会留下索引里看不到的孤儿文件，下一次扫描还能从目录枚举里发现并删掉。
    func applyAttachmentCleanup(
        plan: CleanupPlan,
        now: Date,
        allowed: Bool,
        failures: inout [String]
    ) -> AttachmentApplyResult {
        var result = AttachmentApplyResult()
        guard !plan.attachmentDeletions.isEmpty || plan.attachmentIssue != nil else { return result }

        guard allowed else {
            result.skipped = !plan.attachmentDeletions.isEmpty
            result.issue = plan.attachmentIssue
            return result
        }
        if let issue = plan.attachmentIssue {
            result.issue = issue
            return result
        }

        // 写前重读：预览到执行之间可能已经有会话新建 / 附件新增。
        let loaded = readAttachmentCatalog()
        guard let catalog = loaded.catalog else {
            result.issue = loaded.issue
            return result
        }
        let surviving = (try? collectSessions()) ?? []
        let references = referencedAttachmentIds(in: surviving)
        guard references.complete else {
            result.issue = "无法完整读取会话对附件的引用，本次跳过附件回收"
            return result
        }

        var byId: [String: AttachmentIndexEntry] = [:]
        for entry in catalog.entries where byId[entry.id] == nil { byId[entry.id] = entry }
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let protectMs = Int64(RetentionPolicy.protectMinutes) * 60_000

        var targets: [AttachmentRecord] = []
        for candidate in plan.attachmentDeletions {
            guard !references.ids.contains(candidate.id), isRegularFile(candidate.file) else { continue }
            guard let createdAtMs = byId[candidate.id]?.createdAtMs ?? Self.mtimeMs(candidate.file),
                  nowMs - createdAtMs >= protectMs
            else { continue }
            targets.append(candidate)
        }
        guard !targets.isEmpty else { return result }

        guard let removed = pruneAttachmentIndex(ids: Set(targets.map(\.id)), failures: &failures) else {
            result.issue = "\(attachmentIndexURL.path) 未改动，本次未删除附件"
            return result
        }
        result.recordsRemoved = removed

        let fm = FileManager.default
        for target in targets {
            do {
                try fm.removeItem(at: target.file)
                result.deleted += 1
                result.reclaimed += target.byteSize
            } catch {
                failures.append("\(target.file.path)（\(error.localizedDescription)）")
            }
        }
        return result
    }

    /// 从 `file/index.json` 摘掉被删附件对应的条目；其余字段与条目原样保留。
    /// 有改动才写，`.tmp` 原子替换；返回摘掉的条目数，失败返回 nil。
    func pruneAttachmentIndex(ids: Set<String>, failures: inout [String]) -> Int? {
        guard let data = try? Data(contentsOf: attachmentIndexURL),
              var raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let files = raw["files"] as? [Any]
        else {
            failures.append("\(attachmentIndexURL.path)（无法读取）")
            return nil
        }
        let kept = files.filter { item in
            guard let entry = item as? [String: Any], let id = entry["id"] as? String else { return true }
            return !ids.contains(id)
        }
        let removed = files.count - kept.count
        guard removed > 0 else { return 0 }
        raw["files"] = kept
        guard writeJSON(raw, to: attachmentIndexURL, failures: &failures) else { return nil }
        return removed
    }

}
