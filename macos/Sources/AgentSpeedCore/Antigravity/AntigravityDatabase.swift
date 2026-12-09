import Foundation

/// One short-lived, strictly read-only connection to an Antigravity conversation database (METRICS 4.8, 5.4).
/// Never writes, locks, or creates `-shm`/`-wal` sidecars in the source directory: when `-wal` is absent or 0 bytes,
/// opens directly with `?immutable=1` + `PRAGMA query_only = 1`; when `-wal` is non-empty, opens an O(1) APFS
/// `clonefile` snapshot inside AgentSpeed's private cache directory and removes it immediately on `close()`/`deinit`.
///
/// Used by one thread at a time; never kept open across reads.
final class AntigravityDatabase: @unchecked Sendable {
    /// Blobs larger than this are never loaded; `gen_metadata` rows embed whole prompts, so a larger one is skimmed.
    static let maxBlobBytes = 1 << 20
    static let requiredStepColumns: Set<String> = ["idx", "step_type", "status", "metadata"]

    enum OpenError: Error, Equatable {
        case missing
        case unreadable
        /// No `steps` table with the columns of METRICS 4.8.
        case unsupported
    }

    /// Highest `idx` read so far per table (-1 before the first read).
    struct Cursors: Equatable, Sendable {
        var steps: Int64 = -1
        var generations: Int64 = -1
        var executors: Int64 = -1
        var trajectoryFound = false

        static let complete = Cursors()
    }

    let path: String
    let isImmutable: Bool
    private let openedStat: FileStat
    private let snapshot: SQLiteReadOnlySnapshot
    private var connection: SQLiteConnection { snapshot.connection }
    private let hasStepIndexes: Bool
    private var stepsStatement: SQLiteStatement?
    private var generationsStatement: SQLiteStatement?
    private var executorsStatement: SQLiteStatement?
    private var trajectoryStatement: SQLiteStatement?

    private static let stepColumns = "idx, step_type, status, CASE WHEN length(metadata) <= \(maxBlobBytes) THEN metadata END"
    private static let stepColumnsWithRowid = "rowid, \(stepColumns)"
    /// `executor_metadata` blobs above this size are skimmed for field 1/3 via incremental blob I/O unless full decode is needed.
    private static let executorSkimThresholdBytes = 1024

    convenience init(path: String) throws(OpenError) {
        guard let stat = FileStat.lstat(path), stat.isRegularFile else { throw .missing }
        try self.init(path: path, stat: stat, historyOnly: false)
    }

    private init(path: String, stat: FileStat, historyOnly: Bool) throws(OpenError) {
        self.path = path
        openedStat = stat
        let (opened, columns) = try Self.connectAndColumns(path)
        guard Self.requiredStepColumns.isSubset(of: columns) else {
            opened.close()
            throw .unsupported
        }
        isImmutable = opened.isImmutable
        snapshot = opened
        let conn = opened.connection
        if historyOnly {
            hasStepIndexes = false
            stepsStatement = nil
            generationsStatement = nil
            executorsStatement = nil
            trajectoryStatement = try? conn.prepare("""
                SELECT CASE WHEN length(data) <= \(Self.maxBlobBytes) THEN data END FROM trajectory_metadata_blob \
                ORDER BY rowid LIMIT 1
                """)
            return
        }
        let stepIndexes = (try? Self.indexes(of: "steps", in: conn)) ?? []
        hasStepIndexes = stepIndexes.contains("idx_steps_step_type") && stepIndexes.contains("idx_steps_status")
        do {
            stepsStatement = try conn.prepare("SELECT \(Self.stepColumns) FROM steps WHERE idx > ?1 ORDER BY idx, rowid")
        } catch {
            opened.close()
            throw .unreadable
        }
        // Missing optional tables only mean those rows never exist.
        // Rows larger than one SQLite page are skimmed via incremental blob I/O to avoid overflow page reads.
        generationsStatement = try? Self.prepareGenerationsStatement(in: conn)
        executorsStatement = try? conn.prepare("""
            SELECT idx, CASE WHEN length(data) <= \(Self.maxBlobBytes) THEN data END FROM executor_metadata \
            WHERE idx > ?1 ORDER BY idx, rowid
            """)
        trajectoryStatement = try? conn.prepare("""
            SELECT CASE WHEN length(data) <= \(Self.maxBlobBytes) THEN data END FROM trajectory_metadata_blob \
            ORDER BY rowid LIMIT 1
            """)
    }

