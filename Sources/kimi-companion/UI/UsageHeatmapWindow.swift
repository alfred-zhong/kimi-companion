import AppKit
import SwiftUI

/// 用量热力图窗口的五档配色（浅色 / 深色模式各自一套：空格浅灰 + 四档绿）。
enum HeatmapPalette {
    static func nsColor(level: Int, dark: Bool) -> NSColor {
        let table = dark ? darkColors : lightColors
        guard table.indices.contains(level) else { return table[0] }
        return table[level]
    }

    static func color(level: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return nsColor(level: level, dark: isDark)
        })
    }

    /// 悬停气泡底色：浅色模式深灰 `#323232`，深色模式稍亮 `#3C3C3F`，保持 GitHub 深色气泡观感。
    static var tooltipBackground: Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark ? rgb(60, 60, 63) : rgb(50, 50, 50)
        })
    }

    private static func rgb(_ r: Int, _ g: Int, _ b: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(r) / 255.0, green: CGFloat(g) / 255.0, blue: CGFloat(b) / 255.0, alpha: 1)
    }

    private static let lightColors: [NSColor] = [
        rgb(235, 237, 240),  // 空日
        rgb(155, 233, 168),  // 强度 1
        rgb(64, 196, 99),    // 强度 2
        rgb(48, 161, 78),    // 强度 3
        rgb(33, 110, 57),    // 强度 4
    ]

    private static let darkColors: [NSColor] = [
        rgb(45, 51, 59),
        rgb(14, 68, 41),
        rgb(0, 109, 50),
        rgb(38, 166, 65),
        rgb(57, 211, 83),
    ]
}

/// 用量热力图窗口控制器：独立 `NSWindow`（可关闭、可移动、非模态、关闭即释放）。
/// 沿用偏好设置窗口的模式（`NSHostingController` + `NSWindow`，`windowWillClose` 置 nil）。
public final class UsageHeatmapWindowController: NSObject, NSWindowDelegate {
    static let defaultSize = NSSize(width: 840, height: 320)
    static let minimumSize = NSSize(width: 820, height: 320)
    private var window: NSWindow?
    private let archive: DailyUsageArchive
    private let coordinator: UsageHeatmapCoordinator
    private let hover = HeatmapHoverState()

    public init(archive: DailyUsageArchive, coordinator: UsageHeatmapCoordinator) {
        self.archive = archive
        self.coordinator = coordinator
    }

