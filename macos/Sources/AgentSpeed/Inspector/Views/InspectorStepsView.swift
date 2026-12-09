import AgentSpeedCore
import AppKit
import SwiftUI

/// Tab 2 (Step-by-Step Inspector): filterable, sortable wide table of every planner response and checkpoint compaction
/// step in the selected Antigravity session.
struct InspectorStepsView: View {
    @Bindable var model: InspectorViewModel

    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedStepIdx: Int64?

    var body: some View {
        let l10n = model.l10n
        let rows = model.filteredSteps
        let dark = colorScheme == .dark

        VStack(alignment: .leading, spacing: Spacing.m) {
            // Filter & Search bar
            HStack(spacing: Spacing.s) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.historySecondary)
                    TextField(l10n("inspector.steps.searchPlaceholder"), text: $model.searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                    if !model.searchText.isEmpty {
                        Button { model.searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.historySecondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(dark ? 0.08 : 0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .frame(width: 210)

                HStack(spacing: 4) {
                    ForEach(StepFilterKind.allCases) { kind in
                        let active = model.stepFilter == kind
                        Button {
                            model.stepFilter = kind
                        } label: {
                            Text(l10n(kind.titleKey))
                                .font(.system(size: 11, weight: active ? .semibold : .medium))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    active ? Color.accentColor.opacity(dark ? 0.28 : 0.16) : Color.primary.opacity(0.05),
                                    in: Capsule()
                                )
                                .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.8))
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer(minLength: 8)
                Text(l10n("inspector.steps.count", rows.count))
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(.historySecondary)
            }

            // Table Card
            VStack(spacing: 0) {
                headerRow(l10n: l10n)
                Divider().opacity(0.45)
                if rows.isEmpty {
                    Text(l10n("inspector.steps.empty"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(.historySecondary)
                        .frame(maxWidth: .infinity, minHeight: 160)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { idx, step in
                            stepRow(step: step, index: idx, dark: dark, l10n: l10n)
                        }
                    }
                }
            }
            .historyCard()
        }
    }

    private func headerRow(l10n: Localizer) -> some View {
        HStack(spacing: 8) {
            sortHeader("#", column: .idx, width: 44, alignment: .leading)
            Text(l10n("inspector.col.time"))
                .frame(width: 56, alignment: .leading)
            Text(l10n("inspector.col.model"))
                .frame(maxWidth: .infinity, alignment: .leading)
            sortHeader("TTFT", column: .ttft, width: 58, alignment: .trailing)
            sortHeader(l10n("inspector.col.duration"), column: .duration, width: 58, alignment: .trailing)
            sortHeader(l10n("unit.tokS"), column: .speed, width: 62, alignment: .trailing)
            sortHeader(l10n("telemetry.kpi.context"), column: .context, width: 66, alignment: .trailing)
            sortHeader(l10n("inspector.col.output"), column: .output, width: 96, alignment: .trailing)
            sortHeader(l10n("telemetry.kpi.cache"), column: .cache, width: 54, alignment: .trailing)
            sortHeader(l10n("inspector.col.cost"), column: .cost, width: 66, alignment: .trailing)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.historySecondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func sortHeader(_ title: String, column: StepSortColumn, width: CGFloat, alignment: Alignment) -> some View {
        Button {
            model.toggleSort(column)
        } label: {
            HStack(spacing: 2) {
                if alignment == .trailing { Spacer(minLength: 0) }
                Text(title).lineLimit(1)
                if model.sortColumn == column {
                    Image(systemName: model.sortAscending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                }
                if alignment == .leading { Spacer(minLength: 0) }
            }
            .frame(width: width, alignment: alignment)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func stepRow(step: SessionStepDetail, index: Int, dark: Bool, l10n: Localizer) -> some View {
        let isSelected = selectedStepIdx == step.idx
        let bg: Color = if isSelected {
            Color.accentColor.opacity(dark ? 0.22 : 0.12)
        } else if step.isCompaction {
            Color.orange.opacity(dark ? 0.14 : 0.09)
        } else if step.isError {
            Color.red.opacity(dark ? 0.14 : 0.08)
        } else {
            index % 2 == 1 ? Color.primary.opacity(dark ? 0.025 : 0.02) : .clear
        }

        return HStack(spacing: 8) {
            Text("#\(step.idx)")
                .foregroundStyle(.historySecondary)
                .frame(width: 44, alignment: .leading)
            Text(step.timestampMs.map { Self.formatTime($0, locale: l10n.locale) } ?? "–")
                .foregroundStyle(.historySecondary)
                .frame(width: 56, alignment: .leading)

            HStack(spacing: 5) {
                if step.isCompaction {
                    Text(l10n("inspector.badge.compaction"))
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                }
                if step.isError {
                    Text(l10n("inspector.badge.error"))
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.red)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.red.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                }
                Text(step.model ?? "–")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(step.ttftMs.map(TelemetryFormat.latency) ?? "–")
                .foregroundStyle((step.ttftMs ?? 0) >= 5000 ? .orange : .primary)
                .frame(width: 58, alignment: .trailing)

            Text(step.totalDurationMs.map(TelemetryFormat.duration) ?? "–")
                .foregroundStyle(.historySecondary)
                .frame(width: 58, alignment: .trailing)

            Text(step.speedTokPerSec.map(SpeedFormat.speed) ?? "–")
                .fontWeight(.medium)
                .frame(width: 62, alignment: .trailing)

            Text(step.contextUsedTokens.map(SpeedFormat.tokens) ?? "–")
                .frame(width: 66, alignment: .trailing)

            let outText: String = if step.isCompaction {
                "–"
            } else if step.reasoningTokens > 0 {
                "\(SpeedFormat.tokens(step.reasoningTokens))/\(SpeedFormat.tokens(step.responseTokens))"
            } else {
                SpeedFormat.tokens(step.outputTokens)
            }
            Text(outText)
                .frame(width: 96, alignment: .trailing)

            let hitText = step.cacheHitRate.map { "\(Int(($0 * 100).rounded()))%" } ?? "–"
            let hitColor: Color = if let r = step.cacheHitRate {
                r >= 0.7 ? .green : r < 0.5 ? .orange : .primary
            } else {
                .secondary
            }
            Text(hitText)
                .foregroundStyle(hitColor)
                .frame(width: 54, alignment: .trailing)

            Text(step.costMicroUsd.map { model.appModel.cost.amountText(microUsd: $0) } ?? "–")
                .foregroundStyle(.historySecondary)
                .frame(width: 66, alignment: .trailing)
        }
        .font(.system(size: 11.5).monospacedDigit())
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(bg)
        .contentShape(Rectangle())
        .onTapGesture { selectedStepIdx = step.idx }
        .contextMenu {
            Button(l10n("inspector.steps.copyRow")) {
                copyStep(step)
            }
        }
    }

    private func copyStep(_ step: SessionStepDetail) {
        let summary = "#\(step.idx) \(step.model ?? "-") | TTFT: \(step.ttftMs.map(TelemetryFormat.latency) ?? "-") | "
            + "Speed: \(step.speedTokPerSec.map(SpeedFormat.speed) ?? "-") tok/s | "
            + "In: \(step.inputTokens) (Cached: \(step.cachedInputTokens)) | Out: \(step.outputTokens) (Think: \(step.reasoningTokens))"
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(summary, forType: .string)
    }

    private static func formatTime(_ ms: Int64, locale: Locale) -> String {
        Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
            .formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale))
    }
}
