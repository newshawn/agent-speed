import AgentSpeedCore
import SwiftUI

/// Root view of the native wide Session Inspector window (modeled directly after `HistoryView`).
struct InspectorView: View {
    let model: InspectorViewModel

    @State private var contentWidth: CGFloat = 872

    var body: some View {
        if model.isOpen {
            VStack(spacing: 0) {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 0) {
                        InspectorHeader(model: model)
                            .padding(.bottom, HistoryLayout.sectionSpacing)

                        switch model.selectedTab {
                        case .overview:
                            InspectorOverviewView(model: model, wide: contentWidth >= HistoryLayout.wideCards)
                        case .steps:
                            InspectorStepsView(model: model)
                        case .quotaSafety:
                            InspectorQuotaSafetyView(model: model)
                        }
                    }
                    .padding(HistoryLayout.outerPadding)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width - HistoryLayout.outerPadding * 2 } action: { w in
                        if abs(w - contentWidth) > 0.5 { contentWidth = w }
                    }
                }
                InspectorFooter(model: model)
            }
            .frame(minWidth: 720, minHeight: 540)
        }
    }
}

/// Top title & session metadata line matching `HistoryHeader`.
private struct InspectorHeader: View {
    let model: InspectorViewModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let l10n = model.l10n
        let inspection = model.inspection
        let live = model.liveAgent
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(l10n("inspector.title"))
                    .font(HistoryFont.title)
                    .accessibilityAddTraits(.isHeader)
                if let phase = live?.phase, phase != .idle {
                    Text(l10n(phase == .generating ? "phase.generating" : "phase.tools"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SourceKind.antigravity.tint(dark: colorScheme == .dark))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(SourceKind.antigravity.tint(dark: colorScheme == .dark).opacity(0.14), in: Capsule())
                }
                Spacer(minLength: 0)
                Button {
                    model.appModel.commands?.showHistory(source: .antigravity)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 11, weight: .semibold))
                        Text(l10n("mac.dashboard.history"))
                    }
                    .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.historySecondary)
            }
            HStack(spacing: 6) {
                Circle()
                    .fill(SourceKind.antigravity.tint(dark: colorScheme == .dark))
                    .frame(width: 8, height: 8)
                Text(inspection?.title ?? l10n("inspector.noSessions"))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let modelName = inspection?.model, !modelName.isEmpty {
                    Text(verbatim: "·")
                    Text(verbatim: modelName)
                }
                if let insp = inspection {
                    Text(verbatim: "·")
                    Text(l10n("inspector.header.steps", insp.plannerStepCount))
                    if insp.compactionCount > 0 {
                        Text(verbatim: "·")
                        Text(l10n("inspector.header.compactions", insp.compactionCount))
                    }
                }
            }
            .font(HistoryFont.subtitle)
            .foregroundStyle(.historySecondary)
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Bottom status bar mirroring `HistoryFooter`.
private struct InspectorFooter: View {
    let model: InspectorViewModel

    var body: some View {
        let l10n = model.l10n
        VStack(spacing: 0) {
            Divider().opacity(0.45)
            HStack(spacing: 10) {
                if let updated = model.lastUpdated {
                    Text(l10n("inspector.footer.updated", updated.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(l10n.locale))))
                } else if model.isLoading {
                    Text(l10n("inspector.footer.loading"))
                }
                Spacer(minLength: 8)
                Text(l10n("inspector.footer.localOnly"))
            }
            .font(.system(size: 11))
            .foregroundStyle(.historySecondary)
            .padding(.horizontal, HistoryLayout.outerPadding)
            .padding(.vertical, 8)
        }
        .background(.bar)
    }
}
