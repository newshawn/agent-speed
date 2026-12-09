import Foundation
import Testing
@testable import AgentSpeedOrbModel

@Suite("Telemetry board style")
struct BoardTelemetryStyleTests {
    @Test func encodesAndDecodesTelemetryStyle() throws {
        let doc = BoardsDocument(boards: [BoardConfig(id: "T1", style: .telemetry, size: .medium, sources: .all)])
        let data = try JSONEncoder().encode(doc)
        let decoded = try #require(BoardsDocument(data: data))
        #expect(decoded.boards.count == 1)
        #expect(decoded.boards[0].style == .telemetry)
        #expect(decoded.boards[0].style.cornerRadius == 24)
    }

    @Test func buildsGeometryAndEffectsPresetWithoutError() {
        for size in BoardSize.allCases {
            let geom = BoardGeometry(.telemetry, size, readouts: .all)
            #expect(geom.side == size.side)
            #expect(geom.rankingHeight > 0)
        }
        let preset = BoardEffectsPreset.of(.telemetry)
        #expect(preset.style == .telemetry)
        #expect(!preset.lightning)
    }
}
