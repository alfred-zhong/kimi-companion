import Foundation

/// 用量热力图纯函数模型：本机时区自然日网格（53 周 × 7 天）、可见窗口、强度分档与文案。
/// 无 AppKit 依赖，`SelfCheck` 直接断言。
public enum UsageHeatmapModel {
    public static let weekCount = 53
    public static let rowsPerWeek = 7

    public static let emptyHint = "点『全量扫描』补齐历史"

    /// 本机时区的公历：与 wire 日志「当日零点」的分桶口径一致。
    public static var localCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        return cal
    }

    public struct GridDay: Equatable, Sendable {
        public let key: String
        public let column: Int
        public let row: Int
        public let isFuture: Bool

        public init(key: String, column: Int, row: Int, isFuture: Bool) {
            self.key = key
            self.column = column
            self.row = row
            self.isFuture = isFuture
        }
    }

    public struct MonthLabel: Equatable, Sendable {
        public let column: Int
        public let text: String

        public init(column: Int, text: String) {
            self.column = column
            self.text = text
        }
    }

    public struct WeekdayLabel: Equatable, Sendable {
        public let row: Int
        public let text: String

        public init(row: Int, text: String) {
            self.row = row
            self.text = text
        }
    }

    public struct HeatmapCell: Equatable, Sendable {
        public let key: String
        public let column: Int
        public let row: Int
        public let level: Int
        public let isFuture: Bool

        public init(key: String, column: Int, row: Int, level: Int, isFuture: Bool) {
            self.key = key
            self.column = column
            self.row = row
            self.level = level
            self.isFuture = isFuture
        }
    }

    public struct Snapshot: Equatable, Sendable {
        /// 53 列 × 7 行的网格单元格，**列优先**排列（下标 = `column * rowsPerWeek + row`）。
        public let title: String
        public let hint: String?
        public let totalTokens: Int
        public let cells: [HeatmapCell]
        public let visibleKeys: [String]
        public let monthLabels: [MonthLabel]
        public let weekdayLabels: [WeekdayLabel]

        public init(
            title: String,
            hint: String?,
            totalTokens: Int,
            cells: [HeatmapCell],
            visibleKeys: [String],
            monthLabels: [MonthLabel],
            weekdayLabels: [WeekdayLabel]
        ) {
            self.title = title
            self.hint = hint
            self.totalTokens = totalTokens
            self.cells = cells
            self.visibleKeys = visibleKeys
            self.monthLabels = monthLabels
            self.weekdayLabels = weekdayLabels
        }
    }

    public static let weekdayLabels: [WeekdayLabel] = [
        WeekdayLabel(row: 0, text: "Mon"),
        WeekdayLabel(row: 2, text: "Wed"),
        WeekdayLabel(row: 4, text: "Fri"),
    ]

    /// `yyyy-MM-dd`（本机时区自然日）。
    public static func dayKey(_ date: Date, calendar: Calendar = localCalendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// epoch 毫秒 → `yyyy-MM-dd`（本机时区）。
    public static func dayKey(epochMs: Int64, calendar: Calendar = localCalendar) -> String {
        dayKey(Date(timeIntervalSince1970: Double(epochMs) / 1000), calendar: calendar)
    }

    /// 公历星期 → 行号：周一 = 0 … 周日 = 6（公历里周日 = 1、周一 = 2）。
    private static func rowIndex(weekday: Int) -> Int {
        (weekday + 5) % 7
    }

    /// 53 周网格（列 0 是最早一周的周一，列 52 是含今日的一周）。
    /// 窗口起点 = 含今日那周的周一往前推 52 周；晚于今日的格子标 `isFuture`。
    public static func grid(now: Date, calendar: Calendar = localCalendar) -> [GridDay] {
        let todayStart = calendar.startOfDay(for: now)
        let todayRow = rowIndex(weekday: calendar.component(.weekday, from: todayStart))
        let currentMonday = calendar.date(byAdding: .day, value: -todayRow, to: todayStart) ?? todayStart
        let windowStart = calendar.date(byAdding: .day, value: -(weekCount - 1) * 7, to: currentMonday) ?? currentMonday
        let todayOffset = (weekCount - 1) * 7 + todayRow
        let total = weekCount * rowsPerWeek
        var days: [GridDay] = []
        days.reserveCapacity(total)
        for offset in 0..<total {
            let date = calendar.date(byAdding: .day, value: offset, to: windowStart) ?? windowStart
            days.append(GridDay(
                key: dayKey(date, calendar: calendar),
                column: offset / rowsPerWeek,
                row: offset % rowsPerWeek,
                isFuture: offset > todayOffset
            ))
        }
        return days
    }

    /// 可见窗口 = 网格里不晚于今日的日期（含窗口起点到今日）。
    public static func visibleKeys(now: Date, calendar: Calendar = localCalendar) -> [String] {
        grid(now: now, calendar: calendar).filter { !$0.isFuture }.map(\.key)
    }

    public static func monthLabels(grid: [GridDay]) -> [MonthLabel] {
        var labels: [MonthLabel] = []
        var lastMonth: Int?
        for column in 0..<weekCount {
            guard let monday = grid.first(where: { $0.column == column && $0.row == 0 }) else { continue }
            guard let month = month(fromKey: monday.key) else { continue }
            if lastMonth != month {
                labels.append(MonthLabel(column: column, text: "\(month)月"))
                lastMonth = month
            }
        }
        return labels
    }

    private static func month(fromKey key: String) -> Int? {
        let parts = key.split(separator: "-")
        guard parts.count == 3 else { return nil }
        return Int(parts[1])
    }

    // MARK: - 强度分档

    public struct Thresholds: Equatable, Sendable {
        public let p25: Int
        public let p50: Int
        public let p75: Int

        public init(p25: Int, p50: Int, p75: Int) {
            self.p25 = p25
            self.p50 = p50
            self.p75 = p75
        }
    }

    /// 对非零值集合取 p25 / p50 / p75（最近秩法：`ceil(p% × n)`）。
    /// 全零 / 空集合返回 nil（全空档）。
    public static func thresholds(_ values: [Int]) -> Thresholds? {
        let sorted = values.filter { $0 > 0 }.sorted()
        guard !sorted.isEmpty else { return nil }
        func nearestRank(_ percent: Int) -> Int {
            let rank = Int((Double(sorted.count) * Double(percent) / 100.0).rounded(.up))
            return sorted[min(max(rank - 1, 0), sorted.count - 1)]
        }
        return Thresholds(p25: nearestRank(25), p50: nearestRank(50), p75: nearestRank(75))
    }

    /// 0 → 空档；否则按阈值落入 1…4 档。
    public static func level(value: Int, thresholds: Thresholds) -> Int {
        guard value > 0 else { return 0 }
        if value <= thresholds.p25 { return 1 }
        if value <= thresholds.p50 { return 2 }
        if value <= thresholds.p75 { return 3 }
        return 4
    }

    // MARK: - 渲染快照

    /// 可见窗口内的历史每日用量 → 标题合计 / 空历史提示 / 每格强度档位 / 月份与周几标签。
    /// 裁剪、合计、分档都只用同一份可见日集合。
    public static func render(
        entries: [String: TokenStats],
        now: Date,
        calendar: Calendar = localCalendar
    ) -> Snapshot {
        let grid = grid(now: now, calendar: calendar)
        let visible = grid.filter { !$0.isFuture }
        let visibleKeys = visible.map(\.key)
        let visibleSet = Set(visibleKeys)
        let visibleEntries = entries.filter { visibleSet.contains($0.key) }
        let values = visibleKeys.map { entries[$0]?.realConsumptionTokens ?? 0 }
        let t = thresholds(values)
        let total = values.reduce(0, +)
        let hasData = !visibleEntries.isEmpty

        let cells: [HeatmapCell] = grid.map { day in
            let stats = entries[day.key]
            let level: Int
            if day.isFuture {
                level = 0
            } else if let t {
                level = self.level(
                    value: stats?.realConsumptionTokens ?? 0,
                    thresholds: t
                )
            } else {
                level = 0
            }
            return HeatmapCell(
                key: day.key,
                column: day.column,
                row: day.row,
                level: level,
                isFuture: day.isFuture
            )
        }

        return Snapshot(
            title: "过去一年共 \(CompactFormatter.format(total)) tokens",
            hint: hasData ? nil : emptyHint,
            totalTokens: total,
            cells: cells,
            visibleKeys: visibleKeys,
            monthLabels: monthLabels(grid: grid),
            weekdayLabels: weekdayLabels
        )
    }

    // MARK: - 文案

    /// 悬停明细：日期、token 总量、请求次数、↑输入、↓输出、⚡缓存读取、🎯命中率。
    public static func tooltip(dayKey: String, stats: TokenStats?) -> String {
        let s = stats ?? TokenStats()
        let hit = CompactFormatter.format(Int((s.cacheHitRate * 100).rounded()))
        return "\(dayKey) · 共 \(CompactFormatter.format(s.realConsumptionTokens)) tokens\n"
            + "请求 \(CompactFormatter.format(s.requestCount))"
            + " · ↑\(CompactFormatter.format(s.inputTokens))"
            + " · ↓\(CompactFormatter.format(s.outputTokens))"
            + " · ⚡\(CompactFormatter.format(s.cacheReadTokens))"
            + " · 🎯\(hit)%"
    }

    public static func scanButtonLabel(isScanning: Bool) -> String {
        isScanning ? "扫描中…" : "全量扫描"
    }

    public static func scanFailureText(_ reason: String) -> String {
        "扫描失败：\(reason)"
    }
}
