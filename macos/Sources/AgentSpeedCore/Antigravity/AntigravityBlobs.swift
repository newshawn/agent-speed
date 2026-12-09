import Foundation

/// Decodes the protobuf blobs of an Antigravity conversation database (METRICS 4.8). Blobs are borrowed for the
/// duration of a call only. An empty blob is a valid empty message, so nothing is ever `.blank`.
enum AntigravityBlobs {
    /// A token field above this makes its step malformed.
    static let maxTokens: UInt64 = 10_000_000

    /// `CortexStepMetadata` of `steps.metadata`.
    static func stepMetadata(_ blob: UnsafeRawBufferPointer) -> LineExtraction<AntigravityStepMetadata> {
        extraction(try? step(blob))
    }

    /// `CortexStepGeneratorMetadata` of `gen_metadata.data`.
    static func generation(_ blob: UnsafeRawBufferPointer, includeBreakdown: Bool = false) -> LineExtraction<AntigravityGeneration> {
        extraction(try? generationMetadata(blob, includeBreakdown: includeBreakdown))
    }

    /// Bounds of skimming a `gen_metadata` row too large to load (METRICS 4.8): its blob length, reads, packed step
    /// indices and model names, in bytes.
    static let maxSkimBytes = 64 << 20
    static let maxSkimReads = 4096
    static let maxSkimSteps = 64 << 10
    static let maxSkimName = 4096
    /// Maximum size of `chat_model.field 9` (`contextWindowMetadata` wrapper) skimmed in incremental blob I/O.
    static let maxSkimContextBytes = 256 << 10

    /// `CortexStepGeneratorMetadata` of a row too large to load, from its field headers alone (METRICS 4.8): only
    /// `step_indices` and the last `chat_model`'s model names, TTFT/streaming durations, and context window metadata
    /// are read; `read(offset, size)` returns those bytes of the blob of `length` bytes.
    static func skimGeneration(
        length: Int,
        includeBreakdown: Bool = false,
        read: @escaping (Int, Int) throws -> [UInt8]
    ) -> LineExtraction<AntigravityGeneration> {
        var skim = GenerationSkim(length: length, includeBreakdown: includeBreakdown, read: read)
        return extraction(try? skim.run())
    }

    /// `ExecutorMetadata` of `executor_metadata.data`.
    static func executor(_ blob: UnsafeRawBufferPointer) -> LineExtraction<AntigravityExecutor> {
        extraction(try? executorMetadata(blob))
    }

    /// Top-level `termination_reason` (field 1) and `last_step_idx` (field 3) of `executor_metadata.data`, skimmed
    /// from field headers without reading field 10 (`cascade_config`).
    struct ExecutorHeader: Equatable, Sendable {
        var terminationReason: Int64 = 0
        var lastStepIdx: Int64 = 0
    }

    static func skimExecutorHeader(length: Int, read: @escaping (Int, Int) throws -> [UInt8]) -> LineExtraction<ExecutorHeader> {
        var skim = ExecutorHeaderSkim(length: length, read: read)
        return extraction(try? skim.run())
    }

    /// `CortexTrajectoryMetadata` of `trajectory_metadata_blob.data`.
    static func trajectory(_ blob: UnsafeRawBufferPointer) -> LineExtraction<AntigravityTrajectory> {
        extraction(try? trajectoryMetadata(blob))
    }

    /// Basename of a path or URI (METRICS 4.8 Metadata). A scheme of two or more characters is removed together with
    /// the authority (`//host`), and the rest is percent-decoded as UTF-8 (invalid escapes stay as they are) before
    /// splitting on `/` and `\`. Nil when no component is left.
    static func uriBasename(_ value: String) -> String? {
        var bytes = Array(value.utf8)
        if let colon = schemeEnd(bytes) {
            var rest = bytes[(colon + 1)...]
            if rest.starts(with: [slash, slash]) {
                rest = rest.dropFirst(2).firstIndex(of: slash).map { rest[$0...] } ?? []
            }
            bytes = percentDecoded(rest)
        }
        return lastComponent(bytes)
    }

