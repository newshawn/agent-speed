import Darwin
import Foundation
import Testing
@testable import AgentSpeedCore

/// Deterministic fixed-seed equivalence & regression tests for Track 1 & Track 2 optimizations:
/// - Single-pass ProtobufReader decoding vs reference `ProtobufMessage` decoding
/// - `AntigravityBlobs.skimExecutorHeader` vs full `AntigravityBlobs.executor`
/// - Indexed Antigravity DB history/live reads & binary-search executor resolution
/// - Single-pass Codex & Claude `extractWithTools` vs `extract` + `ToolEventExtractor.events`
/// - `DayLedger` 256s chunked dirty-bitmap peak cache vs brute-force O(N) scan (including strict earliest tie-break)
/// - `SpeedEngine.advance()` pre-filter preserving active/generating/ancestor listing
@Suite("Optimization equivalence")
struct OptimizationEquivalenceTests {
    typealias PB = ProtobufEncoder
    typealias AG = AntigravityBlobEncoder

    /// SplitMix64 deterministic PRNG so every property test run is 100% reproducible.
    private struct RNG {
        var state: UInt64

        init(seed: UInt64) { state = seed }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func int(in range: ClosedRange<Int>) -> Int {
            let span = UInt64(range.upperBound - range.lowerBound + 1)
            return range.lowerBound + Int(next() % span)
        }

        mutating func bool() -> Bool { next() & 1 == 1 }
    }

    // MARK: - Protobuf single-pass vs ProtobufMessage reference

    private static func referenceStep(_ bytes: [UInt8]) -> LineExtraction<AntigravityStepMetadata> {
        bytes.withUnsafeBytes { blob in
            do {
                let message = try ProtobufMessage(blob)
                var step = AntigravityStepMetadata()
                step.createdMs = try message.timestampMs(1)
                step.viewableMs = try message.timestampMs(6)
                step.finishedGeneratingMs = try message.timestampMs(7)
                step.completedMs = try message.timestampMs(8)
                step.lastCompletedChunkMs = try message.timestampMs(22)
                step.startedMs = try message.timestampMs(32)
                if let usage = try message.message(9) {
                    let input = usage.uint(2), output = usage.uint(3), cacheRead = usage.uint(5)
                    let thinking = usage.uint(9), response = usage.uint(10)
                    guard input <= AntigravityBlobs.maxTokens, output <= AntigravityBlobs.maxTokens,
                          cacheRead <= AntigravityBlobs.maxTokens, thinking <= AntigravityBlobs.maxTokens,
                          response <= AntigravityBlobs.maxTokens else { return .malformed }
                    let r = usage.string(11), m = usage.string(7), t = usage.string(13)
                    step.usage = AntigravityUsage(
                        input: Int64(input), output: Int64(output), cacheRead: Int64(cacheRead),
                        thinking: Int64(thinking), response: Int64(response),
                        key: (!r.isEmpty ? r : nil) ?? (!m.isEmpty ? m : nil),
                        tier: t.isEmpty ? nil : t
                    )
                }
                return .line(step)
            } catch {
                return .malformed
            }
        }
    }

    private static func referenceGeneration(_ bytes: [UInt8]) -> LineExtraction<AntigravityGeneration> {
        bytes.withUnsafeBytes { blob in
            do {
                let message = try ProtobufMessage(blob)
                let chat = try message.message(1)
                var gen = AntigravityGeneration(stepIndices: Set(try message.repeatedUInt(2)))
                if let chat {
                    let r = chat.string(19), l = chat.string(21)
                    gen.responseModel = r.isEmpty ? nil : r
                    gen.label = l.isEmpty ? nil : l
                    gen.model = gen.responseModel ?? gen.label
                }
                return .line(gen)
            } catch {
                return .malformed
            }
        }
    }

    private static func referenceExecutor(_ bytes: [UInt8]) -> LineExtraction<AntigravityExecutor> {
        bytes.withUnsafeBytes { blob in
            do {
                let message = try ProtobufMessage(blob)
                let planner = try message.message(10)?.message(1)
                let override = try planner?.message(56)
                let model = planner.flatMap { let s = $0.string(28); return s.isEmpty ? nil : s }
                return .line(AntigravityExecutor(
                    terminationReason: message.int(1),
                    lastStepIdx: message.int(3),
                    model: model,
                    thinking: override.flatMap { AntigravityEffort.token(thinkingLevel: $0.int(19)) }
                ))
            } catch {
                return .malformed
            }
        }
    }

    private static func referenceTrajectory(_ bytes: [UInt8]) -> LineExtraction<AntigravityTrajectory> {
        bytes.withUnsafeBytes { blob in
            do {
                let message = try ProtobufMessage(blob)
                let workspace = try message.message(1, first: true)
                var trajectory = AntigravityTrajectory()
                trajectory.createdMs = try message.timestampMs(2)
                if let field = message.first(7, wire: .lengthDelimited) {
                    let uri = String(decoding: field.payload, as: UTF8.self)
                    trajectory.project = AntigravityBlobs.uriBasename(uri)
                    if trajectory.project != nil { trajectory.cwdPath = AntigravityBlobs.filePath(ofURI: uri) }
                }
                if trajectory.project == nil, let workspace {
                    let uri = workspace.string(1)
                    trajectory.project = AntigravityBlobs.uriBasename(uri)
                    if trajectory.project != nil { trajectory.cwdPath = AntigravityBlobs.filePath(ofURI: uri) }
                }
                let parent = message.string(5)
                trajectory.parentConversationId = parent.isEmpty ? nil : parent
                trajectory.isSubagent = trajectory.parentConversationId != nil || message.int(17) > 0
                    || message.last(8, wire: .lengthDelimited) != nil
                return .line(trajectory)
            } catch {
                return .malformed
            }
        }
    }

