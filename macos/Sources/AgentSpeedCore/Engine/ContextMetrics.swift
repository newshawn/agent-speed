import Foundation

/// Ten-category context window composition for a single model turn (Antigravity local SQLite `tokenBreakdown`).
public struct ContextBreakdown: Equatable, Hashable, Sendable {
    public enum Bucket: String, CaseIterable, Identifiable, Sendable {
        case systemPrompt
        case systemTools
        case mcpTools
        case skills
        case userRules
        case userMessages
        case assistantReplies
        case toolResults
        case subagentNotices
        case compactionSummary

        public var id: String { rawValue }
    }

    public struct Entry: Equatable, Hashable, Sendable, Identifiable {
        public var id: Bucket { bucket }
        public var bucket: Bucket
        public var tokens: Int

        public init(bucket: Bucket, tokens: Int) {
            self.bucket = bucket
            self.tokens = tokens
        }
    }

    public var systemPrompt: Int
    public var systemTools: Int
    public var mcpTools: Int
    public var skills: Int
    public var userRules: Int
    public var userMessages: Int
    public var assistantReplies: Int
    public var toolResults: Int
    public var subagentNotices: Int
    public var compactionSummary: Int

    public init(
        systemPrompt: Int = 0,
        systemTools: Int = 0,
        mcpTools: Int = 0,
        skills: Int = 0,
        userRules: Int = 0,
        userMessages: Int = 0,
        assistantReplies: Int = 0,
        toolResults: Int = 0,
        subagentNotices: Int = 0,
        compactionSummary: Int = 0
    ) {
        self.systemPrompt = systemPrompt
        self.systemTools = systemTools
        self.mcpTools = mcpTools
        self.skills = skills
        self.userRules = userRules
        self.userMessages = userMessages
        self.assistantReplies = assistantReplies
        self.toolResults = toolResults
        self.subagentNotices = subagentNotices
        self.compactionSummary = compactionSummary
    }

    public static let zero = ContextBreakdown()

    public var totalTokens: Int {
        systemPrompt + systemTools + mcpTools + skills + userRules
            + userMessages + assistantReplies + toolResults + subagentNotices + compactionSummary
    }

    public var isEmpty: Bool { totalTokens == 0 }

    public mutating func add(_ tokens: Int, to bucket: Bucket) {
        guard tokens > 0 else { return }
        switch bucket {
        case .systemPrompt: systemPrompt += tokens
        case .systemTools: systemTools += tokens
        case .mcpTools: mcpTools += tokens
        case .skills: skills += tokens
        case .userRules: userRules += tokens
        case .userMessages: userMessages += tokens
        case .assistantReplies: assistantReplies += tokens
        case .toolResults: toolResults += tokens
        case .subagentNotices: subagentNotices += tokens
        case .compactionSummary: compactionSummary += tokens
        }
    }

    /// Non-zero entries sorted from largest to smallest (stable on ties by `Bucket` declaration order).
    public var sortedEntries: [Entry] {
        let all: [Entry] = [
            Entry(bucket: .systemPrompt, tokens: systemPrompt),
            Entry(bucket: .systemTools, tokens: systemTools),
            Entry(bucket: .mcpTools, tokens: mcpTools),
            Entry(bucket: .skills, tokens: skills),
            Entry(bucket: .userRules, tokens: userRules),
            Entry(bucket: .userMessages, tokens: userMessages),
            Entry(bucket: .assistantReplies, tokens: assistantReplies),
            Entry(bucket: .toolResults, tokens: toolResults),
            Entry(bucket: .subagentNotices, tokens: subagentNotices),
            Entry(bucket: .compactionSummary, tokens: compactionSummary),
        ]
        return all.filter { $0.tokens > 0 }.sorted { lhs, rhs in
            lhs.tokens != rhs.tokens ? lhs.tokens > rhs.tokens : false
        }
    }
}

/// Latest context window occupancy of an agent session.
public struct ContextSnapshot: Equatable, Hashable, Sendable {
    public var usedTokens: Int
    public var maxTokens: Int?
    /// Populated on demand for the latest active Antigravity turn and cleared on idle compaction.
    public var breakdown: ContextBreakdown?
    public var updatedAtMs: Int64?

    public init(
        usedTokens: Int,
        maxTokens: Int? = nil,
        breakdown: ContextBreakdown? = nil,
        updatedAtMs: Int64? = nil
    ) {
        self.usedTokens = max(0, usedTokens)
        self.maxTokens = maxTokens.flatMap { $0 > 0 ? $0 : nil }
        self.breakdown = breakdown.flatMap { $0.isEmpty ? nil : $0 }
        self.updatedAtMs = updatedAtMs
    }

    /// Occupancy fraction in `0...1`, or nil when `maxTokens` is unknown.
    public var fraction: Double? {
        guard let maxTokens, maxTokens > 0 else { return nil }
        return min(1, max(0, Double(usedTokens) / Double(maxTokens)))
    }
}

/// Aggregated prompt cache hit rate and API-equivalent savings.
public struct CacheEfficiency: Equatable, Hashable, Sendable {
    public var totalInput: Int
    public var cachedInput: Int
    public var savedMicroUsd: Int64

    public init(totalInput: Int = 0, cachedInput: Int = 0, savedMicroUsd: Int64 = 0) {
        self.totalInput = max(0, totalInput)
        self.cachedInput = max(0, cachedInput)
        self.savedMicroUsd = max(0, savedMicroUsd)
    }

    public static let zero = CacheEfficiency()

    /// Share of input tokens served from prompt cache (`0...1`), or nil when no input tokens were recorded.
    public var hitRate: Double? {
        guard totalInput > 0 else { return nil }
        return min(1, max(0, Double(cachedInput) / Double(totalInput)))
    }
}

/// Shared concise formatters for latency and countdown readouts across Core/UI.
public enum TelemetryFormat {
    public static func latency(_ ms: Int64) -> String {
        if ms < 1000 { return "\(max(0, ms))ms" }
        let sec = Double(ms) / 1000.0
        return sec < 10 ? String(format: "%.1fs", sec) : String(format: "%.0fs", sec)
    }

    public static func duration(_ ms: Int64) -> String {
        if ms < 1000 { return "\(max(0, ms))ms" }
        let sec = Double(ms) / 1000.0
        if sec < 60 { return String(format: "%.1fs", sec) }
        let totalSec = Int(sec.rounded())
        return "\(totalSec / 60)m\(totalSec % 60)s"
    }

    public static func countdown(_ sec: Int) -> String {
        let clamped = max(0, sec)
        return String(format: "%d:%02d", clamped / 60, clamped % 60)
    }
}
