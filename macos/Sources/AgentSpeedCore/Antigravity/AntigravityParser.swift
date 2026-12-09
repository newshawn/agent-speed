import Foundation

/// Per-database Antigravity state machine (METRICS 4.8). Fed one batch per read: the complete first read, then the
/// rows of each incremental read. Responses are planner steps with a terminal status; the phase is a function of the
/// latest step and the executor rows read so far.
struct AntigravityParser: Sendable {
    /// Steps created this long before the conversation are copies made by a fork.
    static let copyToleranceMs: Int64 = 2000

    private struct LatestStep: Sendable {
        var idx: Int64
        var stepType: Int64
        var status: Int64
        var metadata: AntigravityStepMetadata
    }

    private struct Emitted: Sendable {
        var idx: Int64
        var usage: AntigravityUsage
        var record: ResponseRecord
    }

    let agentId: String
    let fileID: FileID
    /// The file name without `.db`.
    let conversationId: String
    private(set) var state: AgentState
    /// The last read found no `steps` table with the required columns (`unsupportedFormat`).
    private(set) var isUnsupported = false

    private struct SortedExecutor: Sendable {
        var lastStepIdx: Int64
        var idx: Int64
        var executor: AntigravityExecutor
    }

    private var createdMs: Int64?
    private var trajectoryApplied = false
    private var latest: LatestStep?
    private var generations: [Int64: AntigravityGeneration] = [:]
    /// Step idx → the lowest `gen_metadata` idx whose `step_indices` contains it.
    private var generationOfStep: [UInt64: Int64] = [:]
    private var executors: [Int64: AntigravityExecutor] = [:]
    private var sortedExecutors: [SortedExecutor] = []
    private var maxTerminatedLastStepIdx: Int64?
    private var executorsDirty = false
    private var emitted: [String: Emitted] = [:]
    /// Step idx whose malformed metadata was counted by an earlier read (open rows are read again).
    private var malformedSteps: Set<Int64> = []

    init(agentId: String, fileID: FileID) {
        self.agentId = agentId
        self.fileID = fileID
        conversationId = String((agentId as NSString).lastPathComponent.dropLast(3))
        state = AgentState(source: .antigravity)
        state.thread = SessionThread(id: conversationId, parentId: nil, createdMs: 0)
    }

    mutating func noteMalformedLine() {
        state.malformedLines += 1
    }

    /// Trims historical step/generation/executor dictionaries for idle databases once their SQLite connection closes,
    /// keeping the latest model/mode context and recent tail entries so future incremental reads remain accurate.
    @discardableResult
    mutating func compactIdleState() -> Bool {
        let maxEmitted = 16
        let maxGenerations = 4
        let maxExecutors = 4
        guard emitted.count > maxEmitted || generations.count > maxGenerations
            || generationOfStep.count > maxEmitted || executors.count > maxExecutors
            || state.context?.breakdown != nil else {
            return false
        }
        state.context?.breakdown = nil
        for key in generations.keys where generations[key]?.contextBreakdown != nil {
            generations[key]?.contextBreakdown = nil
        }

        if emitted.count > maxEmitted {
            let sorted = emitted.sorted { ($0.value.idx, $0.key) > ($1.value.idx, $1.key) }
            var kept: [String: Emitted] = Dictionary(minimumCapacity: maxEmitted + 1)
            for (key, entry) in sorted.prefix(maxEmitted) {
                kept[key] = entry
            }
            if let currentModel = state.model, !kept.values.contains(where: { $0.record.model == currentModel }) {
                if let modelEntry = sorted.first(where: { $0.value.record.model == currentModel }) {
                    kept[modelEntry.key] = modelEntry.value
                }
            }
            emitted = kept
        }

        var keptSteps = Set(emitted.values.compactMap { $0.idx >= 0 ? UInt64($0.idx) : nil })
        if let latestIdx = latest?.idx, latestIdx >= 0 { keptSteps.insert(UInt64(latestIdx)) }

        var neededGenIds = Set<Int64>()
        var newGenOfStep: [UInt64: Int64] = [:]
        for step in keptSteps {
            if let genIdx = generationOfStep[step] {
                newGenOfStep[step] = genIdx
                neededGenIds.insert(genIdx)
            }
        }
        generationOfStep = newGenOfStep

        if generations.count > maxGenerations {
            let topGenIds = generations.keys.sorted(by: >).prefix(maxGenerations)
            neededGenIds.formUnion(topGenIds)
            var keptGens: [Int64: AntigravityGeneration] = Dictionary(minimumCapacity: neededGenIds.count)
            for id in neededGenIds {
                if let gen = generations[id] { keptGens[id] = gen }
            }
            generations = keptGens
        }

        if executors.count > maxExecutors {
            let topExecIds = executors.keys.sorted(by: >).prefix(maxExecutors)
            var keptExecs: [Int64: AntigravityExecutor] = Dictionary(minimumCapacity: topExecIds.count)
            for id in topExecIds {
                if let exec = executors[id] { keptExecs[id] = exec }
            }
            executors = keptExecs
            executorsDirty = true
        }

        return true
    }

