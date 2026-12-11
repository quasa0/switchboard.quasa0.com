import Foundation
import Darwin

/// An opaque snapshot of one provider's live login. Providers define the payload bytes; the repository
/// only stores, compares, and restores them. Payloads contain tokens and never leave the Keychain vault.
public struct ProviderCredential: Codable, Equatable, Sendable {
    public var payload: Data
    public init(payload: Data) { self.payload = payload }
}

/// The provider-specific half of account management: where the live login lives and how to read
/// its identity without a network request.
public protocol ProviderLiveLogin: AnyObject {
    /// Nil means signed out. An unreadable or unsupported store throws, never reports "absent".
    func current() throws -> ProviderCredential?
    /// Parses stored identity. Must not use the network.
    func identity(of credential: ProviderCredential) throws -> CurrentLogin
    /// Replaces only the provider's login. Fails without writing when the live state differs from `expected`.
    func apply(_ target: ProviderCredential, ifUnchangedFrom expected: ProviderCredential?) throws
}

/// Account vault shared by Antigravity, Grok, and Cursor. Claude and ChatGPT keep their dedicated
/// repositories because they carry provider-specific recovery history.
public final class ProviderAccountRepository {
    public let provider: SubscriptionProvider
    public let directory: URL
    public let secrets: SecretStore
    public let live: ProviderLiveLogin
    public let vaultService: String
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private static let previousLoginAccount = "previous-login"

    public init(provider: SubscriptionProvider, directory: URL, secrets: SecretStore,
                live: ProviderLiveLogin, vaultService: String) {
        self.provider = provider; self.directory = directory; self.secrets = secrets
        self.live = live; self.vaultService = vaultService
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    }

