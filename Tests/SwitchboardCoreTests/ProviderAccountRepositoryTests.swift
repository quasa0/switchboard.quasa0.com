import Foundation
import XCTest
@testable import SwitchboardCore

/// An in-memory live login. Payload `identity:<id>:<email>` identifies an account; anything else is unidentifiable.
final class FakeLiveLogin: ProviderLiveLogin {
    var stored: ProviderCredential?
    var beforeApply: (() -> Void)?
    var failApply = false

    func current() throws -> ProviderCredential? { stored }

    func identity(of credential: ProviderCredential) throws -> CurrentLogin {
        let parts = String(decoding: credential.payload, as: UTF8.self).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts[0] == "identity" else {
            throw SwitchboardError.message("Unidentifiable synthetic login.")
        }
        return CurrentLogin(email: String(parts[2]), accountUUID: String(parts[1]), organizationUUID: "", plan: "")
    }

    func apply(_ target: ProviderCredential, ifUnchangedFrom expected: ProviderCredential?) throws {
        beforeApply?()
        if failApply { throw SwitchboardError.message("Synthetic write failure.") }
        guard stored == expected else { throw SwitchboardError.message("Synthetic login changed.") }
        stored = target
    }

    static func login(_ id: String, token: String = "t") -> ProviderCredential {
        ProviderCredential(payload: Data("identity:\(id):\(id)@example.test:\(token)".utf8))
    }
}

final class ProviderAccountRepositoryTests: XCTestCase {
    var root: URL!
    var secrets: MemorySecretStore!
    var live: FakeLiveLogin!
    var repository: ProviderAccountRepository!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ProviderRepo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        secrets = MemorySecretStore()
        live = FakeLiveLogin()
        repository = ProviderAccountRepository(provider: .grok, directory: root, secrets: secrets, live: live,
                                               vaultService: "synthetic.vault")
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func testCaptureDeduplicatesByIdentityAndKeepsNameWhenRecaptured() throws {
        let first = try repository.capture(FakeLiveLogin.login("a"), label: "Personal")
        let again = try repository.capture(FakeLiveLogin.login("a", token: "rotated"))
        XCTAssertEqual(first.id, again.id)
        XCTAssertEqual(try repository.accounts().count, 1)
        XCTAssertEqual(try repository.accounts().first?.label, "Personal")
        XCTAssertEqual(try repository.credential(for: first.id), FakeLiveLogin.login("a", token: "rotated"))
    }

    func testStateMarksTheLiveAccountActiveAndReportsUnsavedLogin() throws {
        let saved = try repository.capture(FakeLiveLogin.login("a"))
        live.stored = FakeLiveLogin.login("a")
        XCTAssertEqual(try repository.state().activeID, saved.id)
        live.stored = FakeLiveLogin.login("b")
        let state = try repository.state()
        XCTAssertNil(state.activeID)
        XCTAssertEqual(state.current?.email, "b@example.test")
    }

    func testActivateSavesRotatedOutgoingLoginThenReplacesLiveLogin() throws {
        let first = try repository.capture(FakeLiveLogin.login("a"))
        let second = try repository.capture(FakeLiveLogin.login("b"))
        live.stored = FakeLiveLogin.login("a", token: "rotated-live")
        try repository.activate(second.id)
        XCTAssertEqual(live.stored, FakeLiveLogin.login("b"))
        XCTAssertEqual(try repository.credential(for: first.id), FakeLiveLogin.login("a", token: "rotated-live"),
                       "Token rotation before the switch must reach the vault.")
        XCTAssertNotNil(secrets.values[SecretKey(service: "synthetic.vault", account: "previous-login")])
    }

    func testActivateRefusesWhenLiveLoginChangesDuringTheSwitch() throws {
        _ = try repository.capture(FakeLiveLogin.login("a"))
        let second = try repository.capture(FakeLiveLogin.login("b"))
        live.stored = FakeLiveLogin.login("a")
        live.beforeApply = { [live] in live?.stored = FakeLiveLogin.login("a", token: "changed-by-cli") }
        XCTAssertThrowsError(try repository.activate(second.id))
        XCTAssertEqual(live.stored, FakeLiveLogin.login("a", token: "changed-by-cli"), "A concurrent login must survive.")
    }

