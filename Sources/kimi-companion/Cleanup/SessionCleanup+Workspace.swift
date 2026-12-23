import Foundation

extension SessionCleanup {
    // MARK: - 工作区注册表（projects.json）

    /// 一份已解析的 `projects.json`。
    struct WorkspaceCatalog {
        var raw: [String: Any]
        var entries: [String: [String: Any]]
        var deletedIds: [String]
    }

    /// 注册表条目在清理语义里的形态。
    struct WorkspaceRegistryEntry {
        let id: String
        let root: String
        let name: String
        /// 主 root + `additional_dirs` 的 root key 集合。判断空工作区时只要其中
        /// 任一 root 仍有 session 就不算空——宁可少删，也不误注销。
        let relatedRootKeys: Set<String>
    }

    /// 一个注册工作区的「归属观察集」：命中任一 bucket id 或 root key 都算仍有 session。
    struct WorkspaceObservers {
        let bucketIds: Set<String>
        let rootKeys: Set<String>

        func contains(_ record: ChatSessionRecord) -> Bool {
            bucketIds.contains(SessionCleanup.bucketId(of: record.directory))
                || rootKeys.contains(SessionCleanup.workspaceRootKey(record.workspace))
        }
    }

    struct IndexWorkDir {
        let bucket: String
        let workDir: String
    }

    struct WorkspaceScanResult {
        let removals: [WorkspaceRemoval]
        let staleBucketIds: [String]
        let issue: String?
    }

    /// 与 kimi-code desktop 的 `workspaceRootKey()` 对齐：反斜杠转 `/`、去尾部 `/`、
    /// Windows 形状（盘符 / UNC）转小写；**不**展开 `~`、不解析符号链接、不做 `.`/`..` 归一化。
    public static func workspaceRootKey(_ root: String) -> String {
        let slashed = root.replacingOccurrences(of: "\\", with: "/")
        let windowsShaped = slashed.range(of: #"^([A-Za-z]:/|//)"#, options: .regularExpression) != nil
        var trimmed = slashed
        while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
        if trimmed == "/" { trimmed = "" }
        return windowsShaped ? trimmed.lowercased() : trimmed
    }

    static func bucketId(of sessionDirectory: URL) -> String {
        sessionDirectory.deletingLastPathComponent().lastPathComponent
    }

    /// 读 `projects.json`（schema v2）。缺失 / 损坏 / 形状不对都返回 issue
    /// （调用方跳过工作区移除）；`schema_version` 高于 2 时同样跳过：
    /// 未知的 schema 可能改变字段语义，宁可不动。
    func readWorkspaceCatalog() -> (catalog: WorkspaceCatalog?, issue: String?) {
        guard FileManager.default.fileExists(atPath: projectsURL.path) else {
            return (nil, "未找到 \(projectsURL.path)")
        }
        guard let data = try? Data(contentsOf: projectsURL) else {
            return (nil, "无法读取 \(projectsURL.path)")
        }
        guard let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return (nil, "\(projectsURL.path) 不是合法的 JSON 对象")
        }
        guard let versionValue = raw["schema_version"] else {
            return (nil, "\(projectsURL.path) 缺少 schema_version 字段")
        }
        guard let version = versionValue as? Int else {
            return (nil, "\(projectsURL.path) 的 schema_version 不是整数")
        }
        guard version == 2 else {
            return (nil, "\(projectsURL.path) 的 schema_version \(version) 不是支持的 2")
        }
        guard let projects = raw["projects"] as? [String: [String: Any]] else {
            return (nil, "\(projectsURL.path) 缺少 projects 字段或含无法解析的条目")
        }
        let deleted: [String]
        if let rawDeleted = raw["deleted_project_ids"] {
            guard let ids = rawDeleted as? [String] else {
                return (nil, "\(projectsURL.path) 的 deleted_project_ids 不是字符串数组")
            }
            deleted = ids
        } else {
            deleted = []
        }
        return (WorkspaceCatalog(raw: raw, entries: projects, deletedIds: deleted), nil)
    }

