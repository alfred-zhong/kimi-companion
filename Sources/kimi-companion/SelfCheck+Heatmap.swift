import Combine
import Foundation

extension SelfCheck {
    // MARK: - 用量热力图模型：网格 / 可见窗口 / 分档 / 月份柱状图 / 文案
    static func section47(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        // 钉死到 2026-12-28（周一；周起始为周日，Asia/Shanghai 本机时区的自然日）。
        let monday = shanghai(2026, 12, 28, 12, 0)
        let grid = UsageHeatmapModel.grid(now: monday)
        check("Heatmap.grid.cellCount", grid.count == 53 * 7)
        check("Heatmap.grid.first", grid.first?.key == "2025-12-28"
            && grid.first?.column == 0 && grid.first?.row == 0 && grid.first?.isFuture == false)
        let todayCell = grid.first { $0.key == "2026-12-28" }
        check("Heatmap.grid.today", todayCell?.column == 52 && todayCell?.row == 1 && todayCell?.isFuture == false)
        let tomorrowCell = grid.first { $0.key == "2026-12-29" }
        check("Heatmap.grid.tomorrow", tomorrowCell?.column == 52 && tomorrowCell?.row == 2 && tomorrowCell?.isFuture == true)
        check("Heatmap.grid.visible", grid.filter { !$0.isFuture }.count == 366)
        check("Heatmap.grid.lastColumnSunday", grid.first { $0.column == 52 && $0.row == 0 }?.key == "2026-12-27")

        // 周三：周日起始行号 = 3；可见天数 = 364 + 3 + 1。
        let wednesday = shanghai(2026, 12, 30, 10, 0)
        let wedGrid = UsageHeatmapModel.grid(now: wednesday)
        check("Heatmap.grid.wedToday",
              wedGrid.first { $0.key == "2026-12-30" }?.column == 52
              && wedGrid.first { $0.key == "2026-12-30" }?.row == 3)
        check("Heatmap.grid.wedFutureStartsNextRow",
              wedGrid.first { $0.key == "2026-12-31" }?.row == 4
              && wedGrid.first { $0.key == "2026-12-31" }?.isFuture == true)
        check("Heatmap.grid.wedVisibleCount", wedGrid.filter { !$0.isFuture }.count == 368)

        check("Heatmap.dayKey", UsageHeatmapModel.dayKey(monday) == "2026-12-28")
        let visible = UsageHeatmapModel.visibleKeys(now: monday)
        check("Heatmap.visibleKeys.count", visible.count == 366)
        check("Heatmap.visibleKeys.bounds",
              visible.first == "2025-12-28" && visible.last == "2026-12-28")
        check("Heatmap.visibleKeys.noFuture", !visible.contains("2026-12-29"))

        let labels = UsageHeatmapModel.monthLabels(grid: grid)
        check("Heatmap.monthLabels.first", labels.first?.column == 0 && labels.first?.text == "12月")
        check("Heatmap.monthLabels.januaryAtCol1", labels.contains { $0.column == 1 && $0.text == "1月" })
        check("Heatmap.monthLabels.increasing", labels.map(\.column) == labels.map(\.column).sorted())
        check("Heatmap.monthLabels.uniqueColumns", Set(labels.map(\.column)).count == labels.count)
        let weekday = UsageHeatmapModel.weekdayLabels
        check("Heatmap.weekdayLabels", weekday.map(\.row) == [0, 2, 4] && weekday.map(\.text) == ["Sun", "Tue", "Thu"])

        // 强度分档：可见窗口非零日取 p25 / p50 / p75，四档。
        let t = UsageHeatmapModel.thresholds([100, 200, 300, 400])
        check("Heatmap.thresholds.four", t?.p25 == 100 && t?.p50 == 200 && t?.p75 == 300)
        let empty = UsageHeatmapModel.thresholds([0, 0])
        check("Heatmap.thresholds.empty", empty == nil)
        let equalThresholds = UsageHeatmapModel.thresholds([700, 700])
        check("Heatmap.thresholds.equal", equalThresholds?.p25 == 700 && equalThresholds?.p75 == 700)
        let bounds = UsageHeatmapModel.Thresholds(p25: 100, p50: 200, p75: 300)
        check("Heatmap.level.bounds",
              UsageHeatmapModel.level(value: 0, thresholds: bounds) == 0
              && UsageHeatmapModel.level(value: 100, thresholds: bounds) == 1
              && UsageHeatmapModel.level(value: 101, thresholds: bounds) == 2
              && UsageHeatmapModel.level(value: 300, thresholds: bounds) == 3
              && UsageHeatmapModel.level(value: 301, thresholds: bounds) == 4)

        // 可见窗口内只在 4 个非零日有值（分段 1..4），集外日期（窗口前一天 / 未来）不参与。
        let keys = visible
        let entries: [String: TokenStats] = [
            keys[0]: TokenStats(outputTokens: 100),
            keys[1]: TokenStats(outputTokens: 200),
            keys[2]: TokenStats(outputTokens: 300),
            keys[3]: TokenStats(outputTokens: 400),
            "2025-12-27": TokenStats(outputTokens: 9_999),
            "2026-12-29": TokenStats(outputTokens: 8_888),
        ]
        let snap = UsageHeatmapModel.render(entries: entries, now: monday)
        check("Heatmap.render.title", snap.title == "过去一年共 1.0K tokens")
        check("Heatmap.render.totalExcludesOutOfWindow", snap.totalTokens == 1_000)
        check("Heatmap.render.hintHiddenWithData", snap.hint == nil)
        let levelsByKey = Dictionary(uniqueKeysWithValues: snap.cells.map { ($0.key, $0.level) })
        check("Heatmap.render.levelsAscending",
              levelsByKey[keys[0]] == 1 && levelsByKey[keys[1]] == 2
              && levelsByKey[keys[2]] == 3 && levelsByKey[keys[3]] == 4)
        check("Heatmap.render.zeroDayEmpty", levelsByKey[keys[4]] == 0)
        check("Heatmap.render.outOfWindowNotShaded", (levelsByKey["2025-12-27"] ?? 0) == 0)

        // 全相等：全部落入第 1 档。
        let equalEntries = [keys[0]: TokenStats(outputTokens: 500), keys[1]: TokenStats(outputTokens: 500)]
        let equalSnap = UsageHeatmapModel.render(entries: equalEntries, now: monday)
        check("Heatmap.render.allEqualLevel1",
              equalSnap.cells.filter { $0.key == keys[0] || $0.key == keys[1] }.allSatisfy { $0.level == 1 })
        // 全零 / 空档：全部为空档，标题为 0，并给出空历史提示。
        let emptySnap = UsageHeatmapModel.render(entries: [:], now: monday)
        check("Heatmap.render.emptyLevels", emptySnap.cells.allSatisfy { $0.level == 0 })
        check("Heatmap.render.emptyTitle", emptySnap.title == "过去一年共 0 tokens")
        check("Heatmap.render.emptyHint", emptySnap.hint == "点『全量扫描』补齐历史")
        check("Heatmap.render.futureFlagKept", emptySnap.cells.first { $0.key == "2026-12-29" }?.isFuture == true)

        // 单日数据：只有一个档位（第 1 档），不报错。
        let singleSnap = UsageHeatmapModel.render(entries: [keys[10]: TokenStats(outputTokens: 42)], now: monday)
        check("Heatmap.render.singleDayLevel1",
              singleSnap.cells.first { $0.key == keys[10] }?.level == 1
              && singleSnap.title == "过去一年共 42 tokens")
        check("Heatmap.render.zeroTokenDayNotShaded",
              UsageHeatmapModel.render(entries: [keys[5]: TokenStats(requestCount: 3)], now: monday)
                  .cells.first { $0.key == keys[5] }?.level == 0)

        // tooltip：日期、token 总量、请求次数、↑输入、↓输出、⚡缓存读取、🎯命中率。
        let tooltip = UsageHeatmapModel.tooltip(
            dayKey: "2026-12-28",
            stats: TokenStats(inputTokens: 10, outputTokens: 5, cacheReadTokens: 90, requestCount: 2)
        )
        check("Heatmap.tooltip.date", tooltip.contains("2026-12-28"))
        check("Heatmap.tooltip.total", tooltip.contains("共 105 tokens"))
        check("Heatmap.tooltip.requests", tooltip.contains("请求 2"))
        check("Heatmap.tooltip.input", tooltip.contains("↑10"))
        check("Heatmap.tooltip.output", tooltip.contains("↓5"))
        check("Heatmap.tooltip.cacheRead", tooltip.contains("⚡90"))
        check("Heatmap.tooltip.hitRate", tooltip.contains("🎯90%"))
        let emptyTooltip = UsageHeatmapModel.tooltip(dayKey: "2026-12-28", stats: nil)
        check("Heatmap.tooltip.emptyStats", emptyTooltip.contains("共 0 tokens") && emptyTooltip.contains("请求 0"))

        // 悬停命中测试：按网格几何把坐标映射到格子（空格 / 未来格不命中）。
        let hitCells = snap.cells
        let step = UsageHeatmapModel.cellStep
        let col = 10, row = 3
        let cx: CGFloat = CGFloat(col) * step + UsageHeatmapModel.cellSize / 2
        let cy: CGFloat = CGFloat(row) * step + UsageHeatmapModel.cellSize / 2
        let center = CGPoint(x: cx, y: cy)
        let hit = UsageHeatmapModel.cell(at: center, in: hitCells)
        check("Heatmap.hitTest.center", hit?.column == col && hit?.row == row && hit?.key == hitCells[col * 7 + row].key)
        check("Heatmap.hitTest.gap",
              UsageHeatmapModel.cell(at: CGPoint(x: CGFloat(col) * step + UsageHeatmapModel.cellSize + 1, y: center.y),
                                     in: hitCells) == nil)
        check("Heatmap.hitTest.edge",
              UsageHeatmapModel.cell(at: CGPoint(x: CGFloat(col) * step, y: CGFloat(row) * step),
                                     in: hitCells)?.key == hit?.key)
        check("Heatmap.hitTest.beforeGrid", UsageHeatmapModel.cell(at: CGPoint(x: -1, y: 0), in: hitCells) == nil)
        check("Heatmap.hitTest.outsideRight",
              UsageHeatmapModel.cell(at: CGPoint(x: UsageHeatmapModel.gridWidth + 1, y: 0), in: hitCells) == nil)
        if let futureDay = hitCells.first(where: { $0.isFuture }) {
            let fx: CGFloat = CGFloat(futureDay.column) * step + UsageHeatmapModel.cellSize / 2
            let fy: CGFloat = CGFloat(futureDay.row) * step + UsageHeatmapModel.cellSize / 2
            let futureCenter = CGPoint(x: fx, y: fy)
            check("Heatmap.hitTest.futureNotHovered",
                  UsageHeatmapModel.cell(at: futureCenter, in: hitCells) == nil)
        } else {
            check("Heatmap.hitTest.futureNotHovered", false)
        }

        // 悬停提示定位：空间够就放格子上方，首行放下方；左右越界向网格内夹紧。
        let tipSize = CGSize(width: 200, height: 40)
        let above = UsageHeatmapModel.tooltipOrigin(
            column: 20, row: 4, tooltipSize: tipSize,
            gridWidth: UsageHeatmapModel.gridWidth, gridHeight: UsageHeatmapModel.gridHeight
        )
        let expectedAboveX: CGFloat = 20 * step + UsageHeatmapModel.cellSize / 2 - tipSize.width / 2
        let expectedAboveY: CGFloat = 4 * step - tipSize.height - UsageHeatmapModel.tooltipGap
        check("Heatmap.tooltipOrigin.above", above.x == expectedAboveX && above.y == expectedAboveY)
        let below = UsageHeatmapModel.tooltipOrigin(
            column: 20, row: 0, tooltipSize: tipSize,
            gridWidth: UsageHeatmapModel.gridWidth, gridHeight: UsageHeatmapModel.gridHeight
        )
        check("Heatmap.tooltipOrigin.row0Below",
              below.y == UsageHeatmapModel.cellSize + UsageHeatmapModel.tooltipGap)
        let leftClamp = UsageHeatmapModel.tooltipOrigin(
            column: 0, row: 4, tooltipSize: tipSize,
            gridWidth: UsageHeatmapModel.gridWidth, gridHeight: UsageHeatmapModel.gridHeight
        )
        check("Heatmap.tooltipOrigin.clampedLeft", leftClamp.x == 0)
        let rightClamp = UsageHeatmapModel.tooltipOrigin(
            column: 52, row: 4, tooltipSize: tipSize,
            gridWidth: UsageHeatmapModel.gridWidth, gridHeight: UsageHeatmapModel.gridHeight
        )
        check("Heatmap.tooltipOrigin.clampedRight",
              rightClamp.x == UsageHeatmapModel.gridWidth - tipSize.width)

        // 月份柱状图：按月份标签分带、按自然月汇总可见日（首尾月跨列仍归自然月）、当月份标记。
        let monthEntries: [String: TokenStats] = [
            "2025-12-28": TokenStats(outputTokens: 100), // 2025-12（窗口首月只含 12-28…12-31）
            "2026-01-01": TokenStats(outputTokens: 50),  // 落在 col0 的那周，但自然月归 2026-01
            "2026-12-27": TokenStats(outputTokens: 100),
            "2026-12-28": TokenStats(inputTokens: 300),
            "2025-12-27": TokenStats(outputTokens: 9_999), // 窗口外，不参与
        ]
        let monthSnap = UsageHeatmapModel.render(entries: monthEntries, now: monday)
        check("Heatmap.monthBars.count", monthSnap.monthBars.count == 13)
        if let firstBar = monthSnap.monthBars.first {
            check("Heatmap.monthBars.first",
                  firstBar.monthKey == "2025-12" && firstBar.startColumn == 0 && firstBar.endColumn == 0
                  && firstBar.stats.realConsumptionTokens == 100 && !firstBar.isCurrentMonth)
        } else {
            check("Heatmap.monthBars.first", false)
        }
        if let janBar = monthSnap.monthBars.first(where: { $0.monthKey == "2026-01" }) {
            check("Heatmap.monthBars.januaryNaturalMonth",
                  janBar.stats.realConsumptionTokens == 50 && janBar.startColumn == 1 && !janBar.isCurrentMonth)
        } else {
            check("Heatmap.monthBars.januaryNaturalMonth", false)
        }
        if let currentBar = monthSnap.monthBars.first(where: { $0.monthKey == "2026-12" }) {
            check("Heatmap.monthBars.current",
                  currentBar.isCurrentMonth && currentBar.startColumn == 49 && currentBar.endColumn == 52
                  && currentBar.stats.realConsumptionTokens == 400)
        } else {
            check("Heatmap.monthBars.current", false)
        }
        if let marBar = monthSnap.monthBars.first(where: { $0.monthKey == "2026-03" }) {
            check("Heatmap.monthBars.emptyMonth", marBar.stats == TokenStats())
        } else {
            check("Heatmap.monthBars.emptyMonth", false)
        }
        check("Heatmap.monthBars.totalMatches", monthSnap.monthBars.reduce(0) { $0 + $1.stats.realConsumptionTokens } == 550)

        // 月份气泡：两行，首行 yyyy-MM + 合计，次行与单日同口径的明细。
        let monthTooltip = UsageHeatmapModel.monthTooltip(
            monthKey: "2026-12",
            stats: TokenStats(inputTokens: 10, outputTokens: 5, cacheReadTokens: 90, requestCount: 2)
        )
        check("Heatmap.monthTooltip.exact",
              monthTooltip == "2026-12 · 共 105 tokens\n请求 2 · ↑10 · ↓5 · ⚡90 · 🎯90%")

        // 柱宽 / 柱高：列带 60% 夹在 10…28，线性高度、0 或最大值为 0 时为 0。
        check("Heatmap.monthBarWidth.bounds",
              UsageHeatmapModel.monthBarWidth(bandWidth: 11) == 10
              && UsageHeatmapModel.monthBarWidth(bandWidth: 30) == 18
              && UsageHeatmapModel.monthBarWidth(bandWidth: 53) == 28)
        check("Heatmap.monthBarHeight.linear",
              UsageHeatmapModel.monthBarHeight(value: 200, maxValue: 400, chartHeight: 96) == 48
              && UsageHeatmapModel.monthBarHeight(value: 400, maxValue: 400, chartHeight: 96) == 96
              && UsageHeatmapModel.monthBarHeight(value: 0, maxValue: 400, chartHeight: 96) == 0
              && UsageHeatmapModel.monthBarHeight(value: 100, maxValue: 0, chartHeight: 96) == 0)

        // 月份悬停命中：整条月列带 × 柱状图全高；0 合计月 / 图外 / 超出高度不命中。
        let chartH: CGFloat = 96
        let decX: CGFloat = (CGFloat(49) * step + UsageHeatmapModel.gridWidth) / 2
        check("Heatmap.monthBar.at.currentHit",
              UsageHeatmapModel.monthBar(at: CGPoint(x: decX, y: 0), in: monthSnap.monthBars, chartHeight: chartH)?.monthKey == "2026-12"
              && UsageHeatmapModel.monthBar(at: CGPoint(x: decX, y: chartH), in: monthSnap.monthBars, chartHeight: chartH)?.monthKey == "2026-12")
        if let marBar = monthSnap.monthBars.first(where: { $0.monthKey == "2026-03" }) {
            let marX: CGFloat = (CGFloat(marBar.startColumn) * step + CGFloat(marBar.endColumn) * step + UsageHeatmapModel.cellSize) / 2
            check("Heatmap.monthBar.at.zeroMonthMiss",
                  UsageHeatmapModel.monthBar(at: CGPoint(x: marX, y: 20), in: monthSnap.monthBars, chartHeight: chartH) == nil)
        } else {
            check("Heatmap.monthBar.at.zeroMonthMiss", false)
        }
        check("Heatmap.monthBar.at.outside",
              UsageHeatmapModel.monthBar(at: CGPoint(x: -1, y: 20), in: monthSnap.monthBars, chartHeight: chartH) == nil
              && UsageHeatmapModel.monthBar(at: CGPoint(x: decX, y: -1), in: monthSnap.monthBars, chartHeight: chartH) == nil
              && UsageHeatmapModel.monthBar(at: CGPoint(x: decX, y: chartH + 1), in: monthSnap.monthBars, chartHeight: chartH) == nil
              && UsageHeatmapModel.monthBar(at: CGPoint(x: UsageHeatmapModel.gridWidth + 1, y: 20), in: monthSnap.monthBars, chartHeight: chartH) == nil)

        // 月份气泡定位：柱顶上方，水平夹紧在网格宽度内；上方空间不足放柱顶下方。
        let monthTipSize = CGSize(width: 200, height: 40)
        let midBar = UsageHeatmapModel.MonthBar(
            monthKey: "2026-06", startColumn: 10, endColumn: 12,
            stats: TokenStats(outputTokens: 200), isCurrentMonth: false
        )
        let midOrigin = UsageHeatmapModel.monthTooltipOrigin(
            bar: midBar, maxValue: 400, tooltipSize: monthTipSize, chartHeight: chartH
        )
        let midCenter: CGFloat = (CGFloat(10) * step + CGFloat(12) * step + UsageHeatmapModel.cellSize) / 2
        check("Heatmap.monthTooltipOrigin.above",
              midOrigin.x == midCenter - monthTipSize.width / 2
              && midOrigin.y == 48 - monthTipSize.height - UsageHeatmapModel.tooltipGap)
        let topBar = UsageHeatmapModel.MonthBar(
            monthKey: "2026-06", startColumn: 10, endColumn: 12,
            stats: TokenStats(outputTokens: 400), isCurrentMonth: false
        )
        let topOrigin = UsageHeatmapModel.monthTooltipOrigin(
            bar: topBar, maxValue: 400, tooltipSize: monthTipSize, chartHeight: chartH
        )
        check("Heatmap.monthTooltipOrigin.noRoomBelow",
              topOrigin.y == UsageHeatmapModel.tooltipGap)
        let tallTipSize = CGSize(width: 200, height: 56)
        let midTallOrigin = UsageHeatmapModel.monthTooltipOrigin(
            bar: midBar, maxValue: 400, tooltipSize: tallTipSize, chartHeight: chartH
        )
        check("Heatmap.monthTooltipOrigin.clampedBottomToChart",
              midTallOrigin.y == chartH - tallTipSize.height)
        let leftBar = UsageHeatmapModel.MonthBar(
            monthKey: "2026-06", startColumn: 0, endColumn: 2,
            stats: TokenStats(outputTokens: 200), isCurrentMonth: false
        )
        check("Heatmap.monthTooltipOrigin.clampedLeft",
              UsageHeatmapModel.monthTooltipOrigin(
                  bar: leftBar, maxValue: 400, tooltipSize: monthTipSize, chartHeight: chartH
              ).x == 0)
        check("Heatmap.monthTooltipOrigin.clampedRight",
              UsageHeatmapModel.monthTooltipOrigin(
                  bar: midBar, maxValue: 400, tooltipSize: monthTipSize, chartHeight: chartH,
                  containerWidth: 220
              ).x == 20)
        if let decBar = monthSnap.monthBars.first(where: { $0.monthKey == "2026-12" }) {
            check("Heatmap.monthTooltipOrigin.clampedRightOnGrid",
                  UsageHeatmapModel.monthTooltipOrigin(
                      bar: decBar, maxValue: 400, tooltipSize: monthTipSize, chartHeight: chartH
                  ).x == UsageHeatmapModel.gridWidth - monthTipSize.width)
        } else {
            check("Heatmap.monthTooltipOrigin.clampedRightOnGrid", false)
        }

        // 月初：当月周日都落在上个月时，月份标签没有当月条目，仍补一根当月柱不漏算可见日。
        let monthStart = shanghai(2026, 12, 2, 10, 0)
        let startSnap = UsageHeatmapModel.render(
            entries: ["2026-12-01": TokenStats(outputTokens: 77)],
            now: monthStart
        )
        if let decStart = startSnap.monthBars.last {
            check("Heatmap.monthBars.monthStartAppended",
                  decStart.monthKey == "2026-12" && decStart.isCurrentMonth
                  && decStart.startColumn == 52 && decStart.endColumn == 52
                  && decStart.stats.realConsumptionTokens == 77
                  && startSnap.monthBars.count == startSnap.monthLabels.count + 1
                  && startSnap.monthBars.filter { $0.monthKey == "2026-12" }.count == 1)
        } else {
            check("Heatmap.monthBars.monthStartAppended", false)
        }

        // 扫描按钮与失败文案。
        check("Heatmap.scanButton.idle", UsageHeatmapModel.scanButtonLabel(isScanning: false) == "全量扫描")
        check("Heatmap.scanButton.busy", UsageHeatmapModel.scanButtonLabel(isScanning: true) == "扫描中…")
        check("Heatmap.scanFailure", UsageHeatmapModel.scanFailureText("未找到 session 目录：/x")
            == "扫描失败：未找到 session 目录：/x")
    }
}