    func testActivateNeverReplacesAnUnidentifiableLiveLogin() throws {
        let saved = try repository.capture(FakeLiveLogin.login("a"))
        live.stored = ProviderCredential(payload: Data("opaque-login-that-cannot-be-identified".utf8))
        XCTAssertThrowsError(try repository.activate(saved.id))
        XCTAssertEqual(live.stored?.payload, Data("opaque-login-that-cannot-be-identified".utf8))
    }

    func testActivateAutoSavesAnUnsavedOutgoingLogin() throws {
        let saved = try repository.capture(FakeLiveLogin.login("a"))
        live.stored = FakeLiveLogin.login("unsaved")
        try repository.activate(saved.id)
        XCTAssertEqual(try repository.accounts().map(\.email).sorted(), ["a@example.test", "unsaved@example.test"])
    }

    func testCollectLiveRotationNeverCreatesAnAccountOrCrossesIdentities() throws {
        let saved = try repository.capture(FakeLiveLogin.login("a"))
        live.stored = FakeLiveLogin.login("stranger")
        try repository.collectLiveRotation()
        XCTAssertEqual(try repository.accounts().count, 1)
        live.stored = FakeLiveLogin.login("a", token: "rotated")
        try repository.collectLiveRotation()
        XCTAssertEqual(try repository.credential(for: saved.id), FakeLiveLogin.login("a", token: "rotated"))
        XCTAssertThrowsError(try repository.store(FakeLiveLogin.login("stranger"), for: saved.id))
    }

    func testRemoveDeletesVaultCopyButNeverTouchesLiveLogin() throws {
        let saved = try repository.capture(FakeLiveLogin.login("a"))
        live.stored = FakeLiveLogin.login("a")
        try repository.remove(saved.id)
        XCTAssertTrue(try repository.accounts().isEmpty)
        XCTAssertNil(secrets.values[SecretKey(service: "synthetic.vault", account: saved.id.uuidString)])
        XCTAssertEqual(live.stored, FakeLiveLogin.login("a"))
    }

    func testUsageUpdatePersistsMetadataAndReportedPlanWithoutCalibration() throws {
        let saved = try repository.capture(FakeLiveLogin.login("a"))
        var usage = UsageSnapshot(sevenDay: UsageWindow(utilization: 12, resetsAt: nil), reportedPlan: "SuperGrok Heavy")
        usage.allowanceCalibration = nil
        try repository.updateUsage(saved.id, usage: usage)
        let stored = try XCTUnwrap(repository.accounts().first)
        XCTAssertEqual(stored.usage, usage)
        XCTAssertEqual(SubscriptionProvider.grok.planLabel(stored.plan), "SuperGrok Heavy")
    }

    func testMetadataEditsPersistAndValidate() throws {
        let saved = try repository.capture(FakeLiveLogin.login("a"))
        try repository.rename(saved.id, label: "  Studio  ")
        XCTAssertEqual(try repository.accounts().first?.label, "Studio")
        XCTAssertThrowsError(try repository.rename(saved.id, label: "   "))
        XCTAssertThrowsError(try repository.setAllowanceMultiplier(saved.id, multiplier: 0))
        let date = Date(timeIntervalSince1970: 1_900_000_000)
        try repository.setRenewal(saved.id, date: date)
        XCTAssertEqual(try repository.accounts().first?.renewalAt, date)
    }

    func testFailedVaultWriteLeavesPreviousCopyIntact() throws {
        let saved = try repository.capture(FakeLiveLogin.login("a"))
        secrets.beforeWrite = { _ in throw SwitchboardError.message("Synthetic Keychain failure.") }
        XCTAssertThrowsError(try repository.capture(FakeLiveLogin.login("a", token: "new")))
        secrets.beforeWrite = nil
        XCTAssertEqual(try repository.credential(for: saved.id), FakeLiveLogin.login("a"))
    }
}
