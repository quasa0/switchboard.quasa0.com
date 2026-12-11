import Foundation
import XCTest
@testable import SwitchboardCore

final class CursorTests: XCTestCase {
    var root: URL!
    var keychain: MemoryKeychain!

    override func setUpWithError() throws {
        root = try Synthetic.temporaryDirectory("CursorTests")
        keychain = MemoryKeychain()
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    // MARK: Installation

    func testConfigDirectoryPrecedenceAndFileStoreLocation() {
        let home = root!
        let plain = CursorInstallation(home: home, environment: [:])
        XCTAssertEqual(plain.configDirectory.lastPathComponent, ".cursor")
        let xdg = CursorInstallation(home: home, environment: ["XDG_CONFIG_HOME": "/tmp/xdg-synthetic"])
        XCTAssertEqual(xdg.configDirectory.path, "/tmp/xdg-synthetic/cursor")
        let custom = CursorInstallation(home: home, environment: ["CURSOR_CONFIG_DIR": "/tmp/custom-synthetic", "XDG_CONFIG_HOME": "/tmp/xdg"])
        XCTAssertEqual(custom.configDirectory.path, "/tmp/custom-synthetic")
        XCTAssertEqual(custom.fileStoreDirectory, plain.fileStoreDirectory, "The file store ignores CURSOR_CONFIG_DIR.")
        XCTAssertEqual(custom.configurationEnvironment, ["CURSOR_CONFIG_DIR": "/tmp/custom-synthetic"])
        let blank = CursorInstallation(home: home, environment: ["CURSOR_CONFIG_DIR": "  "])
        XCTAssertEqual(blank.configDirectory.lastPathComponent, ".cursor")
    }

    func testIsolatedInstallationNeverUsesKeychainAndForcesFileStore() {
        let isolated = CursorInstallation.isolated(at: root.appendingPathComponent("profile"))
        XCTAssertFalse(isolated.usesKeychain)
        XCTAssertEqual(isolated.configurationEnvironment["AGENT_CLI_CREDENTIAL_STORE"], "file")
        XCTAssertEqual(isolated.configurationEnvironment["HOME"], isolated.fileStoreDirectory.deletingLastPathComponent().path)
        XCTAssertEqual(isolated.configurationEnvironment["CURSOR_CONFIG_DIR"], isolated.configDirectory.path)
    }

    // MARK: Identity

    func authInfo(_ extra: [String: Any] = [:]) -> [String: JSONValue] {
        var base: [String: Any] = ["email": "cursor@example.test", "authId": "auth0|synthetic", "teamId": 0]
        base.merge(extra) { _, new in new }
        for (key, value) in extra where value is NSNull { base.removeValue(forKey: key) }
        guard case let .object(object)? = JSONValue(foundation: base) else { return [:] }
        return object
    }

    func testIdentityPrefersAuthIdThenUserIdThenEmailAndTreatsTeamZeroAsPersonal() throws {
        func identity(_ info: [String: JSONValue]) throws -> CurrentLogin {
            try CursorLogin(accessToken: "a", refreshToken: "r", apiKey: nil, authInfo: info, privacyCache: nil).identity()
        }
        let personal = try identity(authInfo())
        XCTAssertEqual(personal.accountUUID, "auth0|synthetic")
        XCTAssertEqual(personal.organizationUUID, "")
        XCTAssertEqual(try identity(authInfo(["authId": NSNull(), "userId": 42])).accountUUID, "42")
        XCTAssertEqual(try identity(authInfo(["authId": NSNull(), "userId": NSNull(), "email": "Mixed@Example.test"])).accountUUID, "mixed@example.test")
        XCTAssertEqual(try identity(authInfo(["teamId": 7])).organizationUUID, "7")
        XCTAssertThrowsError(try identity(authInfo(["email": ""])))
        XCTAssertThrowsError(try identity(["authId": .string("only")]))
    }

    func testAccessTokenExpiryComesFromJWTExpClaim() {
        let expiring = CursorLogin(accessToken: Synthetic.jwt(["exp": 2_000_000_000]), refreshToken: "r", apiKey: nil, authInfo: [:], privacyCache: nil)
        XCTAssertEqual(expiring.accessTokenExpiry, Date(timeIntervalSince1970: 2_000_000_000))
        let opaque = CursorLogin(accessToken: "opaque-token", refreshToken: "r", apiKey: nil, authInfo: [:], privacyCache: nil)
        XCTAssertNil(opaque.accessTokenExpiry)
    }

    // MARK: Live login (file store)

    func fileLogin() throws -> (CursorLiveLogin, CursorInstallation) {
        let installation = CursorInstallation.isolated(at: root.appendingPathComponent("profile"))
        try FileManager.default.createDirectory(at: installation.configDirectory, withIntermediateDirectories: true)
        let login = CursorLiveLogin(installation: installation, keychain: keychain.item)
        return (login, installation)
    }

    func writeFiles(_ installation: CursorInstallation, access: String = "access-1", refresh: String = "refresh-1",
                    email: String = "cursor@example.test", authId: String = "auth0|one", extraAuth: [String: Any] = [:]) throws {
        var auth: [String: Any] = ["accessToken": access, "refreshToken": refresh]
        auth.merge(extraAuth) { _, new in new }
        try JSONSerialization.data(withJSONObject: auth).write(to: installation.authFile)
        let config: [String: Any] = ["authInfo": ["email": email, "authId": authId, "teamId": 0],
                                     "privacyCache": ["ghostMode": true], "model": ["name": "keep-me"], "editor": ["vimMode": true]]
        try JSONSerialization.data(withJSONObject: config).write(to: installation.cliConfigFile)
    }

    func testFileStoreReadReturnsNilWhenSignedOutAndThrowsWithoutRecordedIdentity() throws {
        let (login, installation) = try fileLogin()
        XCTAssertNil(try login.current())
        try JSONSerialization.data(withJSONObject: ["accessToken": "a", "refreshToken": "r"]).write(to: installation.authFile)
        XCTAssertThrowsError(try login.current(), "Tokens without authInfo cannot be identified or saved.")
    }

    func testFileStoreRoundTripPreservesUnrelatedConfigAndSiblingCredentials() throws {
        let (login, installation) = try fileLogin()
        try writeFiles(installation, extraAuth: ["bedrockKey": "sibling-secret", "apiKey": "key-1"])
        let first = try XCTUnwrap(login.current())
        XCTAssertEqual(try login.identity(of: first).email, "cursor@example.test")

        let other = CursorLogin(accessToken: "access-2", refreshToken: "refresh-2", apiKey: nil,
                                authInfo: authInfo(["email": "two@example.test", "authId": "auth0|two"]), privacyCache: nil)
        let target = ProviderCredential(payload: try JSONEncoder().encode(other))
        try login.apply(target, ifUnchangedFrom: first)

        let auth = try XCTUnwrap(ProviderJSON.object(Data(contentsOf: installation.authFile)))
        XCTAssertEqual(auth["accessToken"] as? String, "access-2")
        XCTAssertEqual(auth["bedrockKey"] as? String, "sibling-secret")
        XCTAssertNil(auth["apiKey"], "A login without an API key must not keep the previous account's key.")
        let config = try XCTUnwrap(ProviderJSON.object(Data(contentsOf: installation.cliConfigFile)))
        XCTAssertEqual((config["authInfo"] as? [String: Any])?["email"] as? String, "two@example.test")
        XCTAssertNil(config["privacyCache"])
        XCTAssertEqual((config["model"] as? [String: Any])?["name"] as? String, "keep-me")
        XCTAssertEqual((config["editor"] as? [String: Any])?["vimMode"] as? Bool, true)
        for file in [installation.authFile, installation.cliConfigFile] {
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o600)
        }
    }

