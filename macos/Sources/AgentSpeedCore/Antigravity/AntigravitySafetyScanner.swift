import Foundation

/// One parsed background safety review event from Antigravity's local glog files (`sir_flash_lite` /
/// `severe_internal_risks_agy`). Strictly read-only and on-demand; never polls in the background.
public struct SafetyReviewEvent: Equatable, Hashable, Sendable, Identifiable {
    public enum MonitorKind: String, Equatable, Hashable, Sendable {
        case light = "sir_flash_lite"
        case heavy = "severe_internal_risks_agy"
    }

    public var id: String { "\(timestampMs)-\(monitor.rawValue)-\(durationMs)" }
    public var timestampMs: Int64
    public var monitor: MonitorKind
    public var triggered: Bool
    public var durationMs: Int64
    public var reason: String

    public init(timestampMs: Int64, monitor: MonitorKind, triggered: Bool, durationMs: Int64, reason: String) {
        self.timestampMs = timestampMs
        self.monitor = monitor
        self.triggered = triggered
        self.durationMs = durationMs
        self.reason = reason
    }
}

/// Summary snapshot of local Antigravity background safety reviews over the last 5 hours and 24 hours.
public struct SafetyMonitorSnapshot: Equatable, Hashable, Sendable {
    public var lightCount5h: Int
    public var heavyCount5h: Int
    public var triggeredCount5h: Int
    public var lightCount24h: Int
    public var heavyCount24h: Int
    public var triggeredCount24h: Int
    public var averageDurationMs24h: Int64?
    public var recentEvents: [SafetyReviewEvent]
    public var scannedFiles: Int

    public init(
        lightCount5h: Int = 0,
        heavyCount5h: Int = 0,
        triggeredCount5h: Int = 0,
        lightCount24h: Int = 0,
        heavyCount24h: Int = 0,
        triggeredCount24h: Int = 0,
        averageDurationMs24h: Int64? = nil,
        recentEvents: [SafetyReviewEvent] = [],
        scannedFiles: Int = 0
    ) {
        self.lightCount5h = lightCount5h
        self.heavyCount5h = heavyCount5h
        self.triggeredCount5h = triggeredCount5h
        self.lightCount24h = lightCount24h
        self.heavyCount24h = heavyCount24h
        self.triggeredCount24h = triggeredCount24h
        self.averageDurationMs24h = averageDurationMs24h
        self.recentEvents = recentEvents
        self.scannedFiles = scannedFiles
    }

    public static let empty = SafetyMonitorSnapshot()

    public var totalCount24h: Int { lightCount24h + heavyCount24h }
    public var isEmpty: Bool { totalCount24h == 0 && recentEvents.isEmpty }
}

/// Incremental, bounded-memory, strictly read-only scanner for Antigravity local glog files.
/// Designed to be invoked only when a telemetry board or History window is open (zero idle wakeups).
public final class AntigravitySafetyScanner: @unchecked Sendable {
    private static let fiveHoursMs: Int64 = 5 * 3_600_000
    private static let dayMs: Int64 = 24 * 3_600_000
    private static let maxInitialTailBytes: Int64 = 2 * 1024 * 1024
    private static let maxRecentEvents = 12
    private static let maxStoredEvents = 2000

    private struct FileCursor {
        var inode: UInt64
        var offset: UInt64
        var partialLine: String
    }

    private let logDirs: [String]
    private let lock = NSLock()
    private var cursors: [String: FileCursor] = [:]
    private var events: [SafetyReviewEvent] = []
    private var seenIds: Set<String> = []
    private let calendar: Calendar

    public init(logDirs: [String]? = nil, calendar: Calendar = .current) {
        self.logDirs = logDirs ?? Self.defaultLogDirectories()
        self.calendar = calendar
    }

    public static func defaultLogDirectories(home: String = NSHomeDirectory()) -> [String] {
        [
            (home as NSString).appendingPathComponent(".gemini/antigravity/log"),
            (home as NSString).appendingPathComponent(".gemini/antigravity-cli/log"),
            (home as NSString).appendingPathComponent("Library/Application Support/Antigravity/logs"),
        ]
    }

    /// Performs an incremental read-only scan of local log files modified within the last 24 hours.
    public func scan(now: Date = Date()) -> SafetyMonitorSnapshot {
        lock.withLock {
            scanLocked(now: now)
        }
    }

