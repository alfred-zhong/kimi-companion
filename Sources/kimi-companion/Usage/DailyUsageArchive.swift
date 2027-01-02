import Combine
import Foundation

/// **每日用量存档**：本机偏好存储（UserDefaults 单键）里的「`yyyy-MM-dd` → 完整 TokenStats」。
///
/// 任何写入（tick 的今日用量 / 全量扫描结果）都按日**逐字段取较大值**合并，再裁剪到
/// **可见窗口**（更早的日期裁掉；空档移除键，不留空 JSON）。只增不减保证 session 被清理后
/// 已归档的日期不缩水。载荷损坏 / 无法解码时回退为空档，下一次写入重新填回。
///
/// 线程约定：所有读写都在主线程（tick 的 `MainActor.run` 与扫描完成回调）。
public final class DailyUsageArchive: ObservableObject, @unchecked Sendable {
    public static let defaultsKey = "dailyUsageHistory"

    /// 当前存档内容。只在内容真正变化时赋值（触发 `@Published` 通知）。
    @Published public private(set) var entries: [String: TokenStats]

    private let defaults: UserDefaults
    /// 可见窗口只随本机自然日变化；同一日内复用同一份键集合，避免每次 tick 重算 371 天。
    private var visibleCache: (dayKey: String, keys: Set<String>)?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let result = Self.load(from: defaults)
        self.entries = result.entries
        // 损坏 / 无法解码的载荷在建档时清掉键，不留坏 JSON；下一次写入重新填回。
        if result.wasCorrupt { defaults.removeObject(forKey: Self.defaultsKey) }
    }

    /// 重新从 UserDefaults 读取存档（打开热力图窗口时调用：期间可能被别的写入路径改过）。
    @discardableResult
    public func reload() -> Bool {
        let result = Self.load(from: defaults)
        if result.wasCorrupt { defaults.removeObject(forKey: Self.defaultsKey) }
        guard result.entries != entries else { return false }
        entries = result.entries
        return true
    }

    private static func load(from defaults: UserDefaults) -> (entries: [String: TokenStats], wasCorrupt: Bool) {
        guard let text = defaults.string(forKey: defaultsKey) else { return ([:], false) }
        guard let data = text.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: TokenStats].self, from: data)
        else {
            // 损坏 / 无法解码：回退空档，下一次写入重新填回。
            return ([:], true)
        }
        return (decoded.filter { !$0.value.isEmpty }, false)
    }

    /// 逐字段取较大值（输入、输出、缓存创建、缓存读取、请求次数各自 max）。
    public static func maxMerge(_ lhs: TokenStats, _ rhs: TokenStats) -> TokenStats {
        TokenStats(
            inputTokens: max(lhs.inputTokens, rhs.inputTokens),
            outputTokens: max(lhs.outputTokens, rhs.outputTokens),
            cacheCreationTokens: max(lhs.cacheCreationTokens, rhs.cacheCreationTokens),
            cacheReadTokens: max(lhs.cacheReadTokens, rhs.cacheReadTokens),
            requestCount: max(lhs.requestCount, rhs.requestCount)
        )
    }

    /// 把一个 tick 的今日用量并入存档（按统一 max 规则 + 裁剪）。
    @discardableResult
    public func recordToday(_ stats: TokenStats, now: Date) -> Bool {
        merge([UsageHeatmapModel.dayKey(now): stats], now: now)
    }

    /// 合并一批「日期 → 用量」（全量扫描结果 / 单日今日值），裁剪到可见窗口。
    /// 返回是否发生内容变化；内容未变时不写盘、不发布通知（但损坏载荷在读取时已清掉）。
    @discardableResult
    public func merge(_ incoming: [String: TokenStats], now: Date) -> Bool {
        let visible = visibleKeys(for: now)
        // Fast path：存档已在窗口内且新增只是逐字段不增大时，直接跳过整份字典重建与日期窗口运算。
        if entries.allSatisfy({ visible.contains($0.key) }) {
            var updated = entries
            var changed = false
            for (key, stats) in incoming where visible.contains(key) && !stats.isEmpty {
                let previous = updated[key] ?? TokenStats()
                let merged = Self.maxMerge(previous, stats)
                if merged != previous {
                    updated[key] = merged
                    changed = true
                }
            }
            guard changed else { return false }
            entries = updated
            persist(updated)
            return true
        }

        var merged: [String: TokenStats] = [:]
        for (key, stats) in entries where visible.contains(key) && !stats.isEmpty {
            merged[key] = stats
        }
        for (key, stats) in incoming where visible.contains(key) && !stats.isEmpty {
            merged[key] = Self.maxMerge(merged[key] ?? TokenStats(), stats)
        }
        guard merged != entries else { return false }
        entries = merged
        persist(merged)
        return true
    }

    private func visibleKeys(for now: Date) -> Set<String> {
        let today = UsageHeatmapModel.dayKey(now)
        if let visibleCache, visibleCache.dayKey == today {
            return visibleCache.keys
        }
        let keys = Set(UsageHeatmapModel.visibleKeys(now: now))
        visibleCache = (today, keys)
        return keys
    }

    private func persist(_ entries: [String: TokenStats]) {
        if entries.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(entries),
              let text = String(data: data, encoding: .utf8) else { return }
        defaults.set(text, forKey: Self.defaultsKey)
    }
}
