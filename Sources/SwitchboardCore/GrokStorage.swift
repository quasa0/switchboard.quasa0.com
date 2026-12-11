import Foundation
import Darwin

/// Grok Build keeps its subscription login in `$GROK_HOME/auth.json` (default `~/.grok/auth.json`).
/// Switchboard supports this file store only. Grok's own documentation describes it.
public struct GrokInstallation: Sendable, Equatable {
    public let home: URL
    public let configurationEnvironment: [String: String]
    public var authFile: URL { home.appendingPathComponent("auth.json") }

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                environment: [String: String] = ProcessInfo.processInfo.environment) {
        let custom = environment["GROK_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        self.home = (custom.map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".grok"))
            .standardizedFileURL.resolvingSymlinksInPath()
        configurationEnvironment = ["GROK_HOME": self.home.path]
    }

    private init(directory: URL) {
        home = directory.standardizedFileURL.resolvingSymlinksInPath()
        configurationEnvironment = ["GROK_HOME": home.path, "HOME": home.appendingPathComponent("home").path]
    }

    /// A private sign-in folder. The user's real `~/.grok` is never an input.
    public static func isolated(at directory: URL) -> GrokInstallation { .init(directory: directory) }
}

/// The parsed view of one `auth.json` entry. `key` is the bearer token and never leaves this process
/// except in a request to Grok's own service.
struct GrokAuthEntry: Equatable {
    var scope: String
    var key: String
    var refreshToken: String?
    var expiresAt: Date?
    var email: String?
    var userID: String?
    var teamID: String?
    var principalType: String?

    /// Team seats have no personal usage surface.
    var isTeamSeat: Bool { principalType?.lowercased() == "team" }

    func isExpired(at now: Date) -> Bool { expiresAt.map { $0 <= now } ?? false }

    static let oidcPrefix = "https://auth.x.ai::"
    static let legacyScope = "https://accounts.x.ai/sign-in"

    /// Newer builds key the entry by `https://auth.x.ai::<client-id>`; older builds use the sign-in URL.
    /// Parse by prefix so either shape works, and prefer the OIDC entry when both exist.
    static func parse(_ data: Data) throws -> GrokAuthEntry? {
        guard data.count <= 1_048_576, let root = ProviderJSON.object(data) else {
            throw SwitchboardError.message("Grok's auth.json has an unexpected format. No login was changed.")
        }
        let entries: [GrokAuthEntry] = root.compactMap { scope, value in
            guard let object = value as? [String: Any], let key = object["key"] as? String, !key.isEmpty else { return nil }
            func string(_ name: String) -> String? {
                (object[name] as? String).flatMap { $0.isEmpty ? nil : $0 }
            }
            return GrokAuthEntry(scope: scope, key: key, refreshToken: string("refresh_token"),
                                 expiresAt: ProviderJSON.date(object["expires_at"]),
                                 email: string("email"), userID: string("user_id"),
                                 teamID: string("team_id"), principalType: string("principal_type"))
        }
        let preferred = entries.filter { $0.scope.hasPrefix(oidcPrefix) }
        let pool = preferred.isEmpty ? entries.filter { $0.scope == legacyScope } : preferred
        // Deterministic when several entries exist: the longest-lived token, then the scope name.
        return pool.sorted {
            ($0.expiresAt ?? .distantPast, $1.scope) > ($1.expiresAt ?? .distantPast, $0.scope)
        }.first
    }

    func identity() throws -> CurrentLogin {
        guard let email, !email.isEmpty else {
            throw SwitchboardError.message("This Grok login has no account email. Sign in again with Grok Build, then save the account.")
        }
        // The plan is reported by the billing service, not stored in auth.json.
        return CurrentLogin(email: email, accountUUID: userID ?? email.lowercased(),
                            organizationUUID: teamID ?? "", plan: "")
    }
}

public final class GrokLiveLogin: ProviderLiveLogin {
    public let installation: GrokInstallation
    public init(installation: GrokInstallation = GrokInstallation()) { self.installation = installation }

    public func current() throws -> ProviderCredential? {
        var attributes = stat()
        if lstat(installation.authFile.path, &attributes) != 0 {
            if errno == ENOENT { return nil }
            throw SwitchboardError.message("Grok's login file could not be read. No login was changed.")
        }
        guard attributes.st_mode & S_IFMT == S_IFREG, attributes.st_size <= 1_048_576 else {
            throw SwitchboardError.message("Grok's auth.json must be a regular file. No login was changed.")
        }
        let data = try Data(contentsOf: installation.authFile)
        // A file with no usable entry (for example after logout) is a signed-out state, not an error.
        guard try GrokAuthEntry.parse(data) != nil else { return nil }
        return ProviderCredential(payload: data)
    }

    public func identity(of credential: ProviderCredential) throws -> CurrentLogin {
        guard let entry = try GrokAuthEntry.parse(credential.payload) else {
            throw SwitchboardError.message("This is not a reusable Grok subscription login. Sign in with Grok Build, then save the account.")
        }
        return try entry.identity()
    }

    public func apply(_ target: ProviderCredential, ifUnchangedFrom expected: ProviderCredential?) throws {
        _ = try identity(of: target)
        guard try current() == expected else {
            throw SwitchboardError.message("Grok updated its login during the switch. Nothing was replaced. Try switching again.")
        }
        try privateWrite(target.payload, to: installation.authFile)
    }

    /// The bearer token for a saved or live login, for a read-only request to Grok's own service.
    static func entry(of credential: ProviderCredential) throws -> GrokAuthEntry {
        guard let entry = try GrokAuthEntry.parse(credential.payload) else {
            throw SwitchboardError.message("This is not a reusable Grok subscription login. Sign in with Grok Build, then save the account.")
        }
        return entry
    }
}

public enum GrokExecutable {
    public static func find(home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> URL {
        var paths = [home.appendingPathComponent(".grok/bin/grok").path, "/opt/homebrew/bin/grok",
                     "/usr/local/bin/grok", home.appendingPathComponent(".local/bin/grok").path]
        paths += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/grok" }
        for path in paths where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path).resolvingSymlinksInPath()
        }
        throw SwitchboardError.message("Grok Build is not installed in a supported location. Install it from x.ai, then reopen Switchboard.")
    }
}
