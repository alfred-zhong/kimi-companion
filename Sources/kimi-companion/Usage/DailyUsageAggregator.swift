import Foundation

/// 把 wire 事件流聚合成本地零点以来的**一份合并快照**。
///
/// 三种事件分工：
/// - `usage.record` 贡献 token 四项；
/// - `step.begin` 贡献请求次数；
/// - `step.end` 只贡献性能观测（输出速度 / 首字延迟），**不贡献 token 与请求次数**
///   —— 它的 `usage` 与 `usage.record` 是同一次调用的重复记录。
///
/// 不按 provider / model 区分：所有事件无条件求和（ADR-0006）。
public struct DailyUsageAggregator: Sendable {
    public init() {}

    public func aggregate(events: [UsageEvent], nowMs: Int64, todayStartMs: Int64) -> DailyUsageSnapshot {
        aggregate(events: events[...], nowMs: nowMs, todayStartMs: todayStartMs)
    }

    public func aggregate(events: ArraySlice<UsageEvent>, nowMs: Int64, todayStartMs: Int64) -> DailyUsageSnapshot {
        var today = TokenStats()
        var performances: [(tsMs: Int64, key: String, performance: StepPerformance)] = []

        for ev in events {
            // 今日计入：事件 time ≥ 本地零点。
            guard ev.tsMs >= todayStartMs else { continue }
            today += ev.stats

            if let performance = ev.performance, performance.isUsable {
                performances.append((ev.tsMs, ev.dedupeKey, performance))
            }
        }

        // 事件返回顺序未定义；按时间取最近 10 个，时间相同用去重键稳定排序。
        performances.sort {
            $0.tsMs != $1.tsMs ? $0.tsMs < $1.tsMs : $0.key < $1.key
        }
        let recent = RecentPerformance(
            samples: performances.suffix(RecentPerformance.sampleLimit).map(\.performance)
        )

        return DailyUsageSnapshot(
            today: today,
            recentPerformance: recent,
            capturedAt: Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000)
        )
    }
}
