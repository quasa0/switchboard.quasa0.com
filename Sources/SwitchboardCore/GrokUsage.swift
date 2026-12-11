import Foundation

/// Reads Grok subscription credit usage from Grok Build's own chat proxy, the service its `/usage`
/// command uses. The request is a fixed read-only GET with the saved login's bearer token. It sends no
/// model prompt. Grok owns token refresh; an expired saved login is reported, never silently refreshed.
public struct GrokUsageClient: Sendable {
    static let host = "cli-chat-proxy.grok.com"
    private let http: ProviderHTTP

    public init(http: ProviderHTTP = .live) { self.http = http }

    public func fetch(credential: ProviderCredential, now: Date = Date()) async throws -> UsageSnapshot {
        let entry = try GrokLiveLogin.entry(of: credential)
        if entry.isTeamSeat {
            throw SwitchboardError.message("This Grok login is a team seat. Team seats have no personal usage to read.")
        }
        if entry.isExpired(at: now) {
            throw SwitchboardError.message("This saved Grok login expired. Switch to this account and open Grok Build once to renew it.")
        }
        let billing = try Self.request(path: "/v1/billing", query: [URLQueryItem(name: "format", value: "credits")], token: entry.key)
        let (data, response) = try await http.perform(billing, host: Self.host)
        guard response.statusCode == 200 else { throw Self.failure(status: response.statusCode) }
        // The plan name is a separate, optional read. Its failure never hides usage.
        var settings: Data?
        if let request = try? Self.request(path: "/v1/settings", query: [], token: entry.key),
           let (body, reply) = try? await http.perform(request, host: Self.host), reply.statusCode == 200 {
            settings = body
        }
        try Task.checkCancellation()
        return try Self.parse(billing: data, settings: settings, fetchedAt: now)
    }

    static func request(path: String, query: [URLQueryItem], token: String) throws -> URLRequest {
        guard ProviderHTTP.isSafeHeaderValue(token), !token.contains(" ") else {
            throw SwitchboardError.message("This saved Grok login is not usable. Sign in again with Grok Build.")
        }
        var components = URLComponents()
        components.scheme = "https"; components.host = host; components.path = path
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        // These two headers mirror the CLI's documented proxy calls.
        request.setValue("xai-grok-cli", forHTTPHeaderField: "x-xai-token-auth")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func failure(status: Int) -> SwitchboardError {
        switch status {
        case 401, 403:
            return .message("Grok rejected this saved login. Switch to this account and open Grok Build once to renew it, or sign in again.")
        case 429:
            return .message("Grok is rate limiting usage checks. Wait before refreshing.")
        case 500...599:
            return .message("Grok's service returned an error (HTTP \(status)). Try again later.")
        default:
            return .message("Grok returned an unexpected response (HTTP \(status)). Update Grok Build, then refresh again.")
        }
    }

    /// Separated from the network so protocol changes can be tested with synthetic responses.
    static func parse(billing: Data, settings: Data?, fetchedAt: Date) throws -> UsageSnapshot {
        guard let root = ProviderJSON.object(billing) else {
            throw SwitchboardError.message("Grok returned an unsupported usage format. Update Grok Build, then refresh again.")
        }
        let config = root["config"] as? [String: Any] ?? root
        let period = config["currentPeriod"] as? [String: Any]
        let start = ProviderJSON.date(period?["start"]) ?? ProviderJSON.date(config["billingPeriodStart"])
        let end = ProviderJSON.date(period?["end"]) ?? ProviderJSON.date(config["billingPeriodEnd"])
            ?? ProviderJSON.date((config["usage"] as? [String: Any])?["billingCycleEnd"])

        var snapshot = UsageSnapshot(fetchedAt: fetchedAt)
        if let percent = ProviderJSON.number(config["creditUsagePercent"]) {
            ProviderJSON.assign(UsageWindow(utilization: max(0, percent), resetsAt: end), start: start, end: end, to: &snapshot)
        } else if let legacy = config["usage"] as? [String: Any],
                  let used = ProviderJSON.number(legacy["includedUsed"]),
                  let limit = ProviderJSON.number(config["monthlyLimit"]), limit > 0 {
            // Older responses report cents used against a monthly limit instead of a percentage.
            ProviderJSON.assign(UsageWindow(utilization: max(0, used / limit * 100), resetsAt: end),
                                start: start, end: end, to: &snapshot)
        }

        if let prepaid = config["prepaidBalance"] as? [String: Any] {
            // Protobuf JSON omits zero, so an absent `val` in a reported balance object means zero cents.
            let cents = ProviderJSON.number(prepaid["val"]) ?? 0
            snapshot.creditBalances = [UsageCreditBalance(
                id: "grok-prepaid", name: "Extra credits", hasCredits: cents > 0, unlimited: false,
                balance: String(format: "%.2f", cents / 100), currencyCode: "USD")]
        }

        let tier = (config["subscriptionTier"] as? String)
            ?? settings.flatMap(ProviderJSON.object).flatMap { $0["subscription_tier_display"] as? String }
        if let tier, !tier.isEmpty { snapshot.reportedPlan = tier }

        // No usage field is not a zero. Keep the failure visible and preserve the previous snapshot.
        guard snapshot.sevenDay != nil || snapshot.billingPeriod != nil || snapshot.creditBalances != nil else {
            throw SwitchboardError.message("Grok did not report credit usage for this account. Refresh again later.")
        }
        return snapshot
    }
}