    @Test func singlePassProtobufMatchesReferenceAcrossSeededBlobs() {
        var rng = RNG(seed: 0xA11CE_2026)
        let models = ["", "gemini-3.1-pro", "gemini-3.1-pro-high", "claude-opus-4-6"]
        let labels = ["", "Gemini 3.1 Pro (High)", "Gemini 3.1 Flash", "Claude Opus (Extra)"]
        let tiers = ["", "standard", "priority"]
        let uris = ["", "file:///Users/dev/proj-a", "file://localhost/tmp/p%20b/", "https://example.com/repo"]

        for iteration in 0..<200 {
            // Steps (including repeated fields, malformed earlier occurrence, cap overflow, unknown fields)
            var stepBytes: [UInt8] = []
            if rng.bool() { stepBytes += PB.bytes(1, [0x0F]) } // malformed earlier occurrence
            let base: Int64 = 1_792_540_800_000 + Int64(rng.int(in: 0...500_000))
            if rng.bool() { stepBytes += AG.stamp(1, base) }
            if rng.bool() { stepBytes += AG.stamp(6, base + 10) }
            if rng.bool() { stepBytes += AG.stamp(7, base + 20) }
            if rng.bool() { stepBytes += AG.stamp(8, base + 30) }
            if rng.bool() { stepBytes += AG.stamp(22, base + 15) }
            if rng.bool() { stepBytes += AG.stamp(32, base + 5) }
            if rng.bool() { stepBytes += PB.fixed64(99, rng.next()) + PB.fixed32(100, UInt32(truncatingIfNeeded: rng.next())) }
            if rng.bool() {
                let overCap = iteration % 17 == 0
                let input = overCap ? AntigravityBlobs.maxTokens + 1 : UInt64(rng.int(in: 0...50_000))
                let output = UInt64(rng.int(in: 0...10_000))
                let cache = UInt64(rng.int(in: 0...20_000))
                let thinking = UInt64(rng.int(in: 0...5_000))
                let response = UInt64(rng.int(in: 0...5_000))
                let u = PB.uint(2, input) + PB.uint(3, output) + PB.uint(5, cache)
                    + PB.uint(9, thinking) + PB.uint(10, response)
                    + PB.string(11, rng.bool() ? "r-\(iteration)" : "")
                    + PB.string(7, rng.bool() ? "m-\(iteration)" : "")
                    + PB.string(13, tiers[rng.int(in: 0...(tiers.count - 1))])
                stepBytes += PB.bytes(9, u)
            }
            if iteration % 23 == 0 { stepBytes += [0x0F] } // corrupt top-level wire type
            let actualStep = stepBytes.withUnsafeBytes { AntigravityBlobs.stepMetadata($0) }
            #expect(actualStep == Self.referenceStep(stepBytes), "step iteration \(iteration)")

            // Generations (packed + unpacked + repeated chat_model)
            var genBytes: [UInt8] = []
            let count = rng.int(in: 0...5)
            let ids = (0..<count).map { _ in UInt64(rng.int(in: 0...50)) }
            genBytes += rng.bool() ? PB.packed(2, ids) : ids.flatMap { PB.key(2, 0) + PB.varint($0) }
            if rng.bool() { genBytes += PB.bytes(1, [0x0F]) } // overridden by second chat_model
            if rng.bool() {
                let chat = PB.string(19, models[rng.int(in: 0...(models.count - 1))])
                    + PB.string(21, labels[rng.int(in: 0...(labels.count - 1))])
                genBytes += PB.bytes(1, chat)
            }
            let actualGen = genBytes.withUnsafeBytes { AntigravityBlobs.generation($0) }
            #expect(actualGen == Self.referenceGeneration(genBytes), "gen iteration \(iteration)")

            // Executors (with optional thinking override and large cascade_config)
            let reason = Int64(rng.int(in: 0...5))
            let lastStep = Int64(rng.int(in: -2...100))
            let model = models[rng.int(in: 0...(models.count - 1))]
            let level = Int64(rng.int(in: 0...4))
            let planner = PB.string(28, model) + (rng.bool() ? PB.message(56, PB.int(19, level)) : [])
            var execBytes = PB.int(1, reason) + PB.key(3, 0) + PB.varint(signed: lastStep)
                + PB.message(10, PB.message(1, planner))
            if iteration % 29 == 0 { execBytes += PB.bytes(10, [0x0F]) }
            let actualExec = execBytes.withUnsafeBytes { AntigravityBlobs.executor($0) }
            #expect(actualExec == Self.referenceExecutor(execBytes), "exec iteration \(iteration)")

            // Trajectories (first workspace / first uri + malformed workspace validation)
            var trajBytes: [UInt8] = []
            if iteration % 31 == 0 {
                trajBytes += PB.bytes(1, [0x0F]) // malformed first workspace must fail even when field 7 exists
            } else if rng.bool() {
                trajBytes += PB.message(1, PB.string(1, uris[rng.int(in: 0...(uris.count - 1))]))
            }
            if rng.bool() { trajBytes += AG.stamp(2, base) }
            if rng.bool() { trajBytes += PB.string(5, rng.bool() ? "parent-\(iteration)" : "") }
            if rng.bool() { trajBytes += PB.string(7, uris[rng.int(in: 0...(uris.count - 1))]) }
            if rng.bool() { trajBytes += PB.string(7, uris[rng.int(in: 0...(uris.count - 1))]) }
            if rng.bool() { trajBytes += PB.message(8, PB.string(1, "sub")) }
            if rng.bool() { trajBytes += PB.int(17, Int64(rng.int(in: 0...2))) }
            let actualTraj = trajBytes.withUnsafeBytes { AntigravityBlobs.trajectory($0) }
            #expect(actualTraj == Self.referenceTrajectory(trajBytes), "traj iteration \(iteration)")
        }
    }

