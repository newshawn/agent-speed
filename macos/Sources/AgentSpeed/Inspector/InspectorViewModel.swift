import AgentSpeedCore
import AppKit
import Observation
import SwiftUI

enum InspectorTab: Int, CaseIterable, Identifiable, Sendable {
    case overview = 0
    case steps = 1
    case quotaSafety = 2

    var id: Int { rawValue }

    var titleKey: String {
        switch self {
        case .overview: "inspector.tab.overview"
        case .steps: "inspector.tab.steps"
        case .quotaSafety: "inspector.tab.quotaSafety"
        }
    }
}

enum StepFilterKind: String, CaseIterable, Identifiable {
    case all, slowTtft, lowCache, compaction, error
    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .all: "inspector.filter.all"
        case .slowTtft: "inspector.filter.slowTtft"
        case .lowCache: "inspector.filter.lowCache"
        case .compaction: "inspector.filter.compaction"
        case .error: "inspector.filter.error"
        }
    }
}

enum StepSortColumn: String, CaseIterable, Identifiable {
    case idx, ttft, duration, speed, context, output, cache, cost
    var id: String { rawValue }
}

/// View model for the on-demand native Session Inspector window (modeled after `HistoryViewModel`).
/// Created only when the window opens and destroyed immediately on `windowWillClose` (zero idle cost).
@MainActor
@Observable
final class InspectorViewModel {
    let appModel: AppModel
    var l10n: Localizer { appModel.l10n }

    var selectedTab: InspectorTab = .overview {
        didSet {
            if selectedTab == .quotaSafety {
                ensureSafetyLoaded()
            }
        }
    }

    private(set) var sessions: [SessionSummaryItem] = []
    private(set) var selectedSessionPath: String?
    private(set) var inspection: SessionInspection?
    private(set) var isLoading = false
    private(set) var safety: SafetyMonitorSnapshot = .empty
    private(set) var lastUpdated: Date?

    // Step table filters & sort
    var searchText: String = ""
    var stepFilter: StepFilterKind = .all
    var sortColumn: StepSortColumn = .idx
    var sortAscending: Bool = false

    var isOpen = true {
        didSet {
            if !isOpen {
                loadTask?.cancel()
                safetyTask?.cancel()
                hasLoadedSafety = false
                inspection = nil
                safety = .empty
            }
        }
    }

    @ObservationIgnored private let safetyScanner = AntigravitySafetyScanner()
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var safetyTask: Task<Void, Never>?
    @ObservationIgnored private var hasLoadedSafety = false

    init(appModel: AppModel) {
        self.appModel = appModel
    }

    var selectedSessionItem: SessionSummaryItem? {
        sessions.first { $0.dbPath == selectedSessionPath }
    }

    /// Matching live agent status from `SpeedSnapshot` when the selected session is currently active.
    var liveAgent: AgentStatus? {
        guard let path = selectedSessionPath else { return nil }
        return appModel.snapshot.agents.first { $0.id == path }
    }

    var filteredSteps: [SessionStepDetail] {
        guard let steps = inspection?.steps else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = steps.filter { step in
            switch stepFilter {
            case .all: break
            case .slowTtft:
                guard let ttft = step.ttftMs, ttft >= 5000 else { return false }
            case .lowCache:
                guard !step.isCompaction, let rate = step.cacheHitRate, rate < 0.5 else { return false }
            case .compaction:
                guard step.isCompaction else { return false }
            case .error:
                guard step.isError else { return false }
            }
            if !query.isEmpty {
                let model = (step.model ?? "").lowercased()
                let idxStr = "#\(step.idx)"
                if !model.contains(query) && !idxStr.contains(query) { return false }
            }
            return true
        }
        return filtered.sorted { lhs, rhs in
            let ordered: Bool
            switch sortColumn {
            case .idx: ordered = lhs.idx < rhs.idx
            case .ttft: ordered = (lhs.ttftMs ?? -1) < (rhs.ttftMs ?? -1)
            case .duration: ordered = (lhs.totalDurationMs ?? -1) < (rhs.totalDurationMs ?? -1)
            case .speed: ordered = (lhs.speedTokPerSec ?? -1) < (rhs.speedTokPerSec ?? -1)
            case .context: ordered = (lhs.contextUsedTokens ?? -1) < (rhs.contextUsedTokens ?? -1)
            case .output: ordered = lhs.outputTokens < rhs.outputTokens
            case .cache: ordered = (lhs.cacheHitRate ?? -1) < (rhs.cacheHitRate ?? -1)
            case .cost: ordered = (lhs.costMicroUsd ?? -1) < (rhs.costMicroUsd ?? -1)
            }
            return sortAscending ? ordered : !ordered
        }
    }