    /// The percent-decoded path of a `file:` URI with an empty or `localhost` authority, without trailing slashes.
    /// Nil for any other value.
    static func filePath(ofURI value: String) -> String? {
        let bytes = Array(value.utf8)
        guard let colon = schemeEnd(bytes), bytes[..<colon].map({ $0 | 0x20 }).elementsEqual("file".utf8) else { return nil }
        var rest = bytes[(colon + 1)...]
        if rest.starts(with: [slash, slash]) {
            rest = rest.dropFirst(2)
            let end = rest.firstIndex(of: slash) ?? rest.endIndex
            let host = rest[..<end].map { $0 | 0x20 }
            guard host.isEmpty || host.elementsEqual("localhost".utf8) else { return nil }
            rest = rest[end...]
        }
        var path = percentDecoded(rest)
        while path.count > 1, path.last == slash { path.removeLast() }
        guard path.first == slash else { return nil }
        return String(decoding: path, as: UTF8.self)
    }

    // MARK: - Messages

    private static func extraction<Value>(_ value: Value?) -> LineExtraction<Value> {
        value.map { .line($0) } ?? .malformed
    }

    /// Nil when a token count is implausible.
    private static func step(_ blob: UnsafeRawBufferPointer) throws(ProtobufError) -> AntigravityStepMetadata? {
        var reader = ProtobufReader(blob)
        var createdPayload: UnsafeRawBufferPointer?
        var viewablePayload: UnsafeRawBufferPointer?
        var finishedPayload: UnsafeRawBufferPointer?
        var completedPayload: UnsafeRawBufferPointer?
        var lastChunkPayload: UnsafeRawBufferPointer?
        var startedPayload: UnsafeRawBufferPointer?
        var usagePayload: UnsafeRawBufferPointer?
        while let field = try reader.next() {
            guard field.wire == .lengthDelimited else { continue }
            switch field.number {
            case 1: createdPayload = field.payload
            case 6: viewablePayload = field.payload
            case 7: finishedPayload = field.payload
            case 8: completedPayload = field.payload
            case 9: usagePayload = field.payload
            case 22: lastChunkPayload = field.payload
            case 32: startedPayload = field.payload
            default: break
            }
        }
        var step = AntigravityStepMetadata()
        if let p = createdPayload { step.createdMs = try decodeTimestamp(p) }
        if let p = viewablePayload { step.viewableMs = try decodeTimestamp(p) }
        if let p = finishedPayload { step.finishedGeneratingMs = try decodeTimestamp(p) }
        if let p = completedPayload { step.completedMs = try decodeTimestamp(p) }
        if let p = lastChunkPayload { step.lastCompletedChunkMs = try decodeTimestamp(p) }
        if let p = startedPayload { step.startedMs = try decodeTimestamp(p) }
        if let p = usagePayload {
            guard let usage = try decodeUsage(p) else { return nil }
            step.usage = usage
        }
        return step
    }

    private static func decodeTimestamp(_ blob: UnsafeRawBufferPointer) throws(ProtobufError) -> Int64? {
        var reader = ProtobufReader(blob)
        var seconds: Int64 = 0
        var nanos: Int64 = 0
        while let field = try reader.next() {
            guard field.wire == .varint else { continue }
            if field.number == 1 {
                seconds = Int64(bitPattern: field.varint)
            } else if field.number == 2 {
                nanos = Int64(bitPattern: field.varint)
            }
        }
        guard seconds > 0 else { return nil }
        let (whole, overflow) = seconds.multipliedReportingOverflow(by: 1000)
        let (total, carry) = whole.addingReportingOverflow((0...999_999_999).contains(nanos) ? nanos / 1_000_000 : 0)
        return overflow || carry ? nil : total
    }

