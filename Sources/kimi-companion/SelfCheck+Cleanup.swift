import AppKit
import Combine
import Foundation
import Network

extension SelfCheck {
    // MARK: - SessionCleanup（策略 / 大小格式化 / 文案）
    static func section35(_ support: SelfCheckSupport) {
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
            let nowMs = Int64(now.timeIntervalSince1970 * 1000)
            let dayMs: Int64 = 86_400_000
            let policy = RetentionPolicy(keepCount: 3, retentionDays: 7)

            func verdict(rank: Int, ageMs: Int64, _ policy: RetentionPolicy = policy) -> CleanupVerdict {
                SessionCleanup.verdict(rank: rank, updatedAtMs: nowMs - ageMs, nowMs: nowMs, policy: policy)
            }
            func days(_ n: Double) -> Int64 { Int64(n * Double(dayMs)) }

            // 合取策略：名额内 / 30 分钟内 / 天数内 → 保留，三条都过才删。
            check("Cleanup.policy.keepCount.newest", verdict(rank: 0, ageMs: days(100)) == .keepInKeepCount)
            check("Cleanup.policy.keepCount.lastSlot", verdict(rank: 2, ageMs: days(100)) == .keepInKeepCount)
            check("Cleanup.policy.keepCount.outOfSlot", verdict(rank: 3, ageMs: days(100)) == .delete)
            check("Cleanup.policy.protect.inside", verdict(rank: 9, ageMs: 30 * 60_000 - 1) == .keepRecentlyActive)
            // 30 分钟保护窗口的边界要用「不限天数」的策略才看得见（否则会落到保留天数内）。
            check("Cleanup.policy.protect.boundary",
                  verdict(rank: 9, ageMs: 30 * 60_000, RetentionPolicy(keepCount: 1, retentionDays: 0)) == .delete)
            check("Cleanup.policy.days.inside", verdict(rank: 9, ageMs: days(6.9)) == .keepWithinRetentionDays)
            check("Cleanup.policy.days.boundary", verdict(rank: 9, ageMs: days(7)) == .delete)
            check("Cleanup.policy.days.beyond", verdict(rank: 9, ageMs: days(7.1)) == .delete)
            // 时钟异常（updatedAt 在未来）不删。
            check("Cleanup.policy.futureStamp", verdict(rank: 9, ageMs: -days(1)) == .keepRecentlyActive)

            check("Cleanup.policy.defaults", RetentionPolicy.default == RetentionPolicy(keepCount: 3, retentionDays: 7))
            check("Cleanup.policy.protectMinutes", RetentionPolicy.protectMinutes == 30)
            check("Cleanup.policy.keepCountZeroAllowed", RetentionPolicy(keepCount: 0).keepCount == 0)
            check("Cleanup.policy.keepCountNegative", RetentionPolicy(keepCount: -5).keepCount == 0)
            check("Cleanup.policy.daysNegative", RetentionPolicy(retentionDays: -1).retentionDays == 0)
            // keepCount = 0：名额门槛消失，但 30 分钟保护与保留天数仍然生效。
            let zeroKeep = RetentionPolicy(keepCount: 0, retentionDays: 7)
            check("Cleanup.policy.zeroKeepDeletesOldest",
                  SessionCleanup.verdict(rank: 0, updatedAtMs: nowMs - days(100), nowMs: nowMs, policy: zeroKeep) == .delete)
            check("Cleanup.policy.zeroKeepStillProtectsRecent",
                  SessionCleanup.verdict(rank: 0, updatedAtMs: nowMs - 60_000, nowMs: nowMs, policy: zeroKeep) == .keepRecentlyActive)
            check("Cleanup.policy.zeroKeepStillHonorsDays",
                  SessionCleanup.verdict(rank: 0, updatedAtMs: nowMs - days(3), nowMs: nowMs, policy: zeroKeep) == .keepWithinRetentionDays)
            // retentionDays = 0 → 不限天数：老 session 照删。
            let unlimited = RetentionPolicy(keepCount: 1, retentionDays: 0)
            check("Cleanup.policy.unlimitedDeletesOld",
                  SessionCleanup.verdict(rank: 1, updatedAtMs: nowMs - days(400), nowMs: nowMs, policy: unlimited) == .delete)
            check("Cleanup.policy.unlimitedKeepsRecent",
                  SessionCleanup.verdict(rank: 1, updatedAtMs: nowMs - 60_000, nowMs: nowMs, policy: unlimited) == .keepRecentlyActive)

            // humanBytes：B 无小数，其余 1 位小数（对齐脚本 human() 语义）。
            check("Cleanup.bytes.zero", CleanupPresenter.humanBytes(0) == "0 B")
            check("Cleanup.bytes.1023", CleanupPresenter.humanBytes(1023) == "1023 B")
            check("Cleanup.bytes.1024", CleanupPresenter.humanBytes(1024) == "1.0 KB")
            check("Cleanup.bytes.kiloFloor", CleanupPresenter.humanBytes(1024 * 1024 - 1) == "1024.0 KB")
            check("Cleanup.bytes.mega", CleanupPresenter.humanBytes(1024 * 1024) == "1.0 MB")
            check("Cleanup.bytes.20.7MB", CleanupPresenter.humanBytes(21_700_000) == "20.7 MB")
            check("Cleanup.bytes.giga", CleanupPresenter.humanBytes(1024 * 1024 * 1024) == "1.0 GB")
            check("Cleanup.bytes.tera", CleanupPresenter.humanBytes(1024 * 1024 * 1024 * 1024) == "1.0 TB")
            check("Cleanup.bytes.hugeTera", CleanupPresenter.humanBytes(2000 * 1024 * 1024 * 1024 * 1024) == "2000.0 TB")

            check("Cleanup.shortId", CleanupPresenter.shortSessionId("session_10b4773e-4a3c-4158-893d-5e6a80273c84") == "session_10b4773e")
            check("Cleanup.shortId.short", CleanupPresenter.shortSessionId("session_abc") == "session_abc")
            check("Cleanup.shortId.other", CleanupPresenter.shortSessionId("not-a-session-id") == "not-a-session-id")

            check("Cleanup.shortAttachmentId",
                  CleanupPresenter.shortAttachmentId("f_529749aa-8d5d-42c1-8820-a0e01e632d8a") == "f_529749aa")
            check("Cleanup.shortAttachmentId.other", CleanupPresenter.shortAttachmentId("abc") == "abc")
        }

    }

    // MARK: - CleanupPresenter（预览 / 诊断 / 完成文案）
    static func section36(_ support: SelfCheckSupport) {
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
            let nowMs = Int64(now.timeIntervalSince1970 * 1000)
            let dayMs: Int64 = 86_400_000
            let policy = RetentionPolicy(keepCount: 3, retentionDays: 7)

            let doomed = ChatSessionRecord(
                id: "session_10b4773e-4a3c-4158-893d-5e6a80273c84",
                directory: URL(fileURLWithPath: "/tmp/session_10b4773e"),
                workspace: "/Users/alfred/play",
                updatedAtMs: nowMs - Int64(8.3 * Double(dayMs)),
                byteSize: 21_700_000
            )
            let kept = ChatSessionRecord(
                id: "session_kept0000",
                directory: URL(fileURLWithPath: "/tmp/session_kept0000"),
                workspace: "/Users/alfred/play",
                updatedAtMs: nowMs,
                byteSize: 100
            )
            let group = WorkspaceGroup(workspace: "/Users/alfred/play", items: [
                CleanupPlanItem(record: kept, verdict: .keepInKeepCount),
                CleanupPlanItem(record: doomed, verdict: .delete),
            ])
            let sixtyTwoPointSixMB = Int((62.6 * 1024 * 1024).rounded())
            let plan = CleanupPlan(
                groups: [group],
                orphanEventJournals: [],
                fileHistoryZombieIds: [],
                totalSessionCount: 19,
                totalBytes: sixtyTwoPointSixMB,
                oldestAgeDays: 1.8,
                deletionCount: 1,
                reclaimableBytes: 21_700_000
            )

            let preview = CleanupPresenter.previewContent(
                plan: plan, policy: policy, now: now, desktopRunning: false
            )
            check("Cleanup.preview.title", preview.title == "清理 session 文件")
            check("Cleanup.preview.summary", preview.info == "将删除 1 个 session，释放 20.7 MB；保留 18 个。")
            check("Cleanup.preview.confirmable", preview.confirmable)
            check("Cleanup.preview.groupHeaderAndRow",
                  preview.detail == "── /Users/alfred/play（1 个 · 20.7 MB）\n[将删除] 8.3 天前 · 20.7 MB · session_10b4773e")
            check("Cleanup.preview.keptNotListed", preview.detail?.contains("session_kept0000") == false)
            check("Cleanup.preview.noWarningWhenIdle", !preview.info.contains("⚠"))

            let warned = CleanupPresenter.previewContent(
                plan: plan, policy: policy, now: now, desktopRunning: true
            )
            check("Cleanup.preview.runningWarning",
                  warned.info == preview.info + "\n" + CleanupPresenter.runningWarning())
            check("Cleanup.preview.runningStillConfirmable", warned.confirmable)
            check("Cleanup.preview.runningWarningText", CleanupPresenter.runningWarning().contains("Kimi Code"))

            // 0 删除：不显示「无需清理」这种空话，给策略 + 现存规模 + 最老年龄的诊断，且只给一个「好」。
            let noDeletion = CleanupPlan(
                groups: [WorkspaceGroup(workspace: "/Users/alfred/play", items: [
                    CleanupPlanItem(record: kept, verdict: .keepInKeepCount),
                ])],
                orphanEventJournals: [],
                fileHistoryZombieIds: [],
                totalSessionCount: 19,
                totalBytes: sixtyTwoPointSixMB,
                oldestAgeDays: 1.8,
                deletionCount: 0,
                reclaimableBytes: 0
            )
            let diagnostic = CleanupPresenter.previewContent(
                plan: noDeletion, policy: policy, now: now, desktopRunning: false
            )
            check("Cleanup.preview.noDeletionText",
                  diagnostic.info == "按当前策略（每工作区保留 3 个 / 早于 7 天）没有可清理的 session。"
                      + "现存 19 个，共 62.6 MB，最老的 1.8 天。")
            check("Cleanup.preview.noDeletionHasCounts",
                  diagnostic.info.contains("现存 19 个") && diagnostic.info.contains("最老的 1.8 天"))
            check("Cleanup.preview.noDeletionSingleButton", diagnostic.confirmable == false && diagnostic.detail == nil)
            check("Cleanup.preview.policyLabel", CleanupPresenter.policyLabel(policy) == "每工作区保留 3 个 / 早于 7 天")
            check("Cleanup.preview.policyLabel.unlimited",
                  CleanupPresenter.policyLabel(RetentionPolicy(keepCount: 1, retentionDays: 0)) == "每工作区保留 1 个 / 不限天数")
            check("Cleanup.preview.policyLabel.zero",
                  CleanupPresenter.policyLabel(RetentionPolicy(keepCount: 0, retentionDays: 7)) == "每工作区不保留 / 早于 7 天")

            // 空 home（一个 session 都没有）也要说清「没找到任何 session」。
            let emptyHome = CleanupPlan(
                groups: [], orphanEventJournals: [], fileHistoryZombieIds: [],
                totalSessionCount: 0, totalBytes: 0, oldestAgeDays: 0, deletionCount: 0, reclaimableBytes: 0
            )
            let emptyContent = CleanupPresenter.previewContent(
                plan: emptyHome, policy: policy, now: now, desktopRunning: false
            )
            check("Cleanup.preview.emptyHome", emptyContent.info.hasSuffix("未找到任何 session。"))

            // 只有空工作区、没有 session 可删：仍然是可确认弹窗，并单独列出工作区。
            let workspaceOnly = CleanupPlan(
                groups: [],
                orphanEventJournals: [],
                fileHistoryZombieIds: [],
                totalSessionCount: 0,
                totalBytes: 0,
                oldestAgeDays: 0,
                deletionCount: 0,
                reclaimableBytes: 0,
                workspaceRemovals: [
                    WorkspaceRemoval(id: "wd_empty_1", root: "/Users/alfred/empty", name: "empty",
                                     aliasIds: ["wd_empty_1"], rootExists: true),
                    WorkspaceRemoval(id: "wd_gone_2", root: "/Users/alfred/gone", name: "gone",
                                     aliasIds: ["wd_gone_2"], rootExists: false),
                ],
                staleBucketIds: ["wd_stale_3"]
            )
            let workspacePreview = CleanupPresenter.previewContent(
                plan: workspaceOnly, policy: policy, now: now, desktopRunning: false
            )
            check("Cleanup.preview.workspaceOnlyConfirmable", workspacePreview.confirmable)
            check("Cleanup.preview.workspaceOnlySummary",
                  workspacePreview.info.contains("没有可删除的 session")
                      && workspacePreview.info.contains("将移除 2 个空工作区")
                      && workspacePreview.info.contains("将清理 1 个已移除工作区的空目录"))
            check("Cleanup.preview.workspaceListing",
                  workspacePreview.detail?.contains("── 空工作区（2 个）") == true
                      && workspacePreview.detail?.contains("[将移除] /Users/alfred/empty") == true
                      && workspacePreview.detail?.contains("/Users/alfred/gone（目录已不存在）") == true
                      && workspacePreview.detail?.contains("[将清理] wd_stale_3") == true)
            let workspaceSkipped = CleanupPresenter.previewContent(
                plan: workspaceOnly, policy: policy, now: now, desktopRunning: true
            )
            check("Cleanup.preview.workspaceSkippedSummary",
                  workspaceSkipped.info.contains("本次跳过")
                      && workspaceSkipped.info.contains("有 2 个空工作区可移除"))
            check("Cleanup.preview.workspaceSkippedListing",
                  workspaceSkipped.detail?.contains("[本次跳过] /Users/alfred/empty") == true)
            let issuePlan = CleanupPlan(
                groups: [], orphanEventJournals: [], fileHistoryZombieIds: [],
                totalSessionCount: 0, totalBytes: 0, oldestAgeDays: 0,
                deletionCount: 0, reclaimableBytes: 0,
                workspaceCatalogIssue: "projects.json 无法解析"
            )
            check("Cleanup.preview.catalogIssue",
                  CleanupPresenter.previewContent(plan: issuePlan, policy: policy, now: now, desktopRunning: false)
                      .info.contains("工作区注册表读取失败"))

            // 附件：只有附件可回收时也是可确认弹窗；单独一节、带原名与短 id。
            let attachmentA = AttachmentRecord(
                id: "f_529749aa-8d5d-42c1-8820-a0e01e632d8a",
                file: URL(fileURLWithPath: "/tmp/f_529749aa"),
                name: "IMG_20261012_174041.heic",
                byteSize: 11_700_654,
                createdAtMs: nowMs - 40 * 60_000
            )
            let attachmentB = AttachmentRecord(
                id: "f_9f57909d-7600-402f-b68d-603c0d7fbea0",
                file: URL(fileURLWithPath: "/tmp/f_9f57909d"),
                name: nil,
                byteSize: 1024,
                createdAtMs: nowMs - 90 * 60_000
            )
            let attachmentOnly = CleanupPlan(
                groups: [], orphanEventJournals: [], fileHistoryZombieIds: [],
                totalSessionCount: 0, totalBytes: 0, oldestAgeDays: 0,
                deletionCount: 0, reclaimableBytes: 0,
                attachmentDeletions: [attachmentA, attachmentB],
                attachmentTotalCount: 2,
                attachmentTotalBytes: 11_701_678
            )
            let attachmentPreview = CleanupPresenter.previewContent(
                plan: attachmentOnly, policy: policy, now: now, desktopRunning: false
            )
            check("Cleanup.preview.attachmentOnlyConfirmable", attachmentPreview.confirmable)
            check("Cleanup.preview.attachmentSummary",
                  attachmentPreview.info.contains("没有可删除的 session")
                      && attachmentPreview.info.contains("将回收 2 个附件（11.2 MB）"))
            check("Cleanup.preview.attachmentListing",
                  attachmentPreview.detail == "── 附件（2 个 · 11.2 MB）\n"
                      + "[将回收] 11.2 MB · IMG_20261012_174041.heic（f_529749aa）\n"
                      + "[将回收] 1.0 KB · f_9f57909d")
            let attachmentSkippedPreview = CleanupPresenter.previewContent(
                plan: attachmentOnly, policy: policy, now: now, desktopRunning: true
            )
            check("Cleanup.preview.attachmentSkippedSummary",
                  attachmentSkippedPreview.info.contains("有 2 个附件可回收")
                      && attachmentSkippedPreview.info.contains("本次跳过"))
            check("Cleanup.preview.attachmentSkippedListing",
                  attachmentSkippedPreview.detail?.contains("[本次跳过] 11.2 MB") == true)

            // 附件阶段被跳过（索引损坏 / 引用读不全）：无可删项时写进诊断，不弹确认。
            let attachmentIssuePlan = CleanupPlan(
                groups: [], orphanEventJournals: [], fileHistoryZombieIds: [],
                totalSessionCount: 0, totalBytes: 0, oldestAgeDays: 0,
                deletionCount: 0, reclaimableBytes: 0,
                attachmentTotalCount: 3, attachmentTotalBytes: 1024,
                attachmentIssue: "file/index.json 不是合法的 JSON 对象"
            )
            let attachmentIssueContent = CleanupPresenter.previewContent(
                plan: attachmentIssuePlan, policy: policy, now: now, desktopRunning: false
            )
            check("Cleanup.preview.attachmentIssueDiagnostic",
                  !attachmentIssueContent.confirmable
                      && attachmentIssueContent.info.contains("附件清理已跳过：file/index.json 不是合法的 JSON 对象"))
            // 没有可回收附件、但仓库里有文件：诊断要说清「都被引用」，而不是让人以为没扫到。
            let allReferenced = CleanupPlan(
                groups: [], orphanEventJournals: [], fileHistoryZombieIds: [],
                totalSessionCount: 0, totalBytes: 0, oldestAgeDays: 0,
                deletionCount: 0, reclaimableBytes: 0,
                attachmentTotalCount: 4, attachmentTotalBytes: 2048
            )
            check("Cleanup.preview.attachmentAllReferenced",
                  CleanupPresenter.previewContent(plan: allReferenced, policy: policy, now: now, desktopRunning: false)
                      .info.contains("附件仓库现有 4 个文件（2.0 KB），均仍被现存会话引用"))

            // 完成文案：一行结果 + 一行产物计数（0 也照写）；有失败时列出前 3 条路径。
            let clean = CleanupOutcome(
                deletedSessionCount: 3, deletedEventJournalCount: 2, reclaimedBytes: 21_700_000,
                fileHistoryIdsRemoved: 1, indexRecordsRemoved: 0, failures: [],
                removedWorkspaceCount: 2, deletedEmptyBucketCount: 3,
                deletedEmptyLedgerCount: 1, skippedWorkspaceCount: 1
            )
            let done = CleanupPresenter.completionContent(clean)
            check("Cleanup.completion.title", done.title == "清理完成")
            check("Cleanup.completion.summary",
                  done.info.hasPrefix("已删除 3 个 session，释放 20.7 MB；移除 2 个空工作区；0 个操作失败"))
            check("Cleanup.completion.counters",
                  done.info.contains("session_index.jsonl 移除 0 条记录")
                      && done.info.contains("file-history 清理 1 条条目")
                      && done.info.contains("孤儿事件文件 2 个")
                      && done.info.contains("空 bucket 3 个")
                      && done.info.contains("空账本 1 个"))
            check("Cleanup.completion.skippedWorkspace",
                  done.info.contains("1 个工作区因仍有 session 未移除"))
            check("Cleanup.completion.refreshHint",
                  done.info.contains("通常会随 projects.json 自动刷新"))
            check("Cleanup.completion.singleButton", done.confirmable == false && done.detail == nil)

            let workspaceSkippedOutcome = CleanupOutcome(
                deletedSessionCount: 1, deletedEventJournalCount: 0, reclaimedBytes: 1024,
                fileHistoryIdsRemoved: 0, indexRecordsRemoved: 0, failures: [],
                workspaceActionsSkipped: true, workspaceCatalogIssue: "projects.json 无法解析"
            )
            let workspaceSkippedContent = CleanupPresenter.completionContent(workspaceSkippedOutcome)
            check("Cleanup.completion.workspaceSkip",
                  workspaceSkippedContent.info.contains("本次不会移除空工作区"))
            check("Cleanup.completion.workspaceIssue",
                  workspaceSkippedContent.info.contains("工作区注册表未改动：projects.json 无法解析"))

            let failed = CleanupOutcome(
                deletedSessionCount: 1, deletedEventJournalCount: 0, reclaimedBytes: 1024,
                fileHistoryIdsRemoved: 0, indexRecordsRemoved: 0,
                failures: ["/a（Permission denied）", "/b（x）", "/c（y）", "/d（z）"]
            )
            let failedContent = CleanupPresenter.completionContent(failed)
            check("Cleanup.completion.failureCount", failedContent.info.contains("4 个操作失败"))
            check("Cleanup.completion.failurePathsFirstThree",
                  failedContent.detail == "失败：/a（Permission denied）\n失败：/b（x）\n失败：/c（y）")

            let attachmentOutcome = CleanupOutcome(
                deletedSessionCount: 0, deletedEventJournalCount: 0, reclaimedBytes: 0,
                fileHistoryIdsRemoved: 0, indexRecordsRemoved: 0, failures: [],
                deletedAttachmentCount: 2, reclaimedAttachmentBytes: 11_701_678,
                attachmentIndexRecordsRemoved: 2
            )
            let attachmentDone = CleanupPresenter.completionContent(attachmentOutcome)
            check("Cleanup.completion.attachments",
                  attachmentDone.info.contains("附件 2 个（释放 11.2 MB）")
                      && attachmentDone.info.contains("file/index.json 移除 2 条记录"))
            let attachmentSkippedOutcome = CleanupOutcome(
                deletedSessionCount: 0, deletedEventJournalCount: 0, reclaimedBytes: 0,
                fileHistoryIdsRemoved: 0, indexRecordsRemoved: 0, failures: [],
                attachmentActionsSkipped: true,
                attachmentIssue: "无法完整读取会话对附件的引用"
            )
            let attachmentSkippedContent = CleanupPresenter.completionContent(attachmentSkippedOutcome)
            check("Cleanup.completion.attachmentSkip",
                  attachmentSkippedContent.info.contains("本次不会回收附件"))
            check("Cleanup.completion.attachmentIssue",
                  attachmentSkippedContent.info.contains("附件索引未改动：无法完整读取会话对附件的引用"))

            let missing = CleanupPresenter.missingRootContent(path: "/Users/x/.kimi-code/sessions")
            check("Cleanup.missingRoot.content",
                  missing.title == "清理 session 文件"
                      && missing.info.contains("/Users/x/.kimi-code/sessions")
                      && missing.info.contains("没有可清理的内容")
                      && missing.confirmable == false
                      && missing.detail == nil)

            // NSAlert 接线（D5）：「确定」是第一个按钮（= .alertFirstButtonReturn）、「取消」第二个；
            // 非确认形态只有一个「好」；详情区是固定高度的可滚动等宽文本区。
            MainActor.assumeIsolated {
                let confirmAlert = CleanupAlertPresenter.makeAlert(preview)
                confirmAlert.layout()
                check("Cleanup.alert.confirmButtonTitles", confirmAlert.buttons.map(\.title) == ["确定", "取消"])
                check("Cleanup.alert.firstIsReturn", confirmAlert.buttons.first?.keyEquivalent == "\r")
                // Return 键只能属于「确定」—— 这是 .alertFirstButtonReturn 的实际来源。
                check("Cleanup.alert.returnKeyOnFirstOnly",
                      confirmAlert.buttons.dropFirst().allSatisfy { $0.keyEquivalent != "\r" })
                // 非确认形态只有一个「好」，而它就是 `.alertFirstButtonReturn`：
                // 必须先看内容是否可确认，否则「看完告知点掉」会被当成「确认执行」。
                check("Cleanup.alert.tellOnlyNotConfirmed",
                      !CleanupAlertPresenter.isConfirmed(content: missing, response: .alertFirstButtonReturn))
                check("Cleanup.alert.confirmAccepted",
                      CleanupAlertPresenter.isConfirmed(content: preview, response: .alertFirstButtonReturn))
                check("Cleanup.alert.cancelRejected",
                      !CleanupAlertPresenter.isConfirmed(content: preview, response: .alertSecondButtonReturn))
                check("Cleanup.alert.informativeText", confirmAlert.informativeText == preview.info)
                check("Cleanup.alert.messageText", confirmAlert.messageText == preview.title)
                let scroll = confirmAlert.accessoryView as? NSScrollView
                check("Cleanup.alert.accessoryIsScrollView", scroll != nil)
                check("Cleanup.alert.accessoryFixedHeight", scroll?.frame.height == CleanupAlertPresenter.detailHeight)
                check("Cleanup.alert.accessoryScrollsVertically", scroll?.hasVerticalScroller == true)
                let textView = scroll?.documentView as? NSTextView
                check("Cleanup.alert.detailText", textView?.string == preview.detail)
                check("Cleanup.alert.detailMonospaced", textView?.font?.isFixedPitch == true)
                check("Cleanup.alert.detailNotEditable", textView?.isEditable == false)
                // 详情区是半透明 alert 面板里唯一默认不带 layer 的滚动子树：不开 layer 时每帧都要
                // 回窗口后备存储重绘再合成，触控板滚动发顿。这里把「走 CA 滚动路径」钉住。
                check("Cleanup.alert.detailLayerBacked", scroll?.wantsLayer == true)
                check("Cleanup.alert.detailNonContiguousLayout",
                      textView?.layoutManager?.allowsNonContiguousLayout == true)

                let singleAlert = CleanupAlertPresenter.makeAlert(diagnostic)
                singleAlert.layout()
                check("Cleanup.alert.singleButtonTitle", singleAlert.buttons.map(\.title) == ["好"])
                check("Cleanup.alert.noAccessoryWithoutDetail", singleAlert.accessoryView == nil)

                // 上屏位置：`positionWindow` 必须在 `makeKeyAndOrderFront` 之前把窗口摆好。
                // 否则窗口停在 `NSAlert` 的默认 frame 上（屏幕左上），`runModal()` 不再居中。
                let placedAlert = CleanupAlertPresenter.makeAlert(preview)
                CleanupAlertPresenter.positionWindow(placedAlert)
                let placedWindow = placedAlert.window
                let screen = placedWindow.screen ?? NSScreen.main
                check("Cleanup.alert.windowOnScreen", screen != nil)
                if let visible = screen?.visibleFrame {
                    let frame = placedWindow.frame
                    let leftGap = frame.minX - visible.minX
                    let rightGap = visible.maxX - frame.maxX
                    check("Cleanup.alert.windowHorizontallyCentered", abs(leftGap - rightGap) <= 1)
                    check(
                        "Cleanup.alert.windowWithinVisibleFrame",
                        frame.minX >= visible.minX && frame.maxX <= visible.maxX
                            && frame.minY >= visible.minY && frame.maxY <= visible.maxY
                    )
                }
            }
        }

    }

    // MARK: - SessionCleanup（分组键 / 回退链 / 索引与账本修剪 / 端到端）
    static func section37(_ support: SelfCheckSupport) {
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
            var roots: [URL] = []
            defer { for r in roots { try? fm.removeItem(at: r) } }

            func makeRoot(_ label: String) -> URL {
                let url = fm.temporaryDirectory
                    .appendingPathComponent("kimi-companion-cleanup-\(label)-\(UUID().uuidString)", isDirectory: true)
                roots.append(url)
                return url
            }
            func write(_ root: URL, _ rel: String, _ text: String) {
                let url = root.appendingPathComponent(rel)
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(text.utf8).write(to: url)
            }
            func writeBytes(_ root: URL, _ rel: String, _ count: Int) {
                let url = root.appendingPathComponent(rel)
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(repeating: 0x61, count: count).write(to: url)
            }
            func exists(_ root: URL, _ rel: String) -> Bool {
                fm.fileExists(atPath: root.appendingPathComponent(rel).path)
            }
            func readText(_ root: URL, _ rel: String) -> String? {
                try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)
            }
            /// `state.json` 的最小形状（只放清理关心的字段）。
            func state(cwd: String? = nil, updatedAt: Int64? = nil, createdAt: Int64? = nil) -> String {
                var parts = ["\"id\":\"session_x\"", "\"version\":2"]
                if let cwd { parts.append("\"cwd\":\"\(cwd)\"") }
                if let updatedAt { parts.append("\"updatedAt\":\(updatedAt)") }
                if let createdAt { parts.append("\"createdAt\":\(createdAt)") }
                return "{" + parts.joined(separator: ",") + "}"
            }
            /// 清理不再留备份：整棵树里不该出现任何 `.bak-` 文件。
            func anyBackupFiles(_ root: URL) -> [String] {
                guard let enumerator = fm.enumerator(atPath: root.path) else { return [] }
                return enumerator.compactMap { $0 as? String }.filter { $0.contains(".bak-") }
            }

            let nowMs = Int64(now.timeIntervalSince1970 * 1000)
            let dayMs: Int64 = 86_400_000

            // 数据根路径推导：`dataHome(userHome:)` 是 app 里唯一的拼接点。
            do {
                let derived = SessionCleanup.dataHome(userHome: "/Users/example")
                check("Cleanup.paths.dataHome", derived.path == "/Users/example/.kimi-code")
                let engine = SessionCleanup(kimiCodeHome: derived)
                check("Cleanup.paths.sessionsRoot",
                      engine.sessionsRoot.path == "/Users/example/.kimi-code/sessions")
                check("Cleanup.paths.notUserHomeSessions",
                      !engine.sessionsRoot.path.hasPrefix("/Users/example/sessions"))
            }

            // 分组键：`cwd` 优先，缺失用桶名；updatedAt → createdAt → 目录 mtime。
            do {
                let root = makeRoot("group")
                write(root, "sessions/wd_one_111111111111/session_aaaa1111/state.json",
                      state(cwd: "/work/one", updatedAt: 1_700_000_000_000))
                write(root, "sessions/wd_two_222222222222/session_bbbb2222/state.json",
                      state(createdAt: 1_600_000_000_000))
                write(root, "sessions/wd_three_333333333333/session_cccc3333/agents/main/wire.jsonl", "x")

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult {
                    try await cleanup.scan(now: now, policy: RetentionPolicy())
                }.value
                check("Cleanup.group.scanSucceeded", plan != nil)
                if let plan {
                    let byWorkspace = Dictionary(uniqueKeysWithValues: plan.groups.map { ($0.workspace, $0) })
                    check("Cleanup.group.workspaceKeys",
                          Set(byWorkspace.keys) == ["/work/one", "wd_two_222222222222", "wd_three_333333333333"])
                    check("Cleanup.group.cwdPreferred",
                          byWorkspace["/work/one"]?.items.first?.record.updatedAtMs == 1_700_000_000_000)
                    check("Cleanup.group.createdAtFallback",
                          byWorkspace["wd_two_222222222222"]?.items.first?.record.updatedAtMs == 1_600_000_000_000)
                    let mtimeAge = byWorkspace["wd_three_333333333333"]?.items.first?.record.ageDays(now: now) ?? 99
                    check("Cleanup.group.mtimeFallback", abs(mtimeAge) < 0.05)
                    check("Cleanup.group.threeSessions", plan.totalSessionCount == 3)
                    // 无 state.json 的 session 也要有非零体积（wire.jsonl 1 字节）。
                    check("Cleanup.group.byteSize",
                          byWorkspace["wd_three_333333333333"]?.items.first?.record.byteSize == 1)
                }
            }

            // 端到端：2 个 workspace × 5 个 session + 索引（含墓碑行与坏行）+ 事件 + 账本。
            do {
                let root = makeRoot("e2e")
                let alpha = "sessions/wd_alpha_111111111111"
                let betaBucket = "wd_beta_222222222222"
                let beta = "sessions/\(betaBucket)"
                let alphaCwd = "/w/alpha"

                let ccccState = state(cwd: alphaCwd, updatedAt: nowMs - 60_000)
                let ddddState = state(cwd: alphaCwd, updatedAt: nowMs - 3 * dayMs)
                let aaaaState = state(cwd: alphaCwd, updatedAt: nowMs - 10 * dayMs)
                let bbbbState = state(cwd: alphaCwd, updatedAt: nowMs - 20 * dayMs)
                let eeeeState = state(updatedAt: nowMs - 30 * dayMs)

                write(root, "\(alpha)/session_cccc3333/state.json", ccccState)
                writeBytes(root, "\(alpha)/session_cccc3333/agents/main/wire.jsonl", 100)
                write(root, "\(alpha)/session_dddd4444/state.json", ddddState)
                writeBytes(root, "\(alpha)/session_dddd4444/agents/main/wire.jsonl", 200)
                write(root, "\(alpha)/session_aaaa1111/state.json", aaaaState)
                writeBytes(root, "\(alpha)/session_aaaa1111/agents/main/wire.jsonl", 2048)
                write(root, "\(alpha)/session_bbbb2222/state.json", bbbbState)
                writeBytes(root, "\(alpha)/session_bbbb2222/agents/main/wire.jsonl", 4096)
                write(root, "\(beta)/session_eeee5555/state.json", eeeeState)
                writeBytes(root, "\(beta)/session_eeee5555/agents/main/wire.jsonl", 300)

                // 铁律：`__global__.jsonl` 永不删；不匹配 `session_*.jsonl` 的文件永不入选。
                write(root, "server/events/__global__.jsonl", "{}\n")
                write(root, "server/events/session_aaaa1111.jsonl", "{}\n")
                write(root, "server/events/session_zzzz9999.jsonl", "{}\n")
                write(root, "server/events/notes.txt", "keep me\n")

                // D7：这些一律不许改；projects.json 在没有空工作区时只读不写。
                let untouched = [
                    "server/instances/01M38.json", "server.token", "mcp.json", "search-index/seg",
                    "config.toml", "workspace-trust/wd_x",
                    "sessions/.index-cache/foo", "sessions/.index-dirty/foo",
                ]
                for rel in untouched { write(root, rel, "do not touch\n") }
                let emptyCatalog = "{\"schema_version\":2,\"projects\":{},\"deleted_project_ids\":[]}"
                write(root, "projects.json", emptyCatalog)

                let deadIndex = "{\"sessionId\":\"session_aaaa1111\",\"sessionDir\":\"\(root.path)/\(alpha)/session_aaaa1111\"}"
                let liveIndex = "{\"sessionId\":\"session_cccc3333\",\"sessionDir\":\"\(root.path)/\(alpha)/session_cccc3333\",\"workDir\":\"\(alphaCwd)\"}"
                let tombstone = "{\"sessionId\":\"session_ghost0000\",\"deleted\":true}"
                let broken = "{not json"
                // 路径形态不对（相对路径 / 非字符串）的行无法判定「该目录」是否存在 → 原样保留。
                let relativeDir = "{\"sessionId\":\"session_aaaa1111\",\"sessionDir\":\"sessions/wd_alpha_111111111111/session_aaaa1111\"}"
                let nullDir = "{\"sessionId\":\"session_aaaa1111\",\"sessionDir\":null}"
                let betaIndex = "{\"sessionId\":\"session_eeee5555\",\"sessionDir\":\"\(root.path)/\(beta)/session_eeee5555\"}"
                let originalIndex = [deadIndex, liveIndex, tombstone, broken, relativeDir, nullDir, betaIndex]
                    .joined(separator: "\n") + "\n"
                write(root, "session_index.jsonl", originalIndex)

                let ledger = "{\"sessions\":[{\"id\":\"session_aaaa1111\",\"touchedAt\":1},{\"id\":\"session_ghost0000\",\"touchedAt\":2}]}"
                write(root, "file-history/wd_alpha_111111111111", ledger)
                let brokenLedger = "{\"sessions\":"
                write(root, "file-history/wd_broken_333333333333", brokenLedger)

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let policy = RetentionPolicy(keepCount: 1, retentionDays: 7)
                let plan = syncResult { try await cleanup.scan(now: now, policy: policy) }.value
                check("Cleanup.e2e.scanSucceeded", plan != nil)
                if let plan {
                    let alphaGroup = plan.groups.first { $0.workspace == alphaCwd }
                    let betaGroup = plan.groups.first { $0.workspace == betaBucket }
                    check("Cleanup.e2e.totalSessions", plan.totalSessionCount == 5)
                    check("Cleanup.e2e.groupOrder", plan.groups.first?.workspace == alphaCwd)
                    check("Cleanup.e2e.verdicts",
                          alphaGroup?.items.map(\.verdict) == [.keepInKeepCount, .keepWithinRetentionDays, .delete, .delete])
                    check("Cleanup.e2e.betaKeepsNewest", betaGroup?.items.map(\.verdict) == [.keepInKeepCount])
                    check("Cleanup.e2e.deletionCount", plan.deletionCount == 2)
                    check("Cleanup.e2e.deletionIds", plan.deletionItems.map(\.record.id) == ["session_aaaa1111", "session_bbbb2222"])
                    check("Cleanup.e2e.byteSize",
                          alphaGroup?.items.first { $0.record.id == "session_cccc3333" }?.record.byteSize
                              == ccccState.utf8.count + 100)
                    check("Cleanup.e2e.reclaimableInvariant",
                          plan.reclaimableBytes == plan.deletionItems.reduce(0) { $0 + $1.record.byteSize })
                    check("Cleanup.e2e.reclaimableSmallerThanTotal", plan.reclaimableBytes < plan.totalBytes)
                    check("Cleanup.e2e.totalBytes",
                          plan.totalBytes == plan.groups.flatMap(\.items).reduce(0) { $0 + $1.record.byteSize })
                    check("Cleanup.e2e.oldestAge", abs(plan.oldestAgeDays - 30) < 0.001)
                    // 扫描时 session_aaaa1111 还在 → 只有 zzzz 是孤儿。
                    check("Cleanup.e2e.orphansAtScan",
                          plan.orphanEventJournals.map(\.lastPathComponent) == ["session_zzzz9999.jsonl"])
                    check("Cleanup.e2e.zombiesAtScan", plan.fileHistoryZombieIds == ["session_ghost0000"])

                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.e2e.failuresEmpty", outcome.failures.isEmpty)
                    check("Cleanup.e2e.deletedSessions", outcome.deletedSessionCount == 2)
                    check("Cleanup.e2e.reclaimed", outcome.reclaimedBytes == plan.reclaimableBytes)
                    // 删完 session 目录后重新枚举：本次删掉的 aaaa 的 journal 也成了孤儿。
                    check("Cleanup.e2e.deletedJournals", outcome.deletedEventJournalCount == 2)
                    check("Cleanup.e2e.indexRemoved", outcome.indexRecordsRemoved == 1)
                    check("Cleanup.e2e.ledgerRemoved", outcome.fileHistoryIdsRemoved == 2)

                    check("Cleanup.e2e.deletedDirGone", !exists(root, "\(alpha)/session_aaaa1111"))
                    check("Cleanup.e2e.secondDeletedDirGone", !exists(root, "\(alpha)/session_bbbb2222"))
                    check("Cleanup.e2e.keptDirsRemain",
                          exists(root, "\(alpha)/session_cccc3333") && exists(root, "\(alpha)/session_dddd4444")
                              && exists(root, "\(beta)/session_eeee5555"))
                    check("Cleanup.e2e.globalJournalKept", exists(root, "server/events/__global__.jsonl"))
                    check("Cleanup.e2e.nonSessionFileKept", exists(root, "server/events/notes.txt"))
                    check("Cleanup.e2e.orphanJournalsDeleted",
                          !exists(root, "server/events/session_aaaa1111.jsonl")
                              && !exists(root, "server/events/session_zzzz9999.jsonl"))

                    // 索引：只摘掉指向已消失目录的那一行；墓碑行、坏行、路径形态不对的行逐字保留。
                    let expectedIndex = [liveIndex, tombstone, broken, relativeDir, nullDir, betaIndex]
                        .joined(separator: "\n") + "\n"
                    check("Cleanup.e2e.indexPruned", readText(root, "session_index.jsonl") == expectedIndex)
                    check("Cleanup.e2e.indexKeptTombstone",
                          readText(root, "session_index.jsonl")?.contains(tombstone) == true)
                    check("Cleanup.e2e.indexKeptBrokenLine",
                          readText(root, "session_index.jsonl")?.contains(broken) == true)
                    check("Cleanup.e2e.indexKeptNonAbsoluteDir",
                          readText(root, "session_index.jsonl")?.contains(relativeDir) == true
                              && readText(root, "session_index.jsonl")?.contains(nullDir) == true)
                    check("Cleanup.e2e.noBackup", anyBackupFiles(root).isEmpty)
                    check("Cleanup.e2e.indexTmpRemoved", !exists(root, "session_index.jsonl.tmp"))

                    // 账本：僵尸条目摘掉（含本次删掉的 aaaa）；坏文件原样不动。
                    let ledgerText = readText(root, "file-history/wd_alpha_111111111111") ?? ""
                    let ledgerJSON = (try? JSONSerialization.jsonObject(with: Data(ledgerText.utf8))) as? [String: Any]
                    check("Cleanup.e2e.ledgerEmptied", (ledgerJSON?["sessions"] as? [Any])?.isEmpty == true)
                    check("Cleanup.e2e.ledgerBrokenUntouched",
                          readText(root, "file-history/wd_broken_333333333333") == brokenLedger)
                    check("Cleanup.e2e.ledgerTmpRemoved", !exists(root, "file-history/wd_alpha_111111111111.tmp"))

                    // D7 清单：全部原封不动。
                    let untouchedSurvivors = untouched.filter { exists(root, $0) }
                    check("Cleanup.e2e.forbiddenUntouched", untouchedSurvivors.count == untouched.count)
                    check("Cleanup.e2e.projectsCatalogUntouched",
                          readText(root, "projects.json") == emptyCatalog)
                }
            }

            // 空工作区：keepCount 0 + projects.json 注销 + 空 bucket / 空账本清理。
            do {
                let keepBucket = "wd_keep_111111111111"
                let emptyBucket = "wd_empty_222222222222"
                let aliasBucket = "wd_empty_alias_333333333333"
                let goneBucket = "wd_gone_444444444444"
                let tombBucket = "wd_tomb_555555555555"
                let indexOnlyBucket = "wd_idxonly_666666666666"
                let root = makeRoot("workspaces")
                let emptyRoot = root.appendingPathComponent("workspace-empty", isDirectory: true)
                let goneRoot = root.appendingPathComponent("workspace-gone", isDirectory: true)
                try? fm.createDirectory(at: emptyRoot, withIntermediateDirectories: true)

                // keep：最近活跃，30 分钟保护下不会被删。
                write(root, "sessions/\(keepBucket)/session_keep0001/state.json",
                      state(cwd: "/w/keep", updatedAt: nowMs - 60_000))
                // empty：10 天前；keepCount 0 + retentionDays 7 → 删掉后工作区为空。
                write(root, "sessions/\(emptyBucket)/session_old00001/state.json",
                      state(cwd: emptyRoot.path + "/", updatedAt: nowMs - 10 * dayMs))
                // gone：root 不存在，也没有 bucket。
                // tomb：已注销，但磁盘上留下一个只有隐藏文件的空 bucket。
                write(root, "sessions/\(tombBucket)/.DS_Store", "x")

                let catalog = """
                {
                  "schema_version": 2,
                  "projects": {
                    "\(keepBucket)": {"root": "/w/keep", "name": "keep", "kind": "managed", "created_at": "a", "last_opened_at": "b"},
                    "\(emptyBucket)": {"root": "\(emptyRoot.path)", "name": "empty", "kind": "managed", "created_at": "a", "last_opened_at": "b"},
                    "\(aliasBucket)": {"root": "\(emptyRoot.path)/", "name": "empty-alias", "kind": "implicit", "created_at": "a", "last_opened_at": "b"},
                    "\(goneBucket)": {"root": "\(goneRoot.path)", "name": "gone", "kind": "implicit", "created_at": "a", "last_opened_at": "b"}
                  },
                  "deleted_project_ids": ["\(tombBucket)"],
                  "idempotency_keys": {"key-1": "\(keepBucket)"},
                  "migration": {"source_file": "workspaces.json", "source_version": 1, "migrated_at": "m"},
                  "extra_field": 42
                }
                """
                write(root, "projects.json", catalog)

                // index 里给 emptyRoot 一个额外的 alias bucket（目录不存在）：注销时应一起写墓碑。
                let aliasIndex = "{\"sessionId\":\"session_x\",\"sessionDir\":\"\(root.path)/sessions/\(indexOnlyBucket)/session_x\",\"workDir\":\"\(emptyRoot.path)\"}"
                write(root, "session_index.jsonl", aliasIndex + "\n")

                write(root, "file-history/\(emptyBucket)", "{\"sessions\":[{\"id\":\"session_old00001\"}]}")
                write(root, "file-history/\(tombBucket)", "{\"sessions\":[]}")
                write(root, "file-history/\(keepBucket)", "{\"sessions\":[{\"id\":\"session_keep0001\"}]}")

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let policy = RetentionPolicy(keepCount: 0, retentionDays: 7)
                let plan = syncResult { try await cleanup.scan(now: now, policy: policy) }.value
                check("Cleanup.ws.scanSucceeded", plan != nil)
                if let plan {
                    check("Cleanup.ws.catalogRead", plan.workspaceCatalogIssue == nil)
                    check("Cleanup.ws.removalCount", plan.workspaceRemovalCount == 2)
                    check("Cleanup.ws.removalRoots",
                          plan.workspaceRemovals.map(\.root).sorted() == [emptyRoot.path, goneRoot.path])
                    let emptyRemoval = plan.workspaceRemovals.first { $0.root == emptyRoot.path }
                    check("Cleanup.ws.aliasIds",
                          emptyRemoval?.aliasIds.contains(emptyBucket) == true
                              && emptyRemoval?.aliasIds.contains(aliasBucket) == true
                              && emptyRemoval?.aliasIds.contains(indexOnlyBucket) == true)
                    check("Cleanup.ws.rootExists",
                          emptyRemoval?.rootExists == true
                              && plan.workspaceRemovals.first { $0.root == goneRoot.path }?.rootExists == false)
                    check("Cleanup.ws.keepNotRemoved",
                          !plan.workspaceRemovals.contains { $0.root == "/w/keep" })
                    check("Cleanup.ws.staleBucket", plan.staleBucketIds == [tombBucket])
                    check("Cleanup.ws.zeroKeepDeletes",
                          plan.deletionItems.map(\.record.id) == ["session_old00001"])

                    // 桌面端运行中：session 照删，工作区级动作全部跳过。
                    let skipped = sync {
                        await cleanup.apply(plan: plan, now: now, allowWorkspaceRemoval: false)
                    }
                    check("Cleanup.ws.skipSessionsDeleted", skipped.deletedSessionCount == 1)
                    check("Cleanup.ws.skipFlag", skipped.workspaceActionsSkipped)
                    check("Cleanup.ws.skipNoRemoval", skipped.removedWorkspaceCount == 0)
                    check("Cleanup.ws.skipCatalogUntouched", readText(root, "projects.json") == catalog)
                    check("Cleanup.ws.skipBucketKept", exists(root, "sessions/\(emptyBucket)"))

                    // 第二次允许工作区动作：按当前磁盘状态重新读取、重新校验后执行。
                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.ws.applyFailures", outcome.failures.isEmpty)
                    check("Cleanup.ws.applyRemoved", outcome.removedWorkspaceCount == 2)
                    check("Cleanup.ws.applyBuckets", outcome.deletedEmptyBucketCount == 2)
                    check("Cleanup.ws.applyLedgers", outcome.deletedEmptyLedgerCount == 2)
                    check("Cleanup.ws.applyNoSkip", outcome.skippedWorkspaceCount == 0)
                    check("Cleanup.ws.applyIssueNil", outcome.workspaceCatalogIssue == nil)

                    let data = try? Data(contentsOf: root.appendingPathComponent("projects.json"))
                    let json = data.flatMap {
                        (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any]
                    }
                    let projects = json?["projects"] as? [String: Any]
                    let tombstones = json?["deleted_project_ids"] as? [String]
                    let migration = json?["migration"] as? [String: Any]
                    let idempotency = json?["idempotency_keys"] as? [String: String]
                    check("Cleanup.ws.registryKept", Set((projects ?? [:]).keys) == [keepBucket])
                    check("Cleanup.ws.registryTombstones",
                          Set(tombstones ?? []) == [emptyBucket, aliasBucket, goneBucket, tombBucket, indexOnlyBucket])
                    check("Cleanup.ws.registryPreserved",
                          (json?["schema_version"] as? Int) == 2 && (json?["extra_field"] as? Int) == 42)
                    check("Cleanup.ws.migrationPreserved",
                          (migration?["source_file"] as? String) == "workspaces.json"
                              && (migration?["migrated_at"] as? String) == "m")
                    check("Cleanup.ws.idempotencyPreserved", idempotency?["key-1"] == keepBucket)
                    check("Cleanup.ws.noBackup", anyBackupFiles(root).isEmpty)
                    check("Cleanup.ws.emptyBucketGone", !exists(root, "sessions/\(emptyBucket)"))
                    check("Cleanup.ws.tombBucketGone", !exists(root, "sessions/\(tombBucket)"))
                    check("Cleanup.ws.keepBucketKept", exists(root, "sessions/\(keepBucket)/session_keep0001"))
                    check("Cleanup.ws.emptyLedgerGone", !exists(root, "file-history/\(emptyBucket)"))
                    check("Cleanup.ws.tombLedgerGone", !exists(root, "file-history/\(tombBucket)"))
                    check("Cleanup.ws.keepLedgerKept", exists(root, "file-history/\(keepBucket)"))
                    check("Cleanup.ws.tmpRemoved", !exists(root, "projects.json.tmp"))
                }
            }

            // 预览之后工作区又出现 session：apply 复审必须跳过，不注销。
            do {
                let bucket = "wd_again_111111111111"
                let root = makeRoot("wsrevalidate")
                let original = "{\"schema_version\":2,\"projects\":{\"\(bucket)\":{\"root\":\"/w/again\",\"name\":\"again\",\"kind\":\"implicit\",\"created_at\":\"a\",\"last_opened_at\":\"b\"}},\"deleted_project_ids\":[]}"
                write(root, "projects.json", original)
                try? fm.createDirectory(at: root.appendingPathComponent("sessions"), withIntermediateDirectories: true)

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult {
                    try await cleanup.scan(now: now, policy: RetentionPolicy(keepCount: 0, retentionDays: 0))
                }.value
                check("Cleanup.ws.revalidate.planned", plan?.workspaceRemovalCount == 1)

                // 扫描之后、确认之前，桌面端新建了一个 session。
                write(root, "sessions/\(bucket)/session_new0001/state.json",
                      state(cwd: "/w/again", updatedAt: nowMs))

                if let plan {
                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.ws.revalidate.skipped", outcome.skippedWorkspaceCount == 1)
                    check("Cleanup.ws.revalidate.notRemoved", outcome.removedWorkspaceCount == 0)
                    check("Cleanup.ws.revalidate.catalogUntouched",
                          readText(root, "projects.json") == original)
                    check("Cleanup.ws.revalidate.bucketKept", exists(root, "sessions/\(bucket)"))
                }
            }

            // projects.json 损坏：扫描只报 issue，apply 不覆盖文件。
            do {
                let root = makeRoot("wsbad")
                write(root, "projects.json", "{not json")
                try? fm.createDirectory(at: root.appendingPathComponent("sessions"), withIntermediateDirectories: true)

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult {
                    try await cleanup.scan(now: now, policy: RetentionPolicy())
                }.value
                check("Cleanup.ws.badCatalog.issue", plan?.workspaceCatalogIssue != nil)
                check("Cleanup.ws.badCatalog.noRemoval", plan?.workspaceRemovalCount == 0)
                if let plan {
                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.ws.badCatalog.outcomeIssue", outcome.workspaceCatalogIssue != nil)
                    check("Cleanup.ws.badCatalog.untouched", readText(root, "projects.json") == "{not json")
                    check("Cleanup.ws.badCatalog.noBackup", anyBackupFiles(root).isEmpty)
                }
            }

            // projects.json 的 schema_version 高于支持版本：整轮跳过，文件原样保留。
            do {
                let root = makeRoot("wsfuture")
                let bucket = "wm_future_111111111111"
                let original = "{\"schema_version\":3,\"projects\":{\"\(bucket)\":{\"root\":\"/w/future\",\"name\":\"future\",\"kind\":\"managed\",\"created_at\":\"a\",\"last_opened_at\":\"b\"}},\"deleted_project_ids\":[]}"
                write(root, "projects.json", original)
                try? fm.createDirectory(at: root.appendingPathComponent("sessions"), withIntermediateDirectories: true)

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult {
                    try await cleanup.scan(now: now, policy: RetentionPolicy(keepCount: 0, retentionDays: 0))
                }.value
                check("Cleanup.ws.futureSchema.issue",
                      plan?.workspaceCatalogIssue?.contains("不是支持的 2") == true)
                check("Cleanup.ws.futureSchema.noRemoval", plan?.workspaceRemovalCount == 0)
                if let plan {
                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.ws.futureSchema.outcomeIssue", outcome.workspaceCatalogIssue != nil)
                    check("Cleanup.ws.futureSchema.untouched", readText(root, "projects.json") == original)
                }

                // deleted_project_ids 形状不对同样只报 issue，不尝试写入。
                let malformed = "{\"schema_version\":2,\"projects\":{},\"deleted_project_ids\":\"oops\"}"
                write(root, "projects.json", malformed)
                let badPlan = syncResult {
                    try await cleanup.scan(now: now, policy: RetentionPolicy(keepCount: 0, retentionDays: 0))
                }.value
                check("Cleanup.ws.badTombstones.issue", badPlan?.workspaceCatalogIssue != nil)
                check("Cleanup.ws.badTombstones.untouched", readText(root, "projects.json") == malformed)

                // schema v1 没有定义过 projects 形状：不猜语义，整轮跳过。
                let legacyShape = "{\"schema_version\":1,\"projects\":{},\"deleted_project_ids\":[]}"
                write(root, "projects.json", legacyShape)
                let legacyPlan = syncResult {
                    try await cleanup.scan(now: now, policy: RetentionPolicy(keepCount: 0, retentionDays: 0))
                }.value
                check("Cleanup.ws.schemaV1.issue", legacyPlan?.workspaceCatalogIssue != nil)
                check("Cleanup.ws.schemaV1.untouched", readText(root, "projects.json") == legacyShape)
            }

            // additional_dirs 里仍有 session 时不得判空：宁可少删，也不误注销项目。
            do {
                let root = makeRoot("wsadditional")
                let project = "wm_empty_111111111111"
                let extraBucket = "wd_extra_222222222222"
                let extraDir = root.appendingPathComponent("extra", isDirectory: true)
                let original = """
                {"schema_version":2,"projects":{"\(project)":{"root":"/w/primary","name":"empty","kind":"managed","created_at":"a","last_opened_at":"b","additional_dirs":["\(extraDir.path)"]}},"deleted_project_ids":[]}
                """
                write(root, "projects.json", original)
                write(root, "sessions/\(extraBucket)/session_live0/state.json",
                      state(cwd: extraDir.path, updatedAt: nowMs - 60_000))

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult {
                    try await cleanup.scan(now: now, policy: RetentionPolicy(keepCount: 1, retentionDays: 7))
                }.value
                check("Cleanup.ws.additionalDirs.notRemoved", plan?.workspaceRemovalCount == 0)
                check("Cleanup.ws.additionalDirs.sessionKept", plan?.deletionCount == 0)
                if let plan {
                    _ = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.ws.additionalDirs.untouched", readText(root, "projects.json") == original)
                    check("Cleanup.ws.additionalDirs.noBackup", anyBackupFiles(root).isEmpty)
                }
            }

            // additional_dirs 全空：项目照常注销，但附加目录的 bucket id 不得进墓碑。
            do {
                let root = makeRoot("wsextraempty")
                let project = "wm_empty_111111111111"
                let extraBucket = "wd_extra_222222222222"
                let extraDir = root.appendingPathComponent("extra", isDirectory: true)
                let original = """
                {"schema_version":2,"projects":{"\(project)":{"root":"/w/primary","name":"empty","kind":"managed","created_at":"a","last_opened_at":"b","additional_dirs":["\(extraDir.path)"]}},"deleted_project_ids":[]}
                """
                write(root, "projects.json", original)
                try? fm.createDirectory(at: root.appendingPathComponent("sessions"), withIntermediateDirectories: true)
                // 附加目录在 index 里留有 bucket（目录已不存在）：它只该影响判空，不该被墓碑。
                let indexLine = "{\"sessionId\":\"session_x\",\"sessionDir\":\"\(root.path)/sessions/\(extraBucket)/session_x\",\"workDir\":\"\(extraDir.path)\"}"
                write(root, "session_index.jsonl", indexLine + "\n")

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult {
                    try await cleanup.scan(now: now, policy: RetentionPolicy(keepCount: 0, retentionDays: 0))
                }.value
                check("Cleanup.ws.extraEmpty.removed", plan?.workspaceRemovalCount == 1)
                check("Cleanup.ws.extraEmpty.aliasExcludesAdditional",
                      plan?.workspaceRemovals.first?.aliasIds.contains(extraBucket) == false)
                if let plan {
                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    let data = try? Data(contentsOf: root.appendingPathComponent("projects.json"))
                    let json = data.flatMap {
                        (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any]
                    }
                    let tombstones = json?["deleted_project_ids"] as? [String] ?? []
                    check("Cleanup.ws.extraEmpty.tombstoned", tombstones == [project])
                    check("Cleanup.ws.extraEmpty.additionalNotTombstoned", !tombstones.contains(extraBucket))
                    check("Cleanup.ws.extraEmpty.applied", outcome.removedWorkspaceCount == 1)
                }
            }

            // 无改动 → 不写文件、不留备份、不删任何东西。
            do {
                let root = makeRoot("nochange")
                let bucket = "wd_one_111111111111"
                write(root, "sessions/\(bucket)/session_live1/state.json",
                      state(cwd: "/w/one", updatedAt: nowMs - 3_600_000))
                write(root, "server/events/__global__.jsonl", "{}\n")
                write(root, "server/events/session_live1.jsonl", "{}\n")
                let indexLine = "{\"sessionId\":\"session_live1\",\"sessionDir\":\"\(root.path)/sessions/\(bucket)/session_live1\"}"
                let indexText = indexLine + "\n" + "{\"sessionId\":\"session_tomb\",\"deleted\":true}\n"
                write(root, "session_index.jsonl", indexText)
                let ledgerText = "{\"sessions\":[{\"id\":\"session_live1\",\"touchedAt\":1}]}"
                write(root, "file-history/\(bucket)", ledgerText)

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult { try await cleanup.scan(now: now, policy: RetentionPolicy()) }.value
                check("Cleanup.noChange.planEmpty", plan?.deletionCount == 0 && plan?.totalSessionCount == 1)
                check("Cleanup.noChange.noOrphans", plan?.orphanEventJournals.isEmpty == true)
                check("Cleanup.noChange.noZombies", plan?.fileHistoryZombieIds.isEmpty == true)

                if let plan {
                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.noChange.outcomeZero",
                          outcome.deletedSessionCount == 0 && outcome.deletedEventJournalCount == 0
                              && outcome.reclaimedBytes == 0 && outcome.indexRecordsRemoved == 0
                              && outcome.fileHistoryIdsRemoved == 0 && outcome.failures.isEmpty)
                    check("Cleanup.noChange.indexUntouched", readText(root, "session_index.jsonl") == indexText)
                    check("Cleanup.noChange.noBackup", anyBackupFiles(root).isEmpty)
                    check("Cleanup.noChange.ledgerUntouched", readText(root, "file-history/\(bucket)") == ledgerText)
                    check("Cleanup.noChange.keptSession", exists(root, "sessions/\(bucket)/session_live1"))
                    check("Cleanup.noChange.keptJournal", exists(root, "server/events/session_live1.jsonl"))
                }
            }

            // 附件仓库：无主 blob 回收 + 索引修剪 + 30 分钟保护 + 被删会话的引用不算主人。
            do {
                let root = makeRoot("attachments")
                let bucket = "wd_att_111111111111"
                let recentRef = "f_11111111-1111-4111-8111-111111111111"
                let orphan = "f_22222222-2222-4222-8222-222222222222"
                let fresh = "f_33333333-3333-4333-8333-333333333333"
                let doomedRef = "f_44444444-4444-4444-8444-444444444444"

                write(root, "sessions/\(bucket)/session_recent1/state.json",
                      state(cwd: "/w/att", updatedAt: nowMs - 60_000))
                write(root, "sessions/\(bucket)/session_recent1/agents/main/wire.jsonl",
                      "{\"type\":\"message\",\"file\":\"\(recentRef)\"}\n")
                write(root, "sessions/\(bucket)/session_old0001/state.json",
                      state(cwd: "/w/att", updatedAt: nowMs - 30 * dayMs))
                write(root, "sessions/\(bucket)/session_old0001/agents/main/wire.jsonl",
                      "{\"type\":\"message\",\"file\":\"\(doomedRef)\"}\n")

                writeBytes(root, "files/\(recentRef)", 100)
                writeBytes(root, "files/\(orphan)", 200)
                writeBytes(root, "files/\(fresh)", 300)
                writeBytes(root, "files/\(doomedRef)", 400)

                let iso = ISO8601DateFormatter()
                iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let oldStamp = "2020-01-01T00:00:00.000Z"
                let freshStamp = iso.string(from: Date(timeIntervalSince1970: Double(nowMs - 60_000) / 1000))
                let indexFiles = [
                    "{\"id\":\"\(recentRef)\",\"name\":\"screenshot.png\",\"media_type\":\"image/png\",\"size\":100,\"created_at\":\"\(oldStamp)\"}",
                    "{\"id\":\"\(orphan)\",\"name\":\"image.png\",\"media_type\":\"image/png\",\"size\":200,\"created_at\":\"\(oldStamp)\"}",
                    "{\"id\":\"\(fresh)\",\"name\":\"shot.png\",\"media_type\":\"image/png\",\"size\":300,\"created_at\":\"\(freshStamp)\"}",
                    "{\"id\":\"\(doomedRef)\",\"name\":\"IMG_0001.heic\",\"media_type\":\"image/heic\",\"size\":400,\"created_at\":\"\(oldStamp)\"}",
                ]
                let originalAttachmentIndex = "{\"version\":1,\"extra_field\":\"keep\",\"files\":["
                    + indexFiles.joined(separator: ",") + "]}"
                write(root, "file/index.json", originalAttachmentIndex)
                write(root, "projects.json", "{\"schema_version\":2,\"projects\":{},\"deleted_project_ids\":[]}")

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let policy = RetentionPolicy(keepCount: 1, retentionDays: 7)
                let plan = syncResult { try await cleanup.scan(now: now, policy: policy) }.value
                check("Cleanup.att.scanSucceeded", plan != nil)
                if let plan {
                    check("Cleanup.att.issueNil", plan.attachmentIssue == nil)
                    check("Cleanup.att.totals",
                          plan.attachmentTotalCount == 4 && plan.attachmentTotalBytes == 1000)
                    // 排序按 id 字典序；fresh 在 30 分钟保护内，recent 的引用来自存活会话。
                    check("Cleanup.att.deletions", plan.attachmentDeletions.map(\.id) == [orphan, doomedRef])
                    check("Cleanup.att.reclaimable", plan.reclaimableAttachmentBytes == 600)
                    check("Cleanup.att.nameFromIndex",
                          plan.attachmentDeletions.first?.name == "image.png")
                    check("Cleanup.att.sessionDeletion", plan.deletionItems.map(\.record.id) == ["session_old0001"])

                    // 桌面端运行中：附件阶段整体跳过，blob 与索引都不动。
                    let skipped = sync {
                        await cleanup.apply(plan: plan, now: now, allowAttachmentCleanup: false)
                    }
                    check("Cleanup.att.skipFlag", skipped.attachmentActionsSkipped)
                    check("Cleanup.att.skipNothingDeleted",
                          skipped.deletedAttachmentCount == 0 && skipped.attachmentIndexRecordsRemoved == 0)
                    check("Cleanup.att.skipBlobsKept",
                          exists(root, "files/\(orphan)") && exists(root, "files/\(doomedRef)"))
                    check("Cleanup.att.skipIndexUntouched",
                          readText(root, "file/index.json") == originalAttachmentIndex)

                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.att.failuresEmpty", outcome.failures.isEmpty)
                    check("Cleanup.att.deleted", outcome.deletedAttachmentCount == 2)
                    check("Cleanup.att.reclaimed", outcome.reclaimedAttachmentBytes == 600)
                    check("Cleanup.att.indexRemoved", outcome.attachmentIndexRecordsRemoved == 2)
                    check("Cleanup.att.notSkipped", !outcome.attachmentActionsSkipped)
                    check("Cleanup.att.orphanGone", !exists(root, "files/\(orphan)"))
                    check("Cleanup.att.doomedRefGone", !exists(root, "files/\(doomedRef)"))
                    check("Cleanup.att.referencedKept", exists(root, "files/\(recentRef)"))
                    check("Cleanup.att.freshKept", exists(root, "files/\(fresh)"))

                    let indexText = readText(root, "file/index.json") ?? ""
                    let indexJSON = (try? JSONSerialization.jsonObject(with: Data(indexText.utf8))) as? [String: Any]
                    let remaining = (indexJSON?["files"] as? [[String: Any]])?.compactMap { $0["id"] as? String }
                    check("Cleanup.att.indexKeptReferenced",
                          Set(remaining ?? []) == [recentRef, fresh])
                    check("Cleanup.att.indexPreserved",
                          (indexJSON?["version"] as? Int) == 1 && (indexJSON?["extra_field"] as? String) == "keep")
                    check("Cleanup.att.noBackup", anyBackupFiles(root).isEmpty)
                    check("Cleanup.att.indexTmpRemoved", !exists(root, "file/index.json.tmp"))
                }
            }

            // 附件索引缺失 / 损坏：整轮跳过附件阶段，blob 与索引原样不动。
            do {
                let root = makeRoot("attachbad")
                let bucket = "wd_attbad_111111111111"
                let blob = "f_dddddddd-dddd-4ddd-8ddd-dddddddddddd"
                write(root, "sessions/\(bucket)/session_live1/state.json",
                      state(cwd: "/w/bad", updatedAt: nowMs - 60_000))
                writeBytes(root, "files/\(blob)", 64)
                write(root, "file/index.json", "{not json")

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult { try await cleanup.scan(now: now, policy: RetentionPolicy()) }.value
                check("Cleanup.att.badIndex.issue", plan?.attachmentIssue != nil)
                check("Cleanup.att.badIndex.noDeletions", plan?.attachmentDeletions.isEmpty == true)
                check("Cleanup.att.badIndex.totals",
                      plan?.attachmentTotalCount == 1 && plan?.attachmentTotalBytes == 64)
                if let plan {
                    let outcome = sync { await cleanup.apply(plan: plan, now: now) }
                    check("Cleanup.att.badIndex.outcomeIssue", outcome.attachmentIssue != nil)
                    check("Cleanup.att.badIndex.nothingDeleted", outcome.deletedAttachmentCount == 0)
                    check("Cleanup.att.badIndex.indexUntouched", readText(root, "file/index.json") == "{not json")
                    check("Cleanup.att.badIndex.blobKept", exists(root, "files/\(blob)"))
                }
            }

            // 索引缺失（只有 files/）：同样整轮跳过，不凭目录内容瞎删。
            do {
                let root = makeRoot("attachnoindex")
                let bucket = "wd_attnoidx_111111111111"
                write(root, "sessions/\(bucket)/session_live1/state.json",
                      state(cwd: "/w/noidx", updatedAt: nowMs - 60_000))
                writeBytes(root, "files/f_eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee", 16)

                let cleanup = SessionCleanup(kimiCodeHome: root)
                let plan = syncResult { try await cleanup.scan(now: now, policy: RetentionPolicy()) }.value
                check("Cleanup.att.noIndex.issue", plan?.attachmentIssue?.contains("未找到") == true)
                check("Cleanup.att.noIndex.noDeletions", plan?.attachmentDeletions.isEmpty == true)
            }

            // sessions 根目录不存在：抛出的错误能被调用方区分出来。
            do {
                let root = makeRoot("missing")
                try? fm.createDirectory(at: root, withIntermediateDirectories: true)
                let cleanup = SessionCleanup(kimiCodeHome: root.appendingPathComponent("nope", isDirectory: true))
                let result = syncResult { try await cleanup.scan(now: now, policy: RetentionPolicy()) }
                var missingPath: String?
                if case .failure(let error) = result,
                   let cleanupError = error as? SessionCleanupError,
                   case .sessionsRootMissing(let path) = cleanupError {
                    missingPath = path
                }
                check("Cleanup.missingRoot.distinguishable", missingPath?.hasSuffix("/nope/sessions") == true)
                check("Cleanup.missingRoot.noPlan", result.value == nil)
                check("Cleanup.missingRoot.message",
                      missingPath.map { SessionCleanupError.sessionsRootMissing($0).message.contains($0) } == true)
            }
        }

    }

    // MARK: - 清理的菜单项与偏好默认值
    static func section38(_ support: SelfCheckSupport) {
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
            let items = StatusBarPresenter.renderMenu(.init(), now: now)
            let titles = items.map(\.title)
            let refreshIdx = titles.firstIndex(of: "立即刷新")
            let cleanupIdx = titles.firstIndex(of: "清理 session 文件…")
            let quitIdx = titles.firstIndex(of: "退出")
            let cleanupItem = items.first { $0.title == "清理 session 文件…" }

            check("Menu.cleanup.exists", cleanupIdx != nil)
            check("Menu.cleanup.afterRefresh", (refreshIdx ?? -1) < (cleanupIdx ?? -1))
            check("Menu.cleanup.beforeQuit", (cleanupIdx ?? Int.max) < (quitIdx ?? Int.min))
            check("Menu.cleanup.enabled", cleanupItem?.enabled == true)
            check("Menu.cleanup.noKeyEquivalent", cleanupItem?.key.isEmpty == true)
            check("Menu.cleanup.action", cleanupItem?.action == .cleanupSessions)
            // 独立成组：前后各一条分隔线。
            let beforeIsSeparator = cleanupIdx.map {
                $0 > 0 && items[$0 - 1].title.isEmpty && items[$0 - 1].action == nil && items[$0 - 1].submenu == nil
            } ?? false
            let afterIsSeparator = cleanupIdx.map {
                $0 + 1 < items.count && items[$0 + 1].title.isEmpty
                    && items[$0 + 1].action == nil && items[$0 + 1].submenu == nil
            } ?? false
            check("Menu.cleanup.ownGroup", beforeIsSeparator && afterIsSeparator)
            // 每次打开菜单都重建：不依赖任何状态（空 Inputs 下也在）。
            check("Menu.cleanup.stateIndependent",
                  StatusBarPresenter.renderMenu(.init(configMissing: true), now: now)
                      .map(\.title).contains("清理 session 文件…"))
        }

        do {
            let suiteName = "kimi-companion-selfcheck-\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suiteName) else {
                check("Settings.cleanup.suiteAvailable", false)
                return
            }
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let store = SettingsStore(defaults: defaults)
            check("Settings.cleanup.defaults", store.cleanupKeepCount == 3 && store.cleanupRetentionDays == 7)
            check("Settings.cleanup.defaultConstants",
                  SettingsStore.defaultCleanupKeepCount == 3 && SettingsStore.defaultCleanupRetentionDays == 7)
            check("Settings.cleanup.noWriteOnInit",
                  defaults.object(forKey: SettingsStore.cleanupKeepCountKey) == nil
                      && defaults.object(forKey: SettingsStore.cleanupRetentionDaysKey) == nil)

            store.cleanupKeepCount = 5
            store.cleanupRetentionDays = 30
            check("Settings.cleanup.persistsKeepCount", defaults.integer(forKey: SettingsStore.cleanupKeepCountKey) == 5)
            check("Settings.cleanup.persistsRetentionDays",
                  defaults.object(forKey: SettingsStore.cleanupRetentionDaysKey) as? Int == 30)

            let restored = SettingsStore(defaults: defaults)
            check("Settings.cleanup.restores", restored.cleanupKeepCount == 5 && restored.cleanupRetentionDays == 30)

            // 0 是保留天数的合法值（不限天数），必须与「从未设置」区分开。
            store.cleanupRetentionDays = 0
            check("Settings.cleanup.persistsUnlimitedDays",
                  defaults.object(forKey: SettingsStore.cleanupRetentionDaysKey) as? Int == 0)
            check("Settings.cleanup.restoresUnlimitedDays",
                  SettingsStore(defaults: defaults).cleanupRetentionDays == 0)

            // 0 是 Keep Count 的合法值，必须与「从未设置」区分开（不能回退到默认 3）。
            defaults.set(0, forKey: SettingsStore.cleanupKeepCountKey)
            let zeroKeep = SettingsStore(defaults: defaults)
            check("Settings.cleanup.persistsZeroKeep", zeroKeep.cleanupKeepCount == 0)

            defaults.set(999, forKey: SettingsStore.cleanupKeepCountKey)
            defaults.set(-3, forKey: SettingsStore.cleanupRetentionDaysKey)
            let clamped = SettingsStore(defaults: defaults)
            check("Settings.cleanup.clampsHigh", clamped.cleanupKeepCount == 10)
            check("Settings.cleanup.clampsLow", clamped.cleanupRetentionDays == 0)
            check("Settings.cleanup.clampHelpers",
                  SettingsStore.clampKeepCount(-5) == 0 && SettingsStore.clampKeepCount(999) == 10
                      && SettingsStore.clampRetentionDays(-1) == 0 && SettingsStore.clampRetentionDays(999) == 30)
            check("Settings.cleanup.retentionSnapsToOptions",
                  SettingsStore.clampRetentionDays(0) == 0 && SettingsStore.clampRetentionDays(4) == 3
                      && SettingsStore.clampRetentionDays(6) == 5 && SettingsStore.clampRetentionDays(8) == 7
                      && SettingsStore.clampRetentionDays(20) == 30)
            check("Settings.cleanup.options",
                  SettingsStore.cleanupKeepCountRange == 0...10
                      && SettingsStore.cleanupRetentionDaysOptions == [0, 3, 5, 7, 30])

            // 存量菜单栏 provider 值：未知 → 一次性自愈写回，键从未存在时不写盘；
            // 已启用的 `opencode-go` 原样保留。
            defaults.set("opencode-go", forKey: SettingsStore.providerKey)
            let keptOpencode = SettingsStore(defaults: defaults, fallbackProvider: .kimi)
            check("Settings.provider.opencodeRestored", keptOpencode.selectedProvider == .opencodeGo)
            check("Settings.provider.opencodeNotHealed",
                  defaults.string(forKey: SettingsStore.providerKey) == "opencode-go")

            defaults.set("zenmux", forKey: SettingsStore.providerKey)
            let healedUnknown = SettingsStore(defaults: defaults, fallbackProvider: .deepseek)
            check("Settings.provider.unknownFallsBack", healedUnknown.selectedProvider == .deepseek)
            check("Settings.provider.unknownHealsStored",
                  defaults.string(forKey: SettingsStore.providerKey) == "deepseek")

            defaults.set("deepseek", forKey: SettingsStore.providerKey)
            check("Settings.provider.validRestored",
                  SettingsStore(defaults: defaults).selectedProvider == .deepseek)

            defaults.removeObject(forKey: SettingsStore.providerKey)
            _ = SettingsStore(defaults: defaults)
            check("Settings.provider.noWriteWhenAbsent",
                  defaults.object(forKey: SettingsStore.providerKey) == nil)

            // 「自动」开关：默认关闭、键不存在时不写盘、持久化可恢复（ADR-0013）。
            defaults.removeObject(forKey: SettingsStore.autoKey)
            let fresh = SettingsStore(defaults: defaults)
            check("Settings.auto.defaultOff", fresh.autoEnabled == false)
            check("Settings.auto.noWriteOnInit", defaults.object(forKey: SettingsStore.autoKey) == nil)
            fresh.autoEnabled = true
            check("Settings.auto.persists", defaults.bool(forKey: SettingsStore.autoKey))
            check("Settings.auto.restores", SettingsStore(defaults: defaults).autoEnabled)
            fresh.autoEnabled = false
            check("Settings.auto.persistsOff", defaults.bool(forKey: SettingsStore.autoKey) == false)
            // 自动开关与显式选择正交：开关不改写 selectedProvider 键。
            check("Settings.auto.keepsExplicitProvider", defaults.string(forKey: SettingsStore.providerKey) == nil)

            // Provider 停用开关（ADR-0020）：默认全启用、键不存在不写盘、持久化可恢复。
            defaults.removeObject(forKey: SettingsStore.disabledProvidersKey)
            let toggleStore = SettingsStore(defaults: defaults)
            check("Settings.providers.defaultAllEnabled",
                  toggleStore.enabledProviders == ProviderID.supported)
            check("Settings.providers.defaultNotPersisted",
                  defaults.object(forKey: SettingsStore.disabledProvidersKey) == nil)

            toggleStore.setEnabled(false, for: .opencodeGo)
            toggleStore.setEnabled(false, for: .deepseek)
            check("Settings.providers.enabledOrder",
                  toggleStore.enabledProviders == [.commandCode, .kimi])
            check("Settings.providers.isEnabled",
                  toggleStore.isEnabled(.kimi) && !toggleStore.isEnabled(.deepseek))
            check("Settings.providers.persistSorted",
                  defaults.stringArray(forKey: SettingsStore.disabledProvidersKey)
                  == ["deepseek", "opencode-go"])
            check("Settings.providers.restores",
                  SettingsStore(defaults: defaults).disabledProviders == [.deepseek, .opencodeGo])
            toggleStore.setEnabled(true, for: .deepseek)
            check("Settings.providers.reenable",
                  toggleStore.isEnabled(.deepseek) && !toggleStore.isEnabled(.opencodeGo))

            // 非法 rawValue 读取时忽略，但初始化不自愈写盘（沿用既有纪律）。
            defaults.set(["zenmux", "deepseek"], forKey: SettingsStore.disabledProvidersKey)
            let dirtyToggle = SettingsStore(defaults: defaults)
            check("Settings.providers.ignoresUnknown", dirtyToggle.disabledProviders == [.deepseek])
            check("Settings.providers.noHealOnInit",
                  defaults.stringArray(forKey: SettingsStore.disabledProvidersKey)
                  == ["zenmux", "deepseek"])

            // CommandCode 本地代理开关默认关闭、键不存在不写盘、可持久化（ADR-0021）。
            defaults.removeObject(forKey: SettingsStore.commandCodeProxyEnabledKey)
            defaults.removeObject(forKey: SettingsStore.commandCodeProxyUpstreamKey)
            let freshProxy = SettingsStore(defaults: defaults)
            check("Settings.proxy.defaultOff", freshProxy.commandCodeProxyEnabled == false)
            check("Settings.proxy.noWriteOnInit",
                  defaults.object(forKey: SettingsStore.commandCodeProxyEnabledKey) == nil
                      && defaults.object(forKey: SettingsStore.commandCodeProxyUpstreamKey) == nil)
            check("Settings.proxy.upstreamNilByDefault", freshProxy.commandCodeProxyUpstreamBaseURL == nil)
            freshProxy.commandCodeProxyEnabled = true
            freshProxy.commandCodeProxyUpstreamBaseURL = "https://api.commandcode.ai/provider/v1"
            check("Settings.proxy.persistsEnabled", defaults.bool(forKey: SettingsStore.commandCodeProxyEnabledKey))
            let restoredProxy = SettingsStore(defaults: defaults)
            check("Settings.proxy.restores",
                  restoredProxy.commandCodeProxyEnabled
                      && restoredProxy.commandCodeProxyUpstreamBaseURL == "https://api.commandcode.ai/provider/v1")
            restoredProxy.commandCodeProxyUpstreamBaseURL = nil
            check("Settings.proxy.clearsUpstream",
                  defaults.object(forKey: SettingsStore.commandCodeProxyUpstreamKey) == nil)

            // 配额抓取 / 代理转发的代理上游解析：关闭 → nil；开启无记录 → 官方默认；开启有记录 → 记录值。
            defaults.set(false, forKey: SettingsStore.commandCodeProxyEnabledKey)
            defaults.set("https://custom.example/provider/v1", forKey: SettingsStore.commandCodeProxyUpstreamKey)
            check("Settings.proxy.overrideDisabledNil",
                  SettingsStore.commandCodeUpstreamOverride(in: defaults) == nil)
            defaults.set(true, forKey: SettingsStore.commandCodeProxyEnabledKey)
            check("Settings.proxy.overrideUsesStored",
                  SettingsStore.commandCodeUpstreamOverride(in: defaults)
                  == "https://custom.example/provider/v1")
            defaults.removeObject(forKey: SettingsStore.commandCodeProxyUpstreamKey)
            check("Settings.proxy.overrideFallsBackDefault",
                  SettingsStore.commandCodeUpstreamOverride(in: defaults)
                  == CommandCodeProxyConfigurator.defaultUpstreamBaseURL)
            defaults.set("   ", forKey: SettingsStore.commandCodeProxyUpstreamKey)
            check("Settings.proxy.overrideBlankFallsBackDefault",
                  SettingsStore.commandCodeUpstreamOverride(in: defaults)
                  == CommandCodeProxyConfigurator.defaultUpstreamBaseURL)
        }

    }

    // MARK: - LogoCatalog / 落地资源
    static func section39(_ support: SelfCheckSupport) {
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
            let repoRoot = FileManager.default.currentDirectoryPath
            let needed: [(ProviderID, String)] = [
                (.deepseek, "Resources/provider_deepseek@2x.png"),
                (.deepseek, "Resources/provider_deepseek@3x.png"),
                (.opencodeGo, "Resources/provider_opencode_go@2x.png"),
                (.opencodeGo, "Resources/provider_opencode_go@3x.png"),
                (.kimi, "Resources/provider_kimi@2x.png"),
                (.kimi, "Resources/provider_kimi@3x.png"),
            ]
            let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            for (pid, name) in needed {
                let url = URL(fileURLWithPath: "\(repoRoot)/\(name)")
                guard let data = try? Data(contentsOf: url), data.count >= 8 else {
                    check("Logo.present.\(pid.rawValue).\(name)", false)
                    continue
                }
                check("Logo.signature.\(name)", [UInt8](data.prefix(8)) == png)
                let img = NSImage(contentsOf: url)
                check("Logo.nsimage.\(name)", img != nil)
                if let img {
                    img.setValue(true, forKey: "template")
                    // 注意：NSImage 的 KVC key 是 'template' 而不是 'isTemplate'（ObjC property 名）。
                    check("Logo.template.\(name)", img.isTemplate)
                }
            }
            // 未匹配 provider → nil（宁可只显示文字，也不借用别家 logo）。
            check("Logo.baseName.deepseek", LogoCatalog.assetBaseName(for: .deepseek) == "provider_deepseek")
            check("Logo.baseName.opencodeGo", LogoCatalog.assetBaseName(for: .opencodeGo) == "provider_opencode_go")
            check("Logo.baseName.kimi", LogoCatalog.assetBaseName(for: .kimi) == "provider_kimi")
            check("Logo.baseName.unknownNil", LogoCatalog.assetBaseName(for: .unknown) == nil)
            check("Logo.image.unknownNil", LogoCatalog.image(for: .unknown) == nil)
            // 每个受支持 provider 都必须有落地 logo（含 Kimi）—— 缺一个就会在菜单栏退化成纯文字。
            // 每个受支持 provider 都必须有落地 logo —— 缺一个就会在菜单栏退化成纯文字。
            check("Logo.baseName.allSupported",
                  ProviderID.supported.allSatisfy { LogoCatalog.assetBaseName(for: $0) != nil })
            // CommandCode 的 logo 由 `Tools/make-provider-logo.swift` 从官方 favicon 提取白线生成。
            check("Logo.baseName.commandCode",
                  LogoCatalog.assetBaseName(for: .commandCode) == "provider_commandcode")
            // CommandCode 的 logo 必须是「白色线条 + 透明底」：直接拷官方 favicon 会是
            // 不透明圆角方块，template 渲染下糊成实心矩形。
            let logoPath = FileManager.default.currentDirectoryPath + "/Resources/provider_commandcode@2x.png"
            if let img = NSImage(contentsOfFile: logoPath),
               let rep = NSBitmapImageRep(data: img.tiffRepresentation!) {
                check("Logo.commandCode.size", rep.pixelsWide == 32 && rep.pixelsHigh == 32)
                // 四角必须透明（没有底色方块）。
                let corners = [(0, 0), (31, 0), (0, 31), (31, 31)]
                check("Logo.commandCode.cornersTransparent",
                      corners.allSatisfy { rep.colorAt(x: $0.0, y: $0.1)?.alphaComponent ?? 1 < 0.1 })
                var opaquePixels = 0
                for y in 0..<rep.pixelsHigh {
                    for x in 0..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 {
                        opaquePixels += 1
                    }
                }
                // 线条应占约三成面积：太少 = 提取失败，太多 = 底色没去掉。
                let ratio = Double(opaquePixels) / Double(rep.pixelsWide * rep.pixelsHigh)
                check("Logo.commandCode.strokeRatio", ratio > 0.15 && ratio < 0.55)
            } else {
                check("Logo.commandCode.loadable", false)
            }

            // 无 Resources 的裸二进制（swift run）下不应崩，且未知 provider 仍为 nil。
            let availability = LogoCatalog.debugAssertsAvailable(bundle: .main)
            check("Logo.debugAsserts.keys", Set(availability.keys) == Set(ProviderID.allCases.map { String(describing: $0) }))
        }

    }

    // MARK: - CommandCode 本地代理（ADR-0021）：session 标识抽取与校验
    static func section40(_ support: SelfCheckSupport) {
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
            let identity = CommandCodeSessionIdentity.self
            check("Proxy.Identity.validAscii", identity.isValid("abc-123_XYZ"))
            check("Proxy.Identity.accept256", identity.isValid(String(repeating: "a", count: 256)))
            check("Proxy.Identity.rejectEmpty", !identity.isValid(""))
            check("Proxy.Identity.rejectNull", !identity.isValid("null") && !identity.isValid("undefined"))
            check("Proxy.Identity.rejectNonAscii", !identity.isValid("会话") && !identity.isValid("abc\n"))
            check("Proxy.Identity.rejectOver256", !identity.isValid(String(repeating: "a", count: 257)))

            let bothBody = Data(#"{"prompt_cache_key":"sess-abc","metadata":{"user_id":"anth-1"}}"#.utf8)
            check("Proxy.Identity.prefersPromptCacheKey",
                  identity.extractBodySessionID(from: bothBody) == "sess-abc")
            let metadataOnly = Data(#"{"metadata":{"user_id":"sess-anth"}}"#.utf8)
            check("Proxy.Identity.fallsBackMetadata",
                  identity.extractBodySessionID(from: metadataOnly) == "sess-anth")
            let invalidPrompt = Data(#"{"prompt_cache_key":"null","metadata":{"user_id":"ok"}}"#.utf8)
            check("Proxy.Identity.invalidPromptFallsBack",
                  identity.extractBodySessionID(from: invalidPrompt) == "ok")
            check("Proxy.Identity.missing", identity.extractBodySessionID(from: Data(#"{"model":"x"}"#.utf8)) == nil)
            check("Proxy.Identity.notObject", identity.extractBodySessionID(from: Data(#"[1,2]"#.utf8)) == nil)
            check("Proxy.Identity.notJSON", identity.extractBodySessionID(from: Data("not json".utf8)) == nil)

            check("Proxy.Inject.none",
                  identity.resolve(existingHeader: nil, body: Data(#"{}"#.utf8)) == .none)
            check("Proxy.Inject.fromBody",
                  identity.resolve(existingHeader: nil, body: bothBody) == .inject("sess-abc"))
            check("Proxy.Inject.emptyExisting",
                  identity.resolve(existingHeader: "", body: bothBody) == .inject("sess-abc"))
            check("Proxy.Inject.keepExisting",
                  identity.resolve(existingHeader: "manual-id", body: bothBody) == .keepExisting("manual-id"))
        }

    }

    // MARK: - CommandCode 本地代理（ADR-0021）：base_url 文本手术与配置托管
    static func section41(_ support: SelfCheckSupport) {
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
            let editor = CommandCodeBaseURLEditor.self
            let sample = """
            # top
            default_model = "CommandCode/deepseek/deepseek-v4.1-flash"

            [providers.CommandCode]
            type = "openai_responses"
            api_key = "sk-test"
            base_url = "https://api.commandcode.ai/provider/v1" # keep me

            [providers.Kimi]
            base_url = "https://api.moonshot.cn/v1"
            """
            check("Proxy.Editor.replaces",
                  editor.replacingBaseURL(in: sample, with: "http://127.0.0.1:48620/provider/v1")
                    == .success(sample.replacingOccurrences(
                        of: "https://api.commandcode.ai/provider/v1",
                        with: "http://127.0.0.1:48620/provider/v1"
                    )))
            check("Proxy.Editor.current",
                  editor.baseURL(in: sample) == .success("https://api.commandcode.ai/provider/v1"))

            let quotedSection = """
            [providers."CommandCode"]
            api_key = "sk-test"
            base_url = 'https://api.commandcode.ai/provider/v1'
            """
            check("Proxy.Editor.quotedSection",
                  editor.baseURL(in: quotedSection) == .success("https://api.commandcode.ai/provider/v1"))
            check("Proxy.Editor.singleQuoteReplace",
                  editor.replacingBaseURL(in: quotedSection, with: "http://127.0.0.1:48620/provider/v1")
                    == .success(quotedSection.replacingOccurrences(
                        of: "https://api.commandcode.ai/provider/v1",
                        with: "http://127.0.0.1:48620/provider/v1"
                    )))
            check("Proxy.Editor.missingSection",
                  editor.baseURL(in: "[providers.Kimi]\nbase_url = \"x\"\n") == .failure(.providerSectionMissing))
            check("Proxy.Editor.missingKey",
                  editor.baseURL(in: "[providers.CommandCode]\ntype = \"x\"\n") == .failure(.baseURLMissing))
            check("Proxy.Editor.unquotedValue",
                  editor.baseURL(in: "[providers.CommandCode]\nbase_url = 123\n") == .failure(.unsupportedValueShape))

            check("Proxy.Config.localBaseURL",
                  CommandCodeProxyConfigurator.localBaseURL(
                    forUpstream: "https://api.commandcode.ai/provider/v1", port: 48620
                  ) == "http://127.0.0.1:48620/provider/v1")
            check("Proxy.Config.localBaseURLTrimsSlash",
                  CommandCodeProxyConfigurator.localBaseURL(
                    forUpstream: "https://api.commandcode.ai/provider/v1/", port: 48620
                  ) == "http://127.0.0.1:48620/provider/v1")
            check("Proxy.Config.localBaseURLRejectsHTTP",
                  CommandCodeProxyConfigurator.localBaseURL(
                    forUpstream: "http://api.commandcode.ai/provider/v1", port: 48620
                  ) == nil)

            let fm = FileManager.default
            let dir = fm.temporaryDirectory
                .appendingPathComponent("kimi-companion-proxy-\(UUID().uuidString)", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: dir) }
            let file = dir.appendingPathComponent("config.toml")
            let upstream = "https://api.commandcode.ai/provider/v1"
            let local = "http://127.0.0.1:48620/provider/v1"
            let port: UInt16 = 48620
            let configurator = CommandCodeProxyConfigurator(configPath: file, port: port)

            try? Data(sample.utf8).write(to: file)
            let plan = configurator.planEnable(storedUpstream: nil)
            check("Proxy.Config.plan", plan == .success(.init(
                upstream: upstream, currentBaseURL: upstream, localBaseURL: local, needsRewrite: true
            )))
            let enableResult = plan.value.map { configurator.applyEnable($0) }
            check("Proxy.Config.enableResult",
                  enableResult == .success(.rewritten(upstream: upstream, newBaseURL: local)))
            let afterEnable = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            check("Proxy.Config.enableRewroteBaseURL",
                  CommandCodeBaseURLEditor.baseURL(in: afterEnable) == .success(local))
            check("Proxy.Config.enablePreservedRest",
                  afterEnable.contains("default_model = \"CommandCode/deepseek/deepseek-v4.1-flash\"")
                      && afterEnable.contains("base_url = \"https://api.moonshot.cn/v1\"")
                      && afterEnable.contains("# keep me"))
            check("Proxy.Config.noBackups",
                  ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() == ["config.toml"])
            check("Proxy.Config.alreadyLocalPlan",
                  configurator.planEnable(storedUpstream: upstream) == .success(.init(
                      upstream: upstream, currentBaseURL: local, localBaseURL: local, needsRewrite: false
                  )))
            check("Proxy.Config.disableRestores",
                  configurator.disable(storedUpstream: upstream) == .success(.restored(upstream: upstream)))
            let afterDisable = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            check("Proxy.Config.disableRestoredBaseURL",
                  CommandCodeBaseURLEditor.baseURL(in: afterDisable) == .success(upstream))
            check("Proxy.Config.disableAlreadyUpstream",
                  configurator.disable(storedUpstream: upstream) == .success(.alreadyUpstream(upstream: upstream)))

            let driftedText = "[providers.CommandCode]\nbase_url = \"https://custom.example/provider/v1\"\n"
            try? Data(driftedText.utf8).write(to: file)
            check("Proxy.Config.planDrift",
                  configurator.planEnable(storedUpstream: upstream) == .failure(.drifted(current: "https://custom.example/provider/v1")))
            check("Proxy.Config.disableLeftUntouched",
                  configurator.disable(storedUpstream: upstream)
                    == .success(.leftUntouched(current: "https://custom.example/provider/v1")))
            check("Proxy.Config.driftFileUntouched",
                  (try? String(contentsOf: file, encoding: .utf8)) == driftedText)

            let otherLocalText = "[providers.CommandCode]\nbase_url = \"http://127.0.0.1:48620/other\"\n"
            try? Data(otherLocalText.utf8).write(to: file)
            check("Proxy.Config.disableOtherLocalLeftUntouched",
                  configurator.disable(storedUpstream: upstream)
                    == .success(.leftUntouched(current: "http://127.0.0.1:48620/other")))
            check("Proxy.Config.otherLocalFileUntouched",
                  (try? String(contentsOf: file, encoding: .utf8)) == otherLocalText)

            let missingKeyText = "[providers.CommandCode]\ntype = \"openai_responses\"\n"
            try? Data(missingKeyText.utf8).write(to: file)
            check("Proxy.Config.planMissingKeyFails",
                  configurator.planEnable(storedUpstream: nil) == .failure(.edit(.baseURLMissing)))
            check("Proxy.Config.missingKeyFileUntouched",
                  (try? String(contentsOf: file, encoding: .utf8)) == missingKeyText)

            let missingFile = CommandCodeProxyConfigurator(
                configPath: dir.appendingPathComponent("gone.toml"), port: port
            )
            check("Proxy.Config.missingFileFails",
                  missingFile.planEnable(storedUpstream: nil) == .failure(.configMissing))
            check("Proxy.Config.messages",
                  [CommandCodeProxyConfigurator.Failure.configMissing,
                   .unreadable,
                   .edit(.providerSectionMissing),
                   .edit(.baseURLMissing),
                   .edit(.unsupportedValueShape),
                   .concurrentlyModified,
                   .writeFailed,
                   .unsupportedUpstream("http://x"),
                   .drifted(current: "https://x"),
                   .unexpectedLocalBaseURL("http://127.0.0.1:48620/provider/v1")]
                    .allSatisfy { !CommandCodeProxyConfigurator.message(for: $0).isEmpty })
        }

    }
}