    @Test func executorHeaderSkimSkipsLargeCascadeConfigAndMatchesFullDecode() {
        let padding = [UInt8](repeating: 0x41, count: 52_000)
        let planner = PB.string(1, String(decoding: padding, as: UTF8.self)) + PB.string(28, "gemini-3.1-pro-high")
        let blob = PB.int(1, 4) + PB.message(10, PB.message(1, planner)) + PB.key(3, 0) + PB.varint(signed: 42)
        var bytesRead = 0
        let skimmed = AntigravityBlobs.skimExecutorHeader(length: blob.count) { offset, size in
            bytesRead += size
            return Array(blob[offset..<(offset + size)])
        }
        let full = blob.withUnsafeBytes { AntigravityBlobs.executor($0) }
        guard case .line(let header) = skimmed, case .line(let exec) = full else {
            Issue.record("expected valid executor decode")
            return
        }
        #expect(header.terminationReason == exec.terminationReason && header.terminationReason == 4)
        #expect(header.lastStepIdx == exec.lastStepIdx && header.lastStepIdx == 42)
        #expect(bytesRead < 256, "skimming must not read the 52 KB cascade_config payload")
    }

    // MARK: - Indexed Antigravity DB (history + live/seed + fork + malformed executor fallback)

    @Test func indexedAntigravityHistoryAndLiveMatchFullSemantics() throws {
        let directory = try TempDirectory()
        let path = directory.file("conversations/9a8b7c6d-5e4f-4321-8765-abcdef012345.db").path
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let t0: Int64 = 1_792_573_200_000
        let conn = try SQLiteConnection(path: path, mode: .readWriteCreate)
        try conn.execute("PRAGMA journal_mode=WAL")
        try conn.execute("""
            CREATE TABLE steps(idx INTEGER PRIMARY KEY, step_type INTEGER NOT NULL DEFAULT 0, status INTEGER NOT NULL DEFAULT 0,
                metadata BLOB, step_payload BLOB);
            CREATE INDEX idx_steps_status ON steps(status);
            CREATE INDEX idx_steps_step_type ON steps(step_type);
            CREATE TABLE gen_metadata(idx INTEGER PRIMARY KEY, data BLOB, size INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE executor_metadata(idx INTEGER PRIMARY KEY, data BLOB);
            CREATE TABLE trajectory_metadata_blob(id TEXT PRIMARY KEY, data BLOB);
            """)
        func insert(_ sql: String, _ blob: [UInt8]) throws {
            let stmt = try conn.prepare(sql)
            blob.withUnsafeBytes { stmt.bind(1, blob: $0) }
            try stmt.run()
        }
        try insert("INSERT INTO trajectory_metadata_blob VALUES ('main', ?1)", AG.trajectory(created: t0, uris: ["file:///w/indexed"]))
        // Step 0: closed non-planner with large payload (must be skipped in indexed scan)
        try insert("INSERT INTO steps VALUES (0, 14, 3, ?1, zeroblob(40000))", AG.step(created: t0 + 100, completed: t0 + 110))
        // Step 1: terminal planner fully covered by gen_metadata (model + effort label)
        try insert("INSERT INTO steps VALUES (1, 15, 3, ?1, x'0a00')",
                   AntigravityTests.plannerDone(t0 + 200, t0 + 1200, output: 100, id: "resp-1"))
        // Step 2: terminal planner NOT covered by gen_metadata (must lazily load covering executor!)
        try insert("INSERT INTO steps VALUES (2, 15, 3, ?1, x'0a00')",
                   AntigravityTests.plannerDone(t0 + 1500, t0 + 2500, output: 200, id: "resp-2"))
        // Step 3: open non-planner tool step (must be picked up in live/seed mode, skipped in history mode)
        try insert("INSERT INTO steps VALUES (3, 21, 2, ?1, x'0a00')", AG.step(created: t0 + 2600, started: t0 + 2610))
        // Step 4: fork-copied tail step (created < t0 - 2000; reverse tail scan must skip it and land on step 3!)
        try insert("INSERT INTO steps VALUES (4, 14, 3, ?1, x'0a00')", AG.step(created: t0 - 10_000, completed: t0 - 9_000))

        let gen1 = AG.generation([1], responseModel: "gemini-3.1-pro", display: "Gemini 3.1 Pro (High)")
        try insert("INSERT INTO gen_metadata VALUES (0, ?1, \(gen1.count))", gen1)

        // Large (>1024B) executor 0 covering step 1 only (should be skimmed, never full-loaded in history)
        let pad = String(repeating: "x", count: 4000)
        let exec0 = PB.int(1, 4) + PB.key(3, 0) + PB.varint(signed: 1)
            + PB.message(10, PB.message(1, PB.string(1, pad) + PB.string(28, "unused-model")))
        // Malformed large executor 1 claiming lastStepIdx=2 (field 10 corrupt -> must fall back to executor 2!)
        let exec1Bad = PB.int(1, 0) + PB.key(3, 0) + PB.varint(signed: 2)
            + PB.bytes(10, [0x0F] + [UInt8](repeating: 0x00, count: 2000))
        // Valid large executor 2 covering step 2 (ties: lowest valid idx covering step 2)
        let exec2 = PB.int(1, 0) + PB.key(3, 0) + PB.varint(signed: 2)
            + PB.message(10, PB.message(1, PB.string(1, pad) + PB.string(28, "gemini-3.1-flash-medium")))
        try insert("INSERT INTO executor_metadata VALUES (0, ?1)", exec0)
        try insert("INSERT INTO executor_metadata VALUES (1, ?1)", exec1Bad)
        try insert("INSERT INTO executor_metadata VALUES (2, ?1)", exec2)

        // 1. History read
        let (histBatch, histRead) = AntigravityDatabase.readHistory(path: path)
        #expect(!histRead.failed)
        var histParser = AntigravityParser(agentId: path, fileID: 0)
        var histDeduper = Deduper()
        var histRecords: [String: ResponseRecord] = [:]
        if let histBatch {
            histParser.consume(histBatch, deduper: &histDeduper) { histRecords[$0.record.key] = $0.record }
        }
        #expect(Set(histRecords.keys) == ["resp-1", "resp-2"])
        #expect(histRecords["resp-1"]?.model == "gemini-3.1-pro")
        #expect(histRecords["resp-2"]?.model == "gemini-3.1-flash-medium")
        #expect(histRecords["resp-2"]?.modes.facts.contains { $0.kind == .effort } == true)

        // 2. Live/seed read
        var reader = AntigravityReader(path: path)
        let (liveBatch, liveRead) = reader.read()
        #expect(!liveRead.failed)
        #expect(reader.cursors.steps == 4, "cursor must advance to max idx even when tail step is a fork copy")
        var liveParser = AntigravityParser(agentId: path, fileID: 0)
        var liveDeduper = Deduper()
        var liveRecords: [String: ResponseRecord] = [:]
        if let liveBatch {
            liveParser.consume(liveBatch, deduper: &liveDeduper) { liveRecords[$0.record.key] = $0.record }
        }
        #expect(liveRecords == histRecords)
        #expect(liveParser.state.phase == .tools, "reverse tail scan must skip fork step 4 and see open tool step 3")
        #expect(liveParser.state.lastLineMs == t0 + 2610)

        // 3. Incremental update closing step 3
        try insert("UPDATE steps SET status = 3, metadata = ?1 WHERE idx = 3", AG.step(created: t0 + 2600, completed: t0 + 3000))
        let (incBatch, incRead) = reader.read()
        #expect(!incRead.failed)
        if let incBatch {
            liveParser.consume(incBatch, deduper: &liveDeduper) { liveRecords[$0.record.key] = $0.record }
        }
        #expect(liveParser.state.phase == .generating)
        #expect(liveParser.state.inFlightStartMs == t0 + 3000)
        conn.close()
    }