    private static func decodeUsage(_ blob: UnsafeRawBufferPointer) throws(ProtobufError) -> AntigravityUsage? {
        var reader = ProtobufReader(blob)
        var input: UInt64 = 0
        var output: UInt64 = 0
        var cacheRead: UInt64 = 0
        var thinking: UInt64 = 0
        var response: UInt64 = 0
        var messageId: UnsafeRawBufferPointer?
        var responseId: UnsafeRawBufferPointer?
        var tier: UnsafeRawBufferPointer?
        while let field = try reader.next() {
            switch (field.number, field.wire) {
            case (2, .varint): input = field.varint
            case (3, .varint): output = field.varint
            case (5, .varint): cacheRead = field.varint
            case (9, .varint): thinking = field.varint
            case (10, .varint): response = field.varint
            case (7, .lengthDelimited): messageId = field.payload
            case (11, .lengthDelimited): responseId = field.payload
            case (13, .lengthDelimited): tier = field.payload
            default: break
            }
        }
        guard input <= maxTokens, output <= maxTokens, cacheRead <= maxTokens, thinking <= maxTokens,
              response <= maxTokens else { return nil }
        return AntigravityUsage(
            input: Int64(input), output: Int64(output), cacheRead: Int64(cacheRead), thinking: Int64(thinking),
            response: Int64(response), key: nonEmpty(responseId) ?? nonEmpty(messageId),
            tier: nonEmpty(tier)
        )
    }

    private static func generationMetadata(_ blob: UnsafeRawBufferPointer, includeBreakdown: Bool) throws(ProtobufError) -> AntigravityGeneration {
        var reader = ProtobufReader(blob)
        var chatPayload: UnsafeRawBufferPointer?
        var stepIndices: Set<UInt64> = []
        while let field = try reader.next() {
            if field.number == 1, field.wire == .lengthDelimited {
                chatPayload = field.payload
            } else if field.number == 2 {
                switch field.wire {
                case .varint:
                    stepIndices.insert(field.varint)
                case .lengthDelimited:
                    var position = 0
                    while position < field.payload.count {
                        stepIndices.insert(try ProtobufReader.varint(field.payload, at: &position))
                    }
                case .fixed64, .fixed32:
                    break
                }
            }
        }
        var generation = AntigravityGeneration(stepIndices: stepIndices)
        if let chatPayload {
            var chatReader = ProtobufReader(chatPayload)
            var responsePayload: UnsafeRawBufferPointer?
            var labelPayload: UnsafeRawBufferPointer?
            var ttftPayload: UnsafeRawBufferPointer?
            var streamingPayload: UnsafeRawBufferPointer?
            var contextContainerPayload: UnsafeRawBufferPointer?
            while let field = try chatReader.next() {
                guard field.wire == .lengthDelimited else { continue }
                switch field.number {
                case 9: contextContainerPayload = field.payload
                case 11: ttftPayload = field.payload
                case 12: streamingPayload = field.payload
                case 19: responsePayload = field.payload
                case 21: labelPayload = field.payload
                default: break
                }
            }
            generation.responseModel = nonEmpty(responsePayload)
            generation.label = nonEmpty(labelPayload)
            generation.model = generation.responseModel ?? generation.label
            if let p = ttftPayload { generation.ttftMs = try decodeDurationMs(p) }
            if let p = streamingPayload { generation.streamingMs = try decodeDurationMs(p) }
            if let p = contextContainerPayload, let ctx = try decodeContextContainer(p, includeBreakdown: includeBreakdown) {
                generation.contextUsedTokens = ctx.used
                generation.contextMaxTokens = ctx.max
                generation.contextBreakdown = ctx.breakdown
            }
        }
        return generation
    }

    /// Decodes a `google.protobuf.Duration` payload into non-negative milliseconds (bounded at 1 hour).
    static func decodeDurationMs(_ blob: UnsafeRawBufferPointer) throws(ProtobufError) -> Int64? {
        var reader = ProtobufReader(blob)
        var seconds: Int64 = 0
        var nanos: Int64 = 0
        var seen = false
        while let field = try reader.next() {
            guard field.wire == .varint else { continue }
            if field.number == 1 {
                seconds = Int64(bitPattern: field.varint)
                seen = true
            } else if field.number == 2 {
                nanos = Int64(bitPattern: field.varint)
                seen = true
            }
        }
        guard seen, seconds >= 0, seconds <= 3600, nanos >= 0, nanos <= 999_999_999 else { return nil }
        return seconds * 1000 + nanos / 1_000_000
    }