    public func show() {
        // 重开窗口先重读存档（与偏好设置窗口「再次打开时重新读取」同款）。
        archive.reload()
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        hover.clear()
        let view = UsageHeatmapView(
            archive: archive,
            coordinator: coordinator,
            clock: HeatmapClock(),
            hover: hover
        )
        let host = NSHostingController(rootView: view)
        let w = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        w.contentViewController = host
        w.contentMinSize = Self.minimumSize
        w.setContentSize(Self.defaultSize)
        w.title = "用量热力图"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

/// 窗口内的时间推进：只在本地自然日变化时发布新时刻，让跨零点的空闲窗口按新「今日」重绘可见窗口。
/// 用 `ObservableObject` + `Timer`（不引入 `DispatchQueue`）。
private final class HeatmapClock: ObservableObject {
    @Published private(set) var now = Date()
    private var timer: Timer?

    init() {
        let nextMidnight = UsageHeatmapModel.localCalendar.nextDate(
            after: Date(),
            matching: DateComponents(hour: 0, minute: 0, second: 1),
            matchingPolicy: .nextTime
        ) ?? Date().addingTimeInterval(60)
        let timer = Timer(fire: nextMidnight, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.now = Date()
                self?.scheduleNext()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    deinit { timer?.invalidate() }

    private func scheduleNext() {
        timer?.invalidate()
        let nextMidnight = UsageHeatmapModel.localCalendar.nextDate(
            after: Date(),
            matching: DateComponents(hour: 0, minute: 0, second: 1),
            matchingPolicy: .nextTime
        ) ?? Date().addingTimeInterval(60)
        let timer = Timer(fire: nextMidnight, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.now = Date()
                self?.scheduleNext()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
}

/// 悬停状态：当前指针命中的格子 key 或月份 key（nil = 无悬停 / 落在空格或未来格）。
/// 网格与柱状图共用这一份状态、同时只出一个气泡（进入一边即清掉另一边）。
/// 用 `ObservableObject` 承载（视图不得用 `@State` 等宏展开属性），坐标由
/// `onContinuousHover` 即时回传，不经过系统 tooltip 的延迟。
private final class HeatmapHoverState: ObservableObject {
    @Published var hoveredKey: String?
    @Published var hoveredMonthKey: String?

    func hoverDay(_ key: String?) {
        if hoveredKey != key { hoveredKey = key }
        if key != nil, hoveredMonthKey != nil { hoveredMonthKey = nil }
    }

    func hoverMonth(_ monthKey: String?) {
        if hoveredMonthKey != monthKey { hoveredMonthKey = monthKey }
        if monthKey != nil, hoveredKey != nil { hoveredKey = nil }
    }

    func clear() {
        if hoveredKey != nil { hoveredKey = nil }
        if hoveredMonthKey != nil { hoveredMonthKey = nil }
    }
}

/// 热力图窗口内容。
///
/// 刻意不用 `@State` / `@StateObject` / `@Environment` / `@Bindable`：CommandLineTools-only 环境
/// 缺 `libSwiftUIMacros.dylib`（同 `SettingsView`）。观察 `DailyUsageArchive` 与
/// `UsageHeatmapCoordinator` 的 `@ObservedObject` 即可在 tick 写档 / 全量扫描完成后自动刷新。
private struct UsageHeatmapView: View {
    @ObservedObject var archive: DailyUsageArchive
    @ObservedObject var coordinator: UsageHeatmapCoordinator
    @ObservedObject var clock: HeatmapClock
    @ObservedObject var hover: HeatmapHoverState

    var body: some View {
        let snapshot = UsageHeatmapModel.render(entries: archive.entries, now: clock.now)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(snapshot.title)
                    .font(.title3.weight(.semibold))
                Spacer()
                Button(UsageHeatmapModel.scanButtonLabel(isScanning: coordinator.isScanning)) {
                    coordinator.scan()
                }
                .disabled(coordinator.isScanning)
            }
            if let hint = snapshot.hint {
                Text(hint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let failure = coordinator.lastScanFailure {
                Text(UsageHeatmapModel.scanFailureText(failure))
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Color.clear.frame(width: HeatmapMetrics.rowLabelWidth, height: 10)
                    MonthLabelsRow(labels: snapshot.monthLabels)
                }
                HStack(alignment: .top, spacing: 6) {
                    WeekdayLabelsColumn(labels: snapshot.weekdayLabels)
                        .frame(width: HeatmapMetrics.rowLabelWidth)
                    HeatmapGrid(cells: snapshot.cells, entries: archive.entries, hover: hover)
                }
                HStack(spacing: 6) {
                    Color.clear.frame(width: HeatmapMetrics.rowLabelWidth, height: 1)
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        HeatmapLegend()
                    }
                    .frame(width: HeatmapMetrics.gridWidth)
                }
                HStack(alignment: .top, spacing: 6) {
                    Color.clear.frame(width: HeatmapMetrics.rowLabelWidth, height: 1)
                    MonthBarChart(bars: snapshot.monthBars, hover: hover)
                }
                .padding(.top, 16)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(
            minWidth: UsageHeatmapWindowController.minimumSize.width,
            maxWidth: .infinity,
            minHeight: UsageHeatmapWindowController.minimumSize.height,
            maxHeight: .infinity,
            alignment: .topLeading
        )
    }
}

private enum HeatmapMetrics {
    static let cellSize: CGFloat = UsageHeatmapModel.cellSize
    static let cellSpacing: CGFloat = UsageHeatmapModel.cellSpacing
    static let cellStep: CGFloat = UsageHeatmapModel.cellStep
    static let rowLabelWidth: CGFloat = 24
    static let gridWidth: CGFloat = UsageHeatmapModel.gridWidth
    static let tooltipSize = CGSize(width: 360, height: 56)
    static let chartHeight: CGFloat = 96
}

private struct MonthLabelsRow: View {
    let labels: [UsageHeatmapModel.MonthLabel]

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(labels.enumerated()), id: \.offset) { _, label in
                Text(label.text)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .offset(x: CGFloat(label.column) * HeatmapMetrics.cellStep)
            }
        }
        .frame(width: HeatmapMetrics.gridWidth, height: 10, alignment: .topLeading)
    }
}

private struct WeekdayLabelsColumn: View {
    let labels: [UsageHeatmapModel.WeekdayLabel]

    var body: some View {
        VStack(alignment: .leading, spacing: HeatmapMetrics.cellSpacing) {
            ForEach(0..<UsageHeatmapModel.rowsPerWeek, id: \.self) { row in
                Text(labels.first { $0.row == row }?.text ?? "")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .frame(width: HeatmapMetrics.rowLabelWidth, height: HeatmapMetrics.cellSize, alignment: .leading)
            }
        }
    }
}

private struct HeatmapGrid: View {
    let cells: [UsageHeatmapModel.HeatmapCell]
    let entries: [String: TokenStats]
    @ObservedObject var hover: HeatmapHoverState

    var body: some View {
        ZStack(alignment: .topLeading) {
            HStack(alignment: .top, spacing: HeatmapMetrics.cellSpacing) {
                ForEach(0..<UsageHeatmapModel.weekCount, id: \.self) { column in
                    VStack(spacing: HeatmapMetrics.cellSpacing) {
                        ForEach(0..<UsageHeatmapModel.rowsPerWeek, id: \.self) { row in
                            cellView(column: column, row: row)
                        }
                    }
                }
            }
            if let hovered = hoveredCell {
                HeatmapTooltipView(
                    text: UsageHeatmapModel.tooltip(dayKey: hovered.key, stats: entries[hovered.key])
                )
                .positionedTooltip(
                    at: UsageHeatmapModel.tooltipOrigin(
                        column: hovered.column,
                        row: hovered.row,
                        tooltipSize: HeatmapMetrics.tooltipSize
                    ),
                    in: HeatmapMetrics.tooltipSize
                )
                .allowsHitTesting(false)
            }
        }
        .frame(width: HeatmapMetrics.gridWidth, height: UsageHeatmapModel.gridHeight, alignment: .topLeading)
        .onContinuousHover { phase in
            switch phase {
            case .active(let location):
                let key = UsageHeatmapModel.cell(at: location, in: cells)?.key
                hover.hoverDay(key)
            case .ended:
                hover.clear()
            }
        }
    }

    private var hoveredCell: UsageHeatmapModel.HeatmapCell? {
        guard let key = hover.hoveredKey else { return nil }
        return cells.first { $0.key == key && !$0.isFuture }
    }

    @ViewBuilder
    private func cellView(column: Int, row: Int) -> some View {
        let index = column * UsageHeatmapModel.rowsPerWeek + row
        if index < cells.count {
            let cell = cells[index]
            if cell.isFuture {
                Color.clear
                    .frame(width: HeatmapMetrics.cellSize, height: HeatmapMetrics.cellSize)
            } else {
                RoundedRectangle(cornerRadius: 2)
                    .fill(HeatmapPalette.color(level: cell.level))
                    .frame(width: HeatmapMetrics.cellSize, height: HeatmapMetrics.cellSize)
                    .overlay {
                        if hover.hoveredKey == cell.key {
                            RoundedRectangle(cornerRadius: 2)
                                .strokeBorder(Color.primary.opacity(0.65), lineWidth: 1)
                        }
                    }
            }
        } else {
            Color.clear
                .frame(width: HeatmapMetrics.cellSize, height: HeatmapMetrics.cellSize)
        }
    }
}

/// 按月柱状图：与上方网格同宽同起点，每根柱按月份标签分带，高度为该自然月合计 token 的线性刻度。
/// 整条月列带为悬停命中区，命中时柱体描边并显示月份明细气泡；合计为 0 的月不画柱、不命中。
private struct MonthBarChart: View {
    let bars: [UsageHeatmapModel.MonthBar]
    @ObservedObject var hover: HeatmapHoverState

    private var maxValue: Int {
        bars.map(\.stats.realConsumptionTokens).max() ?? 0
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(width: HeatmapMetrics.gridWidth, height: 1)
                .offset(y: HeatmapMetrics.chartHeight - 1)
            ForEach(Array(bars.enumerated()), id: \.offset) { _, bar in
                barView(bar)
            }
            if let hovered = bars.first(where: { $0.monthKey == hover.hoveredMonthKey }) {
                HeatmapTooltipView(
                    text: UsageHeatmapModel.monthTooltip(monthKey: hovered.monthKey, stats: hovered.stats)
                )
                .positionedTooltip(
                    at: UsageHeatmapModel.monthTooltipOrigin(
                        bar: hovered,
                        maxValue: maxValue,
                        tooltipSize: HeatmapMetrics.tooltipSize,
                        chartHeight: HeatmapMetrics.chartHeight
                    ),
                    in: HeatmapMetrics.tooltipSize
                )
                .allowsHitTesting(false)
            }
        }
        .frame(width: HeatmapMetrics.gridWidth, height: HeatmapMetrics.chartHeight, alignment: .topLeading)
        .onContinuousHover { phase in
            switch phase {
            case .active(let location):
                let monthKey = UsageHeatmapModel.monthBar(
                    at: location,
                    in: bars,
                    chartHeight: HeatmapMetrics.chartHeight
                )?.monthKey
                hover.hoverMonth(monthKey)
            case .ended:
                hover.clear()
            }
        }
    }

    @ViewBuilder
    private func barView(_ bar: UsageHeatmapModel.MonthBar) -> some View {
        let range = UsageHeatmapModel.monthBandRange(bar)
        let bandWidth = range.end - range.start
        let width = UsageHeatmapModel.monthBarWidth(bandWidth: bandWidth)
        let height = UsageHeatmapModel.monthBarHeight(
            value: bar.stats.realConsumptionTokens,
            maxValue: maxValue,
            chartHeight: HeatmapMetrics.chartHeight
        )
        if height > 0 {
            RoundedRectangle(cornerRadius: 2)
                .fill(HeatmapPalette.color(level: 4).opacity(bar.isCurrentMonth ? 0.5 : 1))
                .frame(width: width, height: height)
                .overlay {
                    if hover.hoveredMonthKey == bar.monthKey {
                        RoundedRectangle(cornerRadius: 2)
                            .strokeBorder(Color.primary.opacity(0.65), lineWidth: 1)
                    }
                }
                .offset(x: range.start + (bandWidth - width) / 2, y: HeatmapMetrics.chartHeight - height)
        }
    }
}

/// GitHub 风格的悬停气泡：深色圆角矩形 + 白色两行文字，随指针即时出现。
private struct HeatmapTooltipView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white)
            .multilineTextAlignment(.leading)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(width: HeatmapMetrics.tooltipSize.width - 20, alignment: .leading)
            .padding(.horizontal, 10)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(HeatmapPalette.tooltipBackground)
                    .shadow(color: .black.opacity(0.28), radius: 6, y: 2)
            )
            .frame(width: HeatmapMetrics.tooltipSize.width, height: HeatmapMetrics.tooltipSize.height)
    }
}

private extension View {
    /// 以左上角为原点定位一块固定尺寸的视图。
    func positionedTooltip(at origin: CGPoint, in size: CGSize) -> some View {
        self.frame(width: size.width, height: size.height, alignment: .leading)
            .offset(x: origin.x, y: origin.y)
    }
}

private struct HeatmapLegend: View {
    var body: some View {
        HStack(spacing: 4) {
            Text("Less")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            ForEach(0..<5, id: \.self) { level in
                RoundedRectangle(cornerRadius: 2)
                    .fill(HeatmapPalette.color(level: level))
                    .frame(width: HeatmapMetrics.cellSize, height: HeatmapMetrics.cellSize)
            }
            Text("More")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
    }
}