    @Test func antigravityBinarySearchExecutorMatchesLinearTieBreaking() {
        var parser = AntigravityParser(agentId: "/tmp/abc.db", fileID: 0)
        var deduper = Deduper()
        let t0: Int64 = 1_792_573_200_000
        var batch = AntigravityBatch()
        batch.trajectory = .line(AntigravityTrajectory(createdMs: t0))
        // Insert 40 executors with duplicate lastStepIdx values in scrambled order.
        let execSpecs: [(idx: Int64, last: Int64, model: String)] = [
            (5, 10, "m-idx5"), (2, 10, "m-idx2"), (9, 10, "m-idx9"),
            (7, 20, "m-idx7"), (3, 20, "m-idx3"), (1, 5, "m-idx1"),
        ]
        for spec in execSpecs {
            batch.executors.append(AntigravityIndexedRow(
                idx: spec.idx, value: .line(AntigravityExecutor(terminationReason: 0, lastStepIdx: spec.last, model: spec.model))
            ))
        }
        for stepIdx: Int64 in [4, 5, 6, 10, 11, 20, 21] {
            batch.steps.append(AntigravityStepRow(
                idx: stepIdx, stepType: AntigravityStep.plannerResponse, status: 3,
                metadata: .line(AntigravityStepMetadata(
                    createdMs: t0 + stepIdx * 100, finishedGeneratingMs: t0 + stepIdx * 100 + 50,
                    usage: AntigravityUsage(input: 10, output: 10, key: "k-\(stepIdx)")
                ))
            ))
        }
        var emitted: [String: ResponseRecord] = [:]
        parser.consume(batch, deduper: &deduper) { emitted[$0.record.key] = $0.record }
        #expect(emitted["k-4"]?.model == "m-idx1")
        #expect(emitted["k-5"]?.model == "m-idx1")
        #expect(emitted["k-6"]?.model == "m-idx2")
        #expect(emitted["k-10"]?.model == "m-idx2")
        #expect(emitted["k-11"]?.model == "m-idx3")
        #expect(emitted["k-20"]?.model == "m-idx3")
        #expect(emitted["k-21"]?.model == nil)
    }

