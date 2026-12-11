import Foundation
import Darwin

/// Cursor Agent stores its subscription login in the macOS Keychain by default (generic passwords with
/// account `cursor-user` and services `cursor-access-token`, `cursor-refresh-token`, `cursor-api-key`).
/// `AGENT_CLI_CREDENTIAL_STORE=file` selects `$HOME/.cursor/auth.json` instead. Account identity and
/// privacy flags live in `cli-config.json` under `authInfo` and `privacyCache`; that file also holds
/// unrelated settings that a switch must preserve.
public struct CursorInstallation: Sendable, Equatable {
    /// `CURSOR_CONFIG_DIR`, then `$XDG_CONFIG_HOME/cursor`, then `~/.cursor`.
    public let configDirectory: URL
    /// The file credential store is always `<home>/.cursor/auth.json`, regardless of `CURSOR_CONFIG_DIR`.
    public let fileStoreDirectory: URL
    /// False only for private sign-in folders, which never touch the Keychain.
    public let usesKeychain: Bool
    public let configurationEnvironment: [String: String]
    public var cliConfigFile: URL { configDirectory.appendingPathComponent("cli-config.json") }
    public var authFile: URL { fileStoreDirectory.appendingPathComponent("auth.json") }

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                environment: [String: String] = ProcessInfo.processInfo.environment) {
        let custom = environment["CURSOR_CONFIG_DIR"].flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        let xdg = environment["XDG_CONFIG_HOME"].flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        configDirectory = (custom.map { URL(fileURLWithPath: $0) }
            ?? xdg.map { URL(fileURLWithPath: $0).appendingPathComponent("cursor") }
            ?? home.appendingPathComponent(".cursor")).standardizedFileURL
        fileStoreDirectory = home.appendingPathComponent(".cursor").standardizedFileURL
        usesKeychain = true
        configurationEnvironment = custom.map { ["CURSOR_CONFIG_DIR": $0] } ?? [:]
    }

    private init(directory: URL) {
        let home = directory.standardizedFileURL.appendingPathComponent("home")
        configDirectory = home.appendingPathComponent(".cursor")
        fileStoreDirectory = home.appendingPathComponent(".cursor")
        usesKeychain = false
        configurationEnvironment = ["HOME": home.path, "CURSOR_CONFIG_DIR": configDirectory.path,
                                    "AGENT_CLI_CREDENTIAL_STORE": "file"]
    }

    /// A private sign-in or usage folder. Credentials stay in a file under it, never in the Keychain.
    public static func isolated(at directory: URL) -> CursorInstallation { .init(directory: directory) }
}

/// The saved login. `authInfo` and `privacyCache` come from cli-config.json; tokens from the credential store.
struct CursorLogin: Codable, Equatable {
    var accessToken: String
    var refreshToken: String
    var apiKey: String?
    var authInfo: [String: JSONValue]
    var privacyCache: [String: JSONValue]?

    func identity() throws -> CurrentLogin {
        guard case let .string(email)? = authInfo["email"], !email.isEmpty else {
            throw SwitchboardError.message("Cursor Agent has not recorded this account's email. Run cursor-agent status once, then save the account.")
        }
        // authId is always present when Cursor Agent records authInfo; userId can be absent.
        let user = authInfo["authId"]?.text ?? authInfo["userId"]?.text ?? email.lowercased()
        // A zero or empty team ID means a personal account.
        let team = authInfo["teamId"]?.text.flatMap { $0 == "0" ? nil : $0 } ?? ""
        return CurrentLogin(email: email, accountUUID: user, organizationUUID: team, plan: "")
    }

    /// The access token's expiry, when it is a JWT with an `exp` claim.
    var accessTokenExpiry: Date? {
        ProviderJSON.jwtClaims(accessToken).flatMap { ProviderJSON.number($0["exp"]) }
            .map { Date(timeIntervalSince1970: $0) }
    }
}

/// A Codable JSON value that preserves unknown fields in `authInfo` across a save and restore.
enum JSONValue: Codable, Equatable {
    case string(String), number(Double), bool(Bool), null, array([JSONValue]), object([String: JSONValue])