extension SelfCheck {
    // MARK: - 每日用量存档：UserDefaults 单键 / max 合并 / 裁剪 / 损坏回退 / 变更通知
    static func section48(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        let suiteName = "kimi-companion-archive-\(UUID().uuidString)"
        let defaults = CountingDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let monday = shanghai(2026, 12, 28, 12, 0)
        let todayKey = "2026-12-28"
        let archive = DailyUsageArchive(defaults: defaults)

        // 初始空档；单日写入后可从同一 defaults 重新加载。
        check("Archive.initialEmpty", archive.entries.isEmpty)
        let stats = TokenStats(inputTokens: 10, outputTokens: 5, cacheCreationTokens: 2, cacheReadTokens: 90, requestCount: 3)
        let changed = archive.recordToday(stats, now: monday)
        check("Archive.recordToday.changed", changed)
        check("Archive.recordToday.stored", archive.entries[todayKey] == stats)
        check("Archive.recordToday.persisted", defaults.string(forKey: DailyUsageArchive.defaultsKey) != nil)
        let reloaded = DailyUsageArchive(defaults: defaults)
        check("Archive.reload.roundTrip", reloaded.entries == archive.entries)
        check("Archive.reload.fields", reloaded.entries[todayKey] == stats)

        // 值相同：不写盘、不发布。
        let writesBefore = defaults.writeCount
        var publishes = 0
        let sink = archive.$entries.dropFirst().sink { _ in publishes += 1 }
        defer { sink.cancel() }
        let sameChanged = archive.recordToday(stats, now: monday)
        check("Archive.sameStats.noChange", !sameChanged)
        check("Archive.sameStats.noWrite", defaults.writeCount == writesBefore)
        check("Archive.sameStats.noPublish", publishes == 0)

        // 逐字段取 max：任一字段更大的来源不会被更小值缩小。
        let mixed = TokenStats(inputTokens: 20, outputTokens: 1, cacheCreationTokens: 0, cacheReadTokens: 50, requestCount: 1)
        check("Archive.max.fieldMerge", archive.recordToday(mixed, now: monday))
        let expected = TokenStats(
            inputTokens: 20, outputTokens: 5, cacheCreationTokens: 2, cacheReadTokens: 90, requestCount: 3
        )
        check("Archive.max.result", archive.entries[todayKey] == expected)
        check("Archive.max.published", publishes == 1)
        // 更小的今日值（模拟 session 被清理后的 tick）不缩水。
        let smaller = TokenStats(inputTokens: 1, outputTokens: 1, requestCount: 0)
        check("Archive.shrinkGuard.noChange", !archive.recordToday(smaller, now: monday))
        check("Archive.shrinkGuard.stays", archive.entries[todayKey] == expected)
        check("Archive.shrinkGuard.noPublish", publishes == 1)

        // 空 stats 不入档。
        let emptyWriteBefore = defaults.writeCount
        check("Archive.emptyStats.ignored", !archive.recordToday(TokenStats(), now: monday))
        check("Archive.emptyStats.noWrite", defaults.writeCount == emptyWriteBefore)

        // 全量扫描合并：多日逐日 max，且裁剪到可见窗口（窗口前一天丢弃）。
        let incoming: [String: TokenStats] = [
            todayKey: TokenStats(inputTokens: 1, outputTokens: 999),
            "2025-12-27": TokenStats(outputTokens: 500),
        ]
        let mergeChanged = archive.merge(incoming, now: monday)
        check("Archive.merge.changed", mergeChanged)
        check("Archive.merge.maxKeepsLarger", archive.entries[todayKey]?.inputTokens == 20
            && archive.entries[todayKey]?.outputTokens == 999)
        check("Archive.merge.prunesOld", archive.entries["2025-12-27"] == nil)
        let decodedAfterMerge = DailyUsageArchive(defaults: defaults).entries
        check("Archive.merge.persisted", decodedAfterMerge[todayKey]?.outputTokens == 999
            && decodedAfterMerge["2025-12-27"] == nil)

        // 裁剪到空档：把时间推到两年后（2026-12-28 滑出可见窗口），移除 defaults 键，不留空 JSON。
        let later = shanghai(2028, 12, 28, 12, 0)
        check("Archive.pruneToEmpty.changed", archive.merge([:], now: later))
        check("Archive.pruneToEmpty.entriesEmpty", archive.entries.isEmpty)
        check("Archive.pruneToEmpty.keyRemoved", defaults.object(forKey: DailyUsageArchive.defaultsKey) == nil)
        check("Archive.pruneToEmpty.noEmptyJSON",
              !(defaults.string(forKey: DailyUsageArchive.defaultsKey)?.contains("{}") ?? false))

        // 损坏载荷 → 回退空档，不崩；下一次写入可重新填回。
        let corruptName = "kimi-companion-archive-corrupt-\(UUID().uuidString)"
        let corruptDefaults = CountingDefaults(suiteName: corruptName)!
        corruptDefaults.removePersistentDomain(forName: corruptName)
        defer { corruptDefaults.removePersistentDomain(forName: corruptName) }
        corruptDefaults.set("{not-json", forKey: DailyUsageArchive.defaultsKey)
        let corruptArchive = DailyUsageArchive(defaults: corruptDefaults)
        check("Archive.corrupt.fallsBackEmpty", corruptArchive.entries.isEmpty)
        check("Archive.corrupt.keyRemovedOnLoad",
              corruptDefaults.object(forKey: DailyUsageArchive.defaultsKey) == nil)
        check("Archive.corrupt.canRepopulate",
              corruptArchive.recordToday(TokenStats(outputTokens: 7), now: monday)
              && corruptArchive.entries[todayKey]?.outputTokens == 7)

        // 合并规则纯函数直接断言（独立于存盘）。
        let maxed = DailyUsageArchive.maxMerge(
            TokenStats(inputTokens: 1, outputTokens: 9, cacheCreationTokens: 5, cacheReadTokens: 3, requestCount: 2),
            TokenStats(inputTokens: 8, outputTokens: 2, cacheCreationTokens: 0, cacheReadTokens: 7, requestCount: 1)
        )
        check("Archive.maxMerge", maxed == TokenStats(
            inputTokens: 8, outputTokens: 9, cacheCreationTokens: 5, cacheReadTokens: 7, requestCount: 2
        ))

        // 另一实例写入后被同进程长驻对象重读：窗口重开时能读回最新存档。
        let other = DailyUsageArchive(defaults: defaults)
        other.recordToday(TokenStats(outputTokens: 999), now: monday)
        check("Archive.reload.picksUpExternalWrite",
              archive.reload() && archive.entries[todayKey]?.outputTokens == 999)

    }
}

