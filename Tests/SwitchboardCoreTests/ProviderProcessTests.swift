import Foundation
import XCTest
@testable import SwitchboardCore

final class ProviderProcessTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws { root = try Synthetic.temporaryDirectory("ProviderProcess") }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func runner(_ script: String, timeout: TimeInterval = 10, maximum: Int = 2 * 1024 * 1024) throws -> ProviderProcessRunner {
        ProviderProcessRunner(executable: try Synthetic.script(script, in: root), arguments: [], environment: ["PATH": "/usr/bin:/bin"],
                              workingDirectory: root, timeout: timeout, maximumOutput: maximum, subject: "the fake CLI")
    }

    func testCapturesStdoutAndStatusAndDiscardsStderr() throws {
        let output = try runner("echo visible; echo secret-diagnostic >&2; exit 3").run()
        XCTAssertEqual(output.status, 3)
        XCTAssertEqual(String(decoding: output.stdout, as: UTF8.self), "visible\n")
    }

    func testPassesOnlyTheGivenEnvironment() throws {
        setenv("SYNTHETIC_PROVIDER_SECRET", "leak", 1)
        defer { unsetenv("SYNTHETIC_PROVIDER_SECRET") }
        let output = try runner(#"echo "${SYNTHETIC_PROVIDER_SECRET-unset}""#).run()
        XCTAssertEqual(String(decoding: output.stdout, as: UTF8.self), "unset\n")
    }

    func testTimeoutKillsTheChildPromptly() throws {
        let marker = root.appendingPathComponent("survived")
        let started = Date()
        XCTAssertThrowsError(try runner("sleep 30; touch '\(marker.path)'", timeout: 0.4).run()) {
            XCTAssertTrue($0.localizedDescription.contains("did not respond in time"))
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testExcessOutputIsRejected() throws {
        XCTAssertThrowsError(try runner("yes synthetic | head -c 200000", maximum: 4096).run()) {
            XCTAssertTrue($0.localizedDescription.contains("too much output"))
        }
    }

    func testCancellationStopsAnAsyncRun() async throws {
        let task = Task { try await self.runner("sleep 30", timeout: 60).runAsync() }
        try await Task.sleep(nanoseconds: 300_000_000)
        let started = Date()
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testBaseEnvironmentKeepsOnlyOperatingSystemEssentials() {
        setenv("OPENAI_API_KEY", "synthetic", 1); setenv("XAI_API_KEY", "synthetic", 1)
        defer { unsetenv("OPENAI_API_KEY"); unsetenv("XAI_API_KEY") }
        let environment = ProviderProcessRunner.baseEnvironment()
        XCTAssertNil(environment["OPENAI_API_KEY"])
        XCTAssertNil(environment["XAI_API_KEY"])
        XCTAssertNotNil(environment["PATH"])
    }

    // MARK: Keychain output decoding

    func testHexOutputDecodesOnlyWhenTheBytesAreNotPlainText() {
        let binary = Data([0x00, 0x01, 0xFF, 0x10])
        let hex = Data(binary.map { String(format: "%02x", $0) }.joined().utf8)
        XCTAssertEqual(SecurityKeychainItem.decodeHexOutput(hex), binary)
        // A printable secret that happens to be valid hex must not be mangled.
        let lookalike = Data("48656c6c6f".utf8)
        XCTAssertEqual(SecurityKeychainItem.decodeHexOutput(lookalike), lookalike)
        let jwt = Data(Synthetic.jwt(["sub": "1"]).utf8)
        XCTAssertEqual(SecurityKeychainItem.decodeHexOutput(jwt), jwt)
    }

    // MARK: Login session

    func session(_ script: String, environment: [String: String] = [:], scrub: [String] = []) throws -> ProviderLoginSession {
        try ProviderLoginSession(provider: .grok, directory: root.appendingPathComponent("login-\(UUID().uuidString)"),
                                 executable: try Synthetic.script(script, in: root, name: "login-\(UUID().uuidString)"), arguments: [],
                                 environment: environment, removingEnvironmentPrefixes: scrub)
    }

    func waitUntil(_ timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline { if condition() { return true }; Thread.sleep(forTimeInterval: 0.05) }
        return condition()
    }

    func testSessionSurfacesTheFirstHTTPSLinkAndFinishesSuccessfully() throws {
        let login = try session("echo 'Open https://auth.example.test/authorize?code=abc. to sign in'; sleep 0.3")
        try login.start()
        XCTAssertThrowsError(try login.checkFinished(), "A running sign-in is not finished.")
        XCTAssertTrue(waitUntil { login.authorizationURL != nil })
        XCTAssertEqual(login.authorizationURL?.absoluteString, "https://auth.example.test/authorize?code=abc")
        XCTAssertTrue(waitUntil { !login.isRunning })
        XCTAssertNoThrow(try login.checkFinished())
        login.stop()
    }

    func testSessionIgnoresNonHTTPSLinksAndReportsFailedExit() throws {
        let login = try session("echo 'see http://insecure.example.test/x'; exit 4")
        try login.start()
        XCTAssertTrue(waitUntil { !login.isRunning })
        XCTAssertNil(login.authorizationURL)
        XCTAssertThrowsError(try login.checkFinished())
        login.stop()
    }

    func testSessionScrubsInheritedCredentialsAndPointsTheCLIAtThePrivateFolder() throws {
        setenv("XAI_API_KEY", "synthetic-leak", 1); setenv("GROK_HOME", "/nonexistent-user-home", 1)
        defer { unsetenv("XAI_API_KEY"); unsetenv("GROK_HOME") }
        let marker = root.appendingPathComponent("env-\(UUID().uuidString).txt")
        let private_ = root.appendingPathComponent("private-home")
        let login = try session(#"echo "${XAI_API_KEY-unset}|$GROK_HOME|$HOME" > '\#(marker.path)'"#,
                                environment: ["GROK_HOME": private_.appendingPathComponent(".grok").path, "HOME": private_.path],
                                scrub: ["XAI_", "GROK_"])
        try login.start()
        XCTAssertTrue(waitUntil { !login.isRunning })
        let text = try String(contentsOf: marker).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(text, "unset|\(private_.path)/.grok|\(private_.path)")
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: private_.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        login.stop()
    }

    func testStopTerminatesALongRunningSignInAndIsIdempotent() throws {
        let login = try session("sleep 60")
        try login.start()
        XCTAssertTrue(login.isRunning)
        XCTAssertThrowsError(try login.start(), "A session starts once.")
        login.stop()
        XCTAssertFalse(login.isRunning)
        login.stop()
    }

    func testMissingExecutableFailsToStartWithGuidance() throws {
        let login = try ProviderLoginSession(provider: .cursor, directory: root.appendingPathComponent("l"), executable: root.appendingPathComponent("nope"),
                                             arguments: [], environment: [:], removingEnvironmentPrefixes: [])
        XCTAssertThrowsError(try login.start()) { XCTAssertTrue($0.localizedDescription.contains("Cursor Agent")) }
    }
}
