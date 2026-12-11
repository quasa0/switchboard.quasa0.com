import Foundation

/// One generic-password Keychain item. Production uses `SecurityKeychainItem`; tests inject memory.
protocol KeychainItemAccess {
    func read() throws -> Data?
    func write(_ data: Data) throws
    func delete() throws
}

/// One generic-password Keychain item read and written through Apple's `security` tool.
///
/// Claude Code, Cursor Agent, and Antigravity's CLI all write their logins with `security`, so their
/// items carry that tool's access list. Using the same tool avoids Keychain prompts and ACL changes.
/// Values are raw bytes. Nothing here logs or prints a secret.
struct SecurityKeychainItem: KeychainItemAccess {
    let service: String
    let account: String
    private let helper: ClaudeCredentialHelper
    private let subject: String

    init(service: String, account: String, subject: String,
         executable: URL = URL(fileURLWithPath: "/usr/bin/security")) {
        self.service = service; self.account = account; self.subject = subject
        helper = ClaudeCredentialHelper(executable: executable, subject: "\(subject)'s")
    }

    /// Nil when the item does not exist. A locked or denied Keychain throws.
    func read() throws -> Data? {
        let result = try helper.run(arguments: ["find-generic-password", "-w", "-s", service, "-a", account])
        if result.status == 44 { return nil }
        try check(result.status)
        var data = result.data
        if data.last == 10 { data.removeLast() }
        return Self.decodeHexOutput(data)
    }

    /// Creates or replaces the item. Uses the helper's stdin when the command fits its fixed buffer and
    /// otherwise falls back to a command-line value, as the provider CLIs themselves do.
    func write(_ data: Data) throws {
        if let command = try? ClaudeCredentialHelper.writeCommand(data, service: service, account: account) {
            try check(try helper.run(arguments: ["-q", "-i"], input: command).status)
            return
        }
        // security -i reads at most 4095 bytes per command. Large values must be printable text.
        guard let text = String(data: data, encoding: .utf8),
              text.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) }) else {
            throw SwitchboardError.message("\(subject)'s saved login is too large for the Keychain helper. Nothing was changed.")
        }
        try check(try helper.run(arguments: ["add-generic-password", "-U", "-s", service, "-a", account, "-w", text]).status)
    }

    func delete() throws {
        let result = try helper.run(arguments: ["delete-generic-password", "-s", service, "-a", account])
        if result.status != 44 { try check(result.status) }
    }

    private func check(_ status: Int32) throws {
        guard status == 0 else {
            throw SwitchboardError.message("\(subject)'s Keychain helper failed (\(status)). Unlock your login Keychain, then refresh.")
        }
    }

    /// `security -w` prints hex when the password has nonprintable bytes. Printable secrets such as JWTs and
    /// JSON are returned unchanged. A hex string is decoded only when the result is not plain ASCII text.
    static func decodeHexOutput(_ data: Data) -> Data {
        guard let decoded = ClaudeCredentialHelper.decodeHex(data) else { return data }
        let printable = decoded.allSatisfy { (0x20...0x7E).contains($0) }
        return printable ? data : decoded
    }
}