    /// Finalizes statements, closes the connection, and removes any temporary APFS snapshot directory immediately.
    func close() {
        stepsStatement = nil
        generationsStatement = nil
        executorsStatement = nil
        trajectoryStatement = nil
        snapshot.close()
    }

    deinit { close() }

    private static func prepareGenerationsStatement(in connection: SQLiteConnection) throws -> SQLiteStatement {
        try connection.prepare("""
            SELECT idx, rowid, CASE WHEN typeof(size) = 'integer' AND size <= \(Self.maxBlobBytes) \
            AND length(data) <= \(Self.maxBlobBytes) THEN data END, \
            CASE WHEN typeof(data) = 'blob' THEN length(data) END \
            FROM gen_metadata WHERE idx > ?1 ORDER BY idx, rowid
            """)
    }

    /// Opens via `SQLiteReadOnlySnapshot` (immutable when no non-empty `-wal`, else O(1) APFS `clonefile` snapshot),
    /// verifies that the file can be queried, and returns the columns of `steps` in a single query.
    private static func connectAndColumns(
        _ path: String
    ) throws(OpenError) -> (SQLiteReadOnlySnapshot, Set<String>) {
        let snapshot: SQLiteReadOnlySnapshot
        do {
            snapshot = try SQLiteReadOnlySnapshot.open(path: path)
        } catch {
            throw .unreadable
        }
        guard let columns = try? Self.columns(of: "steps", in: snapshot.connection) else {
            snapshot.close()
            throw .unreadable
        }
        if columns.isEmpty {
            // Confirm the database itself is readable (not a corrupt/locked file returning empty pragma).
            guard (try? snapshot.connection.execute("SELECT 1 FROM sqlite_master LIMIT 1")) != nil else {
                snapshot.close()
                throw .unreadable
            }
        }
        return (snapshot, columns)
    }

    private static func columns(of table: String, in connection: SQLiteConnection) throws -> Set<String> {
        let statement = try connection.prepare("SELECT name FROM pragma_table_info('\(table)')")
        var names: Set<String> = []
        try statement.forEachRow { row in
            if let name = row.string(0) { names.insert(name) }
        }
        return names
    }

    private static func indexes(of table: String, in connection: SQLiteConnection) throws -> Set<String> {
        let statement = try connection.prepare("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = ?1")
        statement.bind(1, table)
        var names: Set<String> = []
        try statement.forEachRow { row in
            if let name = row.string(0) { names.insert(name) }
        }
        return names
    }

    static func headerSaysWAL(_ path: String) -> Bool {
        OpencodeDatabase.headerSaysWAL(path)
    }

    static func hasNonEmptyWAL(_ path: String) -> Bool {
        SQLiteReadOnlySnapshot.hasNonEmptyWAL(path)
    }

    /// Every connection is point-in-time (either `?immutable=1` or an isolated APFS clone snapshot).
    var isStale: Bool {
        guard isImmutable else { return true }
        if Self.hasNonEmptyWAL(path) { return true }
        guard let stat = FileStat.lstat(path) else { return true }
        return stat.size != openedStat.size || stat.modifiedNs != openedStat.modifiedNs || stat.identity != openedStat.identity
    }

