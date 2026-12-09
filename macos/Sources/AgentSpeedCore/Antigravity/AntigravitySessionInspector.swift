import Foundation

/// Lightweight index entry for a recent local Antigravity conversation database.
public struct SessionSummaryItem: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { dbPath }
    public var dbPath: String
    public var conversationId: String
    public var title: String
    public var project: String
    public var clientTag: String
    public var isSubagent: Bool
    public var modifiedAt: Date
    public var stepCount: Int

    public init(
        dbPath: String,
        conversationId: String,
        title: String,
        project: String,
        clientTag: String,
        isSubagent: Bool,
        modifiedAt: Date,
        stepCount: Int
    ) {
        self.dbPath = dbPath
        self.conversationId = conversationId
        self.title = title
        self.project = project
        self.clientTag = clientTag
        self.isSubagent = isSubagent
        self.modifiedAt = modifiedAt
        self.stepCount = stepCount
    }
}

/// One decoded step (planner response or checkpoint compaction) inside an inspected Antigravity session.
public struct SessionStepDetail: Identifiable, Equatable, Hashable, Sendable {
    public var id: Int64 { idx }
    public var idx: Int64
    public var timestampMs: Int64?
    public var model: String?
    public var isCompaction: Bool
    public var isError: Bool
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var outputTokens: Int
    public var reasoningTokens: Int
    public var ttftMs: Int64?
    public var totalDurationMs: Int64?
    public var streamingMs: Int64?
    public var speedTokPerSec: Double?
    public var contextUsedTokens: Int?
    public var contextMaxTokens: Int?
    public var costMicroUsd: Int64?
    public var cacheSavingsMicroUsd: Int64?

    public var responseTokens: Int { max(0, outputTokens - reasoningTokens) }

    public var cacheHitRate: Double? {
        guard inputTokens > 0 else { return nil }
        return min(1, max(0, Double(cachedInputTokens) / Double(inputTokens)))
    }

    public init(
        idx: Int64,
        timestampMs: Int64? = nil,
        model: String? = nil,
        isCompaction: Bool = false,
        isError: Bool = false,
        inputTokens: Int = 0,
        cachedInputTokens: Int = 0,
        outputTokens: Int = 0,
        reasoningTokens: Int = 0,
        ttftMs: Int64? = nil,
        totalDurationMs: Int64? = nil,
        streamingMs: Int64? = nil,
        speedTokPerSec: Double? = nil,
        contextUsedTokens: Int? = nil,
        contextMaxTokens: Int? = nil,
        costMicroUsd: Int64? = nil,
        cacheSavingsMicroUsd: Int64? = nil
    ) {
        self.idx = idx
        self.timestampMs = timestampMs
        self.model = model
        self.isCompaction = isCompaction
        self.isError = isError
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.outputTokens = outputTokens
        self.reasoningTokens = reasoningTokens
        self.ttftMs = ttftMs
        self.totalDurationMs = totalDurationMs
        self.streamingMs = streamingMs
        self.speedTokPerSec = speedTokPerSec
        self.contextUsedTokens = contextUsedTokens
        self.contextMaxTokens = contextMaxTokens
        self.costMicroUsd = costMicroUsd
        self.cacheSavingsMicroUsd = cacheSavingsMicroUsd
    }
}

/// Complete on-demand inspection result of a single Antigravity conversation database.
public struct SessionInspection: Equatable, Sendable {
    public var dbPath: String
    public var conversationId: String
    public var title: String
    public var project: String
    public var cwdPath: String?
    public var isSubagent: Bool
    public var model: String?
    public var context: ContextSnapshot?
    /// Steps ordered newest first (`idx` descending).
    public var steps: [SessionStepDetail]
    public var totalInput: Int
    public var totalCachedInput: Int
    public var totalOutput: Int
    public var totalReasoning: Int
    public var totalCostMicroUsd: Int64
    public var totalCacheSavingsMicroUsd: Int64
    public var compactionCount: Int
    public var errorCount: Int
    public var averageSpeed: Double?
    public var averageTtftMs: Int64?
    public var latestTtftMs: Int64?
    public var latestSpeed: Double?
    public var latestStepAtMs: Int64?

    public var cacheHitRate: Double? {
        guard totalInput > 0 else { return nil }
        return min(1, max(0, Double(totalCachedInput) / Double(totalInput)))
    }

