import Foundation

/// Reads Antigravity quota through the installed, unmodified CLI: `agy usage --json`. The command
/// calls the quota service only. It starts no agent turn, spends no quota, and sends no model prompt.
/// The CLI owns token refresh. Usage output carries no account email or plan name.
public struct AntigravityUsageClient: Sendable {
    public let executable: URL
    private let timeout: TimeInterval

    public init(executable: URL, timeout: TimeInterval = 90) {
        self.executable = executable; self.timeout = timeout
    }

    public func fetch(installation: AntigravityInstallation, now: Date = Date()) async throws -> UsageSnapshot {
        let manager = FileManager.default
        let scratch = manager.temporaryDirectory.appendingPathComponent("switchboard-agy-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: scratch) }
        // A signed-out or expired login must fail, not open a browser. Shadow `open` with a no-op that fails.
        let shim = scratch.appendingPathComponent("bin", isDirectory: true)
        try manager.createDirectory(at: shim, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for name in ["open", "xdg-open"] {
            let file = shim.appendingPathComponent(name)
            try Data("#!/bin/sh\nexit 1\n".utf8).write(to: file)
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        var environment = ProviderProcessRunner.baseEnvironment()
        environment["PATH"] = shim.path + ":" + (environment["PATH"] ?? "")
        // The usage command is unavailable with an API key. Never inherit one from the app's environment.
        environment["HOME"] = installation.usesKeychain ? FileManager.default.homeDirectoryForCurrentUser.path : ""
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        environment.merge(installation.configurationEnvironment) { _, selected in selected }
        let runner = ProviderProcessRunner(executable: executable, arguments: ["usage", "--json"],
                                           environment: environment, workingDirectory: scratch,
                                           timeout: timeout, subject: "the Antigravity CLI")
        let output = try await runner.runAsync()
        try Task.checkCancellation()
        guard output.status == 0 else {
            throw SwitchboardError.message("The Antigravity CLI could not read usage. Check the saved login with agy, then refresh again.")
        }
        return try Self.parse(output.stdout, fetchedAt: now)
    }

    /// Separated from process execution so output changes can be tested without a login.
    static func parse(_ data: Data, fetchedAt: Date) throws -> UsageSnapshot {
        let unsupported = SwitchboardError.message("The Antigravity CLI returned an unsupported usage format. Update agy, then refresh again.")
        // The CLI may print notices before the JSON object. Take the outermost braces.
        guard let first = data.firstIndex(of: UInt8(ascii: "{")), let last = data.lastIndex(of: UInt8(ascii: "}")), first < last,
              let root = ProviderJSON.object(data[first...last]) else { throw unsupported }
        guard (root["status"] as? String)?.uppercased() == "SUCCESS" else {
            throw SwitchboardError.message("The Antigravity CLI could not read subscription usage. Check the saved login, then refresh again.")
        }
        guard let command = root["command"] as? [String: Any], let payload = command["data"] as? [String: Any],
              let groups = payload["groups"] as? [[String: Any]] else { throw unsupported }

        var snapshot = UsageSnapshot(fetchedAt: fetchedAt)
        var primaryAssigned = false
        for group in groups {
            let groupName = (group["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Antigravity"
            let buckets = (group["buckets"] as? [[String: Any]]) ?? []
            var windows: [(label: String, window: UsageWindow)] = []
            for bucket in buckets {
                if bucket["disabled"] as? Bool == true { continue }
                // A bucket without a fraction is unavailable, not exhausted and not unused.
                guard let remaining = ProviderJSON.number(bucket["remaining_fraction"]) else { continue }
                let used = (1 - min(1, max(0, remaining))) * 100
                let reset = ProviderJSON.date(bucket["reset_time"])
                let name = (bucket["window"] as? String)?.lowercased() ?? ""
                windows.append((name, UsageWindow(utilization: used, resetsAt: reset)))
            }
            let fiveHour = windows.first { $0.label == "5h" }?.window
            let weekly = windows.first { $0.label == "weekly" }?.window
            if !primaryAssigned, fiveHour != nil || weekly != nil {
                // The first group with a standard window is the general allowance; later groups are named.
                snapshot.fiveHour = fiveHour; snapshot.sevenDay = weekly
                primaryAssigned = true
                for extra in windows where !["5h", "weekly"].contains(extra.label) {
                    snapshot.modelScoped.append(NamedUsageWindow(name: "\(groupName) · \(extra.label)", window: extra.window))
                }
            } else {
                for entry in windows {
                    let label = entry.label == "5h" ? "5-hour" : entry.label
                    snapshot.modelScoped.append(NamedUsageWindow(name: "\(groupName) · \(label)", window: entry.window))
                }
            }
        }
        guard snapshot.fiveHour != nil || snapshot.sevenDay != nil || !snapshot.modelScoped.isEmpty else {
            throw SwitchboardError.message("The Antigravity CLI did not report quota windows for this account. Refresh again later.")
        }
        return snapshot
    }
}

/// Resolves a Google account's email and user ID from its saved access token. This is the standard
/// Google userinfo endpoint; it is read once per login, at save time, and cached by grant.
public struct AntigravityIdentityClient: Sendable {
    static let host = "www.googleapis.com"
    private let http: ProviderHTTP
    public init(http: ProviderHTTP = .live) { self.http = http }

    /// Returns nil when the access token is expired, so the caller can have `agy` refresh it and retry.
    func lookup(_ token: AntigravityToken) async throws -> (email: String, userID: String)? {
        guard let access = token.accessToken, ProviderHTTP.isSafeHeaderValue(access), !access.contains(" ") else { return nil }
        var request = URLRequest(url: URL(string: "https://\(Self.host)/oauth2/v2/userinfo")!,
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await http.perform(request, host: Self.host, limit: 65_536)
        if response.statusCode == 401 { return nil }
        guard response.statusCode == 200 else {
            throw SwitchboardError.message("Google did not return this account's email (HTTP \(response.statusCode)). Try again.")
        }
        guard let object = ProviderJSON.object(data), let email = object["email"] as? String, !email.isEmpty,
              let id = (object["id"] as? String) ?? (object["sub"] as? String), !id.isEmpty else {
            throw SwitchboardError.message("Google returned an unexpected account response. Try again.")
        }
        return (email, id)
    }
}

extension AntigravityLiveLogin {
    /// Identifies the live login once per Google grant. If the saved access token expired, the CLI
    /// refreshes it first. Only the email and Google user ID are cached; no token is stored.
    public func resolveIdentity(executable: () throws -> URL, client: AntigravityIdentityClient = AntigravityIdentityClient()) async throws {
        guard let credential = try current() else { return }
        if (try? identity(of: credential)) != nil { return }
        var token = try AntigravityToken(raw: credential.payload)
        var found = try await client.lookup(token)
        if found == nil {
            _ = try? await AntigravityUsageClient(executable: executable()).fetch(installation: installation)
            if let refreshed = try current() { token = try AntigravityToken(raw: refreshed.payload) }
            found = try await client.lookup(token)
        }
        guard let found else {
            throw SwitchboardError.message("Google did not accept this Antigravity login. Run agy and sign in again, then refresh.")
        }
        try identityCache.remember(.init(email: found.email, userID: found.userID), for: token)
    }
}

extension AntigravityUsageClient {
    /// Reads usage for an inactive account through a private file-store profile. The Keychain and the
    /// active login are never touched. `refreshed` carries the saved login with any access token the CLI
    /// renewed, in the encoding the saved copy already used.
    public func fetch(credential: ProviderCredential, profileDirectory: URL,
                      identityCache: AntigravityIdentityCache) async throws -> (usage: UsageSnapshot, refreshed: ProviderCredential?) {
        let profile = AntigravityInstallation.isolated(at: profileDirectory)
        let staging = AntigravityLiveLogin(installation: profile, identityCache: identityCache)
        try staging.stage(credential)
        let usage = try await fetch(installation: profile)
        guard let refreshed = try? staging.fileToken(), let original = try? AntigravityToken(raw: credential.payload),
              refreshed.refreshToken == original.refreshToken, let json = try? refreshed.fileData else { return (usage, nil) }
        let renewed = ProviderCredential(payload: original.reencoded(json))
        return (usage, renewed == credential ? nil : renewed)
    }
}