    // MARK: - Codex & Claude single-pass JSONScanner + ToolEvent equivalence

    @Test func singlePassCodexAndClaudeMatchTwoPassExtraction() {
        let codexLines = [
            "",
            "   ",
            "{broken json",
            #"{"timestamp":"2026-10-21T09:00:00Z","type":"session_meta","payload":{"id":"t1","cwd":"/w/app"}}"#,
            #"{"timestamp":"2026-10-21T09:00:01Z","type":"turn_context","payload":{"model":"gpt-5.3","effort":"high"}}"#,
            #"{"timestamp":"2026-10-21T09:00:02Z","type":"response_item","payload":{"type":"function_call","call_id":"c1","name":"shell","arguments":"{\"cmd\":\"ls\"}"}}"#,
            #"{"timestamp":"2026-10-21T09:00:03Z","type":"response_item","payload":{"type":"custom_tool_call","call_id":"c2","name":"edit","input":{"path":"a.swift"}}}"#,
            #"{"timestamp":"2026-10-21T09:00:04Z","type":"response_item","payload":{"type":"function_call_output","call_id":"c1","output":"{\"exit_code\":0} ok"}}"#,
            #"{"timestamp":"2026-10-21T09:00:05Z","type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"c2","output":[{"type":"input_text","text":"{\"exit_code\":2}"}]}}"#,
            // Reversed key order (payload before type)
            #"{"payload":{"output":"{\"exit_code\":1}","call_id":"c3","type":"function_call_output"},"type":"response_item","timestamp":"2026-10-21T09:00:06Z"}"#,
            // Duplicate "type" key where earlier envelope is non-response_item and later envelope switches to response_item
            #"{"timestamp":"2026-10-21T09:00:06Z","type":"event_msg","payload":{"type":"function_call","call_id":"c4","name":"shell","arguments":"{\"cmd\":\"pwd\"}"},"type":"response_item"}"#,
            #"{"timestamp":"2026-10-21T09:00:07Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"output_tokens":20,"total_tokens":120}}}}"#,
            #"{"timestamp":"2026-10-21T09:00:08Z","type":"unknown_type","payload":{"foo":"bar"}}"#,
        ]
        for hashes in [false, true] {
            for raw in codexLines {
                Array(raw.utf8).withUnsafeBytes { bytes in
                    let (line, tools) = CodexLineExtractor.extractWithTools(bytes, hashes: hashes)
                    let refLine = CodexLineExtractor.extract(bytes)
                    let refTools: [ToolEvent] = if case .line = refLine {
                        ToolEventExtractor.events(.codex, bytes, hashes: hashes)
                    } else {
                        []
                    }
                    #expect(line == refLine, "codex line mismatch for \(raw)")
                    #expect(tools == refTools, "codex tools mismatch (hashes=\(hashes)) for \(raw)")
                }
            }
        }

        let claudeLines = [
            "",
            "{not json",
            #"{"type":"user","timestamp":"2026-10-21T09:00:00Z","message":{"content":"hello"}}"#,
            #"{"type":"assistant","timestamp":"2026-10-21T09:00:01Z","message":{"id":"m1","model":"claude-opus-4-6","stop_reason":"tool_use","usage":{"input_tokens":10,"output_tokens":5},"content":[{"type":"text","text":"running"},{"type":"tool_use","id":"t1","name":"Bash","input":{"cmd":"pwd"}},{"type":"tool_result","tool_use_id":"ignored","is_error":true}]}}"#,
            #"{"type":"user","timestamp":"2026-10-21T09:00:02Z","message":{"content":[{"type":"tool_result","tool_use_id":"t1","is_error":false},{"type":"tool_use","id":"ignored","name":"X"}]}}"#,
            #"{"type":"user","timestamp":"2026-10-21T09:00:03Z","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}"#,
            // Reversed key order (message before type)
            #"{"message":{"content":[{"type":"tool_use","id":"t2","name":"Read","input":{"file":"x"}}]},"type":"assistant","timestamp":"2026-10-21T09:00:04Z"}"#,
            #"{"type":"progress","timestamp":"2026-10-21T09:00:05Z","entrypoint":"claude-desktop"}"#,
        ]
        for hashes in [false, true] {
            for raw in claudeLines {
                Array(raw.utf8).withUnsafeBytes { bytes in
                    let (line, tools) = ClaudeLineExtractor.extractWithTools(bytes, hashes: hashes)
                    let refLine = ClaudeLineExtractor.extract(bytes)
                    let refTools: [ToolEvent] = if case .line = refLine {
                        ToolEventExtractor.events(.claude, bytes, hashes: hashes)
                    } else {
                        []
                    }
                    #expect(line == refLine, "claude line mismatch for \(raw)")
                    #expect(tools == refTools, "claude tools mismatch (hashes=\(hashes)) for \(raw)")
                }
            }
        }
    }

    // MARK: - DayLedger 256s chunked dirty-bitmap peak vs brute-force O(N)