    public var plannerStepCount: Int { steps.filter { !$0.isCompaction }.count }
}

/// Strictly read-only, on-demand inspector for local Antigravity conversation databases.
/// Never runs in the background or holds persistent SQLite connections.
public enum AntigravitySessionInspector {
    private static let checkpointStepType: Int64 = 23

    public static func defaultStores(home: String = NSHomeDirectory()) -> [(root: String, tag: String)] {
        [
            ((home as NSString).appendingPathComponent(".gemini/antigravity"), "Desktop"),
            ((home as NSString).appendingPathComponent(".gemini/antigravity-cli"), "CLI"),
        ]
    }

    /// Lists up to `limit` most recently modified local Antigravity sessions, enriched with titles from
    /// `conversation_summaries.db` when readable.
    public static func listRecentSessions(
        stores: [(root: String, tag: String)]? = nil,
        limit: Int = 30
    ) -> [SessionSummaryItem] {
        let fm = FileManager.default
        let resolvedStores = stores ?? defaultStores()
        var candidates: [(path: String, convId: String, tag: String, root: String, mtime: Date)] = []

        for store in resolvedStores {
            let convDir = (store.root as NSString).appendingPathComponent("conversations")
            guard let names = try? fm.contentsOfDirectory(atPath: convDir) else { continue }
            for name in names where name.hasSuffix(".db") {
                let fullPath = (convDir as NSString).appendingPathComponent(name)
                guard let attrs = try? fm.attributesOfItem(atPath: fullPath),
                      let mtime = attrs[.modificationDate] as? Date else { continue }
                let convId = String(name.dropLast(3))
                candidates.append((fullPath, convId, store.tag, store.root, mtime))
            }
        }

        candidates.sort { $0.mtime > $1.mtime }
        let top = Array(candidates.prefix(max(1, limit)))
        guard !top.isEmpty else { return [] }

        // Load metadata titles per store in one quick read-only query.
        var summaryCache: [String: [String: SummaryRow]] = [:]
        for root in Set(top.map(\.root)) {
            let ids = top.filter { $0.root == root }.map(\.convId)
            summaryCache[root] = readSummaries(storeRoot: root, conversationIds: ids)
        }

        return top.map { item in
            let row = summaryCache[item.root]?[item.convId]
            let project = row?.project ?? item.tag
            let title: String
            if let t = row?.title, !t.isEmpty {
                title = t
            } else if !project.isEmpty {
                title = "\(project) · \(String(item.convId.prefix(8)))"
            } else {
                title = String(item.convId.prefix(8))
            }
            return SessionSummaryItem(
                dbPath: item.path,
                conversationId: item.convId,
                title: title,
                project: project,
                clientTag: item.tag,
                isSubagent: row?.isSubagent ?? false,
                modifiedAt: item.mtime,
                stepCount: row?.stepCount ?? 0
            )
        }
    }

    /// Performs a single zero-touch read-only pass over `dbPath`, decoding every planner response, checkpoint
    /// compaction step, TTFT, per-step cost/savings, and the latest 10-bucket context breakdown, then closes the
    /// snapshot immediately without ever touching or creating `-shm` in the source directory.
    public static func inspect(
        dbPath: String,
        title: String? = nil,
        priceBook: PriceBook = PriceBook()
    ) -> SessionInspection? {
        guard let stat = FileStat.lstat(dbPath), stat.isRegularFile else { return nil }
        for attempt in 0..<2 {
            guard let snapshot = try? SQLiteReadOnlySnapshot.open(path: dbPath) else {
                if attempt == 0, SQLiteReadOnlySnapshot.hasNonEmptyWAL(dbPath) { continue }
                return nil
            }
            defer { snapshot.close() }
            if let result = inspect(snapshot: snapshot, dbPath: dbPath, title: title, priceBook: priceBook) {
                return result
            }
            if attempt == 0, SQLiteReadOnlySnapshot.hasNonEmptyWAL(dbPath) { continue }
            return nil
        }
        return nil
    }