    func toggleSort(_ column: StepSortColumn) {
        if sortColumn == column {
            sortAscending.toggle()
        } else {
            sortColumn = column
            sortAscending = false
        }
    }

    /// Loads recent Antigravity sessions and inspects the target session (preferring `preferredPath`, else currently
    /// generating Antigravity session, else most recently modified session).
    func reload(preferredPath: String? = nil, quiet: Bool = false) {
        guard isOpen else { return }
        if !quiet { isLoading = true }
        let targetHint = preferredPath ?? selectedSessionPath
        let liveActivePath = appModel.snapshot.agents
            .filter { $0.source == .antigravity && $0.isLocal }
            .sorted { lhs, rhs in
                let lr = lhs.phase == .generating ? 3 : lhs.phase == .tools ? 2 : 1
                let rr = rhs.phase == .generating ? 3 : rhs.phase == .tools ? 2 : 1
                return lr != rr ? lr > rr : lhs.lastActivity > rhs.lastActivity
            }
            .first?.id
        let priceBook = appModel.priceBook

        loadTask?.cancel()
        loadTask = Task.detached(priority: .userInitiated) { [weak self] in
            let list = AntigravitySessionInspector.listRecentSessions(limit: 30)
            let chosenPath: String? = if let hint = targetHint, list.contains(where: { $0.dbPath == hint }) {
                hint
            } else if let hint = targetHint, FileManager.default.fileExists(atPath: hint) {
                hint
            } else if let live = liveActivePath, list.contains(where: { $0.dbPath == live }) {
                live
            } else {
                list.first?.dbPath
            }
            let title = list.first(where: { $0.dbPath == chosenPath })?.title
            let inspected = chosenPath.flatMap { AntigravitySessionInspector.inspect(dbPath: $0, title: title, priceBook: priceBook) }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.isOpen else { return }
                self.sessions = list
                self.selectedSessionPath = chosenPath
                self.inspection = inspected
                self.isLoading = false
                self.lastUpdated = Date()
            }
        }
        if selectedTab == .quotaSafety {
            refreshSafety()
        }
    }

    func selectSession(path: String) {
        guard path != selectedSessionPath else { return }
        selectedSessionPath = path
        reload(preferredPath: path, quiet: false)
    }

    func ensureSafetyLoaded() {
        guard isOpen, !hasLoadedSafety, safetyTask == nil else { return }
        refreshSafety()
    }

    func refreshSafety() {
        guard isOpen else { return }
        safetyTask?.cancel()
        let scanner = safetyScanner
        safetyTask = Task.detached(priority: .utility) { [weak self] in
            let snap = scanner.scan()
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.isOpen else { return }
                self.hasLoadedSafety = true
                self.safetyTask = nil
                if self.safety != snap { self.safety = snap }
            }
        }
    }

    /// Exports the currently inspected session's steps as UTF-8 CSV (with BOM for Excel).
    func stepsCSVData() -> Data? {
        guard let inspection, !inspection.steps.isEmpty else { return nil }
        var lines = ["step_idx,timestamp,model,type,error,ttft_ms,duration_ms,tok_per_s,context_used,context_max,input,cached_input,cache_hit_pct,output,reasoning,cost_usd"]
        let iso = ISO8601DateFormatter()
        for s in inspection.steps {
            let ts = s.timestampMs.map { iso.string(from: Date(timeIntervalSince1970: TimeInterval($0) / 1000)) } ?? ""
            let model = (s.model ?? "").replacingOccurrences(of: ",", with: " ")
            let kind = s.isCompaction ? "compaction" : "planner"
            let ttft = s.ttftMs.map(String.init) ?? ""
            let dur = s.totalDurationMs.map(String.init) ?? ""
            let spd = s.speedTokPerSec.map { String(format: "%.1f", $0) } ?? ""
            let ctxUsed = s.contextUsedTokens.map(String.init) ?? ""
            let ctxMax = s.contextMaxTokens.map(String.init) ?? ""
            let hitPct = s.cacheHitRate.map { String(format: "%.1f", $0 * 100) } ?? ""
            let cost = s.costMicroUsd.map { String(format: "%.6f", Double($0) / 1_000_000.0) } ?? ""
            lines.append("\(s.idx),\(ts),\(model),\(kind),\(s.isError),\(ttft),\(dur),\(spd),\(ctxUsed),\(ctxMax),\(s.inputTokens),\(s.cachedInputTokens),\(hitPct),\(s.outputTokens),\(s.reasoningTokens),\(cost)")
        }
        return Data(("\u{FEFF}" + lines.joined(separator: "\n") + "\n").utf8)
    }
}