    mutating func consume(_ batch: AntigravityBatch, deduper: inout Deduper, emit: (ResponseUpsert) -> Void) {
        isUnsupported = batch.unsupported
        guard !batch.unsupported else { return }
        if let trajectory = batch.trajectory, !trajectoryApplied {
            trajectoryApplied = true
            apply(trajectory)
        }
        let hadPreviousEmitted = !emitted.isEmpty
        var modelsChanged = false
        for row in batch.generations {
            guard let value = row.value else { continue }
            guard case .line(let generation) = value else {
                noteInvalid(value)
                continue
            }
            let replaced = generations.updateValue(generation, forKey: row.idx) != nil
            if replaced {
                rebuildGenerationIndex()
            } else {
                for step in generation.stepIndices where generationOfStep[step].map({ row.idx < $0 }) ?? true {
                    generationOfStep[step] = row.idx
                }
            }
            modelsChanged = true
        }
        for row in batch.executors {
            guard let value = row.value else { continue }
            guard case .line(let executor) = value else {
                noteInvalid(value)
                continue
            }
            executors[row.idx] = executor
            executorsDirty = true
            modelsChanged = true
        }
        ensureExecutorIndex()
        var counted: Set<Int64> = []
        for row in batch.steps {
            guard let value = row.metadata else { continue }
            guard case .line(let metadata) = value else {
                if !malformedSteps.contains(row.idx) {
                    noteInvalid(value)
                    counted.insert(row.idx)
                }
                continue
            }
            step(row, metadata: metadata, deduper: &deduper, emit: emit)
        }
        malformedSteps.formUnion(counted)
        if modelsChanged && hadPreviousEmitted { resolveModels(emit: emit) }
        updateAgentModel()
        updatePhase()
    }

    /// A blob that does not decode counts as one malformed line.
    private mutating func noteInvalid<Value>(_ extraction: LineExtraction<Value>) {
        if case .malformed = extraction { state.malformedLines += 1 }
    }

    private mutating func apply(_ extraction: LineExtraction<AntigravityTrajectory>) {
        guard case .line(let trajectory) = extraction else {
            noteInvalid(extraction)
            return
        }
        createdMs = trajectory.createdMs
        state.project = trajectory.project
        state.cwdPath = trajectory.cwdPath
        state.isSubagent = trajectory.isSubagent
        state.thread = SessionThread(id: conversationId, parentId: trajectory.parentConversationId, createdMs: createdMs ?? 0)
        if let createdMs { state.noteLine(at: createdMs) }
    }

