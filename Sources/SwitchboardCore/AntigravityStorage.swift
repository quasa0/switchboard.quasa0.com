import Foundation
import CryptoKit
import Darwin

/// Antigravity's CLI (`agy`) stores one Google OAuth login. On macOS it is the generic-password Keychain
/// item with service `gemini` and account `antigravity`. When the Keychain is unavailable it falls back to
/// `~/.gemini/antigravity-cli/antigravity-oauth-token`. `HOME` relocates the file store, and `SSH_TTY`
/// forces `agy` to use it, which gives private profiles that never touch the Keychain.
public struct AntigravityInstallation: Sendable, Equatable {
    public let home: URL
    public let usesKeychain: Bool
    public let configurationEnvironment: [String: String]
    public var tokenFile: URL { home.appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token") }

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home.standardizedFileURL
        usesKeychain = true
        configurationEnvironment = [:]
    }

    private init(directory: URL) {
        home = directory.standardizedFileURL.appendingPathComponent("home")
        usesKeychain = false
        configurationEnvironment = ["HOME": home.path, "SSH_TTY": "/dev/null"]
    }

    /// A private profile for one saved account's usage checks.
    public static func isolated(at directory: URL) -> AntigravityInstallation { .init(directory: directory) }
}

/// The stored token item. The raw bytes are preserved exactly, including `go-keyring` wrapping, so a
/// switch writes back what `agy` itself wrote.
struct AntigravityToken: Equatable {
    enum Encoding: Equatable { case plain, base64, hex }
    static let base64Prefix = "go-keyring-base64:"
    static let hexPrefix = "go-keyring-encoded:"

    let raw: Data
    let encoding: Encoding
    let object: [String: Any]

    static func == (lhs: AntigravityToken, rhs: AntigravityToken) -> Bool { lhs.raw == rhs.raw }

    init(raw: Data) throws {
        self.raw = raw
        guard raw.count <= 1_048_576, let text = String(data: raw, encoding: .utf8) else { throw Self.invalid() }
        var json = Data(text.utf8)
        var encoding = Encoding.plain
        if text.hasPrefix(Self.base64Prefix), let decoded = Data(base64Encoded: String(text.dropFirst(Self.base64Prefix.count))) {
            json = decoded; encoding = .base64
        } else if text.hasPrefix(Self.hexPrefix),
                  let decoded = ClaudeCredentialHelper.decodeHex(Data(text.dropFirst(Self.hexPrefix.count).utf8)) {
            json = decoded; encoding = .hex
        }
        guard let object = ProviderJSON.object(json) else { throw Self.invalid() }
        self.encoding = encoding; self.object = object
        guard refreshToken != nil else { throw Self.invalid() }
    }