    @Test func dayLedgerChunkedPeakMatchesBruteForceAndPreservesEarliestTie() {
        let dayStartMs: Int64 = 1_800_000_000_000
        let firstSecond = ResponseTiming.second(of: dayStartMs)
        let cap = DayLedger.capacitySeconds
        var ledger = DayLedger(dayStartMs: dayStartMs)
        var refOutputs = Array(repeating: 0.0, count: cap)
        var refTotals = Array(repeating: 0.0, count: cap)
        var active: [String: ResponseRecord] = [:]

        func applyRef(_ record: ResponseRecord, sign: Int) {
            guard record.endMs >= dayStartMs, record.isFinal, let timed = TimedResponse(record) else { return }
            let lastSecond = firstSecond + Int64(cap) - 1
            let factor = Double(sign)
            timed.distribute(firstSecond: firstSecond, lastSecond: lastSecond) { second, output, total in
                let idx = Int(second - firstSecond)
                refOutputs[idx] = max(0, refOutputs[idx] + factor * output)
                refTotals[idx] = max(0, refTotals[idx] + factor * total)
            }
        }

        func bruteForcePeak() -> DayLedger.MeasuredPeak {
            var peak = DayLedger.MeasuredPeak()
            var prevOut = (0.0, 0.0)
            var prevTot = (0.0, 0.0)
            for idx in 0..<cap {
                let o = refOutputs[idx]
                let t = refTotals[idx]
                let oa = (prevOut.0 + prevOut.1 + o) / 3
                let ta = (prevTot.0 + prevTot.1 + t) / 3
                if oa > peak.output {
                    peak.output = oa
                    peak.outputAtMs = (firstSecond + Int64(idx) + 1) * 1000
                }
                if ta > peak.total { peak.total = ta }
                prevOut = (prevOut.1, o)
                prevTot = (prevTot.1, t)
            }
            return peak
        }

        // Explicit tie across block boundary (block 0 end at 255 vs block 1 start at 256 vs block 3 at 768)
        let tie1 = ResponseRecord(key: "tie1", source: .codex, agentId: "a", model: "m",
                                  startMs: dayStartMs + 255_000, endMs: dayStartMs + 258_000,
                                  usage: TokenUsage(input: 300, output: 300))
        let tie2 = ResponseRecord(key: "tie2", source: .codex, agentId: "a", model: "m",
                                  startMs: dayStartMs + 768_000, endMs: dayStartMs + 771_000,
                                  usage: TokenUsage(input: 300, output: 300))
        // Insert later one first, then earlier one: earlier one MUST win the tie!
        ledger.replace(nil, with: tie2)
        applyRef(tie2, sign: 1)
        #expect(ledger.measuredPeak() == bruteForcePeak())
        ledger.replace(nil, with: tie1)
        applyRef(tie1, sign: 1)
        let tiedPeak = ledger.measuredPeak()
        #expect(tiedPeak == bruteForcePeak())
        #expect(tiedPeak.outputAtMs == (firstSecond + 257 + 1) * 1000)

        // Remove tie1: tie2 must now become the peak!
        ledger.replace(tie1, with: nil)
        applyRef(tie1, sign: -1)
        #expect(ledger.measuredPeak() == bruteForcePeak())
        ledger.replace(tie2, with: nil)
        applyRef(tie2, sign: -1)
        #expect(ledger.measuredPeak() == DayLedger.MeasuredPeak())

        // Boundary tests: start (0..3) and end (89996..90000) of 25-hour day
        let edgeStart = ResponseRecord(key: "es", source: .claudeCode, agentId: "a", model: "m",
                                       startMs: dayStartMs, endMs: dayStartMs + 2000,
                                       usage: TokenUsage(input: 50, output: 120))
        let edgeEnd = ResponseRecord(key: "ee", source: .claudeCode, agentId: "a", model: "m",
                                     startMs: dayStartMs + Int64(cap - 3) * 1000,
                                     endMs: dayStartMs + Int64(cap) * 1000,
                                     usage: TokenUsage(input: 50, output: 180))
        ledger.replace(nil, with: edgeStart)
        applyRef(edgeStart, sign: 1)
        #expect(ledger.measuredPeak() == bruteForcePeak())
        ledger.replace(nil, with: edgeEnd)
        applyRef(edgeEnd, sign: 1)
        #expect(ledger.measuredPeak() == bruteForcePeak())
        ledger.replace(edgeStart, with: nil)
        applyRef(edgeStart, sign: -1)
        ledger.replace(edgeEnd, with: nil)
        applyRef(edgeEnd, sign: -1)
        #expect(ledger.measuredPeak() == bruteForcePeak())

        // Seeded randomized inserts, replacements, and removals across the full day
        var rng = RNG(seed: 0xD471_ED6E)
        for step in 0..<150 {
            let key = "r-\(rng.int(in: 0...40))"
            let old = active[key]
            let new: ResponseRecord?
            if old != nil, rng.int(in: 0...3) == 0 {
                new = nil
            } else {
                // Bias some starts near block boundaries (multiples of 256)
                let startSec: Int = rng.bool()
                    ? max(0, min(cap - 5, rng.int(in: 0...350) * 256 + rng.int(in: -3...3)))
                    : rng.int(in: 0...(cap - 10))
                let durMs = Int64(rng.int(in: 200...8000))
                let startMs = dayStartMs + Int64(startSec) * 1000 + Int64(rng.int(in: 0...999))
                new = ResponseRecord(
                    key: key, source: .codex, agentId: "a", model: "m",
                    startMs: startMs, endMs: startMs + durMs,
                    usage: TokenUsage(input: rng.int(in: 0...500), output: rng.int(in: 1...600))
                )
            }
            ledger.replace(old, with: new)
            if let old { applyRef(old, sign: -1) }
            if let new { applyRef(new, sign: 1) }
            active[key] = new
            let got = ledger.measuredPeak()
            let want = bruteForcePeak()
            #expect(got == want, "DayLedger peak mismatch at step \(step)")
        }
    }

