import AgentSpeedCore
import SwiftUI

/// Calendar heatmap card inside Usage History: shows daily output or cost intensity across recent weeks (up to 26 weeks
/// or the active range), with hover details and click-to-reveal in the daily table. Rendered only while the History
/// window is open (zero idle overhead).
struct HistoryHeatmapCard: View {
    let model: HistoryViewModel

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredDay: DayKey?

    private static let cellSize: CGFloat = 12
    private static let cellGap: CGFloat = 3
    private static let minWeeks = 16
    private static let maxWeeks = 26

    var body: some View {
        let content = model.content
        let l10n = model.l10n
        let dark = colorScheme == .dark
        let tint = HistoryPalette.tint(content.source, dark: dark)
        let summaryByDay = Dictionary(uniqueKeysWithValues: content.days.map { ($0.day, $0) })
        let grid = buildGrid(today: content.today, range: content.range, summaries: summaryByDay)
        let metric = model.chartMetric == .cost ? HistoryChartMetric.cost : .output
        let maxVal = grid.allDays.compactMap { summaryByDay[$0]?.value(metric) }.filter { $0 > 0 }.max() ?? 0

        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                Text(l10n("history.heatmap.title"))
                    .font(HistoryFont.sectionTitle)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: Spacing.s)
                if let hovered = hoveredDay {
                    Text(hoverSummary(day: hovered, summary: summaryByDay[hovered], today: content.today,
                                      money: content.money, l10n: l10n))
                        .font(HistoryFont.cardNote.monospacedDigit())
                        .foregroundStyle(.historySecondary)
                        .lineLimit(1)
                } else {
                    legend(tint: tint, dark: dark, l10n: l10n)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 4) {
                    // Month markers aligned to columns
                    HStack(spacing: Self.cellGap) {
                        ForEach(Array(grid.weeks.enumerated()), id: \.offset) { idx, _ in
                            Color.clear
                                .frame(width: Self.cellSize, height: 12)
                                .overlay(alignment: .leading) {
                                    if let label = grid.monthLabels[idx] {
                                        Text(label)
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundStyle(.historySecondary)
                                            .fixedSize()
                                    }
                                }
                        }
                    }
                    .frame(height: 12)

                    HStack(alignment: .top, spacing: Self.cellGap) {
                        ForEach(Array(grid.weeks.enumerated()), id: \.offset) { _, week in
                            VStack(spacing: Self.cellGap) {
                                ForEach(0..<7, id: \.self) { row in
                                    if let day = week[row] {
                                        let summary = summaryByDay[day]
                                        let val = summary?.value(metric) ?? 0
                                        let level = Self.level(value: val, max: maxVal)
                                        let inRange = content.range.contains(day)
                                        let isHovered = hoveredDay == day
                                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                            .fill(cellColor(level: level, tint: tint, dark: dark, inRange: inRange))
                                            .overlay {
                                                if isHovered {
                                                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                                        .stroke(Color.primary.opacity(0.65), lineWidth: 1)
                                                }
                                            }
                                            .frame(width: Self.cellSize, height: Self.cellSize)
                                            .onHover { inside in
                                                if inside { hoveredDay = day } else if hoveredDay == day { hoveredDay = nil }
                                            }
                                            .onTapGesture {
                                                if summary != nil, inRange {
                                                    model.interaction.revealInTable(day)
                                                }
                                            }
                                    } else {
                                        Color.clear.frame(width: Self.cellSize, height: Self.cellSize)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, 14)
        .historyCard()
    }

    private func legend(tint: Color, dark: Bool, l10n: Localizer) -> some View {
        HStack(spacing: 4) {
            Text(l10n("history.heatmap.less"))
                .font(.system(size: 10))
                .foregroundStyle(.historySecondary)
            ForEach(0..<5, id: \.self) { level in
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(cellColor(level: level, tint: tint, dark: dark, inRange: true))
                    .frame(width: 9, height: 9)
            }
            Text(l10n("history.heatmap.more"))
                .font(.system(size: 10))
                .foregroundStyle(.historySecondary)
        }
        .accessibilityHidden(true)
    }

    private func hoverSummary(day: DayKey, summary: DaySummary?, today: DayKey, money: HistoryMoney, l10n: Localizer) -> String {
        let dateText = HistoryText.shortDate(day, today: today, l10n)
        guard let summary, summary.hasUsage else {
            return "\(dateText) · \(l10n("history.heatmap.noActivity"))"
        }
        var parts = [dateText, SpeedFormat.tokens(summary.output)]
        if summary.cost.microUsd > 0 {
            parts.append(money.amount(summary.cost.microUsd))
        }
        if let ratio = summary.cacheHitRatio {
            parts.append("\(l10n("telemetry.kpi.cache")) \(Int((ratio * 100).rounded()))%")
        }
        return parts.joined(separator: " · ")
    }

    private func cellColor(level: Int, tint: Color, dark: Bool, inRange: Bool) -> Color {
        let empty = Color.primary.opacity(dark ? 0.07 : 0.06)
        guard level > 0 else { return empty }
        let alphas: [Double] = [0, 0.24, 0.46, 0.70, 0.94]
        let base = tint.opacity(alphas[min(4, max(1, level))])
        return inRange ? base : base.opacity(0.45)
    }

    private static func level(value: Double, max: Double) -> Int {
        guard value > 0, max > 0 else { return 0 }
        let ratio = value / max
        if ratio >= 0.75 { return 4 }
        if ratio >= 0.45 { return 3 }
        if ratio >= 0.20 { return 2 }
        return 1
    }

    private struct HeatmapGrid {
        var weeks: [[DayKey?]]
        var monthLabels: [Int: String]
        var allDays: [DayKey]
    }

    private func buildGrid(today: DayKey, range: DayRange, summaries: [DayKey: DaySummary]) -> HeatmapGrid {
        let calendar = HistoryDates.calendar
        let endDay = min(today, range.end)
        let spanDays = max(Self.minWeeks * 7, min(Self.maxWeeks * 7, range.count))
        let startDay = endDay.adding(days: -(spanDays - 1))

        // Align start to Monday (weekday: 1 = Sun ... 7 = Sat).
        let offsetFromMon = (startDay.weekday + 5) % 7
        let alignedStart = startDay.adding(days: -offsetFromMon)

        var weeks: [[DayKey?]] = []
        var monthLabels: [Int: String] = [:]
        var allDays: [DayKey] = []
        var cursor = alignedStart
        var lastMonth = -1

        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = model.l10n.locale
        formatter.setLocalizedDateFormatFromTemplate("MMM")

        while cursor <= endDay && weeks.count < Self.maxWeeks {
            var col: [DayKey?] = Array(repeating: nil, count: 7)
            let weekIdx = weeks.count
            for row in 0..<7 {
                if cursor <= endDay {
                    col[row] = cursor
                    allDays.append(cursor)
                    if cursor.month != lastMonth, row <= 3 {
                        monthLabels[weekIdx] = formatter.string(from: cursor.date(in: calendar))
                        lastMonth = cursor.month
                    }
                }
                cursor = cursor.adding(days: 1)
            }
            weeks.append(col)
        }
        return HeatmapGrid(weeks: weeks, monthLabels: monthLabels, allDays: allDays)
    }
}