    private var token: [String: Any] { object["token"] as? [String: Any] ?? object }
    var accessToken: String? { (token["access_token"] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    var refreshToken: String? { (token["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    var idToken: String? { ((object["id_token"] as? String) ?? (token["id_token"] as? String)).flatMap { $0.isEmpty ? nil : $0 } }
    var expiry: Date? { ProviderJSON.date(token["expiry"]) }

    /// Stable across access-token refreshes, so it names the Google grant without exposing it.
    var grantKey: String {
        SHA256.hash(data: Data((refreshToken ?? "").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The token JSON `agy` reads from its file store, without Keychain wrapping.
    var fileData: Data {
        get throws { try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) }
    }

    /// Re-wraps refreshed JSON in the encoding this item already used.
    func reencoded(_ json: Data) -> Data {
        switch encoding {
        case .plain: return json
        case .base64: return Data((Self.base64Prefix + json.base64EncodedString()).utf8)
        case .hex: return Data((Self.hexPrefix + json.map { String(format: "%02x", $0) }.joined()).utf8)
        }
    }

    private static func invalid() -> SwitchboardError {
        .message("This is not a reusable Antigravity login. Sign in with the Antigravity CLI, then save the account.")
    }
}

/// Maps a Google grant to its account identity. Stores only an email, a Google user ID, and a hash.
/// Entries come from a Google userinfo lookup at save time, so reading the active login needs no network.
public final class AntigravityIdentityCache {
    struct Entry: Codable, Equatable { var email: String; var userID: String }
    private let file: URL
    private var entries: [String: Entry]

    public init(file: URL) {
        self.file = file
        entries = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: file))) ?? [:]
    }

    func entry(for token: AntigravityToken) -> Entry? { entries[token.grantKey] }

    func remember(_ entry: Entry, for token: AntigravityToken) throws {
        entries[token.grantKey] = entry
        try privateWrite(JSONEncoder().encode(entries), to: file)
    }
}

public final class AntigravityLiveLogin: ProviderLiveLogin {
    public let installation: AntigravityInstallation
    public let identityCache: AntigravityIdentityCache
    private let keychain: KeychainItemAccess

    public init(installation: AntigravityInstallation = AntigravityInstallation(), identityCache: AntigravityIdentityCache) {
        self.installation = installation; self.identityCache = identityCache
        keychain = SecurityKeychainItem(service: "gemini", account: "antigravity", subject: "Antigravity")
    }

    init(installation: AntigravityInstallation, identityCache: AntigravityIdentityCache, keychain: KeychainItemAccess) {
        self.installation = installation; self.identityCache = identityCache; self.keychain = keychain
    }

    private enum Backend { case keychain, file }

    private func readFile() throws -> Data? {
        var attributes = stat()
        if lstat(installation.tokenFile.path, &attributes) != 0 {
            if errno == ENOENT { return nil }
            throw SwitchboardError.message("Antigravity's token file could not be read. No login was changed.")
        }
        guard attributes.st_mode & S_IFMT == S_IFREG, attributes.st_size <= 1_048_576 else {
            throw SwitchboardError.message("Antigravity's token file must be a regular file. No login was changed.")
        }
        return try Data(contentsOf: installation.tokenFile)
    }

    /// A Keychain item wins over a leftover file, matching how `agy` chooses its store. A locked
    /// Keychain throws; it is never evidence that the login is absent.
    private func read() throws -> (Backend, Data)? {
        if installation.usesKeychain, let data = try keychain.read() { return (.keychain, data) }
        if let data = try readFile() { return (.file, data) }
        return nil
    }

    public func current() throws -> ProviderCredential? {
        guard let (_, data) = try read() else { return nil }
        _ = try AntigravityToken(raw: data)
        return ProviderCredential(payload: data)
    }

    public func identity(of credential: ProviderCredential) throws -> CurrentLogin {
        let token = try AntigravityToken(raw: credential.payload)
        if let identity = Self.identity(fromIDToken: token) { return identity }
        guard let known = identityCache.entry(for: token) else { throw AntigravityIdentityUnknown() }
        return CurrentLogin(email: known.email, accountUUID: known.userID, organizationUUID: "", plan: "")
    }

    static func identity(fromIDToken token: AntigravityToken) -> CurrentLogin? {
        guard let claims = token.idToken.flatMap(ProviderJSON.jwtClaims),
              let email = claims["email"] as? String, !email.isEmpty,
              let subject = claims["sub"] as? String, !subject.isEmpty else { return nil }
        return CurrentLogin(email: email, accountUUID: subject, organizationUUID: "", plan: "")
    }

    public func apply(_ target: ProviderCredential, ifUnchangedFrom expected: ProviderCredential?) throws {
        _ = try AntigravityToken(raw: target.payload)
        let before = try read()
        guard before?.1 == expected?.payload else {
            throw SwitchboardError.message("Antigravity updated its login during the switch. Nothing was replaced. Try switching again.")
        }
        let backend = before?.0 ?? (installation.usesKeychain ? .keychain : .file)
        switch backend {
        case .keychain: try keychain.write(target.payload)
        case .file: try privateWrite(target.payload, to: installation.tokenFile)
        }
        guard try read()?.1 == target.payload else {
            if let before {
                switch before.0 {
                case .keychain: try? keychain.write(before.1)
                case .file: try? privateWrite(before.1, to: installation.tokenFile)
                }
            }
            throw SwitchboardError.message("Antigravity's login changed during the switch. Quit agy and refresh before trying again. Saved accounts are intact.")
        }
    }

    /// Writes a token into a private profile's file store for an isolated usage run.
    func stage(_ credential: ProviderCredential) throws {
        let token = try AntigravityToken(raw: credential.payload)
        try privateWrite(try token.fileData, to: installation.tokenFile)
    }

    func fileToken() throws -> AntigravityToken? { try readFile().map(AntigravityToken.init(raw:)) }
}

/// Thrown when a login's email is not yet known. The engine resolves it with a Google userinfo lookup.
public struct AntigravityIdentityUnknown: LocalizedError {
    public init() {}
    public var errorDescription: String? {
        "Switchboard has not identified this Antigravity login yet. Refresh while online, then try again."
    }
}

public enum AntigravityExecutable {
    public static func find(home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> URL {
        var paths = [home.appendingPathComponent(".local/bin/agy").path, "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
        paths += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/agy" }
        for path in paths where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path).resolvingSymlinksInPath()
        }
        throw SwitchboardError.message("The Antigravity CLI (agy) is not installed in a supported location. Install it from antigravity.google, then reopen Switchboard.")
    }
}