    /// Decodes `chat_model.field 9` (`field 10` = `contextWindowMetadata`).
    static func decodeContextContainer(
        _ blob: UnsafeRawBufferPointer,
        includeBreakdown: Bool
    ) throws(ProtobufError) -> (used: Int?, max: Int?, breakdown: ContextBreakdown?)? {
        var reader = ProtobufReader(blob)
        var metaPayload: UnsafeRawBufferPointer?
        while let field = try reader.next() {
            if field.number == 10, field.wire == .lengthDelimited {
                metaPayload = field.payload
            }
        }
        guard let metaPayload else { return nil }
        var metaReader = ProtobufReader(metaPayload)
        var estimated: UInt64 = 0
        var maxTokens: UInt64 = 0
        var breakdownPayload: UnsafeRawBufferPointer?
        while let field = try metaReader.next() {
            switch (field.number, field.wire) {
            case (1, .varint): estimated = field.varint
            case (4, .varint): maxTokens = field.varint
            case (3, .lengthDelimited) where includeBreakdown: breakdownPayload = field.payload
            default: break
            }
        }
        var breakdown: ContextBreakdown?
        var breakdownTotal = 0
        if let breakdownPayload {
            var parsed = ContextBreakdown()
            var tbReader = ProtobufReader(breakdownPayload)
            while let field = try tbReader.next() {
                if field.number == 1, field.wire == .lengthDelimited {
                    try decodeTopTokenGroup(field.payload, into: &parsed)
                } else if field.number == 2, field.wire == .varint, field.varint <= maxTokensLimit {
                    breakdownTotal = Int(field.varint)
                }
            }
            if !parsed.isEmpty { breakdown = parsed }
        }
        let usedRaw = estimated > 0 ? estimated : UInt64(max(0, breakdownTotal))
        let usedVal = usedRaw > 0 && usedRaw <= maxTokensLimit ? Int(usedRaw) : nil
        let maxVal = maxTokens > 0 && maxTokens <= maxTokensLimit ? Int(maxTokens) : nil
        guard usedVal != nil || maxVal != nil || breakdown != nil else { return nil }
        return (usedVal, maxVal, breakdown)
    }

    private static let maxTokensLimit: UInt64 = 100_000_000

    private static func decodeTopTokenGroup(
        _ blob: UnsafeRawBufferPointer,
        into breakdown: inout ContextBreakdown
    ) throws(ProtobufError) {
        var reader = ProtobufReader(blob)
        var name = ""
        var typeNum: UInt64 = 0
        var numTokens: UInt64 = 0
        var children: [UnsafeRawBufferPointer] = []
        while let field = try reader.next() {
            switch (field.number, field.wire) {
            case (1, .lengthDelimited): name = String(decoding: field.payload, as: UTF8.self)
            case (2, .varint): typeNum = field.varint
            case (4, .varint): numTokens = field.varint
            case (5, .lengthDelimited): children.append(field.payload)
            default: break
            }
        }
        guard numTokens <= maxTokensLimit else { return }
        let total = Int(numTokens)
        if typeNum == 7, !children.isEmpty {
            var attributed = 0
            for child in children {
                let (childName, childTokens) = try decodeChildTokenGroup(child)
                guard childTokens > 0 else { continue }
                attributed += childTokens
                breakdown.add(childTokens, to: classifyChatChild(childName))
            }
            if total > attributed {
                breakdown.add(total - attributed, to: .toolResults)
            }
            return
        }
        if typeNum == 2, !children.isEmpty {
            var attributed = 0
            for child in children {
                let (childName, childTokens) = try decodeChildTokenGroup(child)
                guard childTokens > 0 else { continue }
                attributed += childTokens
                breakdown.add(childTokens, to: isMcpName(childName) ? .mcpTools : .systemTools)
            }
            if total > attributed {
                breakdown.add(total - attributed, to: isMcpName(name) ? .mcpTools : .systemTools)
            }
            return
        }
        breakdown.add(total, to: classifyTopGroup(type: typeNum, name: name))
    }

    private static func decodeChildTokenGroup(_ blob: UnsafeRawBufferPointer) throws(ProtobufError) -> (String, Int) {
        var reader = ProtobufReader(blob)
        var name = ""
        var tokens: UInt64 = 0
        while let field = try reader.next() {
            switch (field.number, field.wire) {
            case (1, .lengthDelimited): name = String(decoding: field.payload, as: UTF8.self)
            case (3, .varint): tokens = field.varint
            case (4, .varint) where tokens == 0: tokens = field.varint
            default: break
            }
        }
        let clamped = tokens <= maxTokensLimit ? Int(tokens) : 0
        return (name, clamped)
    }