    private func scanLocked(now: Date) -> SafetyMonitorSnapshot {
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let cutoff24h = nowMs - Self.dayMs
        let cutoff5h = nowMs - Self.fiveHoursMs
        let year = calendar.component(.year, from: now)

        let files = discoverLogFiles(since: Date(timeIntervalSince1970: TimeInterval(cutoff24h) / 1000))
        let activePaths = Set(files.map(\.path))
        cursors = cursors.filter { activePaths.contains($0.key) }

        for file in files {
            scanFile(file.path, inode: file.inode, size: file.size, year: year, nowMs: nowMs)
        }

        // Prune events older than 24h and cap memory.
        if events.count > Self.maxStoredEvents || events.contains(where: { $0.timestampMs < cutoff24h }) {
            events = events.filter { $0.timestampMs >= cutoff24h }
            if events.count > Self.maxStoredEvents {
                events.sort { $0.timestampMs > $1.timestampMs }
                events = Array(events.prefix(Self.maxStoredEvents))
            }
            seenIds = Set(events.map(\.id))
        }

        var light5h = 0, heavy5h = 0, trig5h = 0
        var light24h = 0, heavy24h = 0, trig24h = 0
        var durationSum: Int64 = 0
        var durationCount = 0

        for event in events where event.timestampMs >= cutoff24h {
            switch event.monitor {
            case .light: light24h += 1
            case .heavy: heavy24h += 1
            }
            if event.triggered { trig24h += 1 }
            if event.durationMs > 0 {
                durationSum += event.durationMs
                durationCount += 1
            }
            if event.timestampMs >= cutoff5h {
                switch event.monitor {
                case .light: light5h += 1
                case .heavy: heavy5h += 1
                }
                if event.triggered { trig5h += 1 }
            }
        }

        let recent = events
            .filter { $0.timestampMs >= cutoff24h }
            .sorted { $0.timestampMs > $1.timestampMs }
            .prefix(Self.maxRecentEvents)

        return SafetyMonitorSnapshot(
            lightCount5h: light5h,
            heavyCount5h: heavy5h,
            triggeredCount5h: trig5h,
            lightCount24h: light24h,
            heavyCount24h: heavy24h,
            triggeredCount24h: trig24h,
            averageDurationMs24h: durationCount > 0 ? durationSum / Int64(durationCount) : nil,
            recentEvents: Array(recent),
            scannedFiles: files.count
        )
    }

    private struct LogFile {
        var path: String
        var inode: UInt64
        var size: UInt64
    }

    private func discoverLogFiles(since cutoff: Date) -> [LogFile] {
        let fm = FileManager.default
        var found: [LogFile] = []
        var seenInodes: Set<UInt64> = []
        for dir in logDirs {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in names where name.hasSuffix(".log") {
                // Skip top-level symlink aliases such as `cli.log` to prevent double counting.
                let path = (dir as NSString).appendingPathComponent(name)
                guard let attrs = try? fm.attributesOfItem(atPath: path),
                      let type = attrs[.type] as? FileAttributeType, type == .typeRegular,
                      let mtime = attrs[.modificationDate] as? Date, mtime >= cutoff,
                      let size = (attrs[.size] as? NSNumber)?.uint64Value, size > 0 else { continue }
                let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
                if inode != 0, !seenInodes.insert(inode).inserted { continue }
                found.append(LogFile(path: path, inode: inode, size: size))
            }
        }
        return found
    }

