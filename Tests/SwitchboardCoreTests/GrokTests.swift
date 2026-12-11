import Foundation
import XCTest
@testable import SwitchboardCore

final class GrokTests: XCTestCase {
    var root: URL!
    var installation: GrokInstallation!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("GrokTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        installation = GrokInstallation(home: root, environment: [:])
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func authJSON(scope: String = "https://auth.x.ai::synthetic-client", email: String? = "grok@example.test",
                  user: String = "user-1", team: String? = nil, principal: String? = nil,
                  key: String = "synthetic-access", expires: Any? = 4_102_444_800) -> Data {
        var entry: [String: Any] = ["key": key, "refresh_token": "synthetic-refresh", "user_id": user, "auth_mode": "oidc"]
        if let email { entry["email"] = email }
        if let team { entry["team_id"] = team }
        if let principal { entry["principal_type"] = principal }
        if let expires { entry["expires_at"] = expires }
        return try! JSONSerialization.data(withJSONObject: [scope: entry], options: [.sortedKeys])
    }

    // MARK: Credentials

    func testInstallationResolvesGrokHomeAndIsolatedFolders() {
        XCTAssertEqual(installation.authFile.lastPathComponent, "auth.json")
        XCTAssertTrue(installation.home.path.hasSuffix("/.grok"))
        let custom = GrokInstallation(home: root, environment: ["GROK_HOME": root.appendingPathComponent("custom").path])
        XCTAssertEqual(custom.home.lastPathComponent, "custom")
        let isolated = GrokInstallation.isolated(at: root.appendingPathComponent("login"))
        XCTAssertEqual(isolated.configurationEnvironment["GROK_HOME"], isolated.home.path)
        XCTAssertTrue(isolated.configurationEnvironment["HOME"]!.hasSuffix("/login/home"))
    }

    func testParsesOIDCAndLegacyScopesByPrefix() throws {
        let oidc = try XCTUnwrap(GrokAuthEntry.parse(authJSON()))
        XCTAssertEqual(oidc.email, "grok@example.test")
        XCTAssertEqual(try oidc.identity().accountUUID, "user-1")
        let legacy = try XCTUnwrap(GrokAuthEntry.parse(authJSON(scope: "https://accounts.x.ai/sign-in")))
        XCTAssertEqual(legacy.scope, GrokAuthEntry.legacyScope)
        XCTAssertNil(try GrokAuthEntry.parse(Data("{}".utf8)), "A logged-out file is signed out, not an error.")
        XCTAssertNil(try GrokAuthEntry.parse(authJSON(scope: "https://unrelated.example/login")))
        XCTAssertThrowsError(try GrokAuthEntry.parse(Data("[1,2]".utf8)))
    }

    func testPrefersOIDCEntryWhenBothShapesExist() throws {
        let both: [String: Any] = [
            GrokAuthEntry.legacyScope: ["key": "legacy-key", "email": "old@example.test"],
            "https://auth.x.ai::client": ["key": "oidc-key", "email": "new@example.test"]
        ]
        let entry = try XCTUnwrap(GrokAuthEntry.parse(JSONSerialization.data(withJSONObject: both)))
        XCTAssertEqual(entry.key, "oidc-key")
    }

    func testIdentityRequiresEmailAndUsesTeamAsOrganization() throws {
        let noEmail = try XCTUnwrap(GrokAuthEntry.parse(authJSON(email: nil)))
        XCTAssertThrowsError(try noEmail.identity())
        let team = try XCTUnwrap(GrokAuthEntry.parse(authJSON(team: "team-9", principal: "team")))
        XCTAssertEqual(try team.identity().organizationUUID, "team-9")
        XCTAssertTrue(team.isTeamSeat)
    }

    func testExpiryAcceptsSecondsMillisecondsAndISOStrings() throws {
        let seconds = try XCTUnwrap(GrokAuthEntry.parse(authJSON(expires: 1_000)))
        XCTAssertTrue(seconds.isExpired(at: Date(timeIntervalSince1970: 2_000)))
        let millis = try XCTUnwrap(GrokAuthEntry.parse(authJSON(expires: 1_700_000_000_000)))
        XCTAssertEqual(millis.expiresAt, Date(timeIntervalSince1970: 1_700_000_000))
        let iso = try XCTUnwrap(GrokAuthEntry.parse(authJSON(expires: "2030-01-01T00:00:00Z")))
        XCTAssertFalse(iso.isExpired(at: Date(timeIntervalSince1970: 1_700_000_000)))
        XCTAssertNil(try XCTUnwrap(GrokAuthEntry.parse(authJSON(expires: nil))).expiresAt)
    }

    func testLiveLoginReadsAndAppliesAtomicallyWithOwnerOnlyPermissions() throws {
        let store = GrokLiveLogin(installation: installation)
        XCTAssertNil(try store.current())
        try FileManager.default.createDirectory(at: installation.home, withIntermediateDirectories: true)
        try authJSON(user: "one").write(to: installation.authFile)
        let first = try XCTUnwrap(store.current())
        let target = ProviderCredential(payload: authJSON(email: "two@example.test", user: "two"))
        try store.apply(target, ifUnchangedFrom: first)
        XCTAssertEqual(try store.current(), target)
        let mode = try FileManager.default.attributesOfItem(atPath: installation.authFile.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        // A login written by the CLI after our read must never be overwritten.
        XCTAssertThrowsError(try store.apply(first, ifUnchangedFrom: first))
        XCTAssertEqual(try store.current(), target)
    }

    func testLiveLoginRejectsLinkedAndMalformedFiles() throws {
        try FileManager.default.createDirectory(at: installation.home, withIntermediateDirectories: true)
        let real = root.appendingPathComponent("elsewhere.json")
        try authJSON().write(to: real)
        try FileManager.default.createSymbolicLink(at: installation.authFile, withDestinationURL: real)
        XCTAssertThrowsError(try GrokLiveLogin(installation: installation).current())
        try FileManager.default.removeItem(at: installation.authFile)
        try Data("not json".utf8).write(to: installation.authFile)
        XCTAssertThrowsError(try GrokLiveLogin(installation: installation).current())
    }

    // MARK: Usage

    func testBillingRequestIsReadOnlyFixedHostAndBearerOnly() throws {
        let request = try GrokUsageClient.request(path: "/v1/billing", query: [URLQueryItem(name: "format", value: "credits")], token: "synthetic-token")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString, "https://cli-chat-proxy.grok.com/v1/billing?format=credits")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-xai-token-auth"), "xai-grok-cli")
        XCTAssertNil(request.httpBody)
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        for token in ["", "two words", "line\nbreak", "tab\there"] {
            XCTAssertThrowsError(try GrokUsageClient.request(path: "/v1/billing", query: [], token: token))
        }
    }

    func testWeeklyPoolParsesIntoWeeklyWindowWithResetAndPlan() throws {
        let start = "2030-03-01T00:00:00Z", end = "2030-03-08T00:00:00Z"
        let body = Data("""
        {"config":{"creditUsagePercent":42.5,"currentPeriod":{"start":"\(start)","end":"\(end)"},
        "subscriptionTier":"SuperGrok","prepaidBalance":{"val":"1250"}}}
        """.utf8)
        let snapshot = try GrokUsageClient.parse(billing: body, settings: nil, fetchedAt: Date(timeIntervalSince1970: 5))
        XCTAssertEqual(snapshot.sevenDay?.utilization, 42.5)
        XCTAssertEqual(snapshot.sevenDay?.resetsAt, ISO8601DateFormatter().date(from: end))
        XCTAssertNil(snapshot.billingPeriod)
        XCTAssertEqual(snapshot.reportedPlan, "SuperGrok")
        XCTAssertEqual(snapshot.creditBalances?.first?.balance, "12.50")
        XCTAssertEqual(snapshot.creditBalances?.first?.currencyCode, "USD")
        XCTAssertEqual(snapshot.creditBalances?.first?.hasCredits, true)
    }

    func testMonthlyPoolIsNeverLabelledWeekly() throws {
        let body = Data("""
        {"config":{"creditUsagePercent":10,"billingPeriodStart":"2030-03-01T00:00:00Z","billingPeriodEnd":"2030-04-01T00:00:00Z"}}
        """.utf8)
        let snapshot = try GrokUsageClient.parse(billing: body, settings: nil, fetchedAt: Date())
        XCTAssertNil(snapshot.sevenDay)
        XCTAssertEqual(snapshot.billingPeriod?.utilization, 10)
    }

    func testZeroCreditBalanceStaysDistinctFromMissingBalance() throws {
        let zero = try GrokUsageClient.parse(billing: Data(#"{"config":{"creditUsagePercent":1,"prepaidBalance":{}}}"#.utf8), settings: nil, fetchedAt: Date())
        XCTAssertEqual(zero.creditBalances?.first?.balance, "0.00")
        XCTAssertEqual(zero.creditBalances?.first?.hasCredits, false)
        let missing = try GrokUsageClient.parse(billing: Data(#"{"config":{"creditUsagePercent":1}}"#.utf8), settings: nil, fetchedAt: Date())
        XCTAssertNil(missing.creditBalances)
    }

    func testPlanFallsBackToSettingsAndMissingUsageIsAnErrorNotZero() throws {
        let settings = Data(#"{"subscription_tier_display":"SuperGrok Heavy"}"#.utf8)
        let snapshot = try GrokUsageClient.parse(billing: Data(#"{"config":{"creditUsagePercent":0}}"#.utf8), settings: settings, fetchedAt: Date())
        XCTAssertEqual(snapshot.reportedPlan, "SuperGrok Heavy")
        XCTAssertEqual(snapshot.billingPeriod?.utilization, 0, "A reported zero is real usage.")
        XCTAssertThrowsError(try GrokUsageClient.parse(billing: Data(#"{"config":{}}"#.utf8), settings: nil, fetchedAt: Date()))
        XCTAssertThrowsError(try GrokUsageClient.parse(billing: Data("[]".utf8), settings: nil, fetchedAt: Date()))
    }

    func testLegacyBillingShapeComputesPercentFromCents() throws {
        let body = Data(#"{"config":{"monthlyLimit":2000,"usage":{"includedUsed":500,"billingCycleEnd":"2030-04-01T00:00:00Z"}}}"#.utf8)
        let snapshot = try GrokUsageClient.parse(billing: body, settings: nil, fetchedAt: Date())
        XCTAssertEqual(snapshot.billingPeriod?.utilization, 25)
    }

    func testFetchSendsNothingForExpiredLoginsAndTeamSeats() async throws {
        let http = ProviderHTTP { _ in XCTFail("An unusable login must not reach the network."); throw URLError(.badURL) }
        let client = GrokUsageClient(http: http)
        do { _ = try await client.fetch(credential: .init(payload: authJSON(expires: 1_000))); XCTFail("Expected expiry error") }
        catch { XCTAssertTrue(error.localizedDescription.contains("expired")) }
        do { _ = try await client.fetch(credential: .init(payload: authJSON(principal: "team"))); XCTFail("Expected team error") }
        catch { XCTAssertTrue(error.localizedDescription.contains("team seat")) }
    }

    func testFetchMapsStatusCodesAndKeepsUsageWhenPlanLookupFails() async throws {
        let ok = Data(#"{"config":{"creditUsagePercent":30,"currentPeriod":{"start":"2030-03-01T00:00:00Z","end":"2030-03-08T00:00:00Z"}}}"#.utf8)
        let calls = CallLog()
        let http = ProviderHTTP { request in
            calls.append(request.url!.path)
            let status = request.url!.path == "/v1/billing" ? 200 : 500
            return (request.url!.path == "/v1/billing" ? ok : Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        let snapshot = try await GrokUsageClient(http: http).fetch(credential: .init(payload: authJSON()), now: Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(snapshot.sevenDay?.utilization, 30)
        XCTAssertEqual(calls.values, ["/v1/billing", "/v1/settings"])

        let denied = ProviderHTTP { request in (Data(), HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!) }
        do { _ = try await GrokUsageClient(http: denied).fetch(credential: .init(payload: authJSON()), now: Date(timeIntervalSince1970: 1_000)); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("rejected")) }
    }

    func testTransportRefusesUnexpectedHosts() async {
        let http = ProviderHTTP { _ in XCTFail("Must not send."); throw URLError(.badURL) }
        var request = URLRequest(url: URL(string: "https://evil.example/v1/billing")!)
        request.setValue("Bearer synthetic", forHTTPHeaderField: "Authorization")
        do { _ = try await http.perform(request, host: GrokUsageClient.host); XCTFail("Expected refusal") } catch {}
        do { _ = try await http.perform(URLRequest(url: URL(string: "http://cli-chat-proxy.grok.com/")!), host: GrokUsageClient.host); XCTFail() } catch {}
    }
}

final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ value: String) { lock.lock(); storage.append(value); lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}
