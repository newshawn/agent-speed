@testable import AgentSpeed
import AgentSpeedCore
import AgentSpeedOrbModel
import AppKit

/// Helpers for feeding traffic readouts onto an `OrbPreviewStage` in tests.
@MainActor
enum TrafficOrbPreviews {
    /// How long a still settles before it is taken.
    static let settle: TimeInterval = 2.4

    /// Shows the readout in steady state (faded in long ago, quiet `quietIn` seconds from the stage's time).
    static func show(_ stage: OrbPreviewStage, rx: Double, tx: Double, bits: Bool = false, quietIn: TimeInterval = 60) {
        show(stage, .traffic(rx: TrafficFormat.rateParts(rx, bits: bits), tx: TrafficFormat.rateParts(tx, bits: bits)),
             format: .traffic(bits: bits), quietIn: quietIn)
    }

    /// Shows `content` in steady state: faded in long ago, quiet `quietIn` seconds after the still is taken.
    static func show(_ stage: OrbPreviewStage, _ content: OrbLineContent, format: OrbLineFormat, quietIn: TimeInterval = 60,
                     thinking: OrbThinkingLine = OrbThinkingLine()) {
        stage.feed.lines = OrbLines(format: format,
                                    reading: OrbLineReading(content: content, shownAt: -.infinity, quietAt: stage.time + settle + quietIn,
                                                            thinking: thinking))
    }
}