    /// 把注册表条目解析成清理语义里的形态；`root` 为空的条目跳过（与 desktop 一致）。
    func registryEntries(_ catalog: WorkspaceCatalog) -> [WorkspaceRegistryEntry] {
        var out: [WorkspaceRegistryEntry] = []
        for (id, entry) in catalog.entries {
            guard let root = (entry["root"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !root.isEmpty
            else { continue }
            var related: Set<String> = [Self.workspaceRootKey(root)]
            if let additional = entry["additional_dirs"] as? [String] {
                for dir in additional where !dir.isEmpty {
                    related.insert(Self.workspaceRootKey(dir))
                }
            }
            let name = (entry["name"] as? String) ?? URL(fileURLWithPath: root).lastPathComponent
            out.append(WorkspaceRegistryEntry(
                id: id,
                root: root,
                name: name,
                relatedRootKeys: related
            ))
        }
        return out
    }

    /// 归属观察集：注册表 alias id + 同 root 的 index bucket id，再加上 `additional_dirs`
    /// 对应 root 的 index bucket id。附加目录只用于「判空时保守」，**不**参与墓碑。
    static func observers(
        for entries: [WorkspaceRegistryEntry],
        aliasIds: Set<String>,
        indexIdsByRoot: [String: Set<String>]
    ) -> WorkspaceObservers {
        var rootKeys = Set<String>()
        for entry in entries { rootKeys.formUnion(entry.relatedRootKeys) }
        var bucketIds = aliasIds
        for key in rootKeys { bucketIds.formUnion(indexIdsByRoot[key] ?? []) }
        return WorkspaceObservers(bucketIds: bucketIds, rootKeys: rootKeys)
    }

    /// 从 `session_index.jsonl` 取「bucket id + workDir」对；只用于补齐同 root 的 alias id。
    func readIndexWorkDirs() -> [IndexWorkDir] {
        guard let index = SessionIndex.read(at: indexURL) else { return [] }
        var out: [IndexWorkDir] = []
        for line in index.lines {
            guard let dir = line.sessionDir, let workDir = line.workDir else { continue }
            let bucket = URL(fileURLWithPath: dir).deletingLastPathComponent().lastPathComponent
            guard !bucket.isEmpty else { continue }
            out.append(IndexWorkDir(bucket: bucket, workDir: workDir))
        }
        return out
    }

    /// 扫描空工作区：
    /// - 按注册表 root 去重（同 root 的多个 alias 条目算一个工作区）；
    /// - 空 = `remaining`（本次删除计划执行后仍存活的 session）里没有任何一个属于该工作区——
    ///   归属按 alias bucket id、主 root 与 `additional_dirs` 判定；
    /// - 墓碑列表里仍留有**空** bucket 的 id 单独列为待清理目录。
    func scanWorkspaces(remaining: [ChatSessionRecord]) -> WorkspaceScanResult {
        let loaded = readWorkspaceCatalog()
        guard let catalog = loaded.catalog else {
            return WorkspaceScanResult(removals: [], staleBucketIds: [], issue: loaded.issue)
        }
        let indexDirs = readIndexWorkDirs()

        var entriesByRoot: [String: [WorkspaceRegistryEntry]] = [:]
        for entry in registryEntries(catalog) {
            entriesByRoot[Self.workspaceRootKey(entry.root), default: []].append(entry)
        }

        var indexIdsByRoot: [String: Set<String>] = [:]
        for entry in indexDirs {
            indexIdsByRoot[Self.workspaceRootKey(entry.workDir), default: []].insert(entry.bucket)
        }

        var removals: [WorkspaceRemoval] = []
        var registeredIds = Set<String>()
        for (rootKey, entries) in entriesByRoot {
            // 展示用 root 优先选不带尾斜杠的条目，再按 id 字典序，保证跨次扫描稳定。
            let sorted = entries.sorted {
                let lhsClean = !$0.root.hasSuffix("/") && !$0.root.hasSuffix("\\")
                let rhsClean = !$1.root.hasSuffix("/") && !$1.root.hasSuffix("\\")
                if lhsClean != rhsClean { return lhsClean }
                return $0.id < $1.id
            }
            guard let canonical = sorted.first else { continue }
            var aliasIds = Set(sorted.map(\.id))
            aliasIds.formUnion(indexIdsByRoot[rootKey] ?? [])
            registeredIds.formUnion(aliasIds)

            let observers = Self.observers(
                for: sorted,
                aliasIds: aliasIds,
                indexIdsByRoot: indexIdsByRoot
            )
            guard !remaining.contains(where: observers.contains) else { continue }
            removals.append(WorkspaceRemoval(
                id: canonical.id,
                root: canonical.root,
                name: canonical.name,
                aliasIds: aliasIds.sorted(),
                rootExists: isDirectory(URL(fileURLWithPath: canonical.root))
            ))
        }
        removals.sort { $0.root < $1.root }

        var stale: [String] = []
        for id in Set(catalog.deletedIds) where !registeredIds.contains(id) {
            let bucket = sessionsRoot.appendingPathComponent(id, isDirectory: true)
            guard isDirectory(bucket), isEmptyDirectoryIgnoringHidden(bucket) else { continue }
            stale.append(id)
        }
        stale.sort()

        return WorkspaceScanResult(removals: removals, staleBucketIds: stale, issue: nil)
    }

    /// 目录里除隐藏项外没有任何内容（`.DS_Store` 不算内容）。
    func isEmptyDirectoryIgnoringHidden(_ url: URL) -> Bool {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return false }
        return entries.isEmpty
    }

    /// 枚举 `sessions/<桶>/<session>`。隐藏项（`.index-cache` / `.index-dirty` / `.DS_Store`）直接跳过。
    func collectSessions() throws -> [ChatSessionRecord] {
        let fm = FileManager.default
        let buckets: [URL]
        do {
            buckets = try fm.contentsOfDirectory(
                at: sessionsRoot,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw SessionCleanupError.scanFailed("无法读取 session 目录：\(sessionsRoot.path)")
        }

        var out: [ChatSessionRecord] = []
        for bucket in buckets.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard isDirectory(bucket) else { continue }
            let entries = (try? fm.contentsOfDirectory(
                at: bucket,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard isDirectory(entry) else { continue }
                let state = Self.readState(entry.appendingPathComponent("state.json"))
                // 回退链：updatedAt → createdAt → 目录 mtime。
                let updatedAtMs = state.updatedAtMs ?? Self.directoryMtimeMs(entry) ?? 0
                out.append(ChatSessionRecord(
                    id: entry.lastPathComponent,
                    directory: entry,
                    workspace: state.cwd ?? bucket.lastPathComponent,
                    updatedAtMs: updatedAtMs,
                    byteSize: Self.directorySize(entry)
                ))
            }
        }
        return out
    }

    // MARK: - 工作区级执行

    struct WorkspaceApplyResult {
        var removedWorkspaces = 0
        var deletedBuckets = 0
        var deletedLedgers = 0
        var skipped = 0
        var issue: String?
    }

    /// 按「预览后重新读取 + 重新校验」的纪律执行工作区移除（ADR-0009）。
    /// 不把扫描时的整份快照覆盖回磁盘；只删此刻仍注册、且此刻仍为空的工作区。
    func applyWorkspaceRemovals(
        plan: CleanupPlan,
        failures: inout [String]
    ) -> WorkspaceApplyResult {
        var result = WorkspaceApplyResult()
        let loaded = readWorkspaceCatalog()
        guard var catalog = loaded.catalog else {
            result.issue = loaded.issue
            return result
        }

        let currentRecords = (try? collectSessions()) ?? []
        let indexDirs = readIndexWorkDirs()

        var registryEntriesByRoot: [String: [WorkspaceRegistryEntry]] = [:]
        for entry in registryEntries(catalog) {
            registryEntriesByRoot[Self.workspaceRootKey(entry.root), default: []].append(entry)
        }
        var indexIdsByRoot: [String: Set<String>] = [:]
        for entry in indexDirs {
            indexIdsByRoot[Self.workspaceRootKey(entry.workDir), default: []].insert(entry.bucket)
        }

        var tombstones = catalog.deletedIds
        var tombstoneSet = Set(tombstones)
        var bucketIds = Set<String>()

        for removal in plan.workspaceRemovals {
            let rootKey = Self.workspaceRootKey(removal.root)
            guard let currentEntries = registryEntriesByRoot[rootKey], !currentEntries.isEmpty else {
                // 预览之后已经被 desktop 移除（或没有对应注册条目）：不重复计数。
                result.skipped += 1
                continue
            }
            var aliasIds = Set(currentEntries.map(\.id))
            aliasIds.formUnion(indexIdsByRoot[rootKey] ?? [])
            aliasIds.formUnion(removal.aliasIds)

            let observers = Self.observers(
                for: currentEntries,
                aliasIds: aliasIds,
                indexIdsByRoot: indexIdsByRoot
            )
            guard !currentRecords.contains(where: observers.contains) else {
                result.skipped += 1
                continue
            }

            for id in aliasIds {
                bucketIds.insert(id)
                if tombstoneSet.insert(id).inserted { tombstones.append(id) }
            }
            catalog.entries = catalog.entries.filter { _, entry in
                guard let root = (entry["root"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !root.isEmpty
                else { return true }
                return Self.workspaceRootKey(root) != rootKey
            }
            result.removedWorkspaces += 1
        }

        // 已撤销注册、但磁盘上仍留有空的 bucket：只清目录，不动注册表。
        var remainingIdsByRoot: [String: Set<String>] = [:]
        for entry in registryEntries(catalog) {
            remainingIdsByRoot[Self.workspaceRootKey(entry.root), default: []].insert(entry.id)
        }
        var registeredIds = Set<String>()
        for (rootKey, ids) in remainingIdsByRoot {
            registeredIds.formUnion(ids)
            registeredIds.formUnion(indexIdsByRoot[rootKey] ?? [])
        }
        for id in Set(catalog.deletedIds).union(plan.staleBucketIds) where !registeredIds.contains(id) {
            let bucket = sessionsRoot.appendingPathComponent(id, isDirectory: true)
            guard isDirectory(bucket), isEmptyDirectoryIgnoringHidden(bucket) else { continue }
            bucketIds.insert(id)
        }

        let entriesChanged = result.removedWorkspaces > 0
        let tombstonesChanged = tombstones.count != catalog.deletedIds.count
        if entriesChanged || tombstonesChanged {
            guard writeWorkspaceCatalog(catalog, tombstones: tombstones, failures: &failures) else {
                // 注册表写失败时不继续删 bucket / 账本：宁可留空目录，也不让注册表与磁盘进一步不一致。
                return result
            }
        }

        let fm = FileManager.default
        for id in bucketIds.sorted() {
            let bucket = sessionsRoot.appendingPathComponent(id, isDirectory: true)
            guard isDirectory(bucket), isEmptyDirectoryIgnoringHidden(bucket) else { continue }
            do {
                try fm.removeItem(at: bucket)
                result.deletedBuckets += 1
            } catch {
                failures.append("\(bucket.path)（\(error.localizedDescription)）")
            }
        }

        for id in bucketIds.sorted() {
            let ledger = fileHistoryDirectory.appendingPathComponent(id)
            guard let sessions = Self.readLedgerSessions(ledger), sessions.isEmpty else { continue }
            do {
                try fm.removeItem(at: ledger)
                result.deletedLedgers += 1
            } catch {
                failures.append("\(ledger.path)（\(error.localizedDescription)）")
            }
        }

        return result
    }

    /// 原子写 `projects.json`：有改动才调用。只替换 `projects` 与 `deleted_project_ids`，
    /// `schema_version` / `migration` / `idempotency_keys` 等未知字段原样保留。
    func writeWorkspaceCatalog(
        _ catalog: WorkspaceCatalog,
        tombstones: [String],
        failures: inout [String]
    ) -> Bool {
        var raw = catalog.raw
        raw["projects"] = catalog.entries
        raw["deleted_project_ids"] = tombstones
        return writeJSON(raw, to: projectsURL, failures: &failures)
    }

    /// JSON 对象的受控写盘：有改动才调用，`.tmp` 原子替换。
    /// 写失败时原文件保持不变。
    func writeJSON(
        _ object: [String: Any],
        to url: URL,
        failures: inout [String]
    ) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            failures.append("\(url.path)（无法序列化）")
            return false
        }
        let fm = FileManager.default
        let tmp = URL(fileURLWithPath: url.path + ".tmp")
        do {
            try data.write(to: tmp)
            _ = try fm.replaceItemAt(url, withItemAt: tmp)
        } catch {
            try? fm.removeItem(at: tmp)
            failures.append("\(url.path)（写入失败：\(error.localizedDescription)）")
            return false
        }
        return true
    }

    /// 无对应 session 目录的 `server/events/session_*.jsonl`。
    ///
    /// 铁律：`__global__.jsonl` 永不入选（它不以 `session_` 开头），不匹配 `session_*.jsonl`
    /// 的文件也永不入选。
    func orphanEventJournals(liveIds: Set<String>) -> [URL] {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(
            at: eventsDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        )) ?? []
        return entries.filter { url in
            let name = url.lastPathComponent
            guard name.hasPrefix("session_"), name.hasSuffix(".jsonl") else { return false }
            let stem = String(name.dropLast(".jsonl".count))
            return !liveIds.contains(stem)
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

}