    private static func isMcpName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.contains("mcp") || lower == "call_mcp_tool" || lower == "list_mcp_resources" || lower == "read_mcp_resource"
    }

    private static func classifyTopGroup(type: UInt64, name: String) -> ContextBreakdown.Bucket {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch type {
        case 1:
            if lower.contains("skill") { return .skills }
            if lower.contains("rule") { return .userRules }
            if isMcpName(lower) { return .mcpTools }
            return .systemPrompt
        case 2:
            return isMcpName(lower) ? .mcpTools : .systemTools
        case 3:
            return .userRules
        case 4:
            return .mcpTools
        case 5, 8, 9, 10:
            return .skills
        case 6:
            return .subagentNotices
        case 7:
            return classifyChatChild(lower)
        default:
            if lower.contains("skill") { return .skills }
            if lower.contains("rule") { return .userRules }
            if isMcpName(lower) { return .mcpTools }
            if lower.contains("tool") { return .systemTools }
            return .systemPrompt
        }
    }

    private static func classifyChatChild(_ name: String) -> ContextBreakdown.Bucket {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("checkpoint") || lower.contains("summary") || lower.contains("compact") {
            return .compactionSummary
        }
        if lower.contains("subagent") || lower.contains("swarm") || lower.contains("agent_message") {
            return .subagentNotices
        }
        if lower.contains("user_input") || lower.contains("user_message") || lower == "user" {
            return .userMessages
        }
        if lower.contains("planner") || lower.contains("assistant") || lower.contains("model_response") || lower.contains("notify_user") {
            return .assistantReplies
        }
        return .toolResults
    }

    private static func executorMetadata(_ blob: UnsafeRawBufferPointer) throws(ProtobufError) -> AntigravityExecutor {
        var reader = ProtobufReader(blob)
        var terminationReason: Int64 = 0
        var lastStepIdx: Int64 = 0
        var cascadePayload: UnsafeRawBufferPointer?
        while let field = try reader.next() {
            switch (field.number, field.wire) {
            case (1, .varint): terminationReason = Int64(bitPattern: field.varint)
            case (3, .varint): lastStepIdx = Int64(bitPattern: field.varint)
            case (10, .lengthDelimited): cascadePayload = field.payload
            default: break
            }
        }
        var model: String?
        var thinking: String?
        if let cascadePayload {
            var cascadeReader = ProtobufReader(cascadePayload)
            var plannerPayload: UnsafeRawBufferPointer?
            while let field = try cascadeReader.next() {
                if field.number == 1, field.wire == .lengthDelimited { plannerPayload = field.payload }
            }
            if let plannerPayload {
                var plannerReader = ProtobufReader(plannerPayload)
                var modelPayload: UnsafeRawBufferPointer?
                var overridePayload: UnsafeRawBufferPointer?
                while let field = try plannerReader.next() {
                    guard field.wire == .lengthDelimited else { continue }
                    if field.number == 28 {
                        modelPayload = field.payload
                    } else if field.number == 56 {
                        overridePayload = field.payload
                    }
                }
                model = nonEmpty(modelPayload)
                if let overridePayload {
                    var overrideReader = ProtobufReader(overridePayload)
                    var thinkingLevel: Int64 = 0
                    while let field = try overrideReader.next() {
                        if field.number == 19, field.wire == .varint {
                            thinkingLevel = Int64(bitPattern: field.varint)
                        }
                    }
                    thinking = AntigravityEffort.token(thinkingLevel: thinkingLevel)
                }
            }
        }
        return AntigravityExecutor(
            terminationReason: terminationReason,
            lastStepIdx: lastStepIdx,
            model: model,
            thinking: thinking
        )
    }

    private static func trajectoryMetadata(_ blob: UnsafeRawBufferPointer) throws(ProtobufError) -> AntigravityTrajectory {
        var reader = ProtobufReader(blob)
        var workspacePayload: UnsafeRawBufferPointer?
        var createdPayload: UnsafeRawBufferPointer?
        var parentPayload: UnsafeRawBufferPointer?
        var uriPayload: UnsafeRawBufferPointer?
        var hasSubagentSpec = false
        var nestingDepth: Int64 = 0
        while let field = try reader.next() {
            switch (field.number, field.wire) {
            case (1, .lengthDelimited):
                if workspacePayload == nil { workspacePayload = field.payload }
            case (2, .lengthDelimited):
                createdPayload = field.payload
            case (5, .lengthDelimited):
                parentPayload = field.payload
            case (7, .lengthDelimited):
                if uriPayload == nil { uriPayload = field.payload }
            case (8, .lengthDelimited):
                hasSubagentSpec = true
            case (17, .varint):
                nestingDepth = Int64(bitPattern: field.varint)
            default:
                break
            }
        }
        // Validate the first workspace message unconditionally to match ProtobufMessage.message(1, first: true).
        var workspaceUriPayload: UnsafeRawBufferPointer?
        if let workspacePayload {
            var wsReader = ProtobufReader(workspacePayload)
            while let field = try wsReader.next() {
                if field.number == 1, field.wire == .lengthDelimited { workspaceUriPayload = field.payload }
            }
        }
        var trajectory = AntigravityTrajectory()
        if let createdPayload { trajectory.createdMs = try decodeTimestamp(createdPayload) }
        if let uriPayload {
            let uri = String(decoding: uriPayload, as: UTF8.self)
            trajectory.project = uriBasename(uri)
            if trajectory.project != nil { trajectory.cwdPath = filePath(ofURI: uri) }
        }
        if trajectory.project == nil, workspacePayload != nil {
            let uri = workspaceUriPayload.map { String(decoding: $0, as: UTF8.self) } ?? ""
            trajectory.project = uriBasename(uri)
            if trajectory.project != nil { trajectory.cwdPath = filePath(ofURI: uri) }
        }
        trajectory.parentConversationId = nonEmpty(parentPayload)
        trajectory.isSubagent = trajectory.parentConversationId != nil || nestingDepth > 0 || hasSubagentSpec
        return trajectory
    }

    private static func nonEmpty(_ payload: UnsafeRawBufferPointer?) -> String? {
        guard let payload, payload.count > 0 else { return nil }
        return String(decoding: payload, as: UTF8.self)
    }

    // MARK: - URIs

    private static let slash = UInt8(ascii: "/")
    private static let backslash = UInt8(ascii: "\\")
    private static let percent = UInt8(ascii: "%")

    /// Index of the colon that ends a leading `[A-Za-z][A-Za-z0-9+.-]+:` scheme.
    private static func schemeEnd(_ bytes: [UInt8]) -> Int? {
        guard let first = bytes.first, isLetter(first) else { return nil }
        var index = 1
        while index < bytes.count, isSchemeCharacter(bytes[index]) { index += 1 }
        guard index >= 2, index < bytes.count, bytes[index] == UInt8(ascii: ":") else { return nil }
        return index
    }

    /// `%XX` with two hexadecimal digits becomes that byte; any other `%` stays literal.
    private static func percentDecoded(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        var decoded: [UInt8] = []
        decoded.reserveCapacity(bytes.count)
        var index = bytes.startIndex
        while index < bytes.endIndex {
            if bytes[index] == percent, index + 2 < bytes.endIndex,
               let high = hexValue(bytes[index + 1]), let low = hexValue(bytes[index + 2]) {
                decoded.append(high << 4 | low)
                index += 3
            } else {
                decoded.append(bytes[index])
                index += 1
            }
        }
        return decoded
    }

    /// The last non-empty component between `/` and `\` separators, decoded as UTF-8 with U+FFFD for invalid bytes.
    /// Decoding a component alone equals decoding the whole path, since no invalid sequence ever absorbs ASCII.
    private static func lastComponent(_ bytes: [UInt8]) -> String? {
        var end = bytes.count
        while end > 0, bytes[end - 1] == slash || bytes[end - 1] == backslash { end -= 1 }
        guard end > 0 else { return nil }
        var start = end
        while start > 0, bytes[start - 1] != slash, bytes[start - 1] != backslash { start -= 1 }
        return String(decoding: bytes[start..<end], as: UTF8.self)
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20)
    }

    private static func isSchemeCharacter(_ byte: UInt8) -> Bool {
        isLetter(byte) || isDigit(byte) || byte == UInt8(ascii: "+") || byte == UInt8(ascii: ".")
            || byte == UInt8(ascii: "-")
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        if isDigit(byte) { return byte - UInt8(ascii: "0") }
        let lower = byte | 0x20
        return (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(lower) ? lower - UInt8(ascii: "a") + 10 : nil
    }
}