/// 计数写入的 UserDefaults（SelfCheck 断言「值未变不写盘」用）。
final class CountingDefaults: UserDefaults, @unchecked Sendable {
    private(set) var writeCount = 0

    override func set(_ value: Any?, forKey defaultName: String) {
        writeCount += 1
        super.set(value, forKey: defaultName)
    }

    override func removeObject(forKey defaultName: String) {
        writeCount += 1
        super.removeObject(forKey: defaultName)
    }
}

extension SelfCheck {
    // MARK: - DailyHistoryScanner：全部历史 wire 日志按本机时区自然日汇总
    static func section49(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }
        func usageLine(_ ts: Int64, input: Int, output: Int, cacheRead: Int = 0, cacheCreation: Int = 0) -> String {
            #"{"type":"usage.record","agentId":"main","model":"DeepSeek/x","usage":{"inputOther":\#(input),"output":\#(output),"inputCacheRead":\#(cacheRead),"inputCacheCreation":\#(cacheCreation)},"usageScope":"turn","time":\#(ts)}"# + "\n"
        }
        func stepBeginLine(_ ts: Int64) -> String {
            #"{"type":"context.append_loop_event","agentId":"main","event":{"type":"step.begin","turnId":"0","step":1},"time":\#(ts)}"# + "\n"
        }
        func stepEndLine(_ ts: Int64) -> String {
            #"{"type":"context.append_loop_event","agentId":"main","event":{"type":"step.end","turnId":"0","step":1,"finishReason":"end_turn","usage":{"inputOther":999,"output":8,"inputCacheRead":0,"inputCacheCreation":0},"llmFirstTokenLatencyMs":500,"llmServerDecodeMs":1000},"time":\#(ts)}"# + "\n"
        }

        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("kimi-companion-history-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        func write(_ rel: String, _ content: String) {
            let url = root.appendingPathComponent(rel)
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(content.utf8).write(to: url)
        }

