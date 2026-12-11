import Foundation
import SwitchboardCore

/// Shared vault operations for the providers that use `ProviderAccountRepository`.
protocol AccountVaultEngine: SubscriptionEngine {
    var repository: ProviderAccountRepository { get }
    var isChecking: Bool { get }
}

extension AccountVaultEngine {
    func savedAccounts() throws -> [SavedAccount] { try repository.withLock { try repository.accounts() } }
    func state() async throws -> SwitchboardState { try repository.withLock { try repository.state() } }
    func saveCurrent(label: String) async throws { try repository.withLock { try repository.captureCurrent(label: label) } }
    func activate(_ id: UUID) throws {
        guard !isChecking else { throw SwitchboardError.message("Wait for the usage check to finish, then switch accounts.") }
        try repository.withLock { try repository.activate(id) }
    }
    func rename(_ id: UUID, label: String) throws { try repository.withLock { try repository.rename(id, label: label) } }
    func setRenewal(_ id: UUID, date: Date?) throws { try repository.withLock { try repository.setRenewal(id, date: date) } }
    func setAllowanceMultiplier(_ id: UUID, multiplier: Int?) throws {
        try repository.withLock { try repository.setAllowanceMultiplier(id, multiplier: multiplier) }
    }
    func remove(_ id: UUID) throws { try repository.withLock { try repository.remove(id) } }
    func submitLoginCode(_ code: String) throws {
        throw SwitchboardError.message("Complete the sign-in in your browser, then save the new login.")
    }
}

private func supportDirectory(_ name: String) -> URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Switchboard/\(name)")
}

// MARK: Grok

actor GrokAccountEngine: AccountVaultEngine {
    let repository: ProviderAccountRepository
    private var login: ProviderLoginSession?
    private var refreshing = false
    var isChecking: Bool { refreshing }

    init() {
        repository = ProviderAccountRepository(provider: .grok, directory: supportDirectory("grok"), secrets: KeychainStore(),
                                               live: GrokLiveLogin(), vaultService: "com.quasa0.switchboard.grok-accounts")
    }

    func usage(_ id: UUID) async throws {
        refreshing = true
        defer { refreshing = false }
        let credential = try repository.withLock { () -> ProviderCredential in
            // Grok rotates its own tokens. Keep the vault at least as new as the live file.
            try repository.collectLiveRotation()
            return try repository.credential(for: id)
        }
        let snapshot = try await GrokUsageClient().fetch(credential: credential)
        try Task.checkCancellation()
        try repository.withLock { try repository.updateUsage(id, usage: snapshot) }
    }

    func beginLogin() throws {
        guard login == nil else { return }
        let directory = repository.directory.appendingPathComponent("login/\(UUID().uuidString)")
        let installation = GrokInstallation.isolated(at: directory)
        let session = try ProviderLoginSession(provider: .grok, directory: directory, executable: GrokExecutable.find(),
                                               arguments: ["login", "--oauth"], environment: installation.configurationEnvironment,
                                               removingEnvironmentPrefixes: ["GROK_", "XAI_"])
        do { try session.start(); login = session }
        catch { session.stop(); try? FileManager.default.removeItem(at: directory); throw error }
    }

    func loginURL() -> URL? { login?.authorizationURL }

    func finishLogin(label: String) throws {
        guard let login else { throw SwitchboardError.message("Start a new sign-in first.") }
        try login.checkFinished()
        let installation = GrokInstallation.isolated(at: login.directory)
        guard let credential = try GrokLiveLogin(installation: installation).current() else {
            throw SwitchboardError.message("Grok Build has not saved a login yet.")
        }
        try repository.withLock { _ = try repository.capture(credential, label: label) }
        try cancelLogin()
    }

    func cancelLogin() throws {
        guard let login else { return }
        login.stop()
        try? FileManager.default.removeItem(at: login.directory)
        self.login = nil
    }
    func shutdown() { try? cancelLogin() }
}

// MARK: Cursor