    private static func inspect(
        snapshot: SQLiteReadOnlySnapshot,
        dbPath: String,
        title: String?,
        priceBook: PriceBook
    ) -> SessionInspection? {
        let connection = snapshot.connection
        let isImmutable = snapshot.isImmutable
        if !isImmutable {
            guard (try? connection.execute("BEGIN")) != nil else { return nil }
        }
        defer { if !isImmutable { try? connection.execute("COMMIT") } }

        let conversationId = String((dbPath as NSString).lastPathComponent.dropLast(3))
        var project = ""
        var cwdPath: String?
        var isSubagent = false
        var createdMs: Int64?

        if let trajStmt = try? connection.prepare(
            "SELECT CASE WHEN length(data) <= \(AntigravityDatabase.maxBlobBytes) THEN data END FROM trajectory_metadata_blob ORDER BY rowid LIMIT 1"
        ) {
            try? trajStmt.forEachRow { row in
                guard !row.isNull(0) else { return }
                if case .line(let traj) = row.withBlob(0, { AntigravityBlobs.trajectory($0) }) {
                    project = traj.project ?? ""
                    cwdPath = traj.cwdPath
                    isSubagent = traj.isSubagent
                    createdMs = traj.createdMs
                }
            }
        }

        // Read generations; decode full 10-bucket breakdown only for the highest idx.
        var generations: [Int64: AntigravityGeneration] = [:]
        var genOfStep: [UInt64: Int64] = [:]
        var maxGenIdx: Int64?
        if let maxStmt = try? connection.prepare("SELECT MAX(idx) FROM gen_metadata") {
            try? maxStmt.forEachRow { row in
                if !row.isNull(0) { maxGenIdx = row.int64(0) }
            }
        }
        if let genStmt = try? connection.prepare("""
            SELECT idx, rowid, CASE WHEN typeof(size) = 'integer' AND size <= \(AntigravityDatabase.maxBlobBytes) \
            AND length(data) <= \(AntigravityDatabase.maxBlobBytes) THEN data END, \
            CASE WHEN typeof(data) = 'blob' THEN length(data) END \
            FROM gen_metadata ORDER BY idx, rowid
            """) {
            try? genStmt.forEachRow { row in
                let idx = row.int64(0)
                let wantBreakdown = maxGenIdx == idx
                let length = row.isNull(3) ? 0 : Int(row.int64(3))
                let extracted: LineExtraction<AntigravityGeneration>? = if !row.isNull(2) {
                    row.withBlob(2) { AntigravityBlobs.generation($0, includeBreakdown: wantBreakdown) }
                } else if length > 0, length <= AntigravityBlobs.maxSkimBytes,
                          let blob = try? SQLiteBlob(connection, table: "gen_metadata", column: "data", rowid: row.int64(1)),
                          blob.count == length {
                    AntigravityBlobs.skimGeneration(length: length, includeBreakdown: wantBreakdown) { try blob.read($0, $1) }
                } else {
                    nil
                }
                if case .line(let gen) = extracted {
                    generations[idx] = gen
                    for step in gen.stepIndices where genOfStep[step].map({ idx < $0 }) ?? true {
                        genOfStep[step] = idx
                    }
                }
            }
        }

        // Read planner responses (15) and checkpoint compactions (23).
        var steps: [SessionStepDetail] = []
        var totalInput = 0, totalCached = 0, totalOutput = 0, totalReasoning = 0
        var totalCost: Int64 = 0, totalSaved: Int64 = 0
        var speedOutput = 0
        var speedDurationMs: Int64 = 0
        var ttftSum: Int64 = 0, ttftCount = 0
        var compactionCount = 0, errorCount = 0
        var latestModel: String?
        var latestStepAtMs: Int64?
        var labeler = DayLabeler(timeZone: .current)

        if let stepStmt = try? connection.prepare("""
            SELECT idx, step_type, status, CASE WHEN length(metadata) <= \(AntigravityDatabase.maxBlobBytes) THEN metadata END \
            FROM steps WHERE step_type IN (\(AntigravityStep.plannerResponse), \(Self.checkpointStepType)) \
            ORDER BY idx, rowid
            """) {
            try? stepStmt.forEachRow { row in
                let idx = row.int64(0)
                let stepType = row.int64(1)
                let status = row.int64(2)
                let meta: AntigravityStepMetadata? = if !row.isNull(3),
                    case .line(let m) = row.withBlob(3, { AntigravityBlobs.stepMetadata($0) }) { m } else { nil }

                if let createdMs, let stepCreated = meta?.createdMs, stepCreated < createdMs - AntigravityParser.copyToleranceMs {
                    return
                }

                let isCompaction = stepType == Self.checkpointStepType
                let isError = AntigravityStep.failedStatuses.contains(status)
                let gen = idx >= 0 ? genOfStep[UInt64(idx)].flatMap { generations[$0] } : nil
                let model = gen?.model

                if isCompaction {
                    compactionCount += 1
                    let ts = meta?.completedMs ?? meta?.createdMs
                    steps.append(SessionStepDetail(
                        idx: idx,
                        timestampMs: ts,
                        model: model ?? latestModel,
                        isCompaction: true,
                        isError: isError,
                        contextUsedTokens: gen?.contextUsedTokens,
                        contextMaxTokens: gen?.contextMaxTokens
                    ))
                    return
                }

                guard !AntigravityStep.isOpen(status), let usage = meta?.usage, usage.hasTokens else { return }
                let tokens = usage.tokens
                let startMs = isError ? nil : meta?.createdMs
                let endMs = meta?.finishedGeneratingMs ?? meta?.lastCompletedChunkMs ?? meta?.completedMs ?? meta?.timestamps.max()
                let totalDurationMs: Int64? = if let s = startMs, let e = endMs, e > s { e - s } else { nil }

                let ttftMs: Int64? = if let nativeTtft = gen?.ttftMs, nativeTtft >= 0, nativeTtft <= 600_000 {
                    nativeTtft
                } else if let s = startMs, let v = meta?.viewableMs, v >= s, v - s <= 600_000 {
                    v - s
                } else {
                    nil
                }

                let effectiveSpeedMs: Int64? = if let stream = gen?.streamingMs, stream >= 300 {
                    stream
                } else if let dur = totalDurationMs, dur >= 300 {
                    dur
                } else {
                    nil
                }
                let speed: Double? = if let ms = effectiveSpeedMs, tokens.output > 0 {
                    Double(tokens.output) / (Double(ms) / 1000.0)
                } else {
                    nil
                }

                var costMicro: Int64?
                var savedMicro: Int64?
                if let e = endMs, DayLabeler.hasDay(e) {
                    let day = labeler.label(forMs: e)
                    let rec = ResponseRecord(
                        key: "inspect:\(conversationId):\(idx)",
                        source: .antigravity,
                        agentId: dbPath,
                        model: model,
                        startMs: startMs,
                        endMs: e,
                        usage: tokens
                    )
                    costMicro = priceBook.cost(of: rec, day: day)
                    savedMicro = priceBook.cacheSavings(of: rec, day: day)
                }

                totalInput += tokens.input
                totalCached += tokens.cachedInput
                totalOutput += tokens.output
                totalReasoning += tokens.reasoning
                if let c = costMicro { totalCost += c }
                if let sv = savedMicro { totalSaved += sv }
                if isError { errorCount += 1 }
                if let ms = effectiveSpeedMs, tokens.output > 0 {
                    speedOutput += tokens.output
                    speedDurationMs += ms
                }
                if let t = ttftMs {
                    ttftSum += t
                    ttftCount += 1
                }
                if let m = model { latestModel = m }
                if let e = endMs { latestStepAtMs = max(latestStepAtMs ?? e, e) }

                steps.append(SessionStepDetail(
                    idx: idx,
                    timestampMs: endMs ?? startMs,
                    model: model,
                    isCompaction: false,
                    isError: isError,
                    inputTokens: tokens.input,
                    cachedInputTokens: tokens.cachedInput,
                    outputTokens: tokens.output,
                    reasoningTokens: tokens.reasoning,
                    ttftMs: ttftMs,
                    totalDurationMs: totalDurationMs,
                    streamingMs: gen?.streamingMs,
                    speedTokPerSec: speed,
                    contextUsedTokens: gen?.contextUsedTokens ?? (tokens.input > 0 ? tokens.input : nil),
                    contextMaxTokens: gen?.contextMaxTokens,
                    costMicroUsd: costMicro,
                    cacheSavingsMicroUsd: savedMicro
                ))
            }
        }

        // Build latest ContextSnapshot from the highest generation (with 10-bucket breakdown).
        let newestGen = generations.max(by: { $0.key < $1.key })?.value
        let latestPlanner = steps.last { !$0.isCompaction }
        let context: ContextSnapshot? = if let g = newestGen,
            g.contextUsedTokens != nil || g.contextMaxTokens != nil || g.contextBreakdown != nil {
            ContextSnapshot(
                usedTokens: g.contextUsedTokens ?? g.contextBreakdown?.totalTokens ?? latestPlanner?.inputTokens ?? 0,
                maxTokens: g.contextMaxTokens,
                breakdown: g.contextBreakdown,
                updatedAtMs: latestStepAtMs
            )
        } else if let used = latestPlanner?.inputTokens, used > 0 {
            ContextSnapshot(usedTokens: used, updatedAtMs: latestStepAtMs)
        } else {
            nil
        }

        let resolvedProject = project.isEmpty ? "Antigravity" : project
        let resolvedTitle = (title?.isEmpty == false ? title! : nil) ?? "\(resolvedProject) · \(String(conversationId.prefix(8)))"
        let avgSpeed = speedDurationMs > 0 ? Double(speedOutput) / (Double(speedDurationMs) / 1000.0) : nil
        let avgTtft = ttftCount > 0 ? ttftSum / Int64(ttftCount) : nil
        let newestFirst = Array(steps.reversed())
        let latestTtft = newestFirst.first(where: { !$0.isCompaction && $0.ttftMs != nil })?.ttftMs
        let latestSpd = newestFirst.first(where: { !$0.isCompaction && $0.speedTokPerSec != nil })?.speedTokPerSec

        return SessionInspection(
            dbPath: dbPath,
            conversationId: conversationId,
            title: resolvedTitle,
            project: resolvedProject,
            cwdPath: cwdPath,
            isSubagent: isSubagent,
            model: latestModel ?? newestGen?.model,
            context: context,
            steps: newestFirst,
            totalInput: totalInput,
            totalCachedInput: totalCached,
            totalOutput: totalOutput,
            totalReasoning: totalReasoning,
            totalCostMicroUsd: totalCost,
            totalCacheSavingsMicroUsd: totalSaved,
            compactionCount: compactionCount,
            errorCount: errorCount,
            averageSpeed: avgSpeed,
            averageTtftMs: avgTtft,
            latestTtftMs: latestTtft,
            latestSpeed: latestSpd,
            latestStepAtMs: latestStepAtMs
        )
    }