        let d26 = ms(shanghai(2026, 12, 27, 0, 0).addingTimeInterval(-1))
        let d27 = ms(shanghai(2026, 12, 27, 0, 0).addingTimeInterval(1))
        let d27Noon = ms(shanghai(2026, 12, 27, 12, 0))
        let d27End = ms(shanghai(2026, 12, 27, 12, 0).addingTimeInterval(5))
        let d26Morning = ms(shanghai(2026, 12, 26, 8, 0))
        let d28 = ms(shanghai(2026, 12, 28, 9, 0))
        let old = ms(shanghai(2025, 3, 1, 10, 0))

        // 两个 workspace / 两个 session / 多个 agent 的文件都要计入。
        write("ws_a/s1/agents/main/wire.jsonl",
              usageLine(d26, input: 10, output: 5, cacheRead: 90, cacheCreation: 1)
                  + usageLine(d27, input: 20, output: 7, cacheCreation: 2)
                  + "not json\n"
                  + stepBeginLine(d27Noon)
                  + stepEndLine(d27End))
        // 无尾随换行的最后一行也要读；旧日期同样聚合（裁剪由存档负责）。
        write("ws_a/s2/agents/agent-1/wire.jsonl",
              String(usageLine(old, input: 3, output: 4).dropLast()))
        write("ws_b/s3/agents/agent-2/wire.jsonl",
              usageLine(d26Morning, input: 1, output: 2, cacheRead: 3)
                  + usageLine(d28, input: 5, output: 6, cacheRead: 7, cacheCreation: 8)
                  + stepBeginLine(d28)
                  + stepEndLine(d28))
        // 同目录其它 .jsonl 不读。
        write("ws_b/s3/agents/main/other.jsonl", usageLine(d28, input: 777, output: 777))

