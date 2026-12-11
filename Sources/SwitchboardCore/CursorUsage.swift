import Foundation

/// Reads Cursor subscription usage through the same Connect RPCs as Cursor Agent's `/usage` command:
/// `aiserver.v1.DashboardService/GetCurrentPeriodUsage` and `GetPlanInfo` on `api2.cursor.sh`.
/// Both calls are read-only, unary, and send no model prompt. The saved access token is the bearer
/// credential. Switchboard never refreshes Cursor tokens; an expired login is reported as such.
public struct CursorUsageClient: Sendable {
    static let host = "api2.cursor.sh"
    private let http: ProviderHTTP

    public init(http: ProviderHTTP = .live) { self.http = http }

    public func fetch(credential: ProviderCredential, now: Date = Date()) async throws -> UsageSnapshot {
        let login = try CursorLiveLogin.login(of: credential)
        if let expiry = login.accessTokenExpiry, expiry <= now {
            throw SwitchboardError.message("This saved Cursor login expired. Switch to this account and run cursor-agent once, or sign in again.")
        }
        let usageRequest = try Self.request(method: "GetCurrentPeriodUsage", token: login.accessToken)
        let (usage, reply) = try await http.perform(usageRequest, host: Self.host)
        guard reply.statusCode == 200 else { throw Self.failure(status: reply.statusCode) }
        // The plan name is a separate, optional read. Its failure never hides usage.
        var plan: Data?
        if let request = try? Self.request(method: "GetPlanInfo", token: login.accessToken),
           let (body, planReply) = try? await http.perform(request, host: Self.host), planReply.statusCode == 200 {
            plan = body
        }
        try Task.checkCancellation()
        return try Self.parse(usage: usage, plan: plan, fetchedAt: now)
    }

    static func request(method: String, token: String) throws -> URLRequest {
        guard ProviderHTTP.isSafeHeaderValue(token), !token.contains(" ") else {
            throw SwitchboardError.message("This saved Cursor login is not usable. Sign in again with Cursor Agent.")
        }
        var request = URLRequest(url: URL(string: "https://\(host)/aiserver.v1.DashboardService/\(method)")!,
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue("cli", forHTTPHeaderField: "x-cursor-client-type")
        return request
    }

    static func failure(status: Int) -> SwitchboardError {
        switch status {
        case 401, 403:
            return .message("Cursor rejected this saved login. Switch to this account and run cursor-agent once, or sign in again.")
        case 429:
            return .message("Cursor is rate limiting usage checks. Wait before refreshing.")
        case 500...599:
            return .message("Cursor's service returned an error (HTTP \(status)). Try again later.")
        default:
            return .message("Cursor returned an unexpected response (HTTP \(status)). Update Cursor Agent, then refresh again.")
        }
    }

    /// Separated from the network so protocol changes can be tested with synthetic responses.
    static func parse(usage: Data, plan: Data?, fetchedAt: Date) throws -> UsageSnapshot {
        guard let root = ProviderJSON.object(usage) else {
            throw SwitchboardError.message("Cursor returned an unsupported usage format. Update Cursor Agent, then refresh again.")
        }
        // Connect JSON uses lowerCamelCase; accept the proto field names too.
        func field(_ object: [String: Any]?, _ camel: String, _ snake: String) -> Any? { object?[camel] ?? object?[snake] }
        let planInfo = plan.flatMap(ProviderJSON.object).flatMap { field($0, "planInfo", "plan_info") as? [String: Any] }
        let start = ProviderJSON.date(field(root, "billingCycleStart", "billing_cycle_start"))
        let end = ProviderJSON.date(field(root, "billingCycleEnd", "billing_cycle_end"))
            ?? ProviderJSON.date(field(planInfo, "billingCycleEnd", "billing_cycle_end"))
        guard let included = field(root, "planUsage", "plan_usage") as? [String: Any] else {
            // The CLI reports the same condition for plans without individual usage details.
            throw SwitchboardError.message("Cursor does not report usage details for this plan.")
        }

        func percent(_ camel: String, _ snake: String) -> Double? {
            ProviderJSON.number(field(included, camel, snake)).map { max(0, $0) }
        }
        var snapshot = UsageSnapshot(fetchedAt: fetchedAt)
        var total = percent("totalPercentUsed", "total_percent_used")
        if total == nil, let used = ProviderJSON.number(field(included, "includedSpend", "included_spend")),
           let limit = ProviderJSON.number(field(included, "limit", "limit")), limit > 0 {
            total = max(0, used / limit * 100)
        }
        guard let total else {
            throw SwitchboardError.message("Cursor did not report included usage for this account. Refresh again later.")
        }
        ProviderJSON.assign(UsageWindow(utilization: total, resetsAt: end), start: start, end: end, to: &snapshot)
        for (name, camel, snake) in [("Auto", "autoPercentUsed", "auto_percent_used"), ("API", "apiPercentUsed", "api_percent_used")] {
            if let value = percent(camel, snake) {
                snapshot.modelScoped.append(NamedUsageWindow(name: name, window: UsageWindow(utilization: value, resetsAt: end)))
            }
        }
        // On-demand spend is a meter only when the account has a positive personal limit. A missing,
        // zero, or team-pooled limit is not a quota Switchboard can compare against.
        if let spend = field(root, "spendLimitUsage", "spend_limit_usage") as? [String: Any],
           let limit = ProviderJSON.number(field(spend, "individualLimit", "individual_limit")), limit > 0 {
            let used = ProviderJSON.number(field(spend, "individualUsed", "individual_used")) ?? 0
            snapshot.modelScoped.append(NamedUsageWindow(name: "On-demand spend",
                window: UsageWindow(utilization: max(0, used / limit * 100), resetsAt: end)))
        }
        if let name = field(planInfo, "planName", "plan_name") as? String, !name.isEmpty { snapshot.reportedPlan = name }
        return snapshot
    }
}