    /// History-only one-shot read: queries only terminal planner steps (`step_type = 15 AND status NOT IN (1,2,8,9,11)`)
    /// via `idx_steps_step_type`, skips `gen_metadata` when there are no token-bearing planner steps, and lazily reads
    /// `executor_metadata` via header skim + selective blob fetch only for steps not fully covered by `gen_metadata`.
    /// Retries once if a live WAL checkpoint raced with the APFS snapshot clone.
    static func readHistory(path: String) -> (AntigravityBatch?, FileTailer.ReadResult) {
        var result = FileTailer.ReadResult()
        guard let stat = FileStat.databaseStat(path) else {
            result.failed = true
            return (nil, result)
        }
        result.stat = stat
        for attempt in 0..<2 {
            let database: AntigravityDatabase
            do {
                database = try AntigravityDatabase(path: path, stat: stat, historyOnly: true)
            } catch .unsupported {
                result.bytesRead = 1
                return (AntigravityBatch(unsupported: true), result)
            } catch {
                if attempt == 0, Self.hasNonEmptyWAL(path) { continue }
                result.failed = true
                return (nil, result)
            }
            defer { database.close() }
            do {
                let batch = try database.readForHistory()
                result.bytesRead = max(1, Int(stat.size))
                return (batch, result)
            } catch {
                if attempt == 0, Self.hasNonEmptyWAL(path) { continue }
                result.failed = true
                return (nil, result)
            }
        }
        result.failed = true
        return (nil, result)
    }

    /// Reads the rows needed for history analysis in one short read transaction (or directly when immutable).
    func readForHistory() throws -> AntigravityBatch {
        if !isImmutable { try connection.execute("BEGIN") }
        defer { if !isImmutable { try? connection.execute("COMMIT") } }
        var batch = AntigravityBatch()
        var createdMs: Int64?
        if let trajectoryStatement {
            try trajectoryStatement.forEachRow { row in
                guard !row.isNull(0) else { return }
                let extraction = row.withBlob(0) { AntigravityBlobs.trajectory($0) }
                batch.trajectory = extraction
                if case .line(let trajectory) = extraction { createdMs = trajectory.createdMs }
            }
        }
        let historySteps = try connection.prepare("""
            SELECT \(Self.stepColumns) FROM steps \
            WHERE step_type = \(AntigravityStep.plannerResponse) AND status NOT IN (1,2,8,9,11) \
            ORDER BY idx, rowid
            """)
        try historySteps.forEachRow { batch.steps.append(Self.step($0)) }

        var hasTokenStep = false
        for row in batch.steps {
            guard case .line(let metadata) = row.metadata,
                  let usage = metadata.usage, usage.hasTokens else { continue }
            if let createdMs, let created = metadata.createdMs, created < createdMs - AntigravityParser.copyToleranceMs {
                continue
            }
            hasTokenStep = true
            break
        }
        guard hasTokenStep else { return batch }

        try readGenerations(after: -1, into: &batch, includeLatestBreakdown: false)
        let uncovered = Self.uncoveredPlannerSteps(
            steps: batch.steps, generations: batch.generations, createdMs: createdMs, includeOpen: false
        )
        if !uncovered.isEmpty {
            batch.executors = try readExecutorsLazily(after: -1, uncoveredSteps: uncovered, keepTailAfter: nil, fullOnly: true)
        }
        return batch
    }