        let scanner = DailyHistoryScanner(sessionsRoot: root.path)
        let (days, failure) = sync { await scanner.scan() }
        check("Scanner.noFailure", failure == nil)
        check("Scanner.daysPresent", days != nil)
        check("Scanner.dayCount", days?.count == 4)
        if let days {
            check("Scanner.day26", days["2026-12-26"] == TokenStats(
                inputTokens: 11, outputTokens: 7, cacheCreationTokens: 1, cacheReadTokens: 93, requestCount: 0
            ))
            check("Scanner.day26.crossMidnight", !(days["2026-12-26"]?.outputTokens == 4))
            check("Scanner.day27", days["2026-12-27"] == TokenStats(
                inputTokens: 20, outputTokens: 7, cacheCreationTokens: 2, cacheReadTokens: 0, requestCount: 1
            ))
            check("Scanner.day27.stepEndNoTokens", days["2026-12-27"]?.inputTokens == 20
                && days["2026-12-27"]?.outputTokens == 7)
            check("Scanner.day27.stepBeginRequest", days["2026-12-27"]?.requestCount == 1)
            check("Scanner.day28", days["2026-12-28"] == TokenStats(
                inputTokens: 5, outputTokens: 6, cacheCreationTokens: 8, cacheReadTokens: 7, requestCount: 1
            ))
            check("Scanner.day28.otherJsonIgnored", days["2026-12-28"]?.inputTokens != 777)
            check("Scanner.oldDayIncluded", days["2025-03-01"] == TokenStats(inputTokens: 3, outputTokens: 4))
        } else {
            check("Scanner.daysPresent", false)
        }

