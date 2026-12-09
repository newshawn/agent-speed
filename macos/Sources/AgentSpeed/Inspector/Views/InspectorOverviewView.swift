import AgentSpeedCore
import SwiftUI

/// Tab 1 (Live Overview): mirrors Figure 2's 5-card summary row + wide 10-bucket context composition card +
/// two-column step throughput chart & offline compliance/safety quick card.
struct InspectorOverviewView: View {
    let model: InspectorViewModel
    let wide: Bool

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredBucket: ContextBreakdown.Bucket?

    var body: some View {
        let l10n = model.l10n
        let dark = colorScheme == .dark
        let tint = SourceKind.antigravity.tint(dark: dark)
        let insp = model.inspection

        VStack(alignment: .leading, spacing: HistoryLayout.sectionSpacing) {
            if let insp {
                // 1. 5 KPI Cards row (matching Figure 2 top row)
                kpiCardsGrid(insp: insp, tint: tint, l10n: l10n)

                // 2. Wide 10-Bucket Context Window Composition Card
                contextCompositionCard(insp: insp, dark: dark, l10n: l10n)

                // 3. Bottom Two-Column Row: Step Throughput Trend | Offline Compliance & Safety Quick Card
                HStack(alignment: .top, spacing: HistoryLayout.cardSpacing) {
                    stepThroughputCard(insp: insp, tint: tint, l10n: l10n)
                    complianceSafetyQuickCard(dark: dark, l10n: l10n)
                }
            } else if model.isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 220)
            } else {
                emptyState(l10n: l10n)
            }
        }
    }

    // MARK: - 1. 5 KPI Cards

    private struct KPICardData: Identifiable {
        var id: String
        var title: String
        var value: String
        var unit: String?
        var sub: String
        var spark: [Double?]
        var accent: Color?
    }

    private func kpiCardsGrid(insp: SessionInspection, tint: Color, l10n: Localizer) -> some View {
        let chrono = Array(insp.steps.filter { !$0.isCompaction }.reversed())
        let speedSpark = chrono.suffix(24).map(\.speedTokPerSec)
        let ttftSpark = chrono.suffix(24).map { $0.ttftMs.map { Double($0) / 1000.0 } }
        let ctxSpark = chrono.suffix(24).map { $0.contextUsedTokens.map(Double.init) }
        let cacheSpark = chrono.suffix(24).map(\.cacheHitRate)
        let costSpark = chrono.suffix(24).map { $0.costMicroUsd.map(Double.init) }

        let liveSpeed = model.liveAgent.map { model.appModel.value(of: $0.live) }
        let displaySpeed = (liveSpeed ?? 0) > 0 ? liveSpeed : (insp.latestSpeed ?? insp.averageSpeed)
        let speedSub = insp.averageSpeed.map { l10n("inspector.kpi.sessionAvg", "\(SpeedFormat.speed($0)) \(l10n("unit.tokS"))") }
            ?? l10n("telemetry.noSample")

        let displayTtft = insp.latestTtftMs ?? insp.averageTtftMs
        let ttftSub = insp.averageTtftMs.map { l10n("telemetry.ttft.avg", TelemetryFormat.latency($0)) }
            ?? l10n("telemetry.noSample")

        let ctxValue: String
        let ctxSub: String
        var ctxAccent: Color?
        if let ctx = insp.context {
            if let frac = ctx.fraction, let maxT = ctx.maxTokens {
                ctxValue = "\(Int((frac * 100).rounded()))%"
                ctxSub = "\(SpeedFormat.tokens(ctx.usedTokens)) / \(SpeedFormat.tokens(maxT))"
                if frac >= 0.8 { ctxAccent = .red } else if frac >= 0.6 { ctxAccent = .orange }
            } else {
                ctxValue = SpeedFormat.tokens(ctx.usedTokens)
                ctxSub = l10n("telemetry.context.used")
            }
        } else {
            ctxValue = "–"
            ctxSub = l10n("telemetry.breakdown.empty")
        }

        let cacheValue = insp.cacheHitRate.map { "\(Int(($0 * 100).rounded()))%" } ?? "–"
        var cacheSubParts: [String] = []
        if insp.totalCacheSavingsMicroUsd > 0 {
            cacheSubParts.append(l10n("telemetry.cache.savedShort", model.appModel.cost.amountText(microUsd: insp.totalCacheSavingsMicroUsd)))
        }
        if let updatedMs = insp.latestStepAtMs {
            let elapsed = max(0, Int((Int64(Date().timeIntervalSince1970 * 1000) - updatedMs) / 1000))
            if elapsed < 300 {
                cacheSubParts.append("TTL \(TelemetryFormat.countdown(300 - elapsed))")
            }
        }
        let cacheSub = cacheSubParts.isEmpty ? l10n("inspector.kpi.cachedIn", SpeedFormat.tokens(insp.totalCachedInput))
            : cacheSubParts.joined(separator: " · ")

        let costValue = model.appModel.cost.amountText(microUsd: insp.totalCostMicroUsd)
        let costSub = "\(SpeedFormat.tokens(insp.totalOutput)) \(l10n("inspector.kpi.outShort"))"

        let cards: [KPICardData] = [
            KPICardData(id: "speed", title: l10n("inspector.kpi.speed"),
                        value: displaySpeed.map(SpeedFormat.speed) ?? "–",
                        unit: displaySpeed == nil ? nil : l10n("unit.tokS"),
                        sub: speedSub, spark: speedSpark),
            KPICardData(id: "ttft", title: l10n("telemetry.kpi.ttft"),
                        value: displayTtft.map(TelemetryFormat.latency) ?? "–",
                        unit: nil, sub: ttftSub, spark: ttftSpark),
            KPICardData(id: "ctx", title: l10n("telemetry.kpi.context"),
                        value: ctxValue, unit: nil, sub: ctxSub, spark: ctxSpark, accent: ctxAccent),
            KPICardData(id: "cache", title: l10n("telemetry.kpi.cache"),
                        value: cacheValue, unit: nil, sub: cacheSub, spark: cacheSpark),
            KPICardData(id: "cost", title: l10n("inspector.kpi.sessionCost"),
                        value: costValue, unit: nil, sub: costSub, spark: costSpark),
        ]

        let rows: [ArraySlice<KPICardData>] = wide ? [cards[...]] : [cards[0..<3], cards[3..<5]]
        return VStack(spacing: HistoryLayout.cardSpacing) {
            ForEach(rows.indices, id: \.self) { rowIdx in
                HStack(alignment: .top, spacing: HistoryLayout.cardSpacing) {
                    ForEach(rows[rowIdx]) { card in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(card.title)
                                .font(HistoryFont.cardLabel)
                                .foregroundStyle(.historySecondary)
                                .lineLimit(1)
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(card.value)
                                    .font(HistoryFont.cardValue)
                                    .foregroundStyle(card.accent ?? .primary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.65)
                                if let unit = card.unit {
                                    Text(unit)
                                        .font(HistoryFont.cardUnit)
                                        .foregroundStyle(.historySecondary)
                                }
                            }
                            .padding(.top, 4)
                            Sparkline(values: card.spark, highlight: nil, tint: card.accent ?? tint)
                                .frame(height: 24)
                                .padding(.top, 10)
                            Text(card.sub)
                                .font(HistoryFont.cardNote)
                                .foregroundStyle(.historySecondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .padding(.top, 8)
                        }
                        .padding(.horizontal, Spacing.m)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .historyCard()
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 2. Wide 10-Bucket Context Composition Card

    private func contextCompositionCard(insp: SessionInspection, dark: Bool, l10n: Localizer) -> some View {
        let ctx = insp.context
        let entries = ctx?.breakdown?.sortedEntries ?? []
        let breakdownTotal = max(1, entries.reduce(0) { $0 + $1.tokens })

        return VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                Text(l10n("telemetry.breakdown.title"))
                    .font(HistoryFont.sectionTitle)
                    .accessibilityAddTraits(.isHeader)
                if let hovered = hoveredBucket, let match = entries.first(where: { $0.bucket == hovered }) {
                    let pct = Int((Double(match.tokens) * 100 / Double(breakdownTotal)).rounded())
                    Text("· \(l10n("telemetry.bucket.\(hovered.rawValue)")) \(SpeedFormat.tokens(match.tokens)) (\(pct)%)")
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(Self.bucketSwiftColor(hovered, dark: dark))
                }
                Spacer(minLength: Spacing.s)
                if let ctx {
                    if let maxT = ctx.maxTokens, let frac = ctx.fraction {
                        Text("\(SpeedFormat.tokens(ctx.usedTokens)) / \(SpeedFormat.tokens(maxT)) (\(Int((frac * 100).rounded()))%)")
                            .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(frac >= 0.8 ? .red : frac >= 0.6 ? .orange : .primary)
                    } else {
                        Text(SpeedFormat.tokens(ctx.usedTokens))
                            .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                    }
                }
            }

            // Full-width 14pt rounded stacked bar
            GeometryReader { proxy in
                let w = proxy.size.width
                let fillFraction = ctx?.fraction ?? ((ctx?.usedTokens ?? 0) > 0 ? 1.0 : 0.0)
                let filledW = w * CGFloat(min(1, max(0, fillFraction)))
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(dark ? 0.1 : 0.07))
                    if !entries.isEmpty {
                        HStack(spacing: 1) {
                            ForEach(entries) { entry in
                                let segW = max(2, max(14, filledW) * CGFloat(entry.tokens) / CGFloat(breakdownTotal) - 1)
                                let isDimmed = hoveredBucket != nil && hoveredBucket != entry.bucket
                                Rectangle()
                                    .fill(Self.bucketSwiftColor(entry.bucket, dark: dark).opacity(isDimmed ? 0.3 : 1))
                                    .frame(width: segW)
                                    .onHover { inside in
                                        hoveredBucket = inside ? entry.bucket : (hoveredBucket == entry.bucket ? nil : hoveredBucket)
                                    }
                            }
                        }
                        .frame(width: min(w, max(14, filledW)), alignment: .leading)
                        .clipShape(Capsule(style: .continuous))
                    } else if filledW > 0 {
                        Capsule(style: .continuous)
                            .fill(SourceKind.antigravity.tint(dark: dark))
                            .frame(width: max(8, filledW))
                    }
                }
            }
            .frame(height: 14)

            // 2-column detailed breakdown table
            if entries.isEmpty {
                Text(l10n("telemetry.breakdown.unavailable"))
                    .font(.system(size: 12))
                    .foregroundStyle(.historySecondary)
            } else {
                let leftCol = stride(from: 0, to: entries.count, by: 2).map { entries[$0] }
                let rightCol = stride(from: 1, to: entries.count, by: 2).map { entries[$0] }
                HStack(alignment: .top, spacing: 28) {
                    bucketColumn(entries: leftCol, total: breakdownTotal, dark: dark, l10n: l10n)
                    bucketColumn(entries: rightCol, total: breakdownTotal, dark: dark, l10n: l10n)
                }
            }
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, 16)
        .historyCard()
    }

    private func bucketColumn(entries: [ContextBreakdown.Entry], total: Int, dark: Bool, l10n: Localizer) -> some View {
        VStack(spacing: 8) {
            ForEach(entries) { entry in
                let pct = Double(entry.tokens) / Double(total)
                let color = Self.bucketSwiftColor(entry.bucket, dark: dark)
                let active = hoveredBucket == entry.bucket
                VStack(spacing: 3) {
                    HStack(spacing: 8) {
                        Circle().fill(color).frame(width: 8, height: 8)
                        Text(l10n("telemetry.bucket.\(entry.bucket.rawValue)"))
                            .font(.system(size: 12, weight: active ? .semibold : .medium))
                        Spacer(minLength: 8)
                        Text(SpeedFormat.tokens(entry.tokens))
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        Text(String(format: "%.1f%%", pct * 100))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.historySecondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.06))
                            Capsule().fill(color.opacity(active ? 1.0 : 0.7))
                                .frame(width: max(3, proxy.size.width * CGFloat(pct)))
                        }
                    }
                    .frame(height: 3.5)
                }
                .contentShape(Rectangle())
                .onHover { inside in
                    hoveredBucket = inside ? entry.bucket : (hoveredBucket == entry.bucket ? nil : hoveredBucket)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 3. Bottom Two-Column Cards

    private func stepThroughputCard(insp: SessionInspection, tint: Color, l10n: Localizer) -> some View {
        let recent = Array(insp.steps.filter { !$0.isCompaction && $0.speedTokPerSec != nil }.prefix(24).reversed())
        let maxSpeed = max(1, recent.compactMap(\.speedTokPerSec).max() ?? 1)
        return VStack(alignment: .leading, spacing: Spacing.s) {
            HStack {
                Text(l10n("inspector.chart.stepSpeed"))
                    .font(HistoryFont.sectionTitle)
                Spacer()
                if let avg = insp.averageSpeed {
                    Text("\(l10n("inspector.kpi.sessionAvg", SpeedFormat.speed(avg))) \(l10n("unit.tokS"))")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.historySecondary)
                }
            }
            if recent.isEmpty {
                Text(l10n("telemetry.noSample"))
                    .font(.system(size: 12))
                    .foregroundStyle(.historySecondary)
                    .frame(maxWidth: .infinity, minHeight: 90, alignment: .center)
            } else {
                HStack(alignment: .bottom, spacing: 4) {
                    ForEach(recent) { step in
                        let spd = step.speedTokPerSec ?? 0
                        let h = max(4, CGFloat(spd / maxSpeed) * 92)
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(step.isError ? Color.red.opacity(0.8) : tint.opacity(0.82))
                            .frame(maxWidth: .infinity)
                            .frame(height: h)
                            .help("#\(step.idx) · \(SpeedFormat.speed(spd)) \(l10n("unit.tokS"))"
                                  + (step.ttftMs.map { " · TTFT \(TelemetryFormat.latency($0))" } ?? ""))
                    }
                }
                .frame(height: 96, alignment: .bottom)
            }
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .historyCard()
    }

    private func complianceSafetyQuickCard(dark: Bool, l10n: Localizer) -> some View {
        let safety = model.safety
        return VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.green)
                Text(l10n("inspector.compliance.title"))
                    .font(HistoryFont.sectionTitle)
                Spacer()
                Button {
                    model.selectedTab = .quotaSafety
                } label: {
                    Text(l10n("inspector.compliance.viewDetails"))
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }

            HStack(spacing: 8) {
                Text(l10n("inspector.compliance.badge"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.green.opacity(dark ? 0.18 : 0.12), in: Capsule())
                Text(l10n("inspector.compliance.subtitle"))
                    .font(.system(size: 11))
                    .foregroundStyle(.historySecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            HStack(spacing: Spacing.xs) {
                complianceMiniTile(
                    label: l10n("history.safety.light"),
                    value: "\(safety.lightCount24h)",
                    sub: "24h",
                    warn: false
                )
                complianceMiniTile(
                    label: l10n("history.safety.heavy"),
                    value: "\(safety.heavyCount24h)",
                    sub: "24h",
                    warn: false
                )
                complianceMiniTile(
                    label: l10n("history.safety.triggered"),
                    value: "\(safety.triggeredCount24h)",
                    sub: "24h",
                    warn: safety.triggeredCount24h > 0
                )
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .historyCard()
        .onAppear {
            model.ensureSafetyLoaded()
        }
    }

    private func complianceMiniTile(label: String, value: String, sub: String, warn: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.historySecondary)
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(.system(size: 16, weight: .semibold).monospacedDigit())
                    .foregroundStyle(warn ? .red : .primary)
                Text(sub)
                    .font(.system(size: 10))
                    .foregroundStyle(.historySecondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func emptyState(l10n: Localizer) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 28))
                .foregroundStyle(.historySecondary)
            Text(l10n("inspector.noSessions"))
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.historySecondary)
        }
        .frame(maxWidth: .infinity, minHeight: 260)
        .historyCard()
    }

    static func formatReset(resetMs: Int64, nowMs: Int64) -> String {
        let sec = max(0, Int((resetMs - nowMs) / 1000))
        guard sec > 0 else { return "" }
        if sec >= 86_400 { return "\(sec / 86_400)d\((sec % 86_400) / 3600)h" }
        if sec >= 3600 { return "\(sec / 3600)h\((sec % 3600) / 60)m" }
        return "\(max(1, sec / 60))m"
    }

    static func bucketSwiftColor(_ bucket: ContextBreakdown.Bucket, dark: Bool) -> Color {
        switch bucket {
        case .toolResults: dark ? Color(red: 0.22, green: 0.74, blue: 0.97) : Color(red: 0.01, green: 0.52, blue: 0.78)
        case .mcpTools: dark ? Color(red: 0.65, green: 0.55, blue: 0.98) : Color(red: 0.49, green: 0.23, blue: 0.93)
        case .systemPrompt: dark ? Color(red: 0.38, green: 0.65, blue: 0.98) : Color(red: 0.15, green: 0.39, blue: 0.92)
        case .systemTools: dark ? Color(red: 0.51, green: 0.55, blue: 0.97) : Color(red: 0.31, green: 0.27, blue: 0.90)
        case .userMessages: dark ? Color(red: 0.20, green: 0.83, blue: 0.60) : Color(red: 0.02, green: 0.59, blue: 0.41)
        case .assistantReplies: dark ? Color(red: 0.98, green: 0.75, blue: 0.14) : Color(red: 0.85, green: 0.47, blue: 0.02)
        case .skills: dark ? Color(red: 0.96, green: 0.45, blue: 0.71) : Color(red: 0.86, green: 0.15, blue: 0.47)
        case .userRules: dark ? Color(red: 0.98, green: 0.57, blue: 0.24) : Color(red: 0.92, green: 0.35, blue: 0.05)
        case .subagentNotices: dark ? Color(red: 0.18, green: 0.83, blue: 0.75) : Color(red: 0.05, green: 0.58, blue: 0.53)
        case .compactionSummary: dark ? Color(red: 0.58, green: 0.64, blue: 0.72) : Color(red: 0.39, green: 0.45, blue: 0.55)
        }
    }
}