actor CursorAccountEngine: AccountVaultEngine {
    let repository: ProviderAccountRepository
    private var login: ProviderLoginSession?
    private var refreshing = false
    var isChecking: Bool { refreshing }

    init() {
        repository = ProviderAccountRepository(provider: .cursor, directory: supportDirectory("cursor"), secrets: KeychainStore(),
                                               live: CursorLiveLogin(), vaultService: "com.quasa0.switchboard.cursor-accounts")
    }

    func usage(_ id: UUID) async throws {
        refreshing = true
        defer { refreshing = false }
        let credential = try repository.withLock { () -> ProviderCredential in
            try repository.collectLiveRotation()
            return try repository.credential(for: id)
        }
        let snapshot = try await CursorUsageClient().fetch(credential: credential)
        try Task.checkCancellation()
        try repository.withLock { try repository.updateUsage(id, usage: snapshot) }
    }

    func beginLogin() throws {
        guard login == nil else { return }
        let directory = repository.directory.appendingPathComponent("login/\(UUID().uuidString)")
        let installation = CursorInstallation.isolated(at: directory)
        // The file credential store keeps the new login out of the Keychain and out of the current login.
        let session = try ProviderLoginSession(provider: .cursor, directory: directory, executable: CursorExecutable.find(),
                                               arguments: ["login"], environment: installation.configurationEnvironment,
                                               removingEnvironmentPrefixes: ["CURSOR_", "AGENT_CLI_"])
        do { try session.start(); login = session }
        catch { session.stop(); try? FileManager.default.removeItem(at: directory); throw error }
    }

    func loginURL() -> URL? { login?.authorizationURL }

    func finishLogin(label: String) async throws {
        guard let login else { throw SwitchboardError.message("Start a new sign-in first.") }
        try login.checkFinished()
        let installation = CursorInstallation.isolated(at: login.directory)
        let store = CursorLiveLogin(installation: installation)
        // Cursor Agent records the account email after its first dashboard sync. Trigger it in the private profile.
        if (try? store.current()) == nil {
            await store.recordIdentity(executable: try CursorExecutable.find(), workingDirectory: login.directory)
        }
        guard let credential = try store.current() else {
            throw SwitchboardError.message("Cursor Agent has not saved a login yet.")
        }
        try repository.withLock { _ = try repository.capture(credential, label: label) }
        try cancelLogin()
    }

    func cancelLogin() throws {
        guard let login else { return }
        login.stop()
        try? FileManager.default.removeItem(at: login.directory)
        self.login = nil
    }
    func shutdown() { try? cancelLogin() }
}

// MARK: Antigravity

actor AntigravityAccountEngine: AccountVaultEngine {
    let repository: ProviderAccountRepository
    private let live: AntigravityLiveLogin
    private var refreshing = false
    var isChecking: Bool { refreshing }

    init() {
        let directory = supportDirectory("antigravity")
        live = AntigravityLiveLogin(identityCache: AntigravityIdentityCache(file: directory.appendingPathComponent("identity-cache.json")))
        repository = ProviderAccountRepository(provider: .antigravity, directory: directory, secrets: KeychainStore(),
                                               live: live, vaultService: "com.quasa0.switchboard.antigravity-accounts")
    }

    /// The live login's email is not stored on disk. Resolve it once per Google grant, then cache it.
    private func resolveLiveIdentity() async throws {
        try await live.resolveIdentity(executable: { try AntigravityExecutable.find() })
    }

    func state() async throws -> SwitchboardState {
        try await resolveLiveIdentity()
        return try repository.withLock { try repository.state() }
    }

    func saveCurrent(label: String) async throws {
        try await resolveLiveIdentity()
        try repository.withLock { try repository.captureCurrent(label: label) }
    }

    func usage(_ id: UUID) async throws {
        refreshing = true
        defer { refreshing = false }
        let executable = try AntigravityExecutable.find()
        let (credential, isLive) = try repository.withLock { () -> (ProviderCredential, Bool) in
            try? repository.collectLiveRotation()
            let saved = try repository.credential(for: id)
            let liveCredential = try? live.current()
            let identity = try repository.live.identity(of: saved)
            let isLive = liveCredential.flatMap { try? repository.live.identity(of: $0) }
                .map { $0.accountUUID == identity.accountUUID } ?? false
            return (saved, isLive)
        }
        let client = AntigravityUsageClient(executable: executable)
        let snapshot: UsageSnapshot
        if isLive {
            // The active login: let the CLI read and refresh the live store directly.
            snapshot = try await client.fetch(installation: AntigravityInstallation())
            try repository.withLock { try? repository.collectLiveRotation() }
        } else {
            // Inactive accounts use a private file-store profile. The Keychain is never touched.
            let result = try await client.fetch(credential: credential, profileDirectory: repository.profileDirectory(id),
                                                identityCache: live.identityCache)
            snapshot = result.usage
            // The CLI may have renewed the access token. Keep the saved copy current.
            if let refreshed = result.refreshed { try? repository.withLock { try repository.store(refreshed, for: id) } }
        }
        try Task.checkCancellation()
        try repository.withLock { try repository.updateUsage(id, usage: snapshot) }
    }

    // Antigravity's sign-in has no isolated mode: `agy` stores one login in the shared Keychain item.
    func beginLogin() throws {
        throw SwitchboardError.message("Sign in with /login in agy, then choose Save current login.")
    }
    func finishLogin(label: String) throws {
        throw SwitchboardError.message("Sign in with /login in agy, then choose Save current login.")
    }
    func cancelLogin() throws {}
    func shutdown() {}
}