    private mutating func step(
        _ row: AntigravityStepRow,
        metadata: AntigravityStepMetadata,
        deduper: inout Deduper,
        emit: (ResponseUpsert) -> Void
    ) {
        if let createdMs, let created = metadata.createdMs, created < createdMs - Self.copyToleranceMs { return }
        let times = metadata.timestamps
        for time in times { state.noteLine(at: time) }
        if latest.map({ row.idx >= $0.idx }) ?? true {
            latest = LatestStep(idx: row.idx, stepType: row.stepType, status: row.status, metadata: metadata)
        }
        guard row.stepType == AntigravityStep.plannerResponse, !AntigravityStep.isOpen(row.status),
              let usage = metadata.usage, usage.hasTokens else { return }
        let key = usage.key ?? "antigravity:\(conversationId):\(row.idx)"
        guard !deduper.isOwnedByOtherFile(key, for: fileID) else { return }
        var startMs = metadata.createdMs
        let endMs: Int64
        if let end = metadata.finishedGeneratingMs ?? metadata.lastCompletedChunkMs ?? metadata.completedMs {
            endMs = end
        } else {
            guard let latestTime = times.max() else { return }
            endMs = latestTime
            startMs = nil
        }
        if AntigravityStep.failedStatuses.contains(row.status) { startMs = nil }
        let claim = deduper.claim(key, for: fileID)
        let (resolvedModel, resolvedModes) = modelAndModes(forStep: row.idx, usage: usage)
        let gen = generation(ofStep: row.idx)
        let firstMs = Self.resolveFirstMs(startMs: startMs, endMs: endMs, viewableMs: metadata.viewableMs, genTtftMs: gen?.ttftMs)
        let record = ResponseRecord(
            key: key, source: .antigravity, agentId: agentId, model: resolvedModel, startMs: startMs,
            endMs: endMs, usage: usage.tokens, isFinal: true, modes: resolvedModes, firstMs: firstMs
        )
        let previous = emitted[key]
        emitted[key] = Emitted(idx: row.idx, usage: usage, record: record)
        if previous?.record != record { emit(ResponseUpsert(record: record, isCompletion: claim == .new)) }
    }

    private static func resolveFirstMs(startMs: Int64?, endMs: Int64, viewableMs: Int64?, genTtftMs: Int64?) -> Int64? {
        guard let startMs, endMs >= startMs else { return nil }
        if let ttft = genTtftMs, ttft >= 0, ttft <= 600_000 {
            return min(endMs, startMs + ttft)
        }
        if let viewableMs, viewableMs >= startMs, viewableMs <= endMs, viewableMs - startMs <= 600_000 {
            return viewableMs
        }
        return nil
    }

    /// Resolves both model and execution modes in one lookup, avoiding `executor(coveringStep:)` when the step's
    /// generation already specifies both model and effort label.
    private func modelAndModes(forStep idx: Int64, usage: AntigravityUsage) -> (String?, ExecutionModes) {
        let gen = generation(ofStep: idx)
        let hasModel = gen?.model != nil
        let hasLabelEffort = gen?.label.flatMap(AntigravityEffort.word(ofLabel:)) != nil
        let exec = (hasModel && hasLabelEffort) ? nil : executor(coveringStep: idx)
        let model = gen?.model ?? exec?.model
        let modes = AntigravityEffort.modes(generation: gen, executor: exec, usage: usage)
        return (model, modes)
    }

    /// The lowest generation listing the step.
    private func generation(ofStep idx: Int64) -> AntigravityGeneration? {
        guard idx >= 0 else { return nil }
        return generationOfStep[UInt64(idx)].flatMap { generations[$0] }
    }

    /// Rebuilds the sorted executor index and termination watermark when `executors` changed.
    private mutating func ensureExecutorIndex() {
        guard executorsDirty else { return }
        executorsDirty = false
        var list: [SortedExecutor] = []
        list.reserveCapacity(executors.count)
        var maxTerminated: Int64?
        for (executorIdx, executor) in executors {
            list.append(SortedExecutor(lastStepIdx: executor.lastStepIdx, idx: executorIdx, executor: executor))
            if executor.terminationReason != 0 {
                maxTerminated = max(maxTerminated ?? executor.lastStepIdx, executor.lastStepIdx)
            }
        }
        list.sort { ($0.lastStepIdx, $0.idx) < ($1.lastStepIdx, $1.idx) }
        sortedExecutors = list
        maxTerminatedLastStepIdx = maxTerminated
    }

