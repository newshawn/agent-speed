import AgentSpeedCore
import SwiftUI

/// Model & Source ranking card inside Usage History: aggregates `DaySummary.models`, `modelCosts`, and `sources` across
/// the active date range with proportional bars, average speed, API-equivalent cost, and cache hit ratio.
struct HistoryModelRankingCard: View {
    enum Tab: String, CaseIterable, Identifiable {
        case models, sources
        var id: String { rawValue }
    }

    let content: HistoryContent
    let l10n: Localizer

    @Environment(\.colorScheme) private var colorScheme
    @State private var tab: Tab = .models

    var body: some View {
        let modelRows = Self.aggregateModels(content.days)
        let sourceRows = Self.aggregateSources(content.days)
        let dark = colorScheme == .dark
        let tint = HistoryPalette.tint(content.source, dark: dark)

        if !modelRows.isEmpty || !sourceRows.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.s) {
                HStack(alignment: .center, spacing: Spacing.s) {
                    Text(l10n("history.ranking.title"))
                        .font(HistoryFont.sectionTitle)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: Spacing.s)
                    Picker("", selection: $tab) {
                        Text(l10n("history.ranking.tab.models")).tag(Tab.models)
                        Text(l10n("history.ranking.tab.sources")).tag(Tab.sources)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 170)
                }

                if tab == .models {
                    modelList(rows: modelRows, tint: tint)
                } else {
                    sourceList(rows: sourceRows, dark: dark)
                }
            }
            .padding(.horizontal, Spacing.m)
            .padding(.vertical, 14)
            .historyCard()
        }
    }

    private func modelList(rows: [ModelRankRow], tint: Color) -> some View {
        let topOutput = max(1, rows.map(\.output).max() ?? 1)
        return VStack(spacing: 8) {
            ForEach(rows.prefix(8)) { row in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                        Text(row.displayName)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: Spacing.s)
                        HStack(spacing: 10) {
                            Text("\(row.requests) \(l10n("history.ranking.reqs"))")
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(.historySecondary)
                            if let speed = row.averageSpeed {
                                Text("\(SpeedFormat.speed(speed)) \(l10n("unit.tokS"))")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(.historySecondary)
                            }
                            Text(SpeedFormat.tokens(row.output))
                                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                                .frame(minWidth: 48, alignment: .trailing)
                            if row.costMicroUsd > 0 {
                                Text(content.money.amount(row.costMicroUsd))
                                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                                    .foregroundStyle(.historySecondary)
                                    .frame(minWidth: 54, alignment: .trailing)
                            }
                        }
                    }
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.08))
                            Capsule().fill(tint.opacity(0.75))
                                .frame(width: max(3, proxy.size.width * CGFloat(row.output) / CGFloat(topOutput)))
                        }
                    }
                    .frame(height: 4)
                }
            }
        }
    }

    private func sourceList(rows: [SourceRankRow], dark: Bool) -> some View {
        let topOutput = max(1, rows.map(\.output).max() ?? 1)
        return VStack(spacing: 8) {
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                        Circle()
                            .fill(row.source.tint(dark: dark))
                            .frame(width: 7, height: 7)
                        Text(l10n(row.source.titleKey))
                            .font(.system(size: 12, weight: .medium))
                        Spacer(minLength: Spacing.s)
                        HStack(spacing: 10) {
                            Text("\(row.requests) \(l10n("history.ranking.reqs"))")
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(.historySecondary)
                            Text(SpeedFormat.tokens(row.output))
                                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                                .frame(minWidth: 48, alignment: .trailing)
                            if row.costMicroUsd > 0 {
                                Text(content.money.amount(row.costMicroUsd))
                                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                                    .foregroundStyle(.historySecondary)
                                    .frame(minWidth: 54, alignment: .trailing)
                            }
                        }
                    }
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.08))
                            Capsule().fill(row.source.tint(dark: dark).opacity(0.8))
                                .frame(width: max(3, proxy.size.width * CGFloat(row.output) / CGFloat(topOutput)))
                        }
                    }
                    .frame(height: 4)
                }
            }
        }
    }

    // MARK: - Aggregation

    struct ModelRankRow: Identifiable {
        var id: String { model }
        var model: String
        var displayName: String { model.isEmpty ? "Unknown" : model }
        var requests: Int = 0
        var output: Int = 0
        var measuredOutput: Int = 0
        var measuredMs: Int64 = 0
        var costMicroUsd: Int64 = 0

        var averageSpeed: Double? {
            measuredMs > 0 && measuredOutput > 0 ? Double(measuredOutput) / (Double(measuredMs) / 1000) : nil
        }
    }

    struct SourceRankRow: Identifiable {
        var id: SourceKind { source }
        var source: SourceKind
        var requests: Int = 0
        var output: Int = 0
        var costMicroUsd: Int64 = 0
    }

    static func aggregateModels(_ days: [DaySummary]) -> [ModelRankRow] {
        var byModel: [String: ModelRankRow] = [:]
        for day in days {
            for m in day.models {
                var row = byModel[m.model] ?? ModelRankRow(model: m.model)
                row.requests += m.requests
                row.output += m.output
                row.measuredOutput += m.measuredOutput
                row.measuredMs += m.measuredMs
                if let mc = day.modelCosts[m.model]?.cost {
                    row.costMicroUsd += mc.costMicroUsd
                } else if let c = m.cost {
                    row.costMicroUsd += c.costMicroUsd
                }
                byModel[m.model] = row
            }
        }
        return byModel.values.filter { $0.output > 0 || $0.requests > 0 }.sorted { lhs, rhs in
            if lhs.costMicroUsd != rhs.costMicroUsd { return lhs.costMicroUsd > rhs.costMicroUsd }
            if lhs.output != rhs.output { return lhs.output > rhs.output }
            return lhs.model < rhs.model
        }
    }

    static func aggregateSources(_ days: [DaySummary]) -> [SourceRankRow] {
        var bySource: [SourceKind: SourceRankRow] = [:]
        for day in days {
            for s in day.sources {
                var row = bySource[s.source] ?? SourceRankRow(source: s.source)
                row.requests += s.requests
                row.output += s.output
                row.costMicroUsd += s.cost.microUsd
                bySource[s.source] = row
            }
        }
        return bySource.values.filter { $0.output > 0 || $0.requests > 0 }.sorted { lhs, rhs in
            if lhs.output != rhs.output { return lhs.output > rhs.output }
            return lhs.source.rawValue < rhs.source.rawValue
        }
    }
}
