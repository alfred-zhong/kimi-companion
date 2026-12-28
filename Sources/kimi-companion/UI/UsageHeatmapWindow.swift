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
    static let defaultSize = NSSize(width: 840, height: 300)
    static let minimumSize = NSSize(width: 820, height: 280)
    private var window: NSWindow?
    private let archive: DailyUsageArchive
    private let coordinator: UsageHeatmapCoordinator

    public init(archive: DailyUsageArchive, coordinator: UsageHeatmapCoordinator) {
        self.archive = archive
        self.coordinator = coordinator
    }

    public func show() {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = UsageHeatmapView(archive: archive, coordinator: coordinator)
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

/// 热力图窗口内容。
///
/// 刻意不用 `@State` / `@StateObject` / `@Environment` / `@Bindable`：CommandLineTools-only 环境
/// 缺 `libSwiftUIMacros.dylib`（同 `SettingsView`）。观察 `DailyUsageArchive` 与
/// `UsageHeatmapCoordinator` 的 `@ObservedObject` 即可在 tick 写档 / 全量扫描完成后自动刷新。
private struct UsageHeatmapView: View {
    @ObservedObject var archive: DailyUsageArchive
    @ObservedObject var coordinator: UsageHeatmapCoordinator

    private static let rowLabelWidth: CGFloat = 24

    var body: some View {
        let snapshot = UsageHeatmapModel.render(entries: archive.entries, now: Date())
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
                    Color.clear.frame(width: Self.rowLabelWidth, height: 10)
                    MonthLabelsRow(labels: snapshot.monthLabels)
                }
                HStack(alignment: .top, spacing: 6) {
                    WeekdayLabelsColumn(labels: snapshot.weekdayLabels)
                        .frame(width: Self.rowLabelWidth)
                    HeatmapGrid(cells: snapshot.cells, entries: archive.entries)
                }
            }
            Spacer(minLength: 0)
            HeatmapLegend()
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
    static let cellSize: CGFloat = 11
    static let cellSpacing: CGFloat = 3
    static let cellStep: CGFloat = cellSize + cellSpacing
    static let gridWidth: CGFloat = CGFloat(UsageHeatmapModel.weekCount) * cellSize
        + CGFloat(UsageHeatmapModel.weekCount - 1) * cellSpacing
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
            ForEach(0..<7, id: \.self) { row in
                Text(labels.first { $0.row == row }?.text ?? "")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: HeatmapMetrics.cellSize, alignment: .leading)
            }
        }
    }
}

private struct HeatmapGrid: View {
    let cells: [UsageHeatmapModel.HeatmapCell]
    let entries: [String: TokenStats]

    var body: some View {
        HStack(alignment: .top, spacing: HeatmapMetrics.cellSpacing) {
            ForEach(0..<UsageHeatmapModel.weekCount, id: \.self) { column in
                VStack(spacing: HeatmapMetrics.cellSpacing) {
                    ForEach(0..<7, id: \.self) { row in
                        cellView(column: column, row: row)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func cellView(column: Int, row: Int) -> some View {
        let index = column * 7 + row
        if index < cells.count {
            let cell = cells[index]
            if cell.isFuture {
                Color.clear
                    .frame(width: HeatmapMetrics.cellSize, height: HeatmapMetrics.cellSize)
            } else {
                RoundedRectangle(cornerRadius: 2)
                    .fill(HeatmapPalette.color(level: cell.level))
                    .frame(width: HeatmapMetrics.cellSize, height: HeatmapMetrics.cellSize)
                    .help(UsageHeatmapModel.tooltip(dayKey: cell.key, stats: entries[cell.key]))
            }
        } else {
            Color.clear
                .frame(width: HeatmapMetrics.cellSize, height: HeatmapMetrics.cellSize)
        }
    }
}

private struct HeatmapLegend: View {
    var body: some View {
        HStack(spacing: 4) {
            Spacer()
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
