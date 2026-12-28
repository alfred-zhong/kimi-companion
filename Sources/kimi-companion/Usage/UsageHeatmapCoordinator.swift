import Combine
import Foundation

/// **全量扫描**的协调者：独立于热力图窗口持有扫描任务，关窗不取消；
/// 同一时刻只允许一个扫描在飞（忙碌时重复触发直接忽略）。
///
/// 扫描器在后台只负责读日志算出「日期 → TokenStats」；合并 / 裁剪 / 写回在主线程经
/// 与 tick 共用的 `DailyUsageArchive` 完成，因此不存在扫描旧值盖掉 tick 新值的竞态。
/// 失败（目录缺失 / 不可读）保留存档不动，只把中文原因暴露给窗口。
public final class UsageHeatmapCoordinator: ObservableObject, @unchecked Sendable {
    public let archive: DailyUsageArchive
    private let scanner: any DailyHistoryScanning
    private let now: @Sendable () -> Date

    @Published public private(set) var isScanning = false
    /// 最近一次全量扫描失败的中文原因；再次扫描开始时清空。
    @Published public private(set) var lastScanFailure: String?

    public init(
        archive: DailyUsageArchive,
        scanner: any DailyHistoryScanning,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.archive = archive
        self.scanner = scanner
        self.now = now
    }

    /// 用户点「全量扫描」。同步先落忙碌态（后续点击被 `guard` 挡掉），扫描完成回主线程合并。
    public func scan() {
        guard !isScanning else { return }
        isScanning = true
        lastScanFailure = nil
        let scanner = self.scanner
        Task { [weak self] in
            // 扫描是阻塞式本地 I/O：必须脱离主线程（`Task {}` 在按钮回调里会继承主 actor）。
            let (days, failure) = await Task.detached(priority: .userInitiated) {
                await scanner.scan()
            }.value
            guard let self else { return }
            await self.finishScan(days: days, failure: failure)
        }
    }

    @MainActor
    private func finishScan(days: [String: TokenStats]?, failure: SnapshotError?) {
        defer { isScanning = false }
        if let failure {
            lastScanFailure = failure.menuText
            return
        }
        if let days {
            archive.merge(days, now: now())
        }
    }
}