    /// Reads the rows above the cursors plus the current versions of `openSteps`, in one short read transaction.
    func read(after cursors: Cursors, openSteps: Set<Int64>) throws -> AntigravityBatch {
        if !isImmutable { try connection.execute("BEGIN") }
        defer { if !isImmutable { try? connection.execute("COMMIT") } }
        var batch = AntigravityBatch()
        var createdMs: Int64?
        if !cursors.trajectoryFound, let trajectoryStatement {
            try trajectoryStatement.forEachRow { row in
                guard !row.isNull(0) else { return }
                let extraction = row.withBlob(0) { AntigravityBlobs.trajectory($0) }
                batch.trajectory = extraction
                if case .line(let trajectory) = extraction { createdMs = trajectory.createdMs }
            }
        }
        if cursors == .complete, hasStepIndexes {
            let maxStepIdx = try readInitialIndexedSteps(createdMs: createdMs, into: &batch)
            try readGenerations(after: cursors.generations, into: &batch, includeLatestBreakdown: true)
            let uncovered = Self.uncoveredPlannerSteps(
                steps: batch.steps, generations: batch.generations, createdMs: createdMs, includeOpen: true
            )
            batch.executors = try readExecutorsLazily(
                after: cursors.executors, uncoveredSteps: uncovered, keepTailAfter: maxStepIdx, fullOnly: false
            )
            return batch
        }
        try readGenerations(after: cursors.generations, into: &batch, includeLatestBreakdown: true)
        if let executorsStatement {
            executorsStatement.bind(1, cursors.executors)
            try executorsStatement.forEachRow { row in
                batch.executors.append(AntigravityIndexedRow(
                    idx: row.int64(0), value: row.isNull(1) ? nil : row.withBlob(1) { AntigravityBlobs.executor($0) }))
            }
        }
        let reread = openSteps.filter { $0 <= cursors.steps }.sorted()
        if !reread.isEmpty {
            for chunk in stride(from: 0, to: reread.count, by: 200).map({ reread[$0..<min(reread.count, $0 + 200)] }) {
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let statement = try connection.prepare(
                    "SELECT \(Self.stepColumns) FROM steps WHERE idx IN (\(placeholders)) ORDER BY idx, rowid")
                for (offset, idx) in chunk.enumerated() { statement.bind(Int32(offset + 1), idx) }
                try statement.forEachRow { batch.steps.append(Self.step($0)) }
            }
        }
        if let stepsStatement {
            stepsStatement.bind(1, cursors.steps)
            try stepsStatement.forEachRow { batch.steps.append(Self.step($0)) }
        }
        return batch
    }

    private func readGenerations(after cursor: Int64, into batch: inout AntigravityBatch, includeLatestBreakdown: Bool) throws {
        guard let statement = generationsStatement ?? (try? Self.prepareGenerationsStatement(in: connection)) else { return }
        var maxIdx: Int64?
        if includeLatestBreakdown,
           let maxStmt = try? connection.prepare("SELECT MAX(idx) FROM gen_metadata WHERE idx > ?1") {
            maxStmt.bind(1, cursor)
            try? maxStmt.forEachRow { row in
                if !row.isNull(0) { maxIdx = row.int64(0) }
            }
        }
        statement.bind(1, cursor)
        try statement.forEachRow { row in
            let idx = row.int64(0)
            let wantBreakdown = includeLatestBreakdown && maxIdx == idx
            let length = row.isNull(3) ? 0 : Int(row.int64(3))
            let value: LineExtraction<AntigravityGeneration>? = if !row.isNull(2) {
                row.withBlob(2) { AntigravityBlobs.generation($0, includeBreakdown: wantBreakdown) }
            } else if length > 0, length <= AntigravityBlobs.maxSkimBytes {
                skimGeneration(rowid: row.int64(1), length: length, includeBreakdown: wantBreakdown)
            } else {
                nil
            }
            batch.generations.append(AntigravityIndexedRow(idx: idx, value: value))
        }
    }