    func testApplyRefusesWhenTheCLIChangedTheLoginAfterTheRead() throws {
        let (login, installation) = try fileLogin()
        try writeFiles(installation)
        let stale = try XCTUnwrap(login.current())
        try writeFiles(installation, access: "rotated-by-cli")
        let target = ProviderCredential(payload: try JSONEncoder().encode(
            CursorLogin(accessToken: "x", refreshToken: "y", apiKey: nil, authInfo: authInfo(), privacyCache: nil)))
        XCTAssertThrowsError(try login.apply(target, ifUnchangedFrom: stale))
        XCTAssertEqual(try ProviderJSON.object(Data(contentsOf: installation.authFile))?["accessToken"] as? String, "rotated-by-cli")
    }

    func testApplyRejectsCredentialsThatAreNotCursorLogins() throws {
        let (login, installation) = try fileLogin()
        try writeFiles(installation)
        let current = try login.current()
        XCTAssertThrowsError(try login.apply(ProviderCredential(payload: Data("{}".utf8)), ifUnchangedFrom: current))
        XCTAssertThrowsError(try login.identity(of: ProviderCredential(payload: Data("garbage".utf8))))
    }

    func testFileStoreRejectsSymlinksAndMalformedJSON() throws {
        let (login, installation) = try fileLogin()
        let elsewhere = root.appendingPathComponent("elsewhere.json")
        try Data("{}".utf8).write(to: elsewhere)
        try FileManager.default.createSymbolicLink(at: installation.authFile, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try login.current())
        try FileManager.default.removeItem(at: installation.authFile)
        try Data("nope".utf8).write(to: installation.authFile)
        XCTAssertThrowsError(try login.current())
    }

