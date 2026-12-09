import Foundation

/// Today's totals, average and per-second measured history (METRICS 6.6).
struct DayLedger: Sendable {
    /// Covers the longest local day (25 hours on a DST change).
    static let capacitySeconds = 25 * 3600
    /// Per-block peak cache granularity (matches `SourceSeconds.blockSeconds`), reducing peak recomputation from
    /// 90,000 buckets to the dirty 256-second blocks plus a 352-block merge.
    static let blockSeconds = SourceSeconds.blockSeconds
    private static let blockCount = (capacitySeconds + blockSeconds - 1) / blockSeconds

    private struct BlockPeak: Sendable {
        var output: Double = 0
        var outputIndex: Int = -1
        var total: Double = 0
    }

    let dayStartMs: Int64
    private let firstSecond: Int64
    private(set) var totals = TokenTotals()
    private(set) var bySource: [SourceKind: TokenTotals] = [:]
    /// Today's unfinalized responses (METRICS 6.6).
    private(set) var unfinalized = 0
    /// Today's cost (METRICS 9.6), in total, per source and per source and model.
    private(set) var cost = CostTally()
    private(set) var costBySource: [SourceKind: CostTally] = [:]
    private(set) var costByModel: [SourceKind: [String: CostTally]] = [:]
    /// Today's prompt cache savings in micro-USD.
    private(set) var cacheSavingsMicroUsd: Int64 = 0
    /// Today's measured TTFT accumulator (ms).
    private var ttftSumMs: Int64 = 0
    private var ttftCount: Int = 0
    /// Requests of today's responses without a known cost, per source and fact (METRICS 9.10 *Live*).
    private(set) var unpricedFacts: [SourceKind: [UnpricedFactKey: Int]] = [:]
    /// Today's totals and cost per (host, source) cell (DESIGN 13).
    private(set) var cells: [HostSource: CellDay] = [:]
    private var validOutput = 0
    private var validDurationMs: Int64 = 0
    private var outputBuckets: [Double]
    private var totalBuckets: [Double]
    private var blockPeaks: [BlockPeak]
    private var dirtyBlocks: [UInt64]
    private var hasDirtyBlocks = false
    private var cachedPeak: MeasuredPeak?
    private var sourceSeconds: SourceSeconds

    struct MeasuredPeak: Equatable, Sendable {
        var output: Double = 0
        var outputAtMs: Int64?
        var total: Double = 0
    }

    init(dayStartMs: Int64) {
        self.dayStartMs = dayStartMs
        firstSecond = ResponseTiming.second(of: dayStartMs)
        outputBuckets = Array(repeating: 0, count: Self.capacitySeconds)
        totalBuckets = Array(repeating: 0, count: Self.capacitySeconds)
        blockPeaks = Array(repeating: BlockPeak(), count: Self.blockCount)
        dirtyBlocks = Array(repeating: 0, count: (Self.blockCount + 63) / 64)
        sourceSeconds = SourceSeconds(firstSecond: firstSecond, capacity: Self.capacitySeconds)
    }

    func contains(_ record: ResponseRecord) -> Bool { record.endMs >= dayStartMs }

    /// Output tok/s over today's valid responses, nil when there are none.
    var average: Double? {
        guard validDurationMs > 0 else { return nil }
        return Double(validOutput) / (Double(validDurationMs) / 1000)
    }

    /// Mean time-to-first-token (ms) over today's responses that reported `firstMs`.
    var averageTtftMs: Int64? {
        guard ttftCount > 0, ttftSumMs >= 0 else { return nil }
        return ttftSumMs / Int64(ttftCount)
    }

    /// Replaces the contribution of `old` (if any) with `new` (if any).
    mutating func replace(_ old: ResponseRecord?, with new: ResponseRecord?) {
        if let old { apply(old, sign: -1) }
        if let new { apply(new, sign: 1) }
    }