    /// Initial seed/live read on an indexed Antigravity DB: fetches planner steps (`idx_steps_step_type`), open
    /// non-planner steps (`idx_steps_status`), and walks backward from the highest `idx` until the first non-fork step
    /// so `latest`, `openSteps`, and `cursors.steps` remain exact without scanning non-planner `step_payload` blobs.
    private func readInitialIndexedSteps(createdMs: Int64?, into batch: inout AntigravityBatch) throws -> Int64? {
        var byRowid: [Int64: (rowid: Int64, row: AntigravityStepRow)] = [:]
        let plannerQuery = try connection.prepare("""
            SELECT \(Self.stepColumnsWithRowid) FROM steps \
            WHERE step_type = \(AntigravityStep.plannerResponse) ORDER BY idx, rowid
            """)
        try plannerQuery.forEachRow { row in
            let rowid = row.int64(0)
            byRowid[rowid] = (rowid, Self.step(row, offset: 1))
        }
        let openQuery = try connection.prepare("""
            SELECT \(Self.stepColumnsWithRowid) FROM steps \
            WHERE status IN (1,2,8,9,11) AND step_type != \(AntigravityStep.plannerResponse) ORDER BY idx, rowid
            """)
        try openQuery.forEachRow { row in
            let rowid = row.int64(0)
            byRowid[rowid] = (rowid, Self.step(row, offset: 1))
        }
        let tailQuery = try connection.prepare("""
            SELECT \(Self.stepColumnsWithRowid) FROM steps ORDER BY idx DESC, rowid DESC
            """)
        var maxStepIdx: Int64?
        defer { tailQuery.reset() }
        while try tailQuery.step() {
            let rowid = tailQuery.int64(0)
            let stepRow = byRowid[rowid]?.row ?? Self.step(tailQuery, offset: 1)
            if maxStepIdx == nil { maxStepIdx = stepRow.idx }
            byRowid[rowid] = (rowid, stepRow)
            if case .line(let metadata) = stepRow.metadata {
                let isFork = createdMs.flatMap { base in
                    metadata.createdMs.map { $0 < base - AntigravityParser.copyToleranceMs }
                } ?? false
                if !isFork { break }
            }
        }
        let sorted = byRowid.values.sorted { ($0.row.idx, $0.rowid) < ($1.row.idx, $1.rowid) }
        batch.steps.reserveCapacity(sorted.count)
        for item in sorted { batch.steps.append(item.row) }
        return maxStepIdx
    }

    /// Planner steps that emit responses (or are currently open during live seeding) and need an `executor_metadata`
    /// row for either model or effort.
    private static func uncoveredPlannerSteps(
        steps: [AntigravityStepRow],
        generations: [AntigravityIndexedRow<AntigravityGeneration>],
        createdMs: Int64?,
        includeOpen: Bool
    ) -> [Int64] {
        var genByIdx: [Int64: AntigravityGeneration] = [:]
        genByIdx.reserveCapacity(generations.count)
        for row in generations {
            if case .line(let gen) = row.value { genByIdx[row.idx] = gen }
        }
        var genOfStep: [UInt64: Int64] = [:]
        for (genIdx, gen) in genByIdx {
            for step in gen.stepIndices where genOfStep[step].map({ genIdx < $0 }) ?? true {
                genOfStep[step] = genIdx
            }
        }
        var uncovered: [Int64] = []
        for row in steps {
            guard row.stepType == AntigravityStep.plannerResponse else { continue }
            if AntigravityStep.isOpen(row.status) {
                guard includeOpen else { continue }
                if case .line(let metadata) = row.metadata,
                   let createdMs, let created = metadata.createdMs,
                   created < createdMs - AntigravityParser.copyToleranceMs {
                    continue
                }
            } else {
                guard case .line(let metadata) = row.metadata,
                      let usage = metadata.usage, usage.hasTokens else { continue }
                if let createdMs, let created = metadata.createdMs,
                   created < createdMs - AntigravityParser.copyToleranceMs {
                    continue
                }
            }
            let gen = row.idx >= 0 ? genOfStep[UInt64(row.idx)].flatMap { genByIdx[$0] } : nil
            let hasModel = gen?.model != nil
            let hasLabelEffort = gen?.label.flatMap(AntigravityEffort.word(ofLabel:)) != nil
            if !hasModel || !hasLabelEffort {
                uncovered.append(row.idx)
            }
        }
        return uncovered
    }

    private struct SkimmedExecutorRow {
        var idx: Int64
        var rowid: Int64
        var length: Int?
        var header: LineExtraction<AntigravityBlobs.ExecutorHeader>?
        var full: LineExtraction<AntigravityExecutor>?
    }