    var text: String? {
        switch self {
        case let .string(value): return value.isEmpty ? nil : value
        case let .number(value): return value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : String(value)
        default: return nil
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }

    var foundationObject: Any {
        switch self {
        case .null: return NSNull()
        case let .bool(value): return value
        case let .number(value): return value
        case let .string(value): return value
        case let .array(value): return value.map(\.foundationObject)
        case let .object(value): return value.mapValues(\.foundationObject)
        }
    }

    init?(foundation: Any) {
        switch foundation {
        case is NSNull: self = .null
        case let value as String: self = .string(value)
        case let value as NSNumber:
            self = CFGetTypeID(value) == CFBooleanGetTypeID() ? .bool(value.boolValue) : .number(value.doubleValue)
        case let value as [Any]: self = .array(value.compactMap(JSONValue.init(foundation:)))
        case let value as [String: Any]: self = .object(value.compactMapValues(JSONValue.init(foundation:)))
        default: return nil
        }
    }
}

public final class CursorLiveLogin: ProviderLiveLogin {
    public let installation: CursorInstallation
    private let keychainFactory: (String) -> KeychainItemAccess

    public convenience init(installation: CursorInstallation = CursorInstallation()) {
        self.init(installation: installation, keychain: { service in
            SecurityKeychainItem(service: service, account: "cursor-user", subject: "Cursor")
        })
    }

    init(installation: CursorInstallation, keychain: @escaping (String) -> KeychainItemAccess) {
        self.installation = installation; keychainFactory = keychain
    }

    private enum Backend: Equatable { case keychain, file }
    private struct Tokens: Equatable {
        var backend: Backend
        var access: String?
        var refresh: String?
        var apiKey: String?
    }

    private func item(_ service: String) -> KeychainItemAccess { keychainFactory(service) }