/// Walks a `CortexStepGeneratorMetadata` field by field, reading each key and varint (at most 20 bytes) and passing
/// over payloads by their length, except the step indices and the two model names (METRICS 4.8).
private struct GenerationSkim {
    private struct Field {
        let number: UInt64
        let wire: UInt8
        let varint: UInt64
        let start: Int
        let end: Int
        var size: Int { end - start }
    }

    let length: Int
    let includeBreakdown: Bool
    let read: (Int, Int) throws -> [UInt8]
    private var reads = 0

    init(length: Int, includeBreakdown: Bool = false, read: @escaping (Int, Int) throws -> [UInt8]) {
        self.length = length
        self.includeBreakdown = includeBreakdown
        self.read = read
    }

    mutating func run() throws -> AntigravityGeneration {
        var steps = Set<UInt64>()
        var response = "", label = ""
        var ttftMs: Int64?
        var streamingMs: Int64?
        var contextUsed: Int?
        var contextMax: Int?
        var contextBreakdown: ContextBreakdown?
        var position = 0
        while position < length {
            let field = try field(at: position, end: length)
            position = field.end
            if field.number == 2, field.wire == 0 {
                steps.insert(field.varint)
            } else if field.number == 2, field.wire == 2 {
                guard field.size <= AntigravityBlobs.maxSkimSteps else { throw ProtobufError.truncated }
                let packed = field.size > 0 ? try take(field.start, field.size) : []
                var i = 0
                while i < packed.count { steps.insert(try Self.varint(packed, &i)) }
            } else if field.number == 1, field.wire == 2 {
                response = ""
                label = ""
                ttftMs = nil
                streamingMs = nil
                contextUsed = nil
                contextMax = nil
                contextBreakdown = nil
                var sub = field.start
                while sub < field.end {
                    let inner = try self.field(at: sub, end: field.end)
                    sub = inner.end
                    guard inner.wire == 2 else { continue }
                    switch inner.number {
                    case 19, 21:
                        let text = inner.size > 0 && inner.size <= AntigravityBlobs.maxSkimName
                            ? String(decoding: try take(inner.start, inner.size), as: UTF8.self) : ""
                        if inner.number == 19 { response = text } else { label = text }
                    case 11, 12:
                        if inner.size > 0 && inner.size <= 32 {
                            let bytes = try take(inner.start, inner.size)
                            let ms = bytes.withUnsafeBytes { try? AntigravityBlobs.decodeDurationMs($0) } ?? nil
                            if inner.number == 11 { ttftMs = ms } else { streamingMs = ms }
                        }
                    case 9:
                        if inner.size > 0 && inner.size <= AntigravityBlobs.maxSkimContextBytes {
                            let bytes = try take(inner.start, inner.size)
                            if let ctx = bytes.withUnsafeBytes({
                                try? AntigravityBlobs.decodeContextContainer($0, includeBreakdown: includeBreakdown)
                            }) ?? nil {
                                contextUsed = ctx.used
                                contextMax = ctx.max
                                contextBreakdown = ctx.breakdown
                            }
                        }
                    default:
                        break
                    }
                }
            }
        }
        var generation = AntigravityGeneration(stepIndices: steps)
        generation.responseModel = response.isEmpty ? nil : response
        generation.label = label.isEmpty ? nil : label
        generation.model = generation.responseModel ?? generation.label
        generation.ttftMs = ttftMs
        generation.streamingMs = streamingMs
        generation.contextUsedTokens = contextUsed
        generation.contextMaxTokens = contextMax
        generation.contextBreakdown = contextBreakdown
        return generation
    }

