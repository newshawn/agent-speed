import Foundation
import SQLite3
import Testing
@testable import AgentSpeedCore

@Suite("Antigravity session inspector")
struct AntigravitySessionInspectorTests {
    private static func varint(_ value: UInt64) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        while true {
            let b = UInt8(v & 0x7F)
            v >>= 7
            if v == 0 { out.append(b); return out }
            out.append(b | 0x80)
        }
    }

    private static func tag(_ f: UInt64, _ w: UInt64) -> [UInt8] { varint((f << 3) | w) }
    private static func fv(_ f: UInt64, _ v: UInt64) -> [UInt8] { tag(f, 0) + varint(v) }
    private static func fb(_ f: UInt64, _ b: [UInt8]) -> [UInt8] { tag(f, 2) + varint(UInt64(b.count)) + b }
    private static func fs(_ f: UInt64, _ s: String) -> [UInt8] { fb(f, Array(s.utf8)) }
    private static func ts(_ sec: UInt64) -> [UInt8] { fv(1, sec) }
    private static func dur(_ sec: UInt64, _ ns: UInt64 = 0) -> [UInt8] { fv(1, sec) + fv(2, ns) }

    @Test func inspectsPlannerStepsCompactionAndBreakdown() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("inspect-\(UUID().uuidString)")
        let convDir = dir.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = convDir.appendingPathComponent("11111111-2222-3333-4444-555555555555.db")
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }

        let ddl = """
        CREATE TABLE trajectory_metadata_blob (id TEXT PRIMARY KEY, data BLOB);
        CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, metadata BLOB);
        CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER);
        """
        #expect(sqlite3_exec(db, ddl, nil, nil, nil) == SQLITE_OK)

        func insertBlob(_ sql: String, idx: Int64?, type: Int64? = nil, status: Int64? = nil, bytes: [UInt8], size: Int? = nil) {
            var stmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            var col: Int32 = 1
            if let idx { sqlite3_bind_int64(stmt, col, idx); col += 1 }
            if let type { sqlite3_bind_int64(stmt, col, type); col += 1 }
            if let status { sqlite3_bind_int64(stmt, col, status); col += 1 }
            bytes.withUnsafeBytes { ptr in
                sqlite3_bind_blob(stmt, col, ptr.baseAddress, Int32(ptr.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            col += 1
            if let size { sqlite3_bind_int64(stmt, col, Int64(size)) }
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
        }

        // Trajectory: workspace /tmp/demo-app, created at 1_700_000_000
        let trajBytes = Self.fb(2, Self.ts(1_700_000_000)) + Self.fs(7, "file:///tmp/demo-app")
        insertBlob("INSERT INTO trajectory_metadata_blob (id, data) VALUES ('main', ?1)", idx: nil, bytes: trajBytes)

        // Step 1: planner response (15), DONE (3), created=1700000010, finished=1700000020
        let usageBytes = Self.fv(2, 2000) + Self.fv(3, 800) + Self.fv(5, 8000) + Self.fv(9, 300) + Self.fv(10, 500) + Self.fs(11, "resp-1")
        let step1Meta = Self.fb(1, Self.ts(1_700_000_010)) + Self.fb(7, Self.ts(1_700_000_020)) + Self.fb(9, usageBytes)
        insertBlob("INSERT INTO steps (idx, step_type, status, metadata) VALUES (?1, ?2, ?3, ?4)",
                   idx: 1, type: 15, status: 3, bytes: step1Meta)

        // Step 2: checkpoint compaction (23), DONE (3)
        let step2Meta = Self.fb(1, Self.ts(1_700_000_030)) + Self.fb(8, Self.ts(1_700_000_031))
        insertBlob("INSERT INTO steps (idx, step_type, status, metadata) VALUES (?1, ?2, ?3, ?4)",
                   idx: 2, type: 23, status: 3, bytes: step2Meta)

        // Gen metadata covering step 1 with TTFT 1.5s, streaming 8.0s, and 10-bucket breakdown
        let topSys = Self.fs(1, "System Prompt") + Self.fv(2, 1) + Self.fv(4, 3000)
        let topMcp = Self.fs(1, "Mcp Tools") + Self.fv(2, 4) + Self.fv(4, 1500)
        let tb = Self.fb(1, topSys) + Self.fb(1, topMcp) + Self.fv(2, 4500)
        let ctxMeta = Self.fv(1, 10_000) + Self.fb(3, tb) + Self.fv(4, 512_000)
        let chatModel = Self.fb(9, Self.fb(10, ctxMeta)) + Self.fb(11, Self.dur(1, 500_000_000)) + Self.fb(12, Self.dur(8, 0)) + Self.fs(19, "gemini-4-neon")
        let genBytes = Self.fb(1, chatModel) + Self.fv(2, 1)
        insertBlob("INSERT INTO gen_metadata (idx, data, size) VALUES (?1, ?2, ?3)",
                   idx: 0, bytes: genBytes, size: genBytes.count)

        let listed = AntigravitySessionInspector.listRecentSessions(stores: [(dir.path, "Desktop")], limit: 10)
        #expect(listed.count == 1)
        #expect(listed[0].dbPath == dbURL.path)

        let result = try #require(AntigravitySessionInspector.inspect(dbPath: dbURL.path, title: "Demo Session"))
        #expect(result.title == "Demo Session")
        #expect(result.project == "demo-app")
        #expect(result.model == "gemini-4-neon")
        #expect(result.plannerStepCount == 1)
        #expect(result.compactionCount == 1)
        #expect(result.totalInput == 10_000)
        #expect(result.totalCachedInput == 8000)
        #expect(result.totalOutput == 800)
        #expect(result.totalReasoning == 300)
        #expect(result.averageTtftMs == 1500)
        #expect(result.context?.usedTokens == 10_000)
        #expect(result.context?.maxTokens == 512_000)
        #expect(result.context?.breakdown?.systemPrompt == 3000)
        #expect(result.context?.breakdown?.mcpTools == 1500)
    }

    private static func populateSampleSession(in db: OpaquePointer?) {
        let ddl = """
        CREATE TABLE trajectory_metadata_blob (id TEXT PRIMARY KEY, data BLOB);
        CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, metadata BLOB);
        CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER);
        """
        #expect(sqlite3_exec(db, ddl, nil, nil, nil) == SQLITE_OK)

        func insertBlob(_ sql: String, idx: Int64?, type: Int64? = nil, status: Int64? = nil, bytes: [UInt8], size: Int? = nil) {
            var stmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            var col: Int32 = 1
            if let idx { sqlite3_bind_int64(stmt, col, idx); col += 1 }
            if let type { sqlite3_bind_int64(stmt, col, type); col += 1 }
            if let status { sqlite3_bind_int64(stmt, col, status); col += 1 }
            bytes.withUnsafeBytes { ptr in
                sqlite3_bind_blob(stmt, col, ptr.baseAddress, Int32(ptr.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            col += 1
            if let size { sqlite3_bind_int64(stmt, col, Int64(size)) }
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
        }

        let trajBytes = fb(2, ts(1_700_000_000)) + fs(7, "file:///tmp/wal-demo")
        insertBlob("INSERT INTO trajectory_metadata_blob (id, data) VALUES ('main', ?1)", idx: nil, bytes: trajBytes)

        let usageBytes = fv(2, 2000) + fv(3, 800) + fv(5, 8000) + fv(9, 300) + fv(10, 500) + fs(11, "resp-wal-1")
        let step1Meta = fb(1, ts(1_700_000_010)) + fb(7, ts(1_700_000_020)) + fb(9, usageBytes)
        insertBlob("INSERT INTO steps (idx, step_type, status, metadata) VALUES (?1, ?2, ?3, ?4)",
                   idx: 1, type: 15, status: 3, bytes: step1Meta)

        let topSys = fs(1, "System Prompt") + fv(2, 1) + fv(4, 3200)
        let topMcp = fs(1, "Mcp Tools") + fv(2, 4) + fv(4, 1800)
        let tb = fb(1, topSys) + fb(1, topMcp) + fv(2, 5000)
        let ctxMeta = fv(1, 10_000) + fb(3, tb) + fv(4, 512_000)
        let chatModel = fb(9, fb(10, ctxMeta)) + fb(11, dur(1, 200_000_000)) + fb(12, dur(6, 0)) + fs(19, "gemini-4-neon")
        let genBytes = fb(1, chatModel) + fv(2, 1)
        insertBlob("INSERT INTO gen_metadata (idx, data, size) VALUES (?1, ?2, ?3)",
                   idx: 0, bytes: genBytes, size: genBytes.count)
    }

    @Test func inspectsZeroByteWalWithoutCreatingShm() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("inspect-zero-wal-\(UUID().uuidString)")
        let convDir = dir.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let convId = "22222222-3333-4444-5555-666666666666"
        let dbURL = convDir.appendingPathComponent("\(convId).db")
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil) == SQLITE_OK)
        Self.populateSampleSession(in: db)
        #expect(sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        try? FileManager.default.removeItem(atPath: dbURL.path + "-shm")
        #expect(FileManager.default.createFile(atPath: dbURL.path + "-wal", contents: Data()))

        let sumURL = dir.appendingPathComponent("conversation_summaries.db")
        var sumDb: OpaquePointer?
        #expect(sqlite3_open(sumURL.path, &sumDb) == SQLITE_OK)
        #expect(sqlite3_exec(sumDb, "PRAGMA journal_mode=WAL;", nil, nil, nil) == SQLITE_OK)
        #expect(sqlite3_exec(sumDb, """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY, title TEXT, step_count INTEGER,
                workspace_uris TEXT, parent_conversation_id TEXT, nesting_depth INTEGER
            );
            INSERT INTO conversation_summaries VALUES ('\(convId)', 'Zero WAL Title', 4, '["file:///tmp/wal-demo"]', '', 0);
            """, nil, nil, nil) == SQLITE_OK)
        #expect(sqlite3_exec(sumDb, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(sumDb)
        try? FileManager.default.removeItem(atPath: sumURL.path + "-shm")
        #expect(FileManager.default.createFile(atPath: sumURL.path + "-wal", contents: Data()))

        let listed = AntigravitySessionInspector.listRecentSessions(stores: [(dir.path, "Desktop")], limit: 10)
        #expect(listed.count == 1)
        #expect(listed[0].title == "Zero WAL Title")
        #expect(!FileManager.default.fileExists(atPath: sumURL.path + "-shm"))

        let result = try #require(AntigravitySessionInspector.inspect(dbPath: dbURL.path, title: listed[0].title))
        #expect(result.title == "Zero WAL Title")
        #expect(result.project == "wal-demo")
        #expect(result.plannerStepCount == 1)
        #expect(result.context?.breakdown?.systemPrompt == 3200)
        #expect(result.context?.breakdown?.mcpTools == 1800)
        #expect(!FileManager.default.fileExists(atPath: dbURL.path + "-shm"), "0-byte WAL must never create -shm")
    }

    @Test func inspectsActiveNonEmptyWalWithoutTouchingSourceShm() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("inspect-active-wal-\(UUID().uuidString)")
        let convDir = dir.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let convId = "33333333-4444-5555-6666-777777777777"
        let dbURL = convDir.appendingPathComponent("\(convId).db")
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil) == SQLITE_OK)
        Self.populateSampleSession(in: db)

        let sumURL = dir.appendingPathComponent("conversation_summaries.db")
        var sumDb: OpaquePointer?
        #expect(sqlite3_open(sumURL.path, &sumDb) == SQLITE_OK)
        defer { sqlite3_close(sumDb) }
        #expect(sqlite3_exec(sumDb, "PRAGMA journal_mode=WAL;", nil, nil, nil) == SQLITE_OK)
        #expect(sqlite3_exec(sumDb, """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY, title TEXT, step_count INTEGER,
                workspace_uris TEXT, parent_conversation_id TEXT, nesting_depth INTEGER
            );
            INSERT INTO conversation_summaries VALUES ('\(convId)', 'Active WAL Title', 9, '["file:///tmp/wal-demo"]', '', 0);
            """, nil, nil, nil) == SQLITE_OK)

        #expect(SQLiteReadOnlySnapshot.hasNonEmptyWAL(dbURL.path))
        #expect(SQLiteReadOnlySnapshot.hasNonEmptyWAL(sumURL.path))

        let oldDate = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01T00:00:00Z
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: dbURL.path + "-shm")
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: sumURL.path + "-shm")
        let dbShmBefore = try #require(FileStat.lstat(dbURL.path + "-shm"))
        let sumShmBefore = try #require(FileStat.lstat(sumURL.path + "-shm"))

        let listed = AntigravitySessionInspector.listRecentSessions(stores: [(dir.path, "Desktop")], limit: 10)
        #expect(listed.count == 1)
        #expect(listed[0].title == "Active WAL Title")
        #expect(listed[0].stepCount == 9)

        let result = try #require(AntigravitySessionInspector.inspect(dbPath: dbURL.path, title: listed[0].title))
        #expect(result.title == "Active WAL Title")
        #expect(result.project == "wal-demo")
        #expect(result.model == "gemini-4-neon")
        #expect(result.plannerStepCount == 1)
        #expect(result.averageTtftMs == 1200)
        #expect(result.context?.usedTokens == 10_000)
        #expect(result.context?.maxTokens == 512_000)
        #expect(result.context?.breakdown?.systemPrompt == 3200)
        #expect(result.context?.breakdown?.mcpTools == 1800)

        let dbShmAfter = try #require(FileStat.lstat(dbURL.path + "-shm"))
        let sumShmAfter = try #require(FileStat.lstat(sumURL.path + "-shm"))
        #expect(dbShmAfter == dbShmBefore, "inspect must never touch source -shm")
        #expect(sumShmAfter == sumShmBefore, "listRecentSessions must never touch source conversation_summaries -shm")

        // Also verify standalone uncheckpointed copy (non-empty -wal, no -shm) creates zero -shm in source dir.
        let orphanDir = dir.appendingPathComponent("orphan")
        try FileManager.default.createDirectory(at: orphanDir, withIntermediateDirectories: true)
        let orphanPath = orphanDir.appendingPathComponent("\(convId).db").path
        try FileManager.default.copyItem(atPath: dbURL.path, toPath: orphanPath)
        try FileManager.default.copyItem(atPath: dbURL.path + "-wal", toPath: orphanPath + "-wal")
        #expect(!FileManager.default.fileExists(atPath: orphanPath + "-shm"))
        let orphanResult = try #require(AntigravitySessionInspector.inspect(dbPath: orphanPath, title: "Orphan"))
        #expect(orphanResult.plannerStepCount == 1 && orphanResult.context?.breakdown?.systemPrompt == 3200)
        #expect(!FileManager.default.fileExists(atPath: orphanPath + "-shm"), "inspect must never create -shm in source dir")
    }
}