    /// Reads `executor_metadata` via header skimming (`SQLiteBlob`) and loads full `data` blobs only for rows that
    /// cover an uncovered planner step (or the trailing run when `keepTailAfter` is set).
    private func readExecutorsLazily(
        after cursor: Int64,
        uncoveredSteps: [Int64],
        keepTailAfter maxStepIdx: Int64?,
        fullOnly: Bool
    ) throws -> [AntigravityIndexedRow<AntigravityExecutor>] {
        guard let metaQuery = try? connection.prepare("""
            SELECT idx, rowid, CASE WHEN typeof(data) = 'blob' THEN length(data) END \
            FROM executor_metadata WHERE idx > ?1 ORDER BY idx, rowid
            """) else { return [] }
        metaQuery.bind(1, cursor)
        var rows: [SkimmedExecutorRow] = []
        try metaQuery.forEachRow { row in
            let idx = row.int64(0)
            let rowid = row.int64(1)
            let length = row.isNull(2) ? nil : Int(row.int64(2))
            rows.append(SkimmedExecutorRow(idx: idx, rowid: rowid, length: length))
        }
        guard !rows.isEmpty else { return [] }

        let fullQuery = try connection.prepare("SELECT data FROM executor_metadata WHERE rowid = ?1")
        func loadFull(_ rowid: Int64) throws -> LineExtraction<AntigravityExecutor> {
            fullQuery.bind(1, rowid)
            var extraction: LineExtraction<AntigravityExecutor> = .malformed
            try fullQuery.forEachRow { row in
                extraction = row.isNull(0) ? .malformed : row.withBlob(0) { AntigravityBlobs.executor($0) }
            }
            return extraction
        }

        // Group positions by `idx` (preserving ascending `rowid` order). Real DBs have `idx INTEGER PRIMARY KEY`
        // (unique), while synthetic/unindexed tables may repeat `idx`; full-decode any duplicate `idx` rows so the
        // true last valid row per `idx` and malformed fallback match a full table scan 100%.
        var positionsByIdx: [Int64: [Int]] = [:]
        positionsByIdx.reserveCapacity(rows.count)
        for (pos, row) in rows.enumerated() {
            positionsByIdx[row.idx, default: []].append(pos)
        }

        // First pass: small blobs and duplicate-`idx` rows decode directly; unique large blobs skim field 1/3 via SQLiteBlob.
        for i in rows.indices {
            guard let length = rows[i].length, length <= Self.maxBlobBytes else { continue }
            let isDuplicateIdx = (positionsByIdx[rows[i].idx]?.count ?? 1) > 1
            if length == 0 {
                rows[i].full = .line(AntigravityExecutor())
                rows[i].header = .line(AntigravityBlobs.ExecutorHeader())
            } else if isDuplicateIdx || length <= Self.executorSkimThresholdBytes {
                let decoded = try loadFull(rows[i].rowid)
                rows[i].full = decoded
                if case .line(let exec) = decoded {
                    rows[i].header = .line(AntigravityBlobs.ExecutorHeader(
                        terminationReason: exec.terminationReason, lastStepIdx: exec.lastStepIdx
                    ))
                } else {
                    rows[i].header = .malformed
                }
            } else {
                rows[i].header = skimExecutorHeader(rowid: rows[i].rowid, length: length)
            }
        }

        // Keep the latest valid row per `idx` (matching `executors[row.idx] = executor` in AntigravityParser).
        var latestPositionByIdx: [Int64: Int] = [:]
        latestPositionByIdx.reserveCapacity(positionsByIdx.count)
        for (pos, row) in rows.enumerated() {
            if case .line = row.header { latestPositionByIdx[row.idx] = pos }
        }
        let winningPositions = Set(latestPositionByIdx.values)
        struct Candidate {
            var lastStepIdx: Int64
            var idx: Int64
            var pos: Int
        }
        var candidates: [Candidate] = []
        candidates.reserveCapacity(latestPositionByIdx.count)
        for (_, pos) in latestPositionByIdx {
            if case .line(let header) = rows[pos].header {
                candidates.append(Candidate(lastStepIdx: header.lastStepIdx, idx: rows[pos].idx, pos: pos))
            }
        }
        candidates.sort { ($0.lastStepIdx, $0.idx) < ($1.lastStepIdx, $1.idx) }

        var failedPositions: Set<Int> = []
        if !uncoveredSteps.isEmpty, !candidates.isEmpty {
            let uniqueSteps = Set(uncoveredSteps).sorted()
            for stepIdx in uniqueSteps {
                // Lower bound: first candidate with lastStepIdx >= stepIdx.
                var lo = 0, hi = candidates.count
                while lo < hi {
                    let mid = lo + (hi - lo) / 2
                    if candidates[mid].lastStepIdx < stepIdx { lo = mid + 1 } else { hi = mid }
                }
                while lo < candidates.count {
                    let pos = candidates[lo].pos
                    if failedPositions.contains(pos) {
                        lo += 1
                        continue
                    }
                    if rows[pos].full == nil {
                        rows[pos].full = try loadFull(rows[pos].rowid)
                    }
                    if case .line = rows[pos].full {
                        break
                    } else {
                        failedPositions.insert(pos)
                        lo += 1
                    }
                }
            }
        }

        if !fullOnly, let maxStepIdx {
            for pos in rows.indices where rows[pos].full == nil {
                if case .line(let header) = rows[pos].header, header.lastStepIdx >= maxStepIdx {
                    rows[pos].full = try loadFull(rows[pos].rowid)
                }
            }
        }

        var result: [AntigravityIndexedRow<AntigravityExecutor>] = []
        result.reserveCapacity(fullOnly ? uncoveredSteps.count : rows.count)
        for (pos, row) in rows.enumerated() {
            if fullOnly {
                if winningPositions.contains(pos), case .line = row.full {
                    result.append(AntigravityIndexedRow(idx: row.idx, value: row.full))
                }
            } else {
                let value: LineExtraction<AntigravityExecutor>?
                if let full = row.full {
                    value = full
                } else if let header = row.header {
                    switch header {
                    case .line(let h):
                        value = .line(AntigravityExecutor(terminationReason: h.terminationReason, lastStepIdx: h.lastStepIdx))
                    case .malformed:
                        value = .malformed
                    case .blank:
                        value = .blank
                    }
                } else {
                    value = nil
                }
                result.append(AntigravityIndexedRow(idx: row.idx, value: value))
            }
        }
        return result
    }