    private func text(_ data: Data?) -> String? {
        data.flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// An existing Keychain login wins over a leftover file, matching how the CLI chooses its store.
    private func readTokens() throws -> Tokens {
        if installation.usesKeychain {
            let access = text(try item("cursor-access-token").read())
            if access != nil {
                return Tokens(backend: .keychain, access: access, refresh: text(try item("cursor-refresh-token").read()),
                              apiKey: text(try item("cursor-api-key").read()))
            }
        }
        if let object = try readAuthFile() {
            return Tokens(backend: .file, access: object["accessToken"] as? String, refresh: object["refreshToken"] as? String,
                          apiKey: (object["apiKey"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        }
        return Tokens(backend: installation.usesKeychain ? .keychain : .file)
    }

    private func readAuthFile() throws -> [String: Any]? {
        var attributes = stat()
        if lstat(installation.authFile.path, &attributes) != 0 {
            if errno == ENOENT { return nil }
            throw SwitchboardError.message("Cursor's auth.json could not be read. No login was changed.")
        }
        guard attributes.st_mode & S_IFMT == S_IFREG, attributes.st_size <= 1_048_576 else {
            throw SwitchboardError.message("Cursor's auth.json must be a regular file. No login was changed.")
        }
        guard let object = ProviderJSON.object(try Data(contentsOf: installation.authFile)) else {
            throw SwitchboardError.message("Cursor's auth.json has an unexpected format. No login was changed.")
        }
        return object
    }

    private func readConfig() throws -> [String: Any] {
        var attributes = stat()
        if lstat(installation.cliConfigFile.path, &attributes) != 0 {
            if errno == ENOENT { return [:] }
            throw SwitchboardError.message("Cursor's cli-config.json could not be read. No login was changed.")
        }
        guard attributes.st_mode & S_IFMT == S_IFREG, attributes.st_size <= 4_194_304 else {
            throw SwitchboardError.message("Cursor's cli-config.json must be a regular file. No login was changed.")
        }
        guard let object = ProviderJSON.object(try Data(contentsOf: installation.cliConfigFile)) else {
            throw SwitchboardError.message("Cursor's cli-config.json has an unexpected format. No login was changed.")
        }
        return object
    }

    public func current() throws -> ProviderCredential? {
        let tokens = try readTokens()
        guard let access = tokens.access, let refresh = tokens.refresh else { return nil }
        let config = try readConfig()
        guard let info = (config["authInfo"] as? [String: Any]).flatMap({ JSONValue(foundation: $0) }),
              case let .object(authInfo) = info else {
            throw SwitchboardError.message("Cursor Agent has not recorded this account's email. Run cursor-agent status once, then try again.")
        }
        var privacy: [String: JSONValue]?
        if let raw = config["privacyCache"] as? [String: Any], case let .object(value)? = JSONValue(foundation: raw) { privacy = value }
        let login = CursorLogin(accessToken: access, refreshToken: refresh, apiKey: tokens.apiKey,
                                authInfo: authInfo, privacyCache: privacy)
        _ = try login.identity()
        return ProviderCredential(payload: try encode(login))
    }

    public func identity(of credential: ProviderCredential) throws -> CurrentLogin {
        try decode(credential).identity()
    }

    public func apply(_ target: ProviderCredential, ifUnchangedFrom expected: ProviderCredential?) throws {
        let login = try decode(target)
        _ = try login.identity()
        guard try current() == expected else {
            throw SwitchboardError.message("Cursor updated its login during the switch. Nothing was replaced. Try switching again.")
        }
        let original = try readTokens()
        let originalConfig = try readConfig()
        do {
            try writeTokens(login, backend: original.backend, original: original)
            var config = originalConfig
            config["authInfo"] = JSONValue.object(login.authInfo).foundationObject
            if let privacy = login.privacyCache { config["privacyCache"] = JSONValue.object(privacy).foundationObject }
            else { config.removeValue(forKey: "privacyCache") }
            try privateWrite(try jsonData(config), to: installation.cliConfigFile)
            let read = try readTokens()
            guard read.access == login.accessToken, read.refresh == login.refreshToken else {
                throw SwitchboardError.message("Cursor's login changed during the switch. Quit Cursor Agent and refresh before trying again.")
            }
        } catch {
            let failure = error
            // Best-effort restore of both stores; saved accounts are intact either way.
            try? restoreTokens(original)
            if let data = try? jsonData(originalConfig) { try? privateWrite(data, to: installation.cliConfigFile) }
            throw failure
        }
    }

    private func writeTokens(_ login: CursorLogin, backend: Backend, original: Tokens) throws {
        switch backend {
        case .keychain:
            try item("cursor-access-token").write(Data(login.accessToken.utf8))
            try item("cursor-refresh-token").write(Data(login.refreshToken.utf8))
            if let apiKey = login.apiKey { try item("cursor-api-key").write(Data(apiKey.utf8)) }
            else { try item("cursor-api-key").delete() }
        case .file:
            // Preserve sibling credentials such as Bedrock keys.
            var object = try readAuthFile() ?? [:]
            object["accessToken"] = login.accessToken
            object["refreshToken"] = login.refreshToken
            if let apiKey = login.apiKey { object["apiKey"] = apiKey } else { object.removeValue(forKey: "apiKey") }
            try privateWrite(try jsonData(object), to: installation.authFile)
        }
    }

    private func restoreTokens(_ original: Tokens) throws {
        switch original.backend {
        case .keychain:
            if let access = original.access { try item("cursor-access-token").write(Data(access.utf8)) }
            if let refresh = original.refresh { try item("cursor-refresh-token").write(Data(refresh.utf8)) }
            if let apiKey = original.apiKey { try item("cursor-api-key").write(Data(apiKey.utf8)) }
            else { try item("cursor-api-key").delete() }
        case .file:
            var object = try readAuthFile() ?? [:]
            if let access = original.access { object["accessToken"] = access }
            if let refresh = original.refresh { object["refreshToken"] = refresh }
            if let apiKey = original.apiKey { object["apiKey"] = apiKey } else { object.removeValue(forKey: "apiKey") }
            try privateWrite(try jsonData(object), to: installation.authFile)
        }
    }

    static func login(of credential: ProviderCredential) throws -> CursorLogin {
        try JSONDecoder().decode(CursorLogin.self, from: credential.payload)
    }
    private func decode(_ credential: ProviderCredential) throws -> CursorLogin {
        do { return try Self.login(of: credential) }
        catch { throw SwitchboardError.message("This is not a reusable Cursor subscription login. Sign in with Cursor Agent, then save the account.") }
    }
    private func encode(_ login: CursorLogin) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(login)
    }
}

public enum CursorExecutable {
    public static func find(home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> URL {
        var paths = [home.appendingPathComponent(".local/bin/cursor-agent").path, "/opt/homebrew/bin/cursor-agent",
                     "/usr/local/bin/cursor-agent"]
        paths += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/cursor-agent" }
        for path in paths where FileManager.default.isExecutableFile(atPath: path) {
            // Keep the wrapper script's own path. It locates its bundled runtime relative to itself.
            return URL(fileURLWithPath: path)
        }
        throw SwitchboardError.message("Cursor Agent is not installed in a supported location. Install it from cursor.com, then reopen Switchboard.")
    }
}

extension CursorLiveLogin {
    /// Cursor Agent records the account email after its first dashboard sync. Run its read-only
    /// `status` command once in a private profile so a fresh sign-in can be identified.
    public func recordIdentity(executable: URL, workingDirectory: URL) async {
        var environment = ProviderProcessRunner.baseEnvironment()
        environment.merge(installation.configurationEnvironment) { _, new in new }
        _ = try? await ProviderProcessRunner(executable: executable, arguments: ["status"], environment: environment,
            workingDirectory: workingDirectory, timeout: 30, subject: "Cursor Agent").runAsync()
    }
}