    private func scanFile(_ path: String, inode: UInt64, size: UInt64, year: Int, nowMs: Int64) {
        var cursor = cursors[path]
        if cursor == nil || cursor?.inode != inode || (cursor?.offset ?? 0) > size {
            let startOffset = size > UInt64(Self.maxInitialTailBytes) ? size - UInt64(Self.maxInitialTailBytes) : 0
            cursor = FileCursor(inode: inode, offset: startOffset, partialLine: "")
        }
        guard var current = cursor, current.offset < size else { return }
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: current.offset)
            let chunk = try handle.readToEnd() ?? Data()
            guard !chunk.isEmpty else { return }
            current.offset += UInt64(chunk.count)
            let text = current.partialLine + String(decoding: chunk, as: UTF8.self)
            var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            if !text.hasSuffix("\n") && !text.hasSuffix("\r") {
                current.partialLine = lines.popLast().map(String.init) ?? ""
            } else {
                current.partialLine = ""
            }
            for rawLine in lines {
                let line = String(rawLine)
                // Fast pre-filter skips >97% of log lines without regex or allocations.
                guard line.contains("FINISHED:") && (line.contains("sir_flash_lite") || line.contains("severe_internal_risks_agy")) else {
                    continue
                }
                if let event = parseFinishedLine(line, year: year, nowMs: nowMs), seenIds.insert(event.id).inserted {
                    events.append(event)
                }
            }
            cursors[path] = current
        } catch {
            return
        }
    }

    /// Parses a glog finished line, e.g.:
    /// `I1201 14:27:25.178672   20707 runner.go:892] Monitor sir_flash_lite FINISHED: triggered=false, reason="...", duration=893.59675ms`
    func parseFinishedLine(_ line: String, year: Int, nowMs: Int64) -> SafetyReviewEvent? {
        let monitor: SafetyReviewEvent.MonitorKind
        if line.contains("Monitor severe_internal_risks_agy FINISHED:") {
            monitor = .heavy
        } else if line.contains("Monitor sir_flash_lite FINISHED:") {
            monitor = .light
        } else {
            return nil
        }
        let timestampMs = parseGlogTimestampMs(line, year: year, nowMs: nowMs) ?? nowMs
        let triggered = line.contains("triggered=true")
        let durationMs = parseDurationMs(line) ?? 0
        let reason = parseQuotedField(line, key: "reason=") ?? ""
        return SafetyReviewEvent(
            timestampMs: timestampMs,
            monitor: monitor,
            triggered: triggered,
            durationMs: durationMs,
            reason: reason
        )
    }

    private func parseGlogTimestampMs(_ line: String, year: Int, nowMs: Int64) -> Int64? {
        // Format: [IWEF]MMDD HH:MM:SS.uuuuuu
        let bytes = Array(line.utf8)
        guard bytes.count >= 21,
              bytes[0] == UInt8(ascii: "I") || bytes[0] == UInt8(ascii: "W")
                || bytes[0] == UInt8(ascii: "E") || bytes[0] == UInt8(ascii: "F"),
              bytes[5] == UInt8(ascii: " "), bytes[8] == UInt8(ascii: ":"), bytes[11] == UInt8(ascii: ":") else {
            return nil
        }
        func digits(_ start: Int, _ count: Int) -> Int? {
            var value = 0
            for i in start..<(start + count) {
                let d = Int(bytes[i]) - Int(UInt8(ascii: "0"))
                guard (0...9).contains(d) else { return nil }
                value = value * 10 + d
            }
            return value
        }
        guard let month = digits(1, 2), let day = digits(3, 2),
              let hour = digits(6, 2), let minute = digits(9, 2), let second = digits(12, 2) else {
            return nil
        }
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        guard var date = calendar.date(from: comps) else { return nil }
        // Handle year rollover (e.g. Dec 31 log parsed on Jan 1).
        var ms = Int64(date.timeIntervalSince1970 * 1000)
        if ms > nowMs + 86_400_000 {
            comps.year = year - 1
            if let prev = calendar.date(from: comps) {
                date = prev
                ms = Int64(date.timeIntervalSince1970 * 1000)
            }
        }
        return ms
    }

    private func parseDurationMs(_ line: String) -> Int64? {
        guard let range = line.range(of: "duration=") else { return nil }
        let tail = line[range.upperBound...].prefix { !$0.isWhitespace && $0 != "," }
        let token = String(tail)
        if token.hasSuffix("ms"), let value = Double(token.dropLast(2)) {
            return Int64(value.rounded())
        }
        if token.hasSuffix("µs") || token.hasSuffix("us") {
            let trimmed = token.hasSuffix("µs") ? token.dropLast(2) : token.dropLast(2)
            if let value = Double(trimmed) { return Int64((value / 1000).rounded()) }
        }
        if token.hasSuffix("s"), let value = Double(token.dropLast(1)) {
            return Int64((value * 1000).rounded())
        }
        return nil
    }

    private func parseQuotedField(_ line: String, key: String) -> String? {
        guard let range = line.range(of: key) else { return nil }
        var idx = range.upperBound
        guard idx < line.endIndex, line[idx] == "\"" else { return nil }
        idx = line.index(after: idx)
        var out = ""
        var escaped = false
        while idx < line.endIndex {
            let ch = line[idx]
            if escaped {
                out.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "\"" {
                break
            } else {
                out.append(ch)
            }
            idx = line.index(after: idx)
        }
        return out.count > 240 ? String(out.prefix(239)) + "…" : out
    }
}