    private func skimExecutorHeader(rowid: Int64, length: Int) -> LineExtraction<AntigravityBlobs.ExecutorHeader> {
        guard let blob = try? SQLiteBlob(connection, table: "executor_metadata", column: "data", rowid: rowid),
              blob.count == length else { return .malformed }
        return AntigravityBlobs.skimExecutorHeader(length: length) { try blob.read($0, $1) }
    }

    /// A `gen_metadata` row too large to load, read through incremental blob I/O (METRICS 4.8).
    private func skimGeneration(rowid: Int64, length: Int, includeBreakdown: Bool = false) -> LineExtraction<AntigravityGeneration> {
        guard let blob = try? SQLiteBlob(connection, table: "gen_metadata", column: "data", rowid: rowid),
              blob.count == length else { return .malformed }
        return AntigravityBlobs.skimGeneration(length: length, includeBreakdown: includeBreakdown) { try blob.read($0, $1) }
    }

    private static func step(_ row: SQLiteStatement, offset: Int32 = 0) -> AntigravityStepRow {
        AntigravityStepRow(
            idx: row.int64(offset),
            stepType: row.int64(offset + 1),
            status: row.int64(offset + 2),
            metadata: row.isNull(offset + 3) ? nil : row.withBlob(offset + 3) { AntigravityBlobs.stepMetadata($0) }
        )
    }
}