    public func withLock<T>(_ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent("accounts.lock").path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw SwitchboardError.message("Cannot open the \(provider.displayName) account lock.") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw SwitchboardError.message("Another Switchboard window is updating \(provider.displayName) accounts. Try again.")
        }
        defer { flock(fd, LOCK_UN) }
        return try operation()
    }

    // MARK: Reading

    public func accounts() throws -> [SavedAccount] {
        let file = directory.appendingPathComponent("accounts.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try decoder.decode([SavedAccount].self, from: Data(contentsOf: file))
    }

    private func save(_ accounts: [SavedAccount]) throws {
        try privateWrite(encoder.encode(accounts), to: directory.appendingPathComponent("accounts.json"))
    }

    public func credential(for id: UUID) throws -> ProviderCredential {
        guard let data = try secrets.read(service: vaultService, account: id.uuidString) else {
            throw SwitchboardError.message("The saved \(provider.displayName) login is missing. Sign in and save this account again.")
        }
        let credential = try decoder.decode(ProviderCredential.self, from: data)
        _ = try live.identity(of: credential)
        return credential
    }

    public func state() throws -> SwitchboardState {
        let accounts = try accounts()
        let credential = try live.current()
        let current = try credential.map { try live.identity(of: $0) }
        return SwitchboardState(accounts: accounts, current: current, activeID: accounts.first {
            $0.accountUUID == current?.accountUUID && $0.organizationUUID == current?.organizationUUID
        }?.id)
    }

    // MARK: Saving

    @discardableResult
    public func capture(_ credential: ProviderCredential, label: String = "") throws -> SavedAccount {
        let identity = try live.identity(of: credential)
        var accounts = try accounts()
        let index = accounts.firstIndex { $0.accountUUID == identity.accountUUID && $0.organizationUUID == identity.organizationUUID }
        var account = index.map { accounts[$0] } ?? SavedAccount(label: identity.email, email: identity.email,
            accountUUID: identity.accountUUID, organizationUUID: identity.organizationUUID, plan: identity.plan)
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { account.label = String(trimmed.prefix(80)) }
        account.email = identity.email
        // Identity-only plans are placeholders. Keep a plan the provider reported earlier.
        if !identity.plan.isEmpty { account.plan = identity.plan }
        let previous = try secrets.read(service: vaultService, account: account.id.uuidString)
        if let index { accounts[index] = account } else { accounts.append(account) }
        do {
            try secrets.write(encoder.encode(credential), service: vaultService, account: account.id.uuidString)
            try save(accounts)
        } catch {
            if let previous { try? secrets.write(previous, service: vaultService, account: account.id.uuidString) }
            else { try? secrets.delete(service: vaultService, account: account.id.uuidString) }
            throw error
        }
        return account
    }

    public func captureCurrent(label: String) throws {
        guard let credential = try live.current() else {
            throw SwitchboardError.message("No \(provider.displayName) subscription login was found in \(provider.cliName). Choose Sign in to add one.")
        }
        try capture(credential, label: label)
    }

    /// Copies refreshed live tokens into the vault when the live login is a saved account.
    /// Never creates an account and never overwrites a login for a different identity.
    public func collectLiveRotation() throws {
        guard let credential = try live.current(), let identity = try? live.identity(of: credential),
              try accounts().contains(where: {
                  $0.accountUUID == identity.accountUUID && $0.organizationUUID == identity.organizationUUID
              }) else { return }
        try capture(credential)
    }

    /// Stores a rotated login produced by an isolated usage run for the same saved account.
    public func store(_ credential: ProviderCredential, for id: UUID) throws {
        guard let account = try accounts().first(where: { $0.id == id }) else { return }
        let identity = try live.identity(of: credential)
        guard identity.accountUUID == account.accountUUID, identity.organizationUUID == account.organizationUUID else {
            throw SwitchboardError.message("The refreshed \(provider.displayName) login belongs to another account. The saved login was kept.")
        }
        try secrets.write(encoder.encode(credential), service: vaultService, account: id.uuidString)
    }

    // MARK: Switching

    public func activate(_ id: UUID) throws {
        guard try accounts().contains(where: { $0.id == id }) else {
            throw SwitchboardError.message("This \(provider.displayName) account is no longer saved.")
        }
        let before = try live.current()
        // Save the outgoing login first, so token rotation since the last check is never lost.
        // An unidentifiable live login is never replaced: it could be the only copy.
        if let before { try capture(before) }
        let target = try credential(for: id)
        if let before { try secrets.write(encoder.encode(before), service: vaultService, account: Self.previousLoginAccount) }
        try live.apply(target, ifUnchangedFrom: before)
    }

    // MARK: Metadata

    public func rename(_ id: UUID, label: String) throws {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SwitchboardError.message("Enter an account name.") }
        var accounts = try accounts()
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[index].label = String(trimmed.prefix(80))
        try save(accounts)
    }

    public func setRenewal(_ id: UUID, date: Date?) throws {
        var accounts = try accounts()
        guard let index = accounts.firstIndex(where: { $0.id == id }) else {
            throw SwitchboardError.message("This \(provider.displayName) account is no longer saved.")
        }
        accounts[index].renewalAt = date
        try save(accounts)
    }

    public func setAllowanceMultiplier(_ id: UUID, multiplier: Int?) throws {
        if let multiplier, !SavedAccount.allowanceMultiplierRange.contains(multiplier) {
            throw SwitchboardError.message("Enter an allowance multiplier from 1 to 100.")
        }
        var accounts = try accounts()
        guard let index = accounts.firstIndex(where: { $0.id == id }) else {
            throw SwitchboardError.message("This \(provider.displayName) account is no longer saved.")
        }
        accounts[index].allowanceMultiplier = multiplier
        try save(accounts)
    }

    public func remove(_ id: UUID) throws {
        let existing = try accounts()
        let previous = try secrets.read(service: vaultService, account: id.uuidString)
        do {
            try secrets.delete(service: vaultService, account: id.uuidString)
            try save(existing.filter { $0.id != id })
        } catch {
            if let previous { try? secrets.write(previous, service: vaultService, account: id.uuidString) }
            throw error
        }
        // Deleting the saved copy never signs the provider's client out.
        try? FileManager.default.removeItem(at: profileDirectory(id))
    }

    /// Stores a usage snapshot. A failed read never reaches here, so a previous snapshot survives it.
    public func updateUsage(_ id: UUID, usage: UsageSnapshot) throws {
        var accounts = try accounts()
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        var updated = usage
        // Calibration needs both general windows and a plan name; other providers have no learned scale.
        updated.allowanceCalibration = nil
        accounts[index].usage = updated
        if let reported = updated.reportedPlan, !reported.isEmpty { accounts[index].plan = reported }
        try save(accounts)
    }

    /// A private working directory for this account's isolated usage runs.
    public func profileDirectory(_ id: UUID) -> URL {
        directory.appendingPathComponent("profiles/\(id.uuidString)", isDirectory: true)
    }
}