        // 根目录缺失：返回失败 + 中文原因，不返回空字典冒充成功。
        let missing = DailyHistoryScanner(sessionsRoot: root.appendingPathComponent("nope").path)
        let (missingDays, missingFailure) = sync { await missing.scan() }
        check("Scanner.missingRoot.daysNil", missingDays == nil)
        if case .scanError(let reason) = missingFailure {
            check("Scanner.missingRoot.message", reason.contains("未找到 session 目录"))
        } else {
            check("Scanner.missingRoot.message", false)
        }
    }
}

extension SelfCheck {
    // MARK: - 扫描协调者 + tick 写档：单飞 / 不缩水 / 失败保留 / 不自动扫描
    static func section50(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        let now = support.now
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func waitUntil(_ predicate: @escaping @Sendable () -> Bool) {
            let deadline = Date().addingTimeInterval(5)
            while !predicate(), Date() < deadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.001))
            }
        }
        func makeDefaults(_ tag: String) -> (CountingDefaults, String) {
            let name = "kimi-companion-heatmap-\(tag)-\(UUID().uuidString)"
            let d = CountingDefaults(suiteName: name)!
            d.removePersistentDomain(forName: name)
            return (d, name)
        }
        // 协调者：单飞（忙碌时重复触发不启动第二个）、成功合并 + 裁剪、失败保留存档并给中文原因。
        let (defaults, suiteName) = makeDefaults("coord")
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let archive = DailyUsageArchive(defaults: defaults)
        let todayKey = UsageHeatmapModel.dayKey(now)
        let slow = CountingHistoryScanner(
            result: (["2026-12-26": TokenStats(outputTokens: 42), "2025-12-27": TokenStats(outputTokens: 999)], nil),
            delayNanoseconds: 50_000_000
        )
        let coordinator = UsageHeatmapCoordinator(archive: archive, scanner: slow)
        coordinator.scan()
        check("Coordinator.startsBusy", coordinator.isScanning)
        coordinator.scan()
        waitUntil { !coordinator.isScanning }
        check("Coordinator.singleFlight", slow.callCount == 1)
        check("Coordinator.idleAfterScan", !coordinator.isScanning)
        check("Coordinator.mergesDays", archive.entries["2026-12-26"]?.outputTokens == 42)
        check("Coordinator.prunesOutOfWindow", archive.entries["2025-12-27"] == nil)

        // 扫描进行中 tick 先写入更大的今日值 → 扫描合并后不被旧值盖小。
        let (shrinkDefaults, shrinkSuite) = makeDefaults("shrink")
        defer { shrinkDefaults.removePersistentDomain(forName: shrinkSuite) }
        let shrinkArchive = DailyUsageArchive(defaults: shrinkDefaults)
        let bigToday = TokenStats(outputTokens: 500)
        let smallToday = TokenStats(outputTokens: 100)
        shrinkArchive.recordToday(bigToday, now: now)
        let stale = CountingHistoryScanner(
            result: ([todayKey: smallToday], nil),
            delayNanoseconds: 30_000_000
        )
        let shrinkCoord = UsageHeatmapCoordinator(archive: shrinkArchive, scanner: stale)
        shrinkCoord.scan()
        waitUntil { !shrinkCoord.isScanning }
        check("Coordinator.scanDoesNotShrinkTick", shrinkArchive.entries[todayKey] == bigToday)

        // 失败：存档不动，lastScanFailure 给出中文原因。
        let (failDefaults, failSuite) = makeDefaults("fail")
        defer { failDefaults.removePersistentDomain(forName: failSuite) }
        let failArchive = DailyUsageArchive(defaults: failDefaults)
        failArchive.recordToday(TokenStats(outputTokens: 77), now: now)
        let before = failArchive.entries
        let failing = CountingHistoryScanner(result: (nil, .scanError("未找到 session 目录：/nope")))
        let failCoord = UsageHeatmapCoordinator(archive: failArchive, scanner: failing)
        failCoord.scan()
        waitUntil { !failCoord.isScanning }
        check("Coordinator.failure.archiveUntouched", failArchive.entries == before)
        check("Coordinator.failure.reason", failCoord.lastScanFailure == "未找到 session 目录：/nope")
        check("Coordinator.failure.text",
              UsageHeatmapModel.scanFailureText(failCoord.lastScanFailure ?? "")
              == "扫描失败：未找到 session 目录：/nope")

        // tick 编排：首个 tick 只记录今日用量，不自动扫描历史（fixture 里的旧日期不入档）。
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("kimi-companion-heatmap-tick-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let oldKey = UsageHeatmapModel.dayKey(epochMs: nowMs - 2 * 86_400_000)
        func usageLine(_ ts: Int64, input: Int, output: Int) -> String {
            #"{"type":"usage.record","agentId":"main","model":"DeepSeek/x","usage":{"inputOther":\#(input),"output":\#(output),"inputCacheRead":0,"inputCacheCreation":0},"usageScope":"turn","time":\#(ts)}"# + "\n"
        }
        let wire = root.appendingPathComponent("wd_a/s1/agents/main/wire.jsonl")
        try? fm.createDirectory(at: wire.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data((usageLine(nowMs - 2_000, input: 10, output: 5)
            + usageLine(nowMs - 2 * 86_400_000, input: 3, output: 4)).utf8).write(to: wire)

        func balanceCapture() -> BalanceCapture {
            BalanceCapture(perProvider: [:], configMissing: false, defaultModel: nil, capturedAt: now)
        }
        let (tickDefaults, tickSuite) = makeDefaults("tick")
        defer { tickDefaults.removePersistentDomain(forName: tickSuite) }
        let tickArchive = DailyUsageArchive(defaults: tickDefaults)
        let liveRC = RefreshController(
            balanceSource: FakeBalanceSource(next: balanceCapture()),
            dailySource: LiveDailyUsageSource(reader: WireLogReader(sessionsRoot: root.path)),
            state: AppState()
        )
        liveRC.onDailyCaptured = { snap in
            tickArchive.recordToday(snap.today, now: snap.capturedAt)
        }
        sync { await liveRC.tick() }
        check("Tick.firstRecordsToday", tickArchive.entries[todayKey]?.outputTokens == 5)
        check("Tick.noAutoHistoryScan", tickArchive.entries.count == 1 && tickArchive.entries[oldKey] == nil)

        // 更小的今日值（清理后 tick）不回退；相同值不重复写盘。
        let (shrinkTickDefaults, shrinkTickSuite) = makeDefaults("tick-shrink")
        defer { shrinkTickDefaults.removePersistentDomain(forName: shrinkTickSuite) }
        let tickShrinkArchive = DailyUsageArchive(defaults: shrinkTickDefaults)
        let fakeDaily = FakeDailyUsageSource(next: (
            DailyUsageSnapshot(today: TokenStats(outputTokens: 500, requestCount: 4), capturedAt: now), nil
        ))
        let rc = RefreshController(
            balanceSource: FakeBalanceSource(next: balanceCapture()),
            dailySource: fakeDaily,
            state: AppState()
        )
        rc.onDailyCaptured = { snap in tickShrinkArchive.recordToday(snap.today, now: snap.capturedAt) }
        sync { await rc.tick() }
        check("Tick.fakeRecordsToday", tickShrinkArchive.entries[todayKey]?.outputTokens == 500)
        let writesAfterBig = shrinkTickDefaults.writeCount
        fakeDaily.next = (DailyUsageSnapshot(today: TokenStats(outputTokens: 500, requestCount: 4), capturedAt: now), nil)
        sync { await rc.tick() }
        check("Tick.sameStatsNoWrite", shrinkTickDefaults.writeCount == writesAfterBig)
        fakeDaily.next = (DailyUsageSnapshot(today: TokenStats(outputTokens: 20, requestCount: 1), capturedAt: now), nil)
        sync { await rc.tick() }
        check("Tick.smallerDoesNotShrink", tickShrinkArchive.entries[todayKey]?.outputTokens == 500
            && tickShrinkArchive.entries[todayKey]?.requestCount == 4)

        // 跨零点后首个 tick 也只记录今天，不触发历史扫描；昨天的记录保留。
        let day1 = shanghai(2026, 12, 27, 23, 50)
        let day2 = shanghai(2026, 12, 28, 0, 10)
        let day1Key = UsageHeatmapModel.dayKey(day1)
        let day2Key = UsageHeatmapModel.dayKey(day2)
        let (midDefaults, midSuite) = makeDefaults("midnight")
        defer { midDefaults.removePersistentDomain(forName: midSuite) }
        let midArchive = DailyUsageArchive(defaults: midDefaults)
        let midDaily = FakeDailyUsageSource(next: (DailyUsageSnapshot(
            today: TokenStats(outputTokens: 11), capturedAt: day1
        ), nil))
        let midRC = RefreshController(
            balanceSource: FakeBalanceSource(next: balanceCapture()),
            dailySource: midDaily,
            state: AppState()
        )
        midRC.onDailyCaptured = { snap in midArchive.recordToday(snap.today, now: snap.capturedAt) }
        sync { await midRC.tick() }
        midDaily.next = (DailyUsageSnapshot(today: TokenStats(outputTokens: 22), capturedAt: day2), nil)
        sync { await midRC.tick() }
        check("Tick.midnightKeepsYesterday", midArchive.entries[day1Key]?.outputTokens == 11)
        check("Tick.midnightRecordsToday", midArchive.entries[day2Key]?.outputTokens == 22)
        check("Tick.midnightNoOtherDays", midArchive.entries.count == 2)

        // 快照缺失 / 报错：不写档。
        let (errDefaults, errSuite) = makeDefaults("tick-error")
        defer { errDefaults.removePersistentDomain(forName: errSuite) }
        let errArchive = DailyUsageArchive(defaults: errDefaults)
        let errDaily = FakeDailyUsageSource(next: (nil, .scanError("boom")))
        let errRC = RefreshController(
            balanceSource: FakeBalanceSource(next: balanceCapture()),
            dailySource: errDaily,
            state: AppState()
        )
        errRC.onDailyCaptured = { snap in errArchive.recordToday(snap.today, now: snap.capturedAt) }
        sync { await errRC.tick() }
        check("Tick.errorNoArchive", errArchive.entries.isEmpty && errDefaults.writeCount == 0)

        // 同一轮既返回快照又报错：按「本轮报错不写」处理。
        let (bothDefaults, bothSuite) = makeDefaults("tick-both")
        defer { bothDefaults.removePersistentDomain(forName: bothSuite) }
        let bothArchive = DailyUsageArchive(defaults: bothDefaults)
        let bothDaily = FakeDailyUsageSource(next: (
            DailyUsageSnapshot(today: TokenStats(outputTokens: 9), capturedAt: now), .scanError("partial")
        ))
        let bothRC = RefreshController(
            balanceSource: FakeBalanceSource(next: balanceCapture()),
            dailySource: bothDaily,
            state: AppState()
        )
        bothRC.onDailyCaptured = { snap in bothArchive.recordToday(snap.today, now: snap.capturedAt) }
        sync { await bothRC.tick() }
        check("Tick.snapshotWithErrorSkipsArchive", bothArchive.entries.isEmpty && bothDefaults.writeCount == 0)
    }
}

