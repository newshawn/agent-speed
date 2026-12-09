import AgentSpeedCore
import SwiftUI

/// Tab 3 (Quotas & Safety): full-width subscription quota pools across all connected sources + Antigravity local
/// read-only background safety review dashboard with complete unclipped reason logs.
struct InspectorQuotaSafetyView: View {
    let model: InspectorViewModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let l10n = model.l10n
        let dark = colorScheme == .dark

        VStack(alignment: .leading, spacing: HistoryLayout.sectionSpacing) {
            quotasCard(dark: dark, l10n: l10n)
            safetyCard(dark: dark, l10n: l10n)
        }
        .onAppear {
            model.ensureSafetyLoaded()
        }
    }

    // MARK: - All-Source Quotas Card

    private func quotasCard(dark: Bool, l10n: Localizer) -> some View {
        let nowMs = model.appModel.quota.clockMs
        let activeSources: [(SourceKind, QuotaSnapshot)] = QuotaController.sources.compactMap { src in
            guard let snap = model.appModel.quota.snapshot(src), !snap.windows.isEmpty else { return nil }
            return (src, snap)
        }

        return VStack(alignment: .leading, spacing: Spacing.m) {
            HStack {
                Text(l10n("inspector.quota.allSources"))
                    .font(HistoryFont.sectionTitle)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text(l10n("inspector.quota.count", activeSources.count))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.historySecondary)
            }

            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.green)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(l10n("inspector.compliance.quotaBannerTitle"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(l10n("inspector.compliance.quotaBannerBody"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.historySecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.green.opacity(dark ? 0.12 : 0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.green.opacity(dark ? 0.28 : 0.22), lineWidth: 0.75)
            )

            if activeSources.isEmpty {
                Text(l10n("inspector.quota.empty"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.historySecondary)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .center)
            } else {
                VStack(spacing: 14) {
                    ForEach(activeSources, id: \.0) { source, snap in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 7) {
                                Circle()
                                    .fill(source.tint(dark: dark))
                                    .frame(width: 8, height: 8)
                                Text(l10n(source.titleKey))
                                    .font(.system(size: 13, weight: .semibold))
                                Spacer()
                                let ageMin = max(0, Int((nowMs - snap.observedMs) / 60_000))
                                if ageMin > 0 {
                                    Text(l10n("time.minutesAgo", ageMin))
                                        .font(.system(size: 11))
                                        .foregroundStyle(.historySecondary)
                                }
                            }
                            ForEach(Array(snap.windows.enumerated()), id: \.offset) { _, win in
                                let fraction = min(1, max(0, win.usedPercent / 100))
                                let tag = win.kind == .sevenDay ? "7d" : "5h"
                                let label = win.name.map { "\($0) · \(tag)" } ?? tag
                                let fillColor: Color = fraction >= 0.9 ? .red : fraction >= 0.75 ? .orange
                                    : source.tint(dark: dark)
                                HStack(spacing: 12) {
                                    Text(label)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.historySecondary)
                                        .frame(width: 140, alignment: .leading)
                                        .lineLimit(1)
                                    QuotaBar(
                                        fraction: fraction,
                                        pace: nil,
                                        fill: fillColor,
                                        track: Color.primary.opacity(dark ? 0.12 : 0.08),
                                        tick: Color.primary.opacity(0.35),
                                        animation: nil
                                    )
                                    .frame(maxWidth: .infinity)
                                    Text("\(Int(win.usedPercent.rounded()))%")
                                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                        .foregroundStyle(fraction >= 0.9 ? .red : .primary)
                                        .frame(width: 44, alignment: .trailing)
                                    Text(win.resetsAtMs.map { InspectorOverviewView.formatReset(resetMs: $0, nowMs: nowMs) } ?? "–")
                                        .font(.system(size: 11.5).monospacedDigit())
                                        .foregroundStyle(.historySecondary)
                                        .frame(width: 64, alignment: .trailing)
                                }
                            }
                        }
                        if source != activeSources.last?.0 {
                            Divider().opacity(0.35)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, 16)
        .historyCard()
    }

    // MARK: - Antigravity Local Safety Reviews Card

    private func safetyCard(dark: Bool, l10n: Localizer) -> some View {
        let snap = model.safety
        return VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(l10n("history.safety.title"))
                    .font(HistoryFont.sectionTitle)
                    .accessibilityAddTraits(.isHeader)
                Text(l10n("history.safety.readonlyBadge"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.historySecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                Spacer()
                Button {
                    model.refreshSafety()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                        Text(l10n("history.safety.refresh"))
                            .font(.system(size: 11.5, weight: .medium))
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.historySecondary)
            }

            HStack(spacing: Spacing.s) {
                safetyTile(title: l10n("history.safety.light"), value: "\(snap.lightCount5h) / \(snap.lightCount24h)", sub: "5h / 24h")
                safetyTile(title: l10n("history.safety.heavy"), value: "\(snap.heavyCount5h) / \(snap.heavyCount24h)", sub: "5h / 24h")
                safetyTile(title: l10n("history.safety.triggered"), value: "\(snap.triggeredCount24h)", sub: "24h", warn: snap.triggeredCount24h > 0)
                safetyTile(title: l10n("history.safety.avgLatency"),
                           value: snap.averageDurationMs24h.map(TelemetryFormat.latency) ?? "–", sub: "24h")
            }

            if snap.recentEvents.isEmpty {
                Text(l10n("inspector.safety.empty"))
                    .font(.system(size: 12))
                    .foregroundStyle(.historySecondary)
                    .frame(maxWidth: .infinity, minHeight: 60, alignment: .center)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(snap.recentEvents.enumerated()), id: \.element.id) { idx, ev in
                        HStack(alignment: .top, spacing: 10) {
                            Text(Date(timeIntervalSince1970: TimeInterval(ev.timestampMs) / 1000)
                                .formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(l10n.locale)))
                                .font(.system(size: 11.5).monospacedDigit())
                                .foregroundStyle(.historySecondary)
                                .frame(width: 54, alignment: .leading)
                            Text(ev.monitor == .heavy ? "heavy" : "light")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(ev.monitor == .heavy ? .orange : .secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                                .frame(width: 54, alignment: .leading)
                            if ev.triggered {
                                Text(l10n("history.safety.flag"))
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.red)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                            }
                            Text(ev.reason.isEmpty ? "–" : ev.reason)
                                .font(.system(size: 12))
                                .foregroundStyle(.primary.opacity(0.88))
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(TelemetryFormat.latency(ev.durationMs))
                                .font(.system(size: 11.5).monospacedDigit())
                                .foregroundStyle(.historySecondary)
                                .frame(width: 52, alignment: .trailing)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(idx % 2 == 1 ? Color.primary.opacity(dark ? 0.025 : 0.02) : .clear)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, 16)
        .historyCard()
    }

    private func safetyTile(title: String, value: String, sub: String, warn: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.historySecondary)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(value)
                    .font(.system(size: 18, weight: .semibold).monospacedDigit())
                    .foregroundStyle(warn ? .red : .primary)
                Text(sub)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.historySecondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}