    // MARK: - SpeedEngine.advance() pre-filter preserves active/generating/ancestor listing

    @Test func speedEnginePreFilterListsRecentGeneratingAndAncestorsOnly() {
        var engine = SpeedEngine()
        let nowMs: Int64 = 1_800_005_000_000
        let todayStartMs = nowMs - 3_600_000

        // 1. Silent old agent (not listed)
        var silentState = AgentState(source: .codex)
        silentState.noteLine(at: nowMs - SpeedEngine.agentListWindowMs - 60_000)
        engine.setAgent(EngineAgent(id: "silent", state: silentState))

        // 2. Old parent of an active child (MUST be listed as ancestor)
        var parentState = AgentState(source: .claudeCode)
        parentState.noteLine(at: nowMs - SpeedEngine.agentListWindowMs - 120_000)
        engine.setAgent(EngineAgent(id: "parent", state: parentState))

        // 3. Recent child whose parent is "parent"
        var childState = AgentState(source: .claudeCode)
        childState.noteLine(at: nowMs - 10_000)
        engine.setAgent(EngineAgent(id: "child", state: childState, parentId: "parent"))

        // 4. Generating agent
        var genState = AgentState(source: .antigravity)
        genState.setPhase(.generating, at: nowMs - 5_000, inFlightStartMs: nowMs - 5_000)
        genState.noteLine(at: nowMs - 5_000)
        engine.setAgent(EngineAgent(id: "gen", state: genState))

        let output = engine.advance(nowMs: nowMs, todayStartMs: todayStartMs, emitsEvents: false)
        let listedIds = Set(output.agents.map(\.agent.id))
        #expect(listedIds == ["parent", "child", "gen"])
        #expect(!listedIds.contains("silent"))
    }

    // MARK: - Regression tests for edge cases in lazy executor loading & root availability

    @Test func duplicateExecutorIdxAndLiveOpenPlannerStepMatchFullSemantics() throws {
        let directory = try TempDirectory()
        let t0: Int64 = 1_792_573_200_000
        let pad = String(repeating: "x", count: 3000)

        func makeExec(reason: Int64, lastStep: Int64, model: String, large: Bool) -> [UInt8] {
            let planner = (large ? PB.string(1, pad) : []) + PB.string(28, model)
            return PB.int(1, reason) + PB.key(3, 0) + PB.varint(signed: lastStep) + PB.message(10, PB.message(1, planner))
        }
        func insert(_ conn: SQLiteConnection, _ sql: String, _ blob: [UInt8]) throws {
            let stmt = try conn.prepare(sql)
            blob.withUnsafeBytes { stmt.bind(1, blob: $0) }
            try stmt.run()
        }

        // 1. Duplicate idx: small old row (lastStep=10, "OLD") overwritten by large new row (lastStep=5, "NEW").
        // Step 8 must NOT be covered by the superseded small row.
        do {
            let path = directory.file("00000001-0000-4000-8000-000000000000.db").path
            let conn = try SQLiteConnection(path: path, mode: .readWriteCreate)
            try conn.execute("PRAGMA journal_mode=WAL")
            try conn.execute("""
                CREATE TABLE steps(idx INTEGER, step_type INTEGER, status INTEGER, metadata BLOB, step_payload BLOB);
                CREATE INDEX idx_steps_status ON steps(status);
                CREATE INDEX idx_steps_step_type ON steps(step_type);
                CREATE TABLE gen_metadata(idx INTEGER, data BLOB, size INTEGER);
                CREATE TABLE executor_metadata(idx INTEGER, data BLOB);
                CREATE TABLE trajectory_metadata_blob(id TEXT, data BLOB);
                """)
            try insert(conn, "INSERT INTO trajectory_metadata_blob VALUES ('m', ?1)", AG.trajectory(created: t0))
            try insert(conn, "INSERT INTO steps VALUES (8, 15, 3, ?1, x'00')",
                       AntigravityTests.plannerDone(t0 + 100, t0 + 500, output: 50, id: "r8"))
            try insert(conn, "INSERT INTO executor_metadata VALUES (1, ?1)", makeExec(reason: 4, lastStep: 10, model: "OLD", large: false))
            try insert(conn, "INSERT INTO executor_metadata VALUES (1, ?1)", makeExec(reason: 4, lastStep: 5, model: "NEW", large: true))
            try conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            conn.close()
            for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }

            let (batch, read) = AntigravityDatabase.readHistory(path: path)
            #expect(!read.failed)
            #expect(!FileManager.default.fileExists(atPath: path + "-wal"))
            var parser = AntigravityParser(agentId: path, fileID: 0)
            var deduper = Deduper()
            var records: [String: ResponseRecord] = [:]
            if let batch { parser.consume(batch, deduper: &deduper) { records[$0.record.key] = $0.record } }
            #expect(records["r8"]?.model == nil)
        }