    private mutating func take(_ offset: Int, _ size: Int) throws -> [UInt8] {
        reads += 1
        guard reads <= AntigravityBlobs.maxSkimReads else { throw ProtobufError.truncated }
        let bytes = try read(offset, size)
        guard bytes.count == size else { throw ProtobufError.truncated }
        return bytes
    }

    private mutating func field(at position: Int, end: Int) throws -> Field {
        let head = try take(position, min(20, end - position))
        var i = 0
        let key = try Self.varint(head, &i)
        guard key >> 3 != 0 else { throw ProtobufError.fieldNumberZero }
        let wire = UInt8(key & 7)
        switch wire {
        case 0:
            let value = try Self.varint(head, &i)
            return Field(number: key >> 3, wire: wire, varint: value, start: position + i, end: position + i)
        case 1, 5:
            let size = wire == 1 ? 8 : 4
            guard size <= end - position - i else { throw ProtobufError.truncated }
            return Field(number: key >> 3, wire: wire, varint: 0, start: position + i, end: position + i + size)
        case 2:
            let size = try Self.varint(head, &i)
            guard size <= UInt64(end - position - i) else { throw ProtobufError.truncated }
            return Field(number: key >> 3, wire: wire, varint: 0, start: position + i, end: position + i + Int(size))
        default:
            throw ProtobufError.unsupportedWireType(wire)
        }
    }

