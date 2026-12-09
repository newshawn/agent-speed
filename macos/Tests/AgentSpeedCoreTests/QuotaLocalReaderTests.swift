import Foundation
import Testing
@testable import AgentSpeedCore

/// Sign-in files and Grok's log tail (QUOTAS 9.2, 9.5–9.7).
struct QuotaLocalReaderTests {
    @Test func signInFiles() throws {
        let home = try TempDirectory()
        #expect(QuotaCredentials.kimi(home: home.url, environment: [:]) == nil)
        try home.write(".kimi/credentials/kimi-code.json", #"{"access_token":"legacy","expires_at":1900000000123}"#)
        #expect(QuotaCredentials.kimi(home: home.url, environment: [:])?.value == "legacy")
        #expect(QuotaCredentials.kimi(home: home.url, environment: [:])?.expiresAtMs == 1_900_000_000_123)
        try home.write(".kimi-code/credentials/kimi-code.json", #"{"refresh_token":"r","access_token":"current","expires_at":1900000000}"#)
        #expect(QuotaCredentials.kimi(home: home.url, environment: [:])?.value == "current")
        try home.write("custom/credentials/kimi-code.json", #"{"access_token":"custom"}"#)
        #expect(QuotaCredentials.kimi(home: home.url, environment: ["KIMI_CODE_HOME": home.file("custom").path])?.value == "custom")

        try home.write(".grok/auth.json", #"{"https://a":{"access_token":"acc","expires_at":"2026-11-10T19:27:00Z"},"https://b":{"key":"k2"}}"#)
        let grok = try #require(QuotaCredentials.grok(home: home.url, environment: [:]))
        #expect(grok.value == "acc")
        #expect(grok.isExpired(nowMs: 1_794_338_773_000, marginMs: 60_000))
        #expect(!grok.isExpired(nowMs: 1_794_338_700_000, marginMs: 60_000))
        try home.write(".grok/auth.json", #"[1]"#)
        #expect(QuotaCredentials.grok(home: home.url, environment: [:]) == nil)
        #expect(QuotaCredentials.droid(home: home.url, environment: [:]) == nil)
    }

    @Test func grokLogTailSkipsACutFirstLine() throws {
        let home = try TempDirectory()
        let config = #"{"ts":"2026-11-10T12:00:00Z","msg":"billing: fetched credits config","ctx":{"config":{"creditUsagePercent":33}}}"#
        let filler = String(repeating: "x", count: 1024)
        var text = ""
        for _ in 0..<(GrokLogReader.tailBytes / 1025 + 8) { text += #"{"msg":"\#(filler)"}"# + "\n" }
        text += config + "\n"
        let file = try home.write(".grok/logs/unified.jsonl", text)
        let size = try #require(FileStat.stat(file.path)?.size)
        let lines = try #require(GrokLogReader.tailLines(file, size: size))
        #expect(lines.last == Data(config.utf8))
        #expect(lines.allSatisfy { (try? JSONParser.parse($0)) != nil })
        var reader = GrokLogReader(file: file)
        let first = reader.refresh()
        #expect(first)
        #expect(reader.snapshot?.windows.first?.usedPercent == 33)
        let again = reader.refresh()
        #expect(!again)
        #expect(GrokLogReader.defaultFile(home: home.url, environment: ["GROK_HOME": "/x"]).path == "/x/logs/unified.jsonl")
    }

    @Test func estimatorSanitizesLegacyAntigravityAndGeminiRecords() throws {
        let install = "install-test-id"
        let agyAccount = QuotaAccounts.pairKey(salt: QuotaAccounts.salt, install: install, machine: "local", source: "antigravity")
        let codexAccount = "codex-acct-1234"
        let json = """
        {
          "version": \(QuotaEstimateConstants.storeVersion),
          "observations": [
            {"account":"\(agyAccount)","source":"antigravity","kind":"fiveHour","name":"Gemini","minutes":300,"t":1000,"tLo":1000,"p":20,"R":2000,"plan":null,"tier":null},
            {"account":"gem-acct","source":"gemini","kind":"other","name":"Pro","minutes":1440,"t":1000,"tLo":1000,"p":10,"R":2000,"plan":null,"tier":null},
            {"account":"\(codexAccount)","source":"codex","kind":"sevenDay","name":null,"minutes":10080,"t":1000,"tLo":1000,"p":40,"R":2000,"plan":"pro","tier":null}
          ],
          "instances": [
            {"class":["account","\(agyAccount)","fiveHour:Gemini:300"],"account":"\(agyAccount)","R":2000,"lo":1,"hi":2,"pMax":50,"tLast":1000},
            {"class":["account","gem-acct","other:Pro:1440"],"account":"gem-acct","R":2000,"lo":1,"hi":2,"pMax":50,"tLast":1000},
            {"class":["plan","openai/pro",null,"sevenDay::10080"],"account":"\(codexAccount)","R":2000,"lo":1,"hi":2,"pMax":50,"tLast":1000}
          ],
          "keys": [
            {"source":"gemini","at":1000,"key":"gem-acct","plan":null,"tier":null},
            {"source":"codex","at":1000,"key":"\(codexAccount)","plan":"pro","tier":null}
          ]
        }
        """
        let store = try #require(QuotaEstimateStore.decode(Data(json.utf8)))
        let cleaned = QuotaEstimator.sanitized(store, install: install)
        #expect(cleaned.observations.map(\.source) == ["codex"])
        #expect(cleaned.instances.map(\.account) == [codexAccount])
        #expect(cleaned.keys.map(\.source) == ["codex"])
    }

    @Test func devinLaunchFolders() {
        let taipei = TimeZone(identifier: "Asia/Taipei")!
        #expect(DevinPlan.launchMs("20261111T032000", timeZone: taipei) == 1_794_338_400_000)
        #expect(DevinPlan.launchMs("2026111T032000", timeZone: taipei) == nil)
        #expect(DevinPlan.launchMs("20261311T032000", timeZone: taipei) == nil)
        #expect(DevinPlan.launchMs("main.log", timeZone: taipei) == nil)
    }

    @Test func vendorTimes() {
        #expect(VendorValue.timeMs(.string("2026-11-10T22:00:00")) == 1_794_348_000_000)
        #expect(VendorValue.timeMs(.string("2026-11-10")) == 1_794_268_800_000)
        #expect(VendorValue.timeMs(.string("1794800000")) == 1_794_800_000_000)
        #expect(VendorValue.timeMs(.number(JSONLiteral("1794800000000"))) == 1_794_800_000_000)
        #expect(VendorValue.timeMs(.string("soon")) == nil)
        #expect(VendorValue.timeMs(.bool(true)) == nil)
        #expect(VendorValue.number(.string(" 2.5 ")) == 2.5)
        #expect(VendorValue.number(.bool(true)) == nil)
    }
}