/// 可计数 / 可延迟的假历史扫描器（SelfCheck 断言单飞与合并时机用）。
final class CountingHistoryScanner: DailyHistoryScanning, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let result: ([String: TokenStats]?, SnapshotError?)
    private let delayNanoseconds: UInt64

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    init(result: ([String: TokenStats]?, SnapshotError?), delayNanoseconds: UInt64 = 0) {
        self.result = result
        self.delayNanoseconds = delayNanoseconds
    }

    func scan() async -> ([String: TokenStats]?, SnapshotError?) {
        lock.withLock { calls += 1 }
        if delayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: delayNanoseconds)
        }
        return result
    }
}

extension SelfCheck {
    // MARK: - 菜单入口与热力图配色
    static func section51(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        let pinned = shanghai(2026, 12, 28, 12, 0)
        let daily = DailyUsageSnapshot(
            today: TokenStats(inputTokens: 18_938, outputTokens: 187, cacheReadTokens: 145_024, requestCount: 137),
            recentPerformance: RecentPerformance(samples: [
                StepPerformance(outputTokens: 100, decodeMs: 1000, firstTokenMs: 4400, finishReason: "end_turn"),
            ]),
            capturedAt: pinned
        )
        let items = StatusBarPresenter.renderMenu(.init(daily: daily), now: pinned)
        let titles = items.map(\.title)
        let heatmapIdx = titles.firstIndex(of: "用量热力图…")
        check("Menu.heatmap.entryPresent", heatmapIdx != nil)
        if let idx = heatmapIdx {
            check("Menu.heatmap.action", items[idx].action == .showUsageHeatmap)
            check("Menu.heatmap.enabled", items[idx].enabled)
            // 在合并用量块末尾：今日行、性能行之后，下一个分隔线之前。
            let todayIdx = titles.firstIndex { $0.hasPrefix("今日 · 请求") }
            let perfIdx = titles.firstIndex { $0.hasPrefix("近") }
            check("Menu.heatmap.afterUsageRows",
                  (todayIdx.map { idx > $0 } ?? false) && (perfIdx.map { idx > $0 } ?? false))
            check("Menu.heatmap.beforeMenuBarSelection",
                  StatusBarPresenter.renderMenu(.init(daily: daily), now: pinned)
                      .map(\.title).firstIndex(of: "菜单栏显示").map { idx < $0 } ?? false)
            let isSeparatorAfter = items[(idx + 1)...].first.map { $0.title.isEmpty && $0.action == nil } ?? false
            check("Menu.heatmap.followedBySeparator", isSeparatorAfter)
        }
        // 没有今日快照 / 报错时，热力图入口依然可达。
        let errorTitles = StatusBarPresenter.renderMenu(.init(lastDailyError: "扫描失败"), now: pinned).map(\.title)
        check("Menu.heatmap.entryWithError", errorTitles.contains("用量热力图…"))
        let emptyTitles = StatusBarPresenter.renderMenu(.init(), now: pinned).map(\.title)
        check("Menu.heatmap.entryWithoutDaily", emptyTitles.contains("用量热力图…"))

        // 五档配色在浅色 / 深色模式下都是五种不同颜色（空格 + 四档绿）。
        for dark in [false, true] {
            let colors = (0...4).map { HeatmapPalette.nsColor(level: $0, dark: dark) }
            check("Heatmap.palette.fiveDistinct.\(dark)", Set(colors.map(\.hashValue)).count == 5)
        }
        check("Heatmap.palette.outOfRangeFallsBackToEmpty",
              HeatmapPalette.nsColor(level: 99, dark: false) == HeatmapPalette.nsColor(level: 0, dark: false))
    }
}