    // MARK: - conversation_summaries.db helper

    private struct SummaryRow {
        var title: String
        var project: String
        var stepCount: Int
        var isSubagent: Bool
    }

    private static func readSummaries(storeRoot: String, conversationIds: [String]) -> [String: SummaryRow] {
        guard !conversationIds.isEmpty else { return [:] }
        let dbPath = (storeRoot as NSString).appendingPathComponent("conversation_summaries.db")
        guard FileStat.lstat(dbPath) != nil else { return [:] }
        for attempt in 0..<2 {
            guard let snapshot = try? SQLiteReadOnlySnapshot.open(path: dbPath) else {
                if attempt == 0, SQLiteReadOnlySnapshot.hasNonEmptyWAL(dbPath) { continue }
                return [:]
            }
            defer { snapshot.close() }
            let result: [String: SummaryRow]? = {
                let conn = snapshot.connection
                let placeholders = Array(repeating: "?", count: conversationIds.count).joined(separator: ",")
                let sql = """
                    SELECT conversation_id, title, step_count, workspace_uris, parent_conversation_id, nesting_depth \
                    FROM conversation_summaries WHERE conversation_id IN (\(placeholders))
                    """
                guard let stmt = try? conn.prepare(sql) else { return nil }
                for (idx, id) in conversationIds.enumerated() { stmt.bind(Int32(idx + 1), id) }
                var out: [String: SummaryRow] = [:]
                do {
                    try stmt.forEachRow { row in
                        guard let id = row.string(0) else { return }
                        let rawTitle = (row.string(1) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let steps = Int(row.int64(2))
                        let wsRaw = row.string(3) ?? ""
                        let parent = (row.string(4) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let depth = row.int64(5)
                        let project = parseFirstWorkspaceBasename(wsRaw) ?? ""
                        out[id] = SummaryRow(title: rawTitle, project: project, stepCount: steps, isSubagent: !parent.isEmpty || depth > 0)
                    }
                    return out
                } catch {
                    return nil
                }
            }()
            if let result { return result }
            if attempt == 0, SQLiteReadOnlySnapshot.hasNonEmptyWAL(dbPath) { continue }
            return [:]
        }
        return [:]
    }

    private static func parseFirstWorkspaceBasename(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("["), let data = trimmed.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [String], let first = arr.first {
            return AntigravityBlobs.uriBasename(first)
        }
        return AntigravityBlobs.uriBasename(trimmed)
    }
}