    // MARK: Live login (Keychain)

    func keychainLogin() throws -> (CursorLiveLogin, CursorInstallation) {
        let home = root.appendingPathComponent("home")
        let installation = CursorInstallation(home: home, environment: [:])
        try FileManager.default.createDirectory(at: installation.configDirectory, withIntermediateDirectories: true)
        let config: [String: Any] = ["authInfo": ["email": "cursor@example.test", "authId": "auth0|one", "teamId": 0], "other": "keep"]
        try JSONSerialization.data(withJSONObject: config).write(to: installation.cliConfigFile)
        keychain.values = ["cursor-access-token": Data("kc-access".utf8), "cursor-refresh-token": Data("kc-refresh".utf8)]
        return (CursorLiveLogin(installation: installation, keychain: keychain.item), installation)
    }

    func testKeychainLoginWinsOverALeftoverFile() throws {
        let (login, installation) = try keychainLogin()
        try FileManager.default.createDirectory(at: installation.fileStoreDirectory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["accessToken": "file-access", "refreshToken": "file-refresh"]).write(to: installation.authFile)
        let stored = try CursorLiveLogin.login(of: XCTUnwrap(login.current()))
        XCTAssertEqual(stored.accessToken, "kc-access")
    }

    func testKeychainApplyWritesAllItemsAndRemovesStaleAPIKey() throws {
        let (login, _) = try keychainLogin()
        keychain.values["cursor-api-key"] = Data("old-key".utf8)
        let first = try XCTUnwrap(login.current())
        let target = ProviderCredential(payload: try JSONEncoder().encode(
            CursorLogin(accessToken: "new-access", refreshToken: "new-refresh", apiKey: nil,
                        authInfo: authInfo(["authId": "auth0|two"]), privacyCache: nil)))
        try login.apply(target, ifUnchangedFrom: first)
        XCTAssertEqual(keychain.values["cursor-access-token"], Data("new-access".utf8))
        XCTAssertEqual(keychain.values["cursor-refresh-token"], Data("new-refresh".utf8))
        XCTAssertNil(keychain.values["cursor-api-key"])
    }

    func testKeychainFailureMidSwitchRestoresEveryItemAndTheConfig() throws {
        let (login, installation) = try keychainLogin()
        keychain.values["cursor-api-key"] = Data("old-key".utf8)
        let first = try XCTUnwrap(login.current())
        let configBefore = try Data(contentsOf: installation.cliConfigFile)
        let target = ProviderCredential(payload: try JSONEncoder().encode(
            CursorLogin(accessToken: "new-access", refreshToken: "new-refresh", apiKey: "new-key",
                        authInfo: authInfo(["authId": "auth0|two", "email": "two@example.test"]), privacyCache: nil)))
        keychain.failWrites = ["cursor-refresh-token"]
        XCTAssertThrowsError(try login.apply(target, ifUnchangedFrom: first))
        keychain.failWrites = []
        XCTAssertEqual(keychain.values["cursor-access-token"], Data("kc-access".utf8))
        XCTAssertEqual(keychain.values["cursor-refresh-token"], Data("kc-refresh".utf8))
        XCTAssertEqual(keychain.values["cursor-api-key"], Data("old-key".utf8))
        XCTAssertEqual(try ProviderJSON.object(Data(contentsOf: installation.cliConfigFile))?["other"] as? String, "keep")
        XCTAssertEqual(try ProviderJSON.object(Data(contentsOf: installation.cliConfigFile))?["authInfo"] as? [String: AnyHashable],
                       try ProviderJSON.object(configBefore)?["authInfo"] as? [String: AnyHashable])
    }