        // 2. Duplicate idx: large valid row (lastStep=10, "M1") followed by large row with valid header (lastStep=20)
        // but malformed interior of field 10 -> must fall back to earlier valid row "M1".
        do {
            let path = directory.file("00000002-0000-4000-8000-000000000000.db").path
            let conn = try SQLiteConnection(path: path, mode: .readWriteCreate)
            try conn.execute("PRAGMA journal_mode=WAL")
            try conn.execute("""
                CREATE TABLE steps(idx INTEGER, step_type INTEGER, status INTEGER, metadata BLOB, step_payload BLOB);
                CREATE INDEX idx_steps_status ON steps(status);
                CREATE INDEX idx_steps_step_type ON steps(step_type);
                CREATE TABLE gen_metadata(idx INTEGER, data BLOB, size INTEGER);
                CREATE TABLE executor_metadata(idx INTEGER, data BLOB);
                CREATE TABLE trajectory_metadata_blob(id TEXT, data BLOB);
                """)
            try insert(conn, "INSERT INTO trajectory_metadata_blob VALUES ('m', ?1)", AG.trajectory(created: t0))
            try insert(conn, "INSERT INTO steps VALUES (5, 15, 3, ?1, x'00')",
                       AntigravityTests.plannerDone(t0 + 100, t0 + 500, output: 50, id: "r5"))
            try insert(conn, "INSERT INTO executor_metadata VALUES (1, ?1)", makeExec(reason: 4, lastStep: 10, model: "M1", large: true))
            let bad = PB.int(1, 4) + PB.key(3, 0) + PB.varint(signed: 20)
                + PB.bytes(10, [0x0F] + [UInt8](repeating: 0, count: 2000))
            try insert(conn, "INSERT INTO executor_metadata VALUES (1, ?1)", bad)
            conn.close()

            let (batch, read) = AntigravityDatabase.readHistory(path: path)
            #expect(!read.failed)
            var parser = AntigravityParser(agentId: path, fileID: 0)
            var deduper = Deduper()
            var records: [String: ResponseRecord] = [:]
            if let batch { parser.consume(batch, deduper: &deduper) { records[$0.record.key] = $0.record } }
            #expect(records["r5"]?.model == "M1")
        }

        // 3. Live indexed seed with open planner step 10, closed non-planner step 12, and large executor lastStep=11:
        // when step 10 later finishes, its covering executor must already have been full-decoded at seed time.
        do {
            let path = directory.file("00000003-0000-4000-8000-000000000000.db").path
            let conn = try SQLiteConnection(path: path, mode: .readWriteCreate)
            try conn.execute("PRAGMA journal_mode=WAL")
            try conn.execute("""
                CREATE TABLE steps(idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, metadata BLOB, step_payload BLOB);
                CREATE INDEX idx_steps_status ON steps(status);
                CREATE INDEX idx_steps_step_type ON steps(step_type);
                CREATE TABLE gen_metadata(idx INTEGER PRIMARY KEY, data BLOB, size INTEGER);
                CREATE TABLE executor_metadata(idx INTEGER PRIMARY KEY, data BLOB);
                CREATE TABLE trajectory_metadata_blob(id TEXT PRIMARY KEY, data BLOB);
                """)
            try insert(conn, "INSERT INTO trajectory_metadata_blob VALUES ('m', ?1)", AG.trajectory(created: t0))
            try insert(conn, "INSERT INTO steps VALUES (10, 15, 2, ?1, x'00')", AG.step(created: t0 + 100))
            try insert(conn, "INSERT INTO steps VALUES (12, 21, 3, ?1, x'00')", AG.step(created: t0 + 200, completed: t0 + 250))
            try insert(conn, "INSERT INTO executor_metadata VALUES (0, ?1)",
                       makeExec(reason: 0, lastStep: 11, model: "gemini-3.1-pro-high", large: true))

            var reader = AntigravityReader(path: path)
            var parser = AntigravityParser(agentId: path, fileID: 0)
            var deduper = Deduper()
            var records: [String: ResponseRecord] = [:]
            let (b1, r1) = reader.read()
            #expect(!r1.failed)
            if let b1 { parser.consume(b1, deduper: &deduper) { records[$0.record.key] = $0.record } }

            try insert(conn, "UPDATE steps SET status = 3, metadata = ?1 WHERE idx = 10",
                       AntigravityTests.plannerDone(t0 + 100, t0 + 900, output: 120, id: "r10"))
            let (b2, r2) = reader.read()
            #expect(!r2.failed)
            if let b2 { parser.consume(b2, deduper: &deduper) { records[$0.record.key] = $0.record } }
            #expect(records["r10"]?.model == "gemini-3.1-pro-high")
            #expect(records["r10"]?.modes.facts.contains { $0.kind == .effort } == true)
            conn.close()
        }
    }

    @Test func refreshAvailabilityRespectsDirectoryPermissions() throws {
        let directory = try TempDirectory()
        let unreadable = directory.file("locked-root")
        try FileManager.default.createDirectory(at: unreadable, withIntermediateDirectories: true)
        chmod(unreadable.path, 0o000)
        defer { chmod(unreadable.path, 0o755) }
        let session = TranscriptSession(configuration: MonitorConfiguration(enabledSources: [.codex], codexRoot: unreadable))
        #expect(!session.hasAvailableRoot)
        chmod(unreadable.path, 0o755)
        #expect(session.refreshAvailability())
        #expect(session.hasAvailableRoot)
    }
}
