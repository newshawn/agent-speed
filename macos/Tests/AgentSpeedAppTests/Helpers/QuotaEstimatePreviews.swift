import AgentSpeedCore
import Foundation

/// Sample quota estimate build for report preview tests (REPORTING-EXTENSIONS 11.2).
@MainActor
enum QuotaEstimatePreviews {
    /// A Claude Max account and a Codex Pro account over a closed week and the current one, through the real
    /// estimator: spend every 20 (30) minutes, the vendor's integer percent every 2 hours (after each response), caps of
    /// $5,742 and $397. For the report previews (REPORTING-EXTENSIONS 11.2).
    static func demoBuild(now: Int64) -> QuotaEstimateBuild {
        let minute: Int64 = 60_000, day: Int64 = 86_400_000, week = 7 * day
        let salt = QuotaAccounts.salt
        let at = now / minute * minute
        var inputs = QuotaEstimateInputs()
        inputs.priceVersion = 1
        inputs.claudeProfiles = [QuotaClaudeProfile(at: at - 9 * day, organization: "demo-org", account: "demo-user",
                                                    organizationType: "claude_max", tier: "default_claude_max_20x",
                                                    salt: salt)]
        for reset in [at - day + 17 * minute, at + 6 * day + 17 * minute] {
            var used = 0.0, step = 0
            var t = reset - week + 30 * minute
            while t < min(reset, now - 2 * minute) {
                inputs.spend.append(QuotaEstimateSpend(source: "claudeCode", model: "claude-opus-5-5", startMs: t - minute,
                                                       endMs: t, costMicroUsd: 8_000_000, tokens: 40_000))
                used += 8_000_000
                if step % 6 == 0 {
                    let percent = (100 * used / 5_742_000_000).rounded(.down)
                    inputs.snapshots.append(QuotaEstimateSnapshot(source: "claudeCode", observedMs: t + 30_000, windows: [
                        QuotaWindow(kind: .sevenDay, usedPercent: percent, resetsAtMs: reset)]))
                }
                step += 1
                t += 20 * minute
            }
        }
        for reset in [at - 3 * day + 41 * minute, at + 4 * day + 41 * minute] {
            var used = 0.0
            var t = reset - week + 45 * minute
            while t < min(reset, now - 2 * minute) {
                inputs.spend.append(QuotaEstimateSpend(source: "codex", model: "gpt-5.5", startMs: t - 40_000, endMs: t,
                                                       costMicroUsd: 950_000, tokens: 30_000, file: "/demo/rollout.jsonl"))
                used += 950_000
                inputs.codexLines.append(QuotaCodexLine(file: "/demo/rollout.jsonl", ts: t + 1_500, windows: [
                    QuotaWindow(kind: .sevenDay, usedPercent: (100 * used / 397_000_000).rounded(.down), resetsAtMs: reset)],
                    plan: "pro"))
                t += 30 * minute
            }
        }
        inputs.codexKeys = [QuotaKeyEntry(at: at - 9 * day, key: QuotaAccounts.key(salt: salt, vendor: "codex", id: "demo"))]
        return QuotaEstimateBuild(inputs, salt: salt, install: "demo", nowMs: now)
    }
}
