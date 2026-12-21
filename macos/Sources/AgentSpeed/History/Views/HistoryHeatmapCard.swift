import AgentSpeedCore
import SwiftUI

/// Calendar heatmap card inside Usage History: shows daily or weekly total token intensity (`input + output`) across
/// recent weeks (up to 26 weeks or the active range), with hover details, week-column highlight, and click-to-reveal in
/// the daily table. Rendered only while the History window is open (zero idle overhead).
struct HistoryHeatmapCard: View {
    private enum Granularity: String, CaseIterable, Identifiable {
        case day, week
        var id: String { rawValue }
    }

    let model: HistoryViewModel

    @Environment(\.colorScheme) private var colorScheme
    @State private var granularity: Granularity = .day
    @State private var hoveredDay: DayKey?
    @State private var hoveredWeek: Int?

    private static let cellSize: CGFloat = 12
    private static let cellGap: CGFloat = 3
    private static let columnHeight: CGFloat = cellSize * 7 + cellGap * 6
    private static let minWeeks = 16
    private static let maxWeeks = 26

    var body: some View {
        let content = model.content
        let l10n = model.l10n
        let dark = colorScheme == .dark
        let tint = HistoryPalette.tint(content.source, dark: dark)
        let summaryByDay = Dictionary(uniqueKeysWithValues: content.days.map { ($0.day, $0) })
        let grid = buildGrid(today: content.today, range: content.range, summaries: summaryByDay)
        let maxDayVal = grid.allDays.compactMap { summaryByDay[$0].map { Double($0.totalTokens) } }.filter { $0 > 0 }.max() ?? 0
        let maxWeekVal = grid.weekSummaries.map { Double($0.totalTokens) }.filter { $0 > 0 }.max() ?? 0

        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(alignment: .center, spacing: Spacing.s) {
                Text(l10n("history.heatmap.title"))
                    .font(HistoryFont.sectionTitle)
                    .accessibilityAddTraits(.isHeader)
                Picker(l10n("history.heatmap.title"), selection: $granularity) {
                    Text(l10n("history.heatmap.granularity.day")).tag(Granularity.day)
                    Text(l10n("history.heatmap.granularity.week")).tag(Granularity.week)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                Spacer(minLength: Spacing.s)
                if granularity == .day, let hovered = hoveredDay {
                    let week = hoveredWeek.flatMap { grid.weekSummaries[safe: $0] }
                    Text(dayHoverSummary(day: hovered, summary: summaryByDay[hovered], week: week,
                                         today: content.today, money: content.money, l10n: l10n))
                        .font(HistoryFont.cardNote.monospacedDigit())
                        .foregroundStyle(.historySecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                } else if granularity == .week, let weekIdx = hoveredWeek, let week = grid.weekSummaries[safe: weekIdx] {
                    Text(weekHoverSummary(week: week, today: content.today, money: content.money, l10n: l10n))
                        .font(HistoryFont.cardNote.monospacedDigit())
                        .foregroundStyle(.historySecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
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
                        if granularity == .day {
                            ForEach(Array(grid.weeks.enumerated()), id: \.offset) { weekIdx, week in
                                dayColumn(weekIdx: weekIdx, week: week, summaryByDay: summaryByDay,
                                          maxDayVal: maxDayVal, range: content.range, tint: tint, dark: dark)
                            }
                        } else {
                            ForEach(Array(grid.weekSummaries.enumerated()), id: \.offset) { weekIdx, week in
                                weekColumn(weekIdx: weekIdx, week: week, maxWeekVal: maxWeekVal, tint: tint, dark: dark)
                            }
                        }
                    }
                }
                .padding(.vertical, 3)
                .padding(.horizontal, 3)
            }
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, 14)
        .historyCard()
        .onChange(of: granularity) { _, _ in
            hoveredDay = nil
            hoveredWeek = nil
        }
    }

    private func dayColumn(
        weekIdx: Int, week: [DayKey?], summaryByDay: [DayKey: DaySummary],
        maxDayVal: Double, range: DayRange, tint: Color, dark: Bool
    ) -> some View {
        let isWeekHovered = hoveredWeek == weekIdx
        return VStack(spacing: Self.cellGap) {
            ForEach(0..<7, id: \.self) { row in
                if let day = week[row] {
                    let summary = summaryByDay[day]
                    let val = Double(summary?.totalTokens ?? 0)
                    let level = Self.level(value: val, max: maxDayVal)
                    let inRange = range.contains(day)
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
                            if inside {
                                hoveredDay = day
                                hoveredWeek = weekIdx
                            } else if hoveredDay == day {
                                hoveredDay = nil
                                hoveredWeek = nil
                            }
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
        .background {
            if isWeekHovered {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(dark ? 0.08 : 0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(Color.primary.opacity(dark ? 0.22 : 0.15), lineWidth: 0.75)
                    )
                    .padding(.horizontal, -1.5)
                    .padding(.vertical, -2)
            }
        }
    }

    private func weekColumn(weekIdx: Int, week: WeekSummary, maxWeekVal: Double, tint: Color, dark: Bool) -> some View {
        let level = Self.level(value: Double(week.totalTokens), max: maxWeekVal)
        let isHovered = hoveredWeek == weekIdx
        let filledHeight = CGFloat(week.dayCount) * Self.cellSize + CGFloat(max(0, week.dayCount - 1)) * Self.cellGap
        return ZStack(alignment: .top) {
            if week.dayCount < 7 {
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .fill(Color.primary.opacity(dark ? 0.035 : 0.03))
                    .frame(width: Self.cellSize, height: Self.columnHeight)
            }
            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                .fill(cellColor(level: level, tint: tint, dark: dark, inRange: week.anyInRange))
                .frame(width: Self.cellSize, height: filledHeight)
        }
        .frame(width: Self.cellSize, height: Self.columnHeight, alignment: .top)
        .overlay {
            if isHovered {
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .stroke(Color.primary.opacity(0.65), lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in
            if inside {
                hoveredWeek = weekIdx
            } else if hoveredWeek == weekIdx {
                hoveredWeek = nil
            }
        }
        .onTapGesture {
            if let revealDay = week.revealDay {
                model.interaction.revealInTable(revealDay)
            }
        }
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

    private func dayHoverSummary(day: DayKey, summary: DaySummary?, week: WeekSummary?,
                                 today: DayKey, money: HistoryMoney, l10n: Localizer) -> String {
        let dateText = HistoryText.shortDate(day, today: today, l10n)
        var parts: [String]
        if let summary, summary.hasUsage {
            parts = [dateText, SpeedFormat.tokens(summary.totalTokens)]
            if summary.cost.microUsd > 0 {
                parts.append(money.amount(summary.cost.microUsd))
            }
            if let ratio = summary.cacheHitRatio {
                parts.append("\(l10n("telemetry.kpi.cache")) \(Int((ratio * 100).rounded()))%")
            }
        } else {
            parts = [dateText, l10n("history.heatmap.noActivity")]
        }
        if let week, week.hasUsage {
            parts.append(l10n("history.heatmap.weekTotal", SpeedFormat.tokens(week.totalTokens)))
        }
        return parts.joined(separator: " · ")
    }

    private func weekHoverSummary(week: WeekSummary, today: DayKey, money: HistoryMoney, l10n: Localizer) -> String {
        let startText = HistoryText.shortDate(week.startDay, today: today, l10n)
        let rangeText = week.startDay == week.endDay
            ? startText
            : "\(startText)–\(HistoryText.shortDate(week.endDay, today: today, l10n))"
        guard week.hasUsage else {
            return "\(rangeText) · \(l10n("history.heatmap.noActivity"))"
        }
        var parts = [rangeText, SpeedFormat.tokens(week.totalTokens)]
        if week.costMicroUsd > 0 {
            parts.append(money.amount(week.costMicroUsd))
        }
        if let ratio = week.cacheHitRatio {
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

    private struct WeekSummary {
        var startDay: DayKey
        var endDay: DayKey
        var dayCount: Int
        var totalTokens: Int
        var input: Int
        var cachedInput: Int
        var costMicroUsd: Int64
        var hasUsage: Bool
        var anyInRange: Bool
        var revealDay: DayKey?

        var cacheHitRatio: Double? {
            input > 0 ? (Double(cachedInput) / Double(input)).clamped(to: 0...1) : nil
        }
    }

    private struct HeatmapGrid {
        var weeks: [[DayKey?]]
        var weekSummaries: [WeekSummary]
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
        var weekSummaries: [WeekSummary] = []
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
            var firstDay: DayKey?
            var lastDay: DayKey?
            var dayCount = 0
            var totalTokens = 0
            var input = 0
            var cachedInput = 0
            var costMicroUsd: Int64 = 0
            var hasUsage = false
            var anyInRange = false
            var revealDay: DayKey?

            for row in 0..<7 {
                if cursor <= endDay {
                    col[row] = cursor
                    allDays.append(cursor)
                    if firstDay == nil { firstDay = cursor }
                    lastDay = cursor
                    dayCount += 1
                    let inRange = range.contains(cursor)
                    if inRange { anyInRange = true }
                    if let s = summaries[cursor] {
                        totalTokens += s.totalTokens
                        input += s.input
                        cachedInput += s.cachedInput
                        costMicroUsd += s.cost.microUsd
                        if s.hasUsage { hasUsage = true }
                        if inRange { revealDay = cursor }
                    }
                    if cursor.month != lastMonth, row <= 3 {
                        monthLabels[weekIdx] = formatter.string(from: cursor.date(in: calendar))
                        lastMonth = cursor.month
                    }
                }
                cursor = cursor.adding(days: 1)
            }
            if let firstDay, let lastDay {
                weeks.append(col)
                weekSummaries.append(WeekSummary(
                    startDay: firstDay,
                    endDay: lastDay,
                    dayCount: dayCount,
                    totalTokens: totalTokens,
                    input: input,
                    cachedInput: cachedInput,
                    costMicroUsd: costMicroUsd,
                    hasUsage: hasUsage,
                    anyInRange: anyInRange,
                    revealDay: revealDay
                ))
            }
        }
        return HeatmapGrid(weeks: weeks, weekSummaries: weekSummaries, monthLabels: monthLabels, allDays: allDays)
    }
}
