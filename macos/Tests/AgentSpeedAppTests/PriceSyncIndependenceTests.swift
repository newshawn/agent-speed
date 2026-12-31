@testable import AgentSpeed
import AgentSpeedCore
import Foundation
import Testing

@Suite("Price table sync independence")
@MainActor
struct PriceSyncIndependenceTests {
    private struct StubTransport: HTTPTransport {
        let response: HTTPFetchResponse

        func get(_ request: HTTPFetchRequest) async throws -> HTTPFetchResponse {
            response
        }
    }

    @Test func bundledTablePricesGpt63Astra() {
        let table = PriceBook.bundled
        let usage = TokenUsage(input: 1_000_000, cachedInput: 0, cacheWriteInput: 0, output: 1_000_000)
        let cost = table.cost(model: "gpt-6.3-astra", provider: "openai", usage: usage, endMs: nil, fast: false)
        #expect(table.version >= 20)
        #expect(cost == 48_000_000)
    }

    @Test func bundledTableResolvesGemini4HeliumToGeminiHelium() {
        let table = PriceBook.bundled
        let usage = TokenUsage(input: 1_000_000, cachedInput: 0, cacheWriteInput: 0, output: 1_000_000)
        for model in ["gemini-4-helium", "gemini-4-helium-tiered-xhigh", "Gemini 4 Helium", "Gemini 4 Helium (High)"] {
            #expect(table.reportModelId(model: model, provider: nil) == "gemini-helium", "\(model)")
            #expect(table.cost(model: model, provider: nil, usage: usage, endMs: nil, fast: false) == 9_000_000, "\(model)")
        }
        #expect(table.reportModelId(model: "gemini-4-helium-private", provider: nil) == "unknown")
        #expect(table.cost(model: "gemini-4-helium-private", provider: nil, usage: usage, endMs: nil, fast: false) == nil)
    }

    @Test func priceSyncRemainsAvailableWhileGlobalNetworkIsOff() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("price-sync-indep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let suite = "price-sync-indep-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        #expect(!settings.networkEnabled, "global network remains off by default")
        #expect(settings.syncPrices, "static price-table sync remains enabled by default")

        let controller = PriceSyncController(
            book: PriceBook(),
            userAgent: "AgentSpeed/tests",
            appDataDirectory: folder,
            transport: StubTransport(response: HTTPFetchResponse(status: 304))
        )
        controller.update(autoSync: settings.syncPrices)
        #expect(controller.canCheck)

        controller.update(autoSync: false)
        #expect(controller.canCheck, "manual check remains available even when daily auto-sync is off")
        controller.checkNow()
        for _ in 0..<50 where controller.isSyncing {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.checkState == .finished(.upToDate))
    }
}