    private mutating func apply(_ record: ResponseRecord, sign: Int) {
        guard contains(record) else { return }
        totals.add(record.usage, sign: sign, requestCount: record.requestCount)
        bySource[record.source, default: TokenTotals()].add(record.usage, sign: sign, requestCount: record.requestCount)
        if !record.isFinal { unfinalized += sign * record.requestCount }
        let cell = HostSource(host: record.host, source: record.source)
        cells[cell, default: CellDay()].apply(record, sign: sign)
        if cells[cell]?.isEmpty == true { cells[cell] = nil }
        cost.add(record.costMicroUsd, sign: sign, requestCount: record.requestCount)
        if let saved = record.cacheSavingsMicroUsd {
            cacheSavingsMicroUsd = max(0, cacheSavingsMicroUsd + Int64(sign) * saved)
        }
        if record.isFinal, let ttft = record.ttftMs {
            ttftSumMs = max(0, ttftSumMs + Int64(sign) * ttft)
            ttftCount = max(0, ttftCount + sign)
        }
        costBySource[record.source, default: CostTally()].add(record.costMicroUsd, sign: sign, requestCount: record.requestCount)
        let model = record.model ?? ""
        costByModel[record.source, default: [:]][model, default: CostTally()].add(record.costMicroUsd, sign: sign, requestCount: record.requestCount)
        if record.costMicroUsd == nil {
            let fact = UnpricedFactKey(model: record.model, provider: record.provider, fast: record.fast,
                                       noDate: !DayLabeler.hasDay(record.endMs))
            let count = (unpricedFacts[record.source]?[fact] ?? 0) + sign * record.requestCount
            unpricedFacts[record.source, default: [:]][fact] = count == 0 ? nil : count
        }
        guard record.isFinal, let timed = TimedResponse(record) else { return }
        validOutput = validOutput.saturatingAdd(sign * record.usage.output)
        validDurationMs += Int64(sign) * timed.durationMs
        let lastSecond = firstSecond + Int64(Self.capacitySeconds) - 1
        let factor = Double(sign)
        let base = firstSecond
        var minIndex = Self.capacitySeconds
        var maxIndex = -1
        outputBuckets.withUnsafeMutableBufferPointer { outputs in
            totalBuckets.withUnsafeMutableBufferPointer { totals in
                timed.distribute(firstSecond: base, lastSecond: lastSecond) { second, output, total in
                    let index = Int(second - base)
                    outputs[index] = max(0, outputs[index] + factor * output)
                    totals[index] = max(0, totals[index] + factor * total)
                    if index < minIndex { minIndex = index }
                    if index > maxIndex { maxIndex = index }
                }
            }
        }
        if minIndex <= maxIndex {
            let firstBlock = minIndex / Self.blockSeconds
            let lastBlock = min(maxIndex + 2, Self.capacitySeconds - 1) / Self.blockSeconds
            for block in firstBlock...lastBlock {
                dirtyBlocks[block >> 6] |= 1 << UInt64(block & 63)
            }
            hasDirtyBlocks = true
            cachedPeak = nil
        }
        sourceSeconds.apply(timed, cell: cell, sign: sign)
    }

    /// Maximum 3-bucket trailing average of the measured one-second buckets.
    /// Strict `>` in ascending index/block order preserves the earliest `outputAtMs` on ties.
    mutating func measuredPeak() -> MeasuredPeak {
        if let cachedPeak { return cachedPeak }
        if hasDirtyBlocks {
            outputBuckets.withUnsafeBufferPointer { outputs in
                totalBuckets.withUnsafeBufferPointer { totals in
                    for word in dirtyBlocks.indices {
                        var bits = dirtyBlocks[word]
                        while bits != 0 {
                            let block = (word << 6) + bits.trailingZeroBitCount
                            bits &= bits - 1
                            blockPeaks[block] = Self.computeBlockPeak(block, outputs: outputs, totals: totals)
                        }
                        dirtyBlocks[word] = 0
                    }
                }
            }
            hasDirtyBlocks = false
        }
        var peak = MeasuredPeak()
        for block in blockPeaks {
            if block.output > peak.output {
                peak.output = block.output
                peak.outputAtMs = (firstSecond + Int64(block.outputIndex) + 1) * 1000
            }
            if block.total > peak.total { peak.total = block.total }
        }
        cachedPeak = peak
        return peak
    }

    private static func computeBlockPeak(
        _ block: Int,
        outputs: UnsafeBufferPointer<Double>,
        totals: UnsafeBufferPointer<Double>
    ) -> BlockPeak {
        let first = block * blockSeconds
        let last = min(first + blockSeconds, capacitySeconds) - 1
        var prevOutputs = (first >= 2 ? outputs[first - 2] : 0.0, first >= 1 ? outputs[first - 1] : 0.0)
        var prevTotals = (first >= 2 ? totals[first - 2] : 0.0, first >= 1 ? totals[first - 1] : 0.0)
        var best = BlockPeak()
        for index in first...last {
            let output = outputs[index]
            let total = totals[index]
            let outputAverage = (prevOutputs.0 + prevOutputs.1 + output) / 3
            let totalAverage = (prevTotals.0 + prevTotals.1 + total) / 3
            if outputAverage > best.output {
                best.output = outputAverage
                best.outputIndex = index
            }
            if totalAverage > best.total { best.total = totalAverage }
            prevOutputs = (prevOutputs.1, output)
            prevTotals = (prevTotals.1, total)
        }
        return best
    }

    /// Maximum 3-bucket trailing average of today's measured output summed over the cells of `key` (METRICS 6.8).
    mutating func measuredPeakOutput(for key: SubsetKey) -> Double {
        sourceSeconds.measuredPeak(for: key)
    }

    /// The same for `set` on every host.
    mutating func measuredPeakOutput(for set: SourceSet) -> Double {
        sourceSeconds.measuredPeak(for: SubsetKey(set))
    }

    /// Sources that have per-second buckets today.
    var sourcesWithBuckets: SourceSet { sourceSeconds.allocated }

    /// Subset peaks computed rather than answered from the cache, and the blocks they scanned (tests).
    var subsetPeakScans: Int { sourceSeconds.peakScans }
    var subsetScannedBlocks: Int { sourceSeconds.scannedBlocks }
}