    private static func varint(_ bytes: [UInt8], _ i: inout Int) throws -> UInt64 {
        var value: UInt64 = 0
        for shift in stride(from: UInt64(0), through: 63, by: 7) {
            guard i < bytes.count else { throw ProtobufError.truncated }
            let byte = bytes[i]
            i += 1
            value |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
        }
        throw ProtobufError.overlongVarint
    }
}

/// Walks an `ExecutorMetadata` blob's top-level field headers via incremental blob I/O, reading only
/// `termination_reason` (field 1) and `last_step_idx` (field 3) and skipping length-delimited payloads such as
/// `cascade_config` (field 10, ~96.7% of the blob) by length alone.
private struct ExecutorHeaderSkim {
    let length: Int
    let read: (Int, Int) throws -> [UInt8]
    private var reads = 0

    init(length: Int, read: @escaping (Int, Int) throws -> [UInt8]) {
        self.length = length
        self.read = read
    }

    mutating func run() throws -> AntigravityBlobs.ExecutorHeader {
        var header = AntigravityBlobs.ExecutorHeader()
        var position = 0
        while position < length {
            let head = try take(position, min(20, length - position))
            var i = 0
            let key = try Self.varint(head, &i)
            let number = key >> 3
            guard number != 0 else { throw ProtobufError.fieldNumberZero }
            let wire = UInt8(key & 7)
            switch wire {
            case 0:
                let value = try Self.varint(head, &i)
                if number == 1 {
                    header.terminationReason = Int64(bitPattern: value)
                } else if number == 3 {
                    header.lastStepIdx = Int64(bitPattern: value)
                }
                position += i
            case 1, 5:
                let size = wire == 1 ? 8 : 4
                guard size <= length - position - i else { throw ProtobufError.truncated }
                position += i + size
            case 2:
                let size = try Self.varint(head, &i)
                guard size <= UInt64(length - position - i) else { throw ProtobufError.truncated }
                position += i + Int(size)
            default:
                throw ProtobufError.unsupportedWireType(wire)
            }
        }
        return header
    }

    private mutating func take(_ offset: Int, _ size: Int) throws -> [UInt8] {
        reads += 1
        guard reads <= AntigravityBlobs.maxSkimReads else { throw ProtobufError.truncated }
        let bytes = try read(offset, size)
        guard bytes.count == size else { throw ProtobufError.truncated }
        return bytes
    }

    private static func varint(_ bytes: [UInt8], _ i: inout Int) throws -> UInt64 {
        var value: UInt64 = 0
        for shift in stride(from: UInt64(0), through: 63, by: 7) {
            guard i < bytes.count else { throw ProtobufError.truncated }
            let byte = bytes[i]
            i += 1
            value |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
        }
        throw ProtobufError.overlongVarint
    }
}
