import Foundation

/// The requests of QUOTAS 9.2–9.9, each with only the headers its section lists plus `User-Agent`
/// (`AgentSpeed/<version> (macOS)`; WorkBuddy sends the browser's own).
public enum QuotaRequests {
    static let json = "application/json"

    public enum ZaiRegion: String, CaseIterable, Sendable {
        case global
        case bigmodelCn = "bigmodel-cn"

        public var host: String { self == .global ? QuotaHosts.zai : QuotaHosts.bigmodel }
    }

    static func grokBilling(token: String, userAgent: String) -> QuotaHTTPRequest {
        QuotaHTTPRequest(.get, URL(string: "https://\(QuotaHosts.grok)/v1/billing?format=credits")!, headers: [
            QuotaHeader("Accept", json), QuotaHeader("Authorization", "Bearer \(token)"),
            QuotaHeader("x-xai-token-auth", "xai-grok-cli"), QuotaHeader("User-Agent", userAgent),
        ])
    }

    static func kimiUsages(token: String, userAgent: String) -> QuotaHTTPRequest {
        QuotaHTTPRequest(.get, URL(string: "https://\(QuotaHosts.kimi)/coding/v1/usages")!, headers: [
            QuotaHeader("Accept", json), QuotaHeader("Authorization", "Bearer \(token)"), QuotaHeader("User-Agent", userAgent),
        ])
    }

    static func droidLimits(key: String, userAgent: String) -> QuotaHTTPRequest {
        QuotaHTTPRequest(.get, URL(string: "https://\(QuotaHosts.factory)/api/billing/limits")!, headers: [
            QuotaHeader("Accept", json), QuotaHeader("Authorization", "Bearer \(key)"), QuotaHeader("User-Agent", userAgent),
        ])
    }

    static func zaiLimits(key: String, region: ZaiRegion, userAgent: String) -> QuotaHTTPRequest {
        QuotaHTTPRequest(.get, URL(string: "https://\(region.host)/api/monitor/usage/quota/limit")!, headers: [
            QuotaHeader("Authorization", "Bearer \(key)"), QuotaHeader("User-Agent", userAgent),
        ])
    }

    /// `site` is `qoder.com` or `qoder.com.cn`, where the cookies came from.
    static func qoderCredits(cookie: String, site: String, userAgent: String) -> QuotaHTTPRequest? {
        guard site == QuotaHosts.qoder || site == QuotaHosts.qoderCn else { return nil }
        return QuotaHTTPRequest(.get, URL(string: "https://\(site)/api/v2/me/usages/big_model_credits")!, headers: [
            QuotaHeader("Cookie", cookie), QuotaHeader("Origin", "https://\(site)"), QuotaHeader("Referer", "https://\(site)/"),
            QuotaHeader("Accept", json), QuotaHeader("User-Agent", userAgent),
        ])
    }

    /// The browser's user agent: the server ties the session to it.
    static func workBuddySummary(cookie: String, browserUserAgent: String) -> QuotaHTTPRequest {
        QuotaHTTPRequest(.post, URL(string: "https://\(QuotaHosts.workbuddy)/billing/meter/get-user-resource-summary")!,
                         headers: [QuotaHeader("Content-Type", json), QuotaHeader("Cookie", cookie),
                                   QuotaHeader("User-Agent", browserUserAgent)],
                         body: Data("{}".utf8))
    }
}
