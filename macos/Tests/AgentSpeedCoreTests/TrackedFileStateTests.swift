@testable import AgentSpeedCore
import Foundation
import os
import Testing

/// A tracked file keeps its parser's state until the parser changes, so that the session's every-publish passes over
/// thousands of files read it without copying the parser each time.
@Suite("Tracked file state")
struct TrackedFileStateTests {
    private static func file(_ family: TranscriptFamily) -> TrackedFile {
        TrackedFile(path: "/tmp/agent-speed-tests/a.jsonl", family: family, root: "/tmp/agent-speed-tests", fileID: FileID(1),
                    stat: FileStat(identity: FileIdentity(device: 1, inode: 1), size: 0, modifiedNs: 0, isRegularFile: true),
                    start: .beginning)
    }

    private static func codexTurn(_ id: String, endingAt end: Date, output: Int) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return #"{"timestamp":"\#(formatter.string(from: end.addingTimeInterval(-4)))","type":"event_msg","payload":{"type":"user_message","message":"x"}}"#
            + "\n"
            + #"{"timestamp":"\#(formatter.string(from: end))","type":"token_usage_record","payload":{"response_id":"\#(id)","usage":{"input_tokens":100,"output_tokens":\#(output)}}}"#
            + "\n"
    }

    @Test(arguments: [TranscriptFamily.claude, .codex])
    func theStateFollowsEveryChangeOfTheParser(_ family: TranscriptFamily) {
        let file = Self.file(family)
        #expect(file.state == file.parser.state)
        #expect(file.state.malformedLines == 0)
        file.parser.noteMalformedLine()
        #expect(file.state.malformedLines == 1, "a change through the parser drops the kept state")
        file.parser.noteMalformedLine()
        #expect(file.state == file.parser.state && file.state.malformedLines == 2)
        file.resetParser()
        #expect(file.state.malformedLines == 0, "a new parser starts a new state")
    }

    @Test func crossDayIdleFileDemotesToColdAndPreservesMalformedLines() throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: today))
        let evening = today.addingTimeInterval(-10 * 60)
        let (todayStartMs, yesterdayStartMs) = (Clock.milliseconds(today), Clock.milliseconds(yesterday))

        let directory = try TempDirectory()
        let relative = "2026/12/06/rollout-evening.jsonl"
        let filePath = try directory.write(relative, Self.codexTurn("resp-eve", endingAt: evening, output: 40) + "{broken\n", modified: evening).path

        let now = OSAllocatedUnfairLock(initialState: Clock.milliseconds(evening) + 60_000)
        let session = TranscriptSession(
            configuration: MonitorConfiguration(enabledSources: [.codex], codexRoot: directory.url),
            clock: { now.withLock { $0 } }
        )
        _ = session.seed(todayStartMs: yesterdayStartMs)
        #expect(session.isTrackedFile(filePath))
        #expect(!session.isColdFile(filePath))
        #expect(session.malformedLines == 1)
        #expect(session.sessionCounts(todayStartMs: yesterdayStartMs)[.codex] == 1)

        // Cross-day, but idle only 20 minutes (< 30 min coldDemoteIdleMs): must remain tracked.
        now.withLock { $0 = todayStartMs + 10 * 60_000 }
        #expect(!session.rediscover(todayStartMs: todayStartMs))
        #expect(session.isTrackedFile(filePath))
        #expect(!session.isColdFile(filePath))

        // Idle 35 minutes (>= 30 min) and strictly before todayStartMs: demotes to lightweight ColdFile.
        now.withLock { $0 = todayStartMs + 25 * 60_000 }
        #expect(!session.rediscover(todayStartMs: todayStartMs))
        #expect(!session.isTrackedFile(filePath))
        #expect(session.isColdFile(filePath))
        #expect(session.trackedFileCount == 0)
        #expect(session.coldFileCount == 1)
        #expect(session.malformedLines == 1, "malformed count transfers once to removedMalformedLines")
        #expect(session.sessionCounts(todayStartMs: todayStartMs)[.codex] == nil)
    }

    @Test func demotedColdFilePromotesOnNewActivityWithoutBreakingDeduperOrCounts() throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: today))
        let evening = today.addingTimeInterval(-2 * 3600)
        let morning = today.addingTimeInterval(45 * 60)
        let (todayStartMs, yesterdayStartMs) = (Clock.milliseconds(today), Clock.milliseconds(yesterday))

        let directory = try TempDirectory()
        let relative = "2026/12/06/rollout-roundtrip.jsonl"
        let filePath = try directory.write(relative, Self.codexTurn("resp-old", endingAt: evening, output: 30) + "{broken\n", modified: evening).path

        let now = OSAllocatedUnfairLock(initialState: Clock.milliseconds(evening) + 60_000)
        let session = TranscriptSession(
            configuration: MonitorConfiguration(enabledSources: [.codex], codexRoot: directory.url),
            clock: { now.withLock { $0 } }
        )
        _ = session.seed(todayStartMs: yesterdayStartMs)

        // Demote after midnight + > 30 min idle.
        now.withLock { $0 = todayStartMs + 40 * 60_000 }
        _ = session.rediscover(todayStartMs: todayStartMs)
        #expect(session.isColdFile(filePath))
        #expect(!session.isTrackedFile(filePath))
        #expect(session.malformedLines == 1)

        // Resume the session in the morning: promotes back to TrackedFile, tails only new bytes, no double malformed count.
        try directory.append(relative, Self.codexTurn("resp-morning", endingAt: morning, output: 75))
        try FileManager.default.setAttributes([.modificationDate: morning], ofItemAtPath: filePath)
        let morningNowMs = Clock.milliseconds(morning) + 1_000
        now.withLock { $0 = morningNowMs }

        #expect(session.rediscover(todayStartMs: todayStartMs))
        #expect(session.isTrackedFile(filePath))
        #expect(!session.isColdFile(filePath))
        #expect(session.malformedLines == 1)
        #expect(session.sessionCounts(todayStartMs: todayStartMs)[.codex] == 1)

        let (output, events) = session.advance(nowMs: morningNowMs, todayStartMs: todayStartMs, emitsEvents: true)
        #expect(output.today.output == 75)
        #expect(events.count == 1)

        // Another file attempting to emit the already-owned key `resp-old` is still blocked by `deduper`.
        let duplicate = "2026/12/07/rollout-duplicate.jsonl"
        try directory.write(duplicate, Self.codexTurn("resp-old", endingAt: morning.addingTimeInterval(5), output: 99), modified: morning.addingTimeInterval(5))
        now.withLock { $0 = morningNowMs + 6_000 }
        _ = session.rediscover(todayStartMs: todayStartMs)
        let afterDup = session.advance(nowMs: morningNowMs + 6_000, todayStartMs: todayStartMs, emitsEvents: true).output
        #expect(afterDup.today.output == 75, "deduper ownership survives cold demotion and promotion")
    }

    @Test func todaySessionIsNeverDemotedEvenWhenIdleBeyondThreshold() throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: today))
        let evening = today.addingTimeInterval(-2 * 3600)
        let earlyToday = today.addingTimeInterval(5 * 60)
        let (todayStartMs, yesterdayStartMs) = (Clock.milliseconds(today), Clock.milliseconds(yesterday))

        let directory = try TempDirectory()
        let yesterdayPath = try directory.write("2026/12/06/rollout-old.jsonl",
                                                Self.codexTurn("resp-old", endingAt: evening, output: 20),
                                                modified: evening).path
        let todayPath = try directory.write("2026/12/07/rollout-today.jsonl",
                                            Self.codexTurn("resp-today", endingAt: earlyToday, output: 60),
                                            modified: earlyToday).path

        // Seed on yesterday so both files start tracked, then move clock 2 hours into today (idle > 30 min for both).
        let now = OSAllocatedUnfairLock(initialState: Clock.milliseconds(earlyToday) + 1_000)
        let session = TranscriptSession(
            configuration: MonitorConfiguration(enabledSources: [.codex], codexRoot: directory.url),
            clock: { now.withLock { $0 } }
        )
        _ = session.seed(todayStartMs: yesterdayStartMs)
        #expect(session.isTrackedFile(yesterdayPath))
        #expect(session.isTrackedFile(todayPath))

        now.withLock { $0 = todayStartMs + 2 * 3_600_000 }
        _ = session.rediscover(todayStartMs: todayStartMs)
        #expect(session.isColdFile(yesterdayPath), "cross-day idle file is demoted")
        #expect(!session.isTrackedFile(yesterdayPath))
        #expect(session.isTrackedFile(todayPath), "today's session must never be demoted")
        #expect(!session.isColdFile(todayPath))
        #expect(session.sessionCounts(todayStartMs: todayStartMs)[.codex] == 1)
    }
}