    /// The executor run with the smallest `last_step_idx >=` the step (ties: lowest idx), via binary search.
    private func executor(coveringStep idx: Int64) -> AntigravityExecutor? {
        guard !sortedExecutors.isEmpty else { return nil }
        var lo = 0
        var hi = sortedExecutors.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if sortedExecutors[mid].lastStepIdx < idx {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo < sortedExecutors.count ? sortedExecutors[lo].executor : nil
    }

    private mutating func rebuildGenerationIndex() {
        generationOfStep = [:]
        for (idx, generation) in generations {
            for step in generation.stepIndices where generationOfStep[step].map({ idx < $0 }) ?? true {
                generationOfStep[step] = idx
            }
        }
    }

    /// A later read may name the model or the effort of an earlier response: the response is updated (METRICS 4.4).
    private mutating func resolveModels(emit: (ResponseUpsert) -> Void) {
        ensureExecutorIndex()
        for (key, entry) in emitted.sorted(by: { ($0.value.idx, $0.key) < ($1.value.idx, $1.key) }) {
            let (model, modes) = modelAndModes(forStep: entry.idx, usage: entry.usage)
            guard model != entry.record.model || modes != entry.record.modes else { continue }
            var record = entry.record
            record.model = model
            record.modes = modes
            emitted[key] = Emitted(idx: entry.idx, usage: entry.usage, record: record)
            emit(ResponseUpsert(record: record, isCompletion: false))
        }
    }

    /// The model of the response with the highest idx that has one, and the facts of the response with the highest idx.
    private mutating func updateAgentModel() {
        var best: (idx: Int64, model: String)?
        var latest: Emitted?
        for entry in emitted.values {
            if entry.idx > latest?.idx ?? .min { latest = entry }
            guard let model = entry.record.model else { continue }
            if let current = best, current.idx > entry.idx || (current.idx == entry.idx && current.model <= model) { continue }
            best = (entry.idx, model)
        }
        state.model = best?.model
        state.modes = latest?.record.modes ?? .empty
        if let latestRecord = latest?.record, let ttft = latestRecord.ttftMs {
            state.latestTtftMs = ttft
        }
        if let newestGen = generations.max(by: { $0.key < $1.key })?.value,
           newestGen.contextUsedTokens != nil || newestGen.contextMaxTokens != nil || newestGen.contextBreakdown != nil {
            let fallbackUsed = latest?.record.usage.input ?? 0
            let used = newestGen.contextUsedTokens ?? newestGen.contextBreakdown?.totalTokens ?? fallbackUsed
            let maxTokens = newestGen.contextMaxTokens ?? state.context?.maxTokens
            let breakdown = newestGen.contextBreakdown ?? state.context?.breakdown
            state.context = ContextSnapshot(
                usedTokens: used,
                maxTokens: maxTokens,
                breakdown: breakdown,
                updatedAtMs: latest?.record.endMs ?? state.lastLineMs
            )
        } else if let latestInput = latest?.record.usage.input, latestInput > 0 {
            if var existing = state.context {
                existing.usedTokens = latestInput
                existing.updatedAtMs = latest?.record.endMs ?? state.lastLineMs
                state.context = existing
            } else {
                state.context = ContextSnapshot(usedTokens: latestInput, updatedAtMs: latest?.record.endMs ?? state.lastLineMs)
            }
        }
    }

    /// METRICS 4.8 Phase: a function of the latest step and the executor rows.
    private mutating func updatePhase() {
        let at = state.lastLineMs ?? 0
        guard let latest else {
            state.setPhase(.idle, at: at)
            return
        }
        if let maxTerm = maxTerminatedLastStepIdx, maxTerm >= latest.idx {
            state.setPhase(.idle, at: at)
            return
        }
        let open = AntigravityStep.isOpen(latest.status)
        switch latest.stepType {
        case AntigravityStep.plannerResponse:
            if open {
                state.setPhase(.generating, at: at, inFlightStartMs: latest.metadata.createdMs)
            } else {
                state.setPhase(.idle, at: at)
            }
        case AntigravityStep.userInput:
            if AntigravityStep.failedStatuses.contains(latest.status) {
                state.setPhase(.idle, at: at)
            } else {
                state.setPhase(.generating, at: at, inFlightStartMs: latest.metadata.createdMs)
            }
        default:
            if open {
                state.setPhase(.tools, at: at)
            } else if latest.status == AntigravityStep.done {
                state.setPhase(.generating, at: at, inFlightStartMs: latest.metadata.completedMs ?? latest.metadata.createdMs)
            } else {
                state.setPhase(.idle, at: at)
            }
        }
    }
}
