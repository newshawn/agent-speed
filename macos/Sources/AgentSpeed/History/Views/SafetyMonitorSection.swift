import AgentSpeedCore
import SwiftUI

/// Strictly read-only, on-demand card displaying Antigravity background safety review activity parsed from local
/// glog files (`sir_flash_lite` / `severe_internal_risks_agy`). Scanned only when Usage History opens or refreshes.
struct SafetyMonitorSection: View {
    let snapshot: SafetyMonitorSnapshot
    let l10n: Localizer
    let onRefresh: () -> Void

    @State private var expanded = false

    var body: some View {
        if !snapshot.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.s) {
                HStack(alignment: .center, spacing: Spacing.s) {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(l10n("history.safety.title"))
                        .font(HistoryFont.sectionTitle)
                        .accessibilityAddTraits(.isHeader)
                    Text(l10n("history.safety.readonlyBadge"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.historySecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                    Spacer(minLength: Spacing.s)
                    Button {
                        onRefresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.historySecondary)
                    .help(l10n("history.safety.refresh"))
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { expanded.toggle() }
                    } label: {
                        HStack(spacing: 3) {
                            Text(expanded ? l10n("history.safety.hide") : l10n("history.safety.show"))
                                .font(.system(size: 11, weight: .medium))
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.historySecondary)
                }

                // 4 compact metric tiles
                HStack(spacing: Spacing.s) {
                    statPill(title: l10n("history.safety.light"), value: "\(snapshot.lightCount5h) / \(snapshot.lightCount24h)",
                             sub: "5h / 24h")
                    statPill(title: l10n("history.safety.heavy"), value: "\(snapshot.heavyCount5h) / \(snapshot.heavyCount24h)",
                             sub: "5h / 24h")
                    statPill(title: l10n("history.safety.triggered"), value: "\(snapshot.triggeredCount24h)",
                             sub: "24h", warn: snapshot.triggeredCount24h > 0)
                    statPill(title: l10n("history.safety.avgLatency"),
                             value: snapshot.averageDurationMs24h.map { BoardTelemetryContent.formatLatency($0) } ?? "–",
                             sub: "24h")
                }

                if expanded, !snapshot.recentEvents.isEmpty {
                    Divider().opacity(0.35)
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(snapshot.recentEvents.prefix(10)) { event in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(Self.formatTime(event.timestampMs, locale: l10n.locale))
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundStyle(.historySecondary)
                                    .frame(width: 56, alignment: .leading)
                                Text(event.monitor == .heavy ? "heavy" : "light")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(event.monitor == .heavy ? Color.orange : Color.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                                if event.triggered {
                                    Text(l10n("history.safety.flag"))
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Color.red)
                                }
                                Text(event.reason.isEmpty ? "–" : event.reason)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.primary.opacity(0.85))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 6)
                                Text(BoardTelemetryContent.formatLatency(event.durationMs))
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundStyle(.historySecondary)
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, Spacing.m)
            .padding(.vertical, 14)
            .historyCard()
        }
    }

    private func statPill(title: String, value: String, sub: String, warn: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.historySecondary)
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(.system(size: 14, weight: .semibold).monospacedDigit())
                    .foregroundStyle(warn ? Color.red : Color.primary)
                Text(sub)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.historySecondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private static func formatTime(_ ms: Int64, locale: Locale) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        return date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale))
    }
}
