import Foundation
import XCTest
@testable import SwitchboardCore

final class AntigravityTests: XCTestCase {
    var root: URL!
    var keychain: MemoryKeychain!
    var cache: AntigravityIdentityCache!

    override func setUpWithError() throws {
        root = try Synthetic.temporaryDirectory("AntigravityTests")
        keychain = MemoryKeychain()
        cache = AntigravityIdentityCache(file: root.appendingPathComponent("identity.json"))
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func tokenJSON(refresh: String = "refresh-1", access: String = "access-1", idToken: String? = nil, nested: Bool = true) -> Data {
        var token: [String: Any] = ["access_token": access, "refresh_token": refresh, "expiry": "2030-01-01T00:00:00Z"]
        if let idToken { token["id_token"] = idToken }
        let object: [String: Any] = nested ? ["token": token] : token
        return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
    func wrapBase64(_ data: Data) -> Data { Data(("go-keyring-base64:" + data.base64EncodedString()).utf8) }
    func wrapHex(_ data: Data) -> Data { Data(("go-keyring-encoded:" + data.map { String(format: "%02x", $0) }.joined()).utf8) }

    // MARK: Token encodings

    func testTokenDecodesPlainBase64AndHexWrappings() throws {
        let json = tokenJSON()
        XCTAssertEqual(try AntigravityToken(raw: json).encoding, .plain)
        XCTAssertEqual(try AntigravityToken(raw: wrapBase64(json)).encoding, .base64)
        XCTAssertEqual(try AntigravityToken(raw: wrapHex(json)).encoding, .hex)
        for raw in [json, wrapBase64(json), wrapHex(json)] {
            let token = try AntigravityToken(raw: raw)
            XCTAssertEqual(token.refreshToken, "refresh-1")
            XCTAssertEqual(token.accessToken, "access-1")
            XCTAssertNotNil(token.expiry)
        }
        XCTAssertEqual(try AntigravityToken(raw: tokenJSON(nested: false)).refreshToken, "refresh-1")
    }

    func testTokenRejectsLoginsWithoutARefreshTokenOrWithBadWrapping() {
        XCTAssertThrowsError(try AntigravityToken(raw: Data(#"{"token":{"access_token":"a"}}"#.utf8)))
        XCTAssertThrowsError(try AntigravityToken(raw: Data("go-keyring-base64:!!!not-base64".utf8)))
        XCTAssertThrowsError(try AntigravityToken(raw: Data("plain text".utf8)))
        XCTAssertThrowsError(try AntigravityToken(raw: Data([0xFF, 0xFE, 0x00])))
    }

    func testGrantKeyIsStableAcrossAccessTokenRefreshAndHidesTheRefreshToken() throws {
        let one = try AntigravityToken(raw: tokenJSON(access: "a1"))
        let two = try AntigravityToken(raw: wrapBase64(tokenJSON(access: "a2")))
        let other = try AntigravityToken(raw: tokenJSON(refresh: "refresh-2"))
        XCTAssertEqual(one.grantKey, two.grantKey)
        XCTAssertNotEqual(one.grantKey, other.grantKey)
        XCTAssertFalse(one.grantKey.contains("refresh"))
        XCTAssertEqual(one.grantKey.count, 64)
    }

    func testReencodingUsesTheOriginalWrapping() throws {
        let fresh = tokenJSON(access: "renewed")
        for original in [tokenJSON(), wrapBase64(tokenJSON()), wrapHex(tokenJSON())] {
            let token = try AntigravityToken(raw: original)
            let reencoded = try AntigravityToken(raw: token.reencoded(fresh))
            XCTAssertEqual(reencoded.encoding, token.encoding)
            XCTAssertEqual(reencoded.accessToken, "renewed")
        }
    }

    // MARK: Identity

    func testIdentityComesFromIDTokenThenCacheThenIsUnknown() throws {
        let installation = AntigravityInstallation(home: root)
        let live = AntigravityLiveLogin(installation: installation, identityCache: cache, keychain: keychain.item("gemini"))
        let withID = ProviderCredential(payload: tokenJSON(idToken: Synthetic.jwt(["email": "agy@example.test", "sub": "1122"])))
        let identity = try live.identity(of: withID)
        XCTAssertEqual(identity.email, "agy@example.test")
        XCTAssertEqual(identity.accountUUID, "1122")

        let bare = ProviderCredential(payload: tokenJSON(refresh: "refresh-bare"))
        XCTAssertThrowsError(try live.identity(of: bare)) { XCTAssertTrue($0 is AntigravityIdentityUnknown) }
        try cache.remember(.init(email: "cached@example.test", userID: "99"), for: AntigravityToken(raw: bare.payload))
        XCTAssertEqual(try live.identity(of: bare).email, "cached@example.test")
        // The cache survives a restart and follows the grant across access-token rotation.
        let reloaded = AntigravityIdentityCache(file: root.appendingPathComponent("identity.json"))
        let rotated = ProviderCredential(payload: wrapBase64(tokenJSON(refresh: "refresh-bare", access: "rotated")))
        XCTAssertEqual(try AntigravityLiveLogin(installation: installation, identityCache: reloaded, keychain: keychain.item("gemini")).identity(of: rotated).accountUUID, "99")
    }

    func testIdentityCacheFileHoldsNoTokens() throws {
        let token = try AntigravityToken(raw: tokenJSON(refresh: "super-secret-refresh"))
        try cache.remember(.init(email: "x@example.test", userID: "1"), for: token)
        let text = try String(contentsOf: root.appendingPathComponent("identity.json"))
        XCTAssertFalse(text.contains("super-secret-refresh"))
        XCTAssertFalse(text.contains("access-1"))
    }

    func testIdentityLookupMapsResponsesAndNeverSendsAnExpiredTokenTwice() async throws {
        func client(status: Int, body: String) -> AntigravityIdentityClient {
            AntigravityIdentityClient(http: ProviderHTTP { request in
                XCTAssertEqual(request.url?.host, "www.googleapis.com")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer access-1")
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            })
        }
        let token = try AntigravityToken(raw: tokenJSON())
        let ok = try await client(status: 200, body: #"{"email":"agy@example.test","id":"77"}"#).lookup(token)
        XCTAssertEqual(ok?.email, "agy@example.test")
        XCTAssertEqual(ok?.userID, "77")
        let expired = try await client(status: 401, body: "{}").lookup(token)
        XCTAssertNil(expired)
        do { _ = try await client(status: 500, body: "{}").lookup(token); XCTFail() } catch {}
        do { _ = try await client(status: 200, body: #"{"id":"77"}"#).lookup(token); XCTFail("An email is required.") } catch {}
        let unsafe = try AntigravityToken(raw: tokenJSON(access: "has space"))
        let skipped = try await AntigravityIdentityClient(http: ProviderHTTP { _ in XCTFail("Unsafe token sent."); throw URLError(.badURL) }).lookup(unsafe)
        XCTAssertNil(skipped)
    }

    // MARK: Live login

    func testKeychainLoginWinsOverFileAndApplyIsCompareAndSwap() throws {
        let installation = AntigravityInstallation(home: root)
        let live = AntigravityLiveLogin(installation: installation, identityCache: cache, keychain: keychain.item("gemini"))
        XCTAssertNil(try live.current())
        let one = wrapBase64(tokenJSON(refresh: "r1")), two = wrapBase64(tokenJSON(refresh: "r2"))
        try FileManager.default.createDirectory(at: installation.tokenFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try tokenJSON(refresh: "file-leftover").write(to: installation.tokenFile)
        keychain.values["gemini"] = one
        let current = try XCTUnwrap(live.current())
        XCTAssertEqual(current.payload, one)
        try live.apply(ProviderCredential(payload: two), ifUnchangedFrom: current)
        XCTAssertEqual(keychain.values["gemini"], two)
        XCTAssertThrowsError(try live.apply(ProviderCredential(payload: one), ifUnchangedFrom: current), "Stale expectation must refuse.")
        XCTAssertEqual(keychain.values["gemini"], two)
        XCTAssertThrowsError(try live.apply(ProviderCredential(payload: Data("bad".utf8)), ifUnchangedFrom: ProviderCredential(payload: two)))
    }

    func testFileStoreFallbackAndOwnerOnlyPermissions() throws {
        let installation = AntigravityInstallation(home: root)
        let live = AntigravityLiveLogin(installation: installation, identityCache: cache, keychain: keychain.item("gemini"))
        try FileManager.default.createDirectory(at: installation.tokenFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let one = tokenJSON(refresh: "r1"), two = tokenJSON(refresh: "r2")
        try one.write(to: installation.tokenFile)
        let current = try XCTUnwrap(live.current())
        try live.apply(ProviderCredential(payload: two), ifUnchangedFrom: current)
        XCTAssertEqual(try Data(contentsOf: installation.tokenFile), two)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: installation.tokenFile.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertTrue(keychain.writes.isEmpty, "A file-store login must not touch the Keychain.")
    }

    func testIgnoredKeychainWriteRollsBackAndReports() throws {
        let installation = AntigravityInstallation(home: root)
        let live = AntigravityLiveLogin(installation: installation, identityCache: cache, keychain: keychain.item("gemini"))
        let one = tokenJSON(refresh: "r1")
        keychain.values["gemini"] = one
        keychain.ignoreWrites = ["gemini"]
        let current = try XCTUnwrap(live.current())
        XCTAssertThrowsError(try live.apply(ProviderCredential(payload: tokenJSON(refresh: "r2")), ifUnchangedFrom: current))
        XCTAssertEqual(keychain.values["gemini"], one)
    }

    func testFileStoreRejectsSymlink() throws {
        let installation = AntigravityInstallation(home: root)
        let live = AntigravityLiveLogin(installation: installation, identityCache: cache, keychain: keychain.item("gemini"))
        try FileManager.default.createDirectory(at: installation.tokenFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let elsewhere = root.appendingPathComponent("elsewhere")
        try tokenJSON().write(to: elsewhere)
        try FileManager.default.createSymbolicLink(at: installation.tokenFile, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try live.current())
    }

    func testIsolatedProfileUsesFileStoreWithSSHTTYAndRelocatedHome() {
        let profile = AntigravityInstallation.isolated(at: root.appendingPathComponent("p"))
        XCTAssertFalse(profile.usesKeychain)
        XCTAssertEqual(profile.configurationEnvironment["SSH_TTY"], "/dev/null")
        XCTAssertEqual(profile.configurationEnvironment["HOME"], profile.home.path)
        XCTAssertTrue(profile.tokenFile.path.hasPrefix(profile.home.path))
    }

    // MARK: Usage parsing

    func usage(_ groups: String, status: String = "SUCCESS") -> Data {
        Data(#"{"status":"\#(status)","command":{"data":{"groups":\#(groups)}}}"#.utf8)
    }

    func testStandardGroupMapsFiveHourAndWeeklyWithResetsAndNamedExtras() throws {
        let body = usage("""
        [{"name":"Gemini Pro","buckets":[
          {"window":"5h","remaining_fraction":0.75,"reset_time":"2030-03-01T05:00:00Z"},
          {"window":"weekly","remaining_fraction":0.4,"reset_time":"2030-03-08T00:00:00Z"},
          {"window":"daily","remaining_fraction":1.0}]},
         {"name":"Claude","buckets":[{"window":"5h","remaining_fraction":0.5},{"window":"weekly","remaining_fraction":0.1}]}]
        """)
        let snapshot = try AntigravityUsageClient.parse(body, fetchedAt: Date(timeIntervalSince1970: 3))
        XCTAssertEqual(snapshot.fiveHour?.utilization, 25)
        XCTAssertEqual(snapshot.sevenDay?.utilization, 60)
        XCTAssertEqual(snapshot.sevenDay?.resetsAt, ISO8601DateFormatter().date(from: "2030-03-08T00:00:00Z"))
        XCTAssertEqual(snapshot.modelScoped.map(\.name), ["Gemini Pro · daily", "Claude · 5-hour", "Claude · weekly"])
        XCTAssertEqual(snapshot.modelScoped.last?.window.utilization, 90)
        XCTAssertEqual(snapshot.fetchedAt, Date(timeIntervalSince1970: 3))
    }

    func testMissingFractionsAndDisabledBucketsAreSkippedNotZeroOrFull() throws {
        let body = usage(#"[{"name":"A","buckets":[{"window":"5h"},{"window":"weekly","remaining_fraction":0.9,"disabled":true},{"window":"weekly","remaining_fraction":0}]}]"#)
        let snapshot = try AntigravityUsageClient.parse(body, fetchedAt: Date())
        XCTAssertNil(snapshot.fiveHour, "No fraction means unavailable, never unused.")
        XCTAssertEqual(snapshot.sevenDay?.utilization, 100, "A reported zero remaining is exhausted.")
        XCTAssertThrowsError(try AntigravityUsageClient.parse(usage(#"[{"name":"A","buckets":[{"window":"5h"}]}]"#), fetchedAt: Date()))
    }

    func testFractionsAreClampedAndNoticesBeforeJSONAreIgnored() throws {
        var data = Data("Update available: run agy update\n".utf8)
        data.append(usage(#"[{"name":"A","buckets":[{"window":"5h","remaining_fraction":1.7},{"window":"weekly","remaining_fraction":-0.2}]}]"#))
        let snapshot = try AntigravityUsageClient.parse(data, fetchedAt: Date())
        XCTAssertEqual(snapshot.fiveHour?.utilization, 0)
        XCTAssertEqual(snapshot.sevenDay?.utilization, 100)
    }

    func testFailureStatusAndUnsupportedShapesThrow() {
        XCTAssertThrowsError(try AntigravityUsageClient.parse(usage("[]", status: "FAIL"), fetchedAt: Date()))
        XCTAssertThrowsError(try AntigravityUsageClient.parse(usage("[]"), fetchedAt: Date()), "No windows is an error, not zero usage.")
        XCTAssertThrowsError(try AntigravityUsageClient.parse(Data("{}".utf8), fetchedAt: Date()))
        XCTAssertThrowsError(try AntigravityUsageClient.parse(Data("no json here".utf8), fetchedAt: Date()))
        XCTAssertThrowsError(try AntigravityUsageClient.parse(Data(#"{"status":"SUCCESS","command":{"data":{}}}"#.utf8), fetchedAt: Date()))
    }

    // MARK: Process runner (fake agy)

    func testUsageRunsInAScrubbedEnvironmentWithOpenDisabledAndReadsTheCLIOutput() async throws {
        let capture = root.appendingPathComponent("capture.txt")
        let agy = try Synthetic.script("""
        printf '%s|%s|%s|%s|%s\\n' "$HOME" "${SSH_TTY-unset}" "${AGY_CLI_DISABLE_AUTO_UPDATE-unset}" "${GEMINI_API_KEY-unset}" "$*" > '\(capture.path)'
        open https://example.test/login; echo "open=$?" >> '\(capture.path)'
        echo 'notice before json'
        echo '{"status":"SUCCESS","command":{"data":{"groups":[{"name":"G","buckets":[{"window":"5h","remaining_fraction":0.5}]}]}}}'
        """, in: root, name: "agy")
        setenv("GEMINI_API_KEY", "synthetic-key-must-not-leak", 1)
        defer { unsetenv("GEMINI_API_KEY") }
        let profile = AntigravityInstallation.isolated(at: root.appendingPathComponent("profile"))
        let snapshot = try await AntigravityUsageClient(executable: agy, timeout: 20).fetch(installation: profile)
        XCTAssertEqual(snapshot.fiveHour?.utilization, 50)
        let lines = try String(contentsOf: capture).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.first, "\(profile.home.path)|/dev/null|true|unset|usage --json")
        XCTAssertEqual(lines.last, "open=1", "The browser shim must fail instead of opening a page.")
    }

    func testStagedUsageProfileReturnsRefreshedCredentialInOriginalEncoding() async throws {
        let renewed = tokenJSON(refresh: "r1", access: "renewed-by-cli")
        let renewedFile = root.appendingPathComponent("renewed.json")
        try renewed.write(to: renewedFile)
        let agy = try Synthetic.script("""
        grep -q 'access-1' "$HOME/.gemini/antigravity-cli/antigravity-oauth-token" || exit 3
        cp '\(renewedFile.path)' "$HOME/.gemini/antigravity-cli/antigravity-oauth-token"
        echo '{"status":"SUCCESS","command":{"data":{"groups":[{"name":"G","buckets":[{"window":"weekly","remaining_fraction":0.25}]}]}}}'
        """, in: root, name: "agy")
        let saved = ProviderCredential(payload: wrapBase64(tokenJSON(refresh: "r1", access: "access-1")))
        let result = try await AntigravityUsageClient(executable: agy, timeout: 20)
            .fetch(credential: saved, profileDirectory: root.appendingPathComponent("usage-profile"), identityCache: cache)
        XCTAssertEqual(result.usage.sevenDay?.utilization, 75)
        let refreshed = try XCTUnwrap(result.refreshed)
        let token = try AntigravityToken(raw: refreshed.payload)
        XCTAssertEqual(token.encoding, .base64)
        XCTAssertEqual(token.accessToken, "renewed-by-cli")
        XCTAssertEqual(token.refreshToken, "r1")
    }

    func testUnchangedTokenReturnsNoRefreshAndFailureStatusIsReported() async throws {
        let ok = try Synthetic.script(#"echo '{"status":"SUCCESS","command":{"data":{"groups":[{"name":"G","buckets":[{"window":"5h","remaining_fraction":1}]}]}}}'"#, in: root, name: "agy-ok")
        let saved = ProviderCredential(payload: tokenJSON(refresh: "r1"))
        let result = try await AntigravityUsageClient(executable: ok, timeout: 20)
            .fetch(credential: saved, profileDirectory: root.appendingPathComponent("p1"), identityCache: cache)
        XCTAssertNil(result.refreshed)
        let failing = try Synthetic.script("exit 2", in: root, name: "agy-fail")
        do { _ = try await AntigravityUsageClient(executable: failing, timeout: 20).fetch(installation: .isolated(at: root.appendingPathComponent("p2"))); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("could not read usage")) }
    }

    func testMissingExecutableReportsInstallGuidance() async {
        let missing = root.appendingPathComponent("no-such-agy")
        do { _ = try await AntigravityUsageClient(executable: missing, timeout: 5).fetch(installation: .isolated(at: root.appendingPathComponent("p"))); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("Cannot start")) }
    }
}
