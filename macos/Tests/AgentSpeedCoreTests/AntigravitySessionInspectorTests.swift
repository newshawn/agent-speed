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
        let trajBytes = fb(2, ts(1_700_000_000)) + fs(7, "file:///tmp/demo-app")
        insertBlob("INSERT INTO trajectory_metadata_blob (id, data) VALUES ('main', ?1)", idx: nil, bytes: trajBytes)

        // Step 1: planner response (15), DONE (3), created=1700000010, finished=1700000020
        let usageBytes = fv(2, 2000) + fv(3, 800) + fv(5, 8000) + fv(9, 300) + fv(10, 500) + fs(11, "resp-1")
        let step1Meta = fb(1, ts(1_700_000_010)) + fb(7, ts(1_700_000_020)) + fb(9, usageBytes)
        insertBlob("INSERT INTO steps (idx, step_type, status, metadata) VALUES (?1, ?2, ?3, ?4)",
                   idx: 1, type: 15, status: 3, bytes: step1Meta)

        // Step 2: checkpoint compaction (23), DONE (3)
        let step2Meta = fb(1, ts(1_700_000_030)) + fb(8, ts(1_700_000_031))
        insertBlob("INSERT INTO steps (idx, step_type, status, metadata) VALUES (?1, ?2, ?3, ?4)",
                   idx: 2, type: 23, status: 3, bytes: step2Meta)

        // Gen metadata covering step 1 with TTFT 1.5s, streaming 8.0s, and 10-bucket breakdown
        let topSys = fs(1, "System Prompt") + fv(2, 1) + fv(4, 3000)
        let topMcp = fs(1, "Mcp Tools") + fv(2, 4) + fv(4, 1500)
        let tb = fb(1, topSys) + fb(1, topMcp) + fv(2, 4500)
        let ctxMeta = fv(1, 10_000) + fb(3, tb) + fv(4, 512_000)
        let chatModel = fb(9, fb(10, ctxMeta)) + fb(11, dur(1, 500_000_000)) + fb(12, dur(8, 0)) + fs(19, "gemini-4-neon")
        let genBytes = fb(1, chatModel) + fv(2, 1)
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
}
