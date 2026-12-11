import Foundation
import Darwin

/// Runs a provider's official `login` command against a private, empty configuration. The user's
/// current login is never an input, so a failed or abandoned sign-in cannot replace or revoke it.
/// The CLI opens the browser. Its output is kept in a small in-memory buffer only so Switchboard can
/// offer the sign-in link if the browser did not open. Output is never logged or written to disk.
public final class ProviderLoginSession {
    public let provider: SubscriptionProvider
    public let directory: URL
    private let process = Process()
    private let output = Pipe()
    private let lock = NSLock()
    private var buffer = Data()
    private var started = false

    /// - Parameters:
    ///   - environment: Variables that point the CLI at `directory`.
    ///   - removingEnvironmentPrefixes: Inherited variables (API keys, endpoints, account selectors) to drop.
    public init(provider: SubscriptionProvider, directory: URL, executable: URL, arguments: [String],
                environment: [String: String], removingEnvironmentPrefixes: [String]) throws {
        self.provider = provider; self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        if let home = environment["HOME"] {
            try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        process.executableURL = executable
        process.arguments = arguments
        var merged = ProcessInfo.processInfo.environment
        for key in Array(merged.keys) where removingEnvironmentPrefixes.contains(where: { key.hasPrefix($0) }) {
            merged.removeValue(forKey: key)
        }
        merged.merge(environment) { _, new in new }
        process.environment = merged
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
    }

    public func start() throws {
        guard !started else { throw SwitchboardError.message("This \(provider.displayName) sign-in has already started.") }
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self else { return }
            if chunk.isEmpty { handle.readabilityHandler = nil; return }
            self.lock.lock()
            // Bound the buffer. A sign-in prints a few lines.
            if self.buffer.count < 16_384 { self.buffer.append(chunk.prefix(16_384 - self.buffer.count)) }
            self.lock.unlock()
        }
        do { try process.run() }
        catch {
            output.fileHandleForReading.readabilityHandler = nil
            throw SwitchboardError.message("Cannot start \(provider.cliName). Check that it is installed, then try again.")
        }
        started = true
    }

    public var isRunning: Bool { started && process.isRunning }

    /// The first HTTPS link the CLI printed, for use when the browser did not open.
    public var authorizationURL: URL? {
        lock.lock(); defer { lock.unlock() }
        guard let text = String(data: buffer, encoding: .utf8),
              let match = text.range(of: #"https://[^\s"'<>\u001B]+"#, options: .regularExpression),
              let url = URL(string: String(text[match]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;)"))),
              url.scheme == "https", url.host != nil else { return nil }
        return url
    }

    /// Throws while the sign-in is still running or when the CLI failed.
    public func checkFinished() throws {
        guard started, !process.isRunning else {
            throw SwitchboardError.message("Finish signing in in the browser, then choose Save new login.")
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw SwitchboardError.message("\(provider.cliName) did not complete sign-in. Cancel and try again.")
        }
    }

    public func stop() {
        output.fileHandleForReading.readabilityHandler = nil
        guard started else { return }
        if process.isRunning {
            process.terminate()
            let deadline = Date().addingTimeInterval(1)
            while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        process.waitUntilExit()
        try? output.fileHandleForReading.close()
    }
    deinit { stop() }
}