    func testSilentlyIgnoredKeychainWriteIsDetectedByReadBack() throws {
        let (login, _) = try keychainLogin()
        let first = try XCTUnwrap(login.current())
        keychain.ignoreWrites = ["cursor-access-token"]
        let target = ProviderCredential(payload: try JSONEncoder().encode(
            CursorLogin(accessToken: "new-access", refreshToken: "new-refresh", apiKey: nil, authInfo: authInfo(["authId": "auth0|two"]), privacyCache: nil)))
        XCTAssertThrowsError(try login.apply(target, ifUnchangedFrom: first))
        XCTAssertEqual(keychain.values["cursor-refresh-token"], Data("kc-refresh".utf8), "The partial switch must be rolled back.")
    }

    // MARK: Usage

    func testRequestsArePostOnlyFixedHostAndReadOnly() throws {
        let request = try CursorUsageClient.request(method: "GetCurrentPeriodUsage", token: "synthetic.token")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage")
        XCTAssertEqual(request.httpBody, Data("{}".utf8))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic.token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Connect-Protocol-Version"), "1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        for token in ["", "a b", "line\nbreak"] { XCTAssertThrowsError(try CursorUsageClient.request(method: "X", token: token)) }
    }

    func testWeeklyCycleParsesToWeeklyWindowWithNamedBreakdown() throws {
        let usage = Data("""
        {"billingCycleStart":"2030-03-01T00:00:00Z","billingCycleEnd":"2030-03-08T00:00:00Z",
         "planUsage":{"totalPercentUsed":37.5,"autoPercentUsed":10,"apiPercentUsed":0},
         "spendLimitUsage":{"individualLimit":2000,"individualUsed":500}}
        """.utf8)
        let plan = Data(#"{"planInfo":{"planName":"Pro+"}}"#.utf8)
        let snapshot = try CursorUsageClient.parse(usage: usage, plan: plan, fetchedAt: Date(timeIntervalSince1970: 7))
        XCTAssertEqual(snapshot.sevenDay?.utilization, 37.5)
        XCTAssertNil(snapshot.billingPeriod)
        XCTAssertEqual(snapshot.reportedPlan, "Pro+")
        XCTAssertEqual(snapshot.modelScoped.map(\.name), ["Auto", "API", "On-demand spend"])
        XCTAssertEqual(snapshot.modelScoped.first { $0.name == "API" }?.window.utilization, 0, "A reported zero is real usage.")
        XCTAssertEqual(snapshot.modelScoped.last?.window.utilization, 25)
    }

    func testMonthlyCycleNeverBecomesWeeklyAndSnakeCaseIsAccepted() throws {
        let usage = Data("""
        {"billing_cycle_start":"2030-03-01T00:00:00Z","billing_cycle_end":"2030-04-01T00:00:00Z",
         "plan_usage":{"included_spend":30,"limit":200}}
        """.utf8)
        let snapshot = try CursorUsageClient.parse(usage: usage, plan: nil, fetchedAt: Date())
        XCTAssertNil(snapshot.sevenDay)
        XCTAssertEqual(snapshot.billingPeriod?.utilization, 15)
        XCTAssertNil(snapshot.reportedPlan)
    }

    func testOnDemandSpendRequiresAPositivePersonalLimit() throws {
        for spend in [#"{"individualLimit":0,"individualUsed":10}"#, #"{"individualUsed":10}"#, "{}"] {
            let usage = Data(#"{"planUsage":{"totalPercentUsed":5},"spendLimitUsage":\#(spend)}"#.utf8)
            XCTAssertTrue(try CursorUsageClient.parse(usage: usage, plan: nil, fetchedAt: Date()).modelScoped.isEmpty)
        }
    }

    func testMissingIncludedUsageIsAnErrorNeverZero() {
        for body in ["{}", #"{"planUsage":{}}"#, "[]", "not json", #"{"planUsage":{"limit":0,"includedSpend":3}}"#] {
            XCTAssertThrowsError(try CursorUsageClient.parse(usage: Data(body.utf8), plan: nil, fetchedAt: Date()), body)
        }
    }

    func credential(access: String) throws -> ProviderCredential {
        ProviderCredential(payload: try JSONEncoder().encode(
            CursorLogin(accessToken: access, refreshToken: "r", apiKey: nil, authInfo: authInfo(), privacyCache: nil)))
    }

    func testFetchSkipsNetworkForExpiredTokensAndMapsFailures() async throws {
        let silent = ProviderHTTP { _ in XCTFail("An expired login must not reach the network."); throw URLError(.badURL) }
        do { _ = try await CursorUsageClient(http: silent).fetch(credential: credential(access: Synthetic.jwt(["exp": 1_000])), now: Date(timeIntervalSince1970: 2_000)); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("expired")) }

        for (status, phrase) in [(401, "rejected"), (403, "rejected"), (429, "rate limiting"), (503, "HTTP 503"), (418, "unexpected")] {
            let http = ProviderHTTP { request in (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!) }
            do { _ = try await CursorUsageClient(http: http).fetch(credential: credential(access: "opaque")); XCTFail("status \(status)") }
            catch { XCTAssertTrue(error.localizedDescription.contains(phrase), "\(status): \(error.localizedDescription)") }
        }
    }

    func testFetchKeepsUsageWhenPlanLookupFails() async throws {
        let calls = CallLog()
        let http = ProviderHTTP { request in
            let method = request.url!.lastPathComponent
            calls.append(method)
            if method == "GetCurrentPeriodUsage" {
                return (Data(#"{"planUsage":{"totalPercentUsed":12}}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            throw URLError(.timedOut)
        }
        let snapshot = try await CursorUsageClient(http: http).fetch(credential: credential(access: "opaque"))
        XCTAssertEqual(snapshot.billingPeriod?.utilization, 12)
        XCTAssertNil(snapshot.reportedPlan)
        XCTAssertEqual(calls.values, ["GetCurrentPeriodUsage", "GetPlanInfo"])
    }

    func testPlanLabelsNormalizeKnownIDsAndPreserveDisplayNames() {
        let cursor = SubscriptionProvider.cursor
        XCTAssertEqual(cursor.planLabel("pro_plus"), "Pro+")
        XCTAssertEqual(cursor.planLabel("Pro+"), "Pro+")
        XCTAssertEqual(cursor.planLabel("free"), "Hobby")
        XCTAssertEqual(cursor.planLabel("Ultra"), "Ultra")
        XCTAssertEqual(cursor.planLabel(""), "Cursor")
        XCTAssertEqual(cursor.planLabel("Custom Team Plan"), "Custom Team Plan")
        let grok = SubscriptionProvider.grok
        XCTAssertEqual(grok.planLabel("SUPER_GROK_HEAVY"), "SuperGrok Heavy")
        XCTAssertEqual(grok.planLabel("x_premium_plus"), "X Premium+")
        XCTAssertEqual(grok.planLabel("SuperGrok Lite"), "SuperGrok Lite")
        XCTAssertEqual(SubscriptionProvider.antigravity.planLabel(""), "Antigravity")
    }

    func testBillingPeriodDrivesReadinessAndDeadlineOrdering() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func account(_ used: Double, resetIn: TimeInterval) -> SavedAccount {
            let window = UsageWindow(utilization: used, resetsAt: now.addingTimeInterval(resetIn))
            return SavedAccount(label: "A", email: "a@example.test", accountUUID: UUID().uuidString, organizationUUID: "", plan: "pro",
                                usage: UsageSnapshot(fetchedAt: now, billingPeriod: window))
        }
        let soon = account(40, resetIn: 3_600), later = account(10, resetIn: 86_400), exhausted = account(100, resetIn: 600)
        let readiness = AccountReadiness(usage: soon.usage, now: now)
        XCTAssertEqual(readiness.status, .ready)
        XCTAssertEqual(readiness.limitingWindow, "Billing-period")
        XCTAssertEqual(AccountReadiness(usage: exhausted.usage, now: now).status, .exhausted)
        XCTAssertEqual(AccountReadiness.recommendation(accounts: [later, soon, exhausted], now: now), soon.id)
        XCTAssertEqual(AccountReadiness.orderedAccounts(accounts: [later, soon], now: now).map(\.id), [soon.id, later.id])
    }
}
