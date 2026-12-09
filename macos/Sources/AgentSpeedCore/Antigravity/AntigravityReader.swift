import Foundation

/// Follows one Antigravity conversation database (METRICS 5.4): a complete first read, then incremental reads of the
/// rows above the cursors plus the current versions of the steps last seen open. A new identity of the `.db` resets
/// it. Every read is strictly zero-touch and short-lived: when `-wal` is absent or 0 bytes it opens `?immutable=1`;
/// when `-wal` is non-empty it opens an O(1) APFS `clonefile` snapshot in AgentSpeed's private cache directory, then
/// immediately closes and deletes the snapshot. No connection or `-shm` descriptor is ever held in the source folder.
struct AntigravityReader: Sendable {
    let path: String
    private(set) var cursors = AntigravityDatabase.Cursors()
    private var openSteps: Set<Int64> = []
    private var identity: FileIdentity?
    private var lastReadStat: FileStat?
    /// Not read at startup: the first read is complete and runs off the live loop (METRICS 5.4).
    private(set) var defersFirstRead: Bool

    init(path: String, start: FileTailer.Start = .beginning) {
        self.path = path
        defersFirstRead = start != .beginning
    }

    /// Always `false`: Antigravity reads never hold persistent SQLite connections or `-shm` descriptors.
    var hasOpenConnection: Bool { false }

    mutating func closeConnection() {}

    mutating func read() -> (AntigravityBatch?, FileTailer.ReadResult) {
        var result = FileTailer.ReadResult()
        guard let stat = FileStat.databaseStat(path) else {
            lastReadStat = nil
            result.failed = true
            return (nil, result)
        }
        result.stat = stat
        if let identity, identity != stat.identity {
            cursors = AntigravityDatabase.Cursors()
            openSteps = []
            lastReadStat = nil
            result.didReset = true
        }
        identity = stat.identity
        if let lastReadStat, lastReadStat == stat, !defersFirstRead {
            return (AntigravityBatch(), result)
        }
        let complete = cursors == .complete
        switch attempt() {
        case .unsupported:
            defersFirstRead = false
            lastReadStat = stat
            result.bytesRead = 1
            return (AntigravityBatch(unsupported: true), result)
        case .failed:
            result.failed = true
            return (nil, result)
        case .read(let batch):
            advance(over: batch)
            defersFirstRead = false
            lastReadStat = stat
            let rows = batch.steps.count + batch.generations.count + batch.executors.count + (batch.trajectory == nil ? 0 : 1)
            result.bytesRead = complete ? max(1, Int(stat.size)) : rows
            return (batch, result)
        }
    }

    private enum Outcome {
        case read(AntigravityBatch)
        case unsupported
        case failed
    }

    /// One zero-touch query pass: opens `?immutable=1` (when no non-empty `-wal`) or an isolated APFS `clonefile`
    /// snapshot, reads incremental rows, and immediately closes/removes the snapshot. Retries once on a transient
    /// mid-checkpoint WAL race.
    private mutating func attempt() -> Outcome {
        for pass in 0..<2 {
            let database: AntigravityDatabase
            do {
                database = try AntigravityDatabase(path: path)
            } catch .unsupported {
                return .unsupported
            } catch {
                if pass == 0, AntigravityDatabase.hasNonEmptyWAL(path) { continue }
                return .failed
            }
            defer { database.close() }
            do {
                let batch = try database.read(after: cursors, openSteps: openSteps)
                return .read(batch)
            } catch {
                if pass == 0, AntigravityDatabase.hasNonEmptyWAL(path) { continue }
                return .failed
            }
        }
        return .failed
    }

    private mutating func advance(over batch: AntigravityBatch) {
        if batch.trajectory != nil { cursors.trajectoryFound = true }
        for row in batch.generations { cursors.generations = max(cursors.generations, row.idx) }
        for row in batch.executors { cursors.executors = max(cursors.executors, row.idx) }
        for row in batch.steps {
            cursors.steps = max(cursors.steps, row.idx)
            if AntigravityStep.isOpen(row.status) {
                openSteps.insert(row.idx)
            } else {
                openSteps.remove(row.idx)
            }
        }
    }
}
