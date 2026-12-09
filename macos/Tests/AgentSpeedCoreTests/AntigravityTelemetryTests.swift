import Foundation
import Testing
@testable import AgentSpeedCore

@Suite("Antigravity telemetry, cache savings & safety scanner")
struct AntigravityTelemetryTests {
    // MARK: - Protobuf wire builders

    private static func varint(_ value: UInt64) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        while true {
            let byte = UInt8(v & 0x7F)
            v >>= 7
            if v == 0 {
                out.append(byte)
                return out
            }
            out.append(byte | 0x80)
        }
    }

    private static func tag(_ field: UInt64, wire: UInt64) -> [UInt8] {
        varint((field << 3) | wire)
    }

    private static func fieldVarint(_ field: UInt64, _ value: UInt64) -> [UInt8] {
        tag(field, wire: 0) + varint(value)
    }

    private static func fieldBytes(_ field: UInt64, _ bytes: [UInt8]) -> [UInt8] {
        tag(field, wire: 2) + varint(UInt64(bytes.count)) + bytes
    }

    private static func fieldString(_ field: UInt64, _ text: String) -> [UInt8] {
        fieldBytes(field, Array(text.utf8))
    }

    private static func duration(seconds: UInt64, nanos: UInt64) -> [UInt8] {
        fieldVarint(1, seconds) + fieldVarint(2, nanos)
    }

    private static func childGroup(name: String, tokens: UInt64) -> [UInt8] {
        fieldString(1, name) + fieldVarint(3, tokens)
    }

    private static func topGroup(name: String, type: UInt64, tokens: UInt64, children: [[UInt8]] = []) -> [UInt8] {
        var out = fieldString(1, name) + fieldVarint(2, type) + fieldVarint(4, tokens)
        for child in children { out += fieldBytes(5, child) }
        return out
    }

    // MARK: - GenerationSkim & full decode

    @Test func decodesTtftStreamingAndTenBucketBreakdown() throws {
        let chatChildren = [
            Self.childGroup(name: "1: USER_INPUT", tokens: 1200),
            Self.childGroup(name: "2: PLANNER_RESPONSE", tokens: 3400),
            Self.childGroup(name: "3: RUN_COMMAND", tokens: 5600),
            Self.childGroup(name: "4: CHECKPOINT", tokens: 900),
            Self.childGroup(name: "5: INVOKE_SUBAGENT", tokens: 400),
        ]
        let toolChildren = [
            Self.childGroup(name: "read_file", tokens: 800),
            Self.childGroup(name: "call_mcp_tool", tokens: 1500),
        ]
        let tokenBreakdown = Self.fieldBytes(1, Self.topGroup(name: "system_prompt", type: 1, tokens: 4000))
            + Self.fieldBytes(1, Self.topGroup(name: "tools", type: 2, tokens: 2300, children: toolChildren))
            + Self.fieldBytes(1, Self.topGroup(name: "user_rules", type: 3, tokens: 700))
            + Self.fieldBytes(1, Self.topGroup(name: "skills", type: 5, tokens: 600))
            + Self.fieldBytes(1, Self.topGroup(name: "chat_messages", type: 7, tokens: 11_500, children: chatChildren))
            + Self.fieldVarint(2, 19_100)
        let ctxMeta = Self.fieldVarint(1, 19_100) + Self.fieldBytes(3, tokenBreakdown) + Self.fieldVarint(4, 1_000_000)
        let ctxContainer = Self.fieldBytes(10, ctxMeta)

        let chatModel = Self.fieldBytes(9, ctxContainer)
            + Self.fieldBytes(11, Self.duration(seconds: 2, nanos: 350_000_000))
            + Self.fieldBytes(12, Self.duration(seconds: 11, nanos: 120_000_000))
            + Self.fieldString(19, "gemini-4-neon")
        let genBlob = Self.fieldBytes(1, chatModel) + Self.fieldVarint(2, 42)

        // Full decode with breakdown enabled
        let full = genBlob.withUnsafeBytes { AntigravityBlobs.generation($0, includeBreakdown: true) }
        guard case .line(let gen) = full else {
            Issue.record("Expected valid generation")
            return
        }
        #expect(gen.model == "gemini-4-neon")
        #expect(gen.ttftMs == 2350)
        #expect(gen.streamingMs == 11_120)
        #expect(gen.contextUsedTokens == 19_100)
        #expect(gen.contextMaxTokens == 1_000_000)
        let bd = try #require(gen.contextBreakdown)
        #expect(bd.systemPrompt == 4000)
        #expect(bd.systemTools == 800)
        #expect(bd.mcpTools == 1500)
        #expect(bd.userRules == 700)
        #expect(bd.skills == 600)
        #expect(bd.userMessages == 1200)
        #expect(bd.assistantReplies == 3400)
        #expect(bd.toolResults == 5600)
        #expect(bd.compactionSummary == 900)
        #expect(bd.subagentNotices == 400)
        #expect(bd.totalTokens == 19_100)

        // Skim path without breakdown skips breakdown but keeps TTFT & scalar occupancy
        let skimmed = AntigravityBlobs.skimGeneration(length: genBlob.count, includeBreakdown: false) { offset, count in
            Array(genBlob[offset..<(offset + count)])
        }
        guard case .line(let sgen) = skimmed else {
            Issue.record("Expected valid skimmed generation")
            return
        }
        #expect(sgen.ttftMs == 2350)
        #expect(sgen.contextUsedTokens == 19_100)
        #expect(sgen.contextMaxTokens == 1_000_000)
        #expect(sgen.contextBreakdown == nil)
    }

    // MARK: - Cache savings

    @Test func computesExactCacheSavingsMicroUsd() {
        let prices = TieredPrices(
            prices: PriceSet(input: 3_000_000, cachedInput: 300_000, cacheWrite: 3_750_000, cacheWrite1h: 3_750_000, output: 15_000_000),
            tiers: []
        )
        let usage = TokenUsage(input: 100_000, cachedInput: 80_000, output: 1000)
        let savedPico = ResponseCost.cacheSavingsPicoUsd(usage: usage, pricing: prices)
        let savedMicro = ResponseCost.microUsd(savedPico)
        // 80,000 * (3.0 - 0.3) / 1e6 = $0.216 = 216,000 micro-USD
        #expect(savedMicro == 216_000)
    }

    // MARK: - Safety scanner

    @Test func parsesSafetyLogsIncrementallyAndSkipsSymlinks() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("safety-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let now = Date()
        let cal = Calendar.current
        let mm = String(format: "%02d", cal.component(.month, from: now))
        let dd = String(format: "%02d", cal.component(.day, from: now))
        let hh = String(format: "%02d", cal.component(.hour, from: now))
        let mi = String(format: "%02d", cal.component(.minute, from: now))

        let logFile = tmp.appendingPathComponent("cli-test.log")
        let line1 = "I\(mm)\(dd) \(hh):\(mi):10.123456 1234 runner.go:892] Monitor sir_flash_lite FINISHED: triggered=false, reason=\"Routine edit\", duration=420.5ms\n"
        try line1.write(to: logFile, atomically: true, encoding: .utf8)

        // Create symlink alias like `~/.gemini/antigravity/cli.log` -> must not double-count
        let alias = tmp.appendingPathComponent("cli.log")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: logFile)

        let scanner = AntigravitySafetyScanner(logDirs: [tmp.path], calendar: cal)
        let first = scanner.scan(now: now)
        #expect(first.lightCount24h == 1)
        #expect(first.heavyCount24h == 0)
        #expect(first.triggeredCount24h == 0)
        #expect(first.averageDurationMs24h == 421)
        #expect(first.recentEvents.first?.reason == "Routine edit")

        // Append heavy triggered event and rescan incrementally
        let line2 = "I\(mm)\(dd) \(hh):\(mi):20.654321 1234 runner.go:892] Monitor severe_internal_risks_agy FINISHED: triggered=true, reason=\"High risk shell\", duration=1.5s\n"
        let handle = try FileHandle(forWritingTo: logFile)
        try handle.seekToEnd()
        handle.write(Data(line2.utf8))
        try handle.close()

        let second = scanner.scan(now: now)
        #expect(second.lightCount24h == 1)
        #expect(second.heavyCount24h == 1)
        #expect(second.triggeredCount24h == 1)
        #expect(second.recentEvents.count == 2)
    }
}
