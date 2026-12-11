import Foundation
import Darwin

/// Runs one short-lived official CLI command to completion. Output is bounded, stderr is discarded
/// (it can contain account-specific diagnostics), and the child is always reaped on timeout or cancel.
final class ProviderProcessRunner: @unchecked Sendable {
    struct Output { var status: Int32; var stdout: Data }

    private let executable: URL
    private let arguments: [String]
    private let environment: [String: String]
    private let workingDirectory: URL
    private let timeout: TimeInterval
    private let maximumOutput: Int
    private let subject: String
    private let lock = NSLock()
    private var cancelled = false

    init(executable: URL, arguments: [String], environment: [String: String], workingDirectory: URL,
         timeout: TimeInterval, maximumOutput: Int = 2 * 1024 * 1024, subject: String) {
        self.executable = executable; self.arguments = arguments; self.environment = environment
        self.workingDirectory = workingDirectory; self.timeout = timeout
        self.maximumOutput = maximumOutput; self.subject = subject
    }

    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    private func checkCancellation() throws {
        lock.lock(); let isCancelled = cancelled; lock.unlock()
        if isCancelled { throw CancellationError() }
    }

    func runAsync() async throws -> Output {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async { continuation.resume(with: Result { try self.run() }) }
            }
        } onCancel: { cancel() }
    }

    func run() throws -> Output {
        try checkCancellation()
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = workingDirectory
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        var started = false
        defer {
            if started {
                if process.isRunning {
                    process.terminate()
                    let grace = ProcessInfo.processInfo.systemUptime + 0.5
                    while process.isRunning, ProcessInfo.processInfo.systemUptime < grace { usleep(10_000) }
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
                process.waitUntilExit()
            }
            try? output.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
        }
        do { try process.run(); started = true }
        catch { throw SwitchboardError.message("Cannot start \(subject). Check that it is installed, then refresh again.") }
        try output.fileHandleForWriting.close()
        let descriptor = output.fileHandleForReading.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            throw SwitchboardError.message("Cannot read \(subject)'s response.")
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        var reachedEOF = false
        while true {
            try checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw SwitchboardError.message("\(subject) did not respond in time. Refresh again.")
            }
            var poller = pollfd(fd: reachedEOF ? -1 : descriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            let polled = poll(&poller, 1, 100)
            if polled < 0, errno != EINTR { throw SwitchboardError.message("The \(subject) connection failed. Refresh again.") }
            if polled > 0, !reachedEOF {
                let count = Darwin.read(descriptor, &buffer, buffer.count)
                if count > 0 {
                    data.append(contentsOf: buffer.prefix(count))
                    guard data.count <= maximumOutput else {
                        throw SwitchboardError.message("\(subject) returned too much output. Update it, then refresh again.")
                    }
                } else if count == 0 { reachedEOF = true }
                else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                    throw SwitchboardError.message("The \(subject) connection closed unexpectedly.")
                }
            }
            if reachedEOF, !process.isRunning { break }
            if reachedEOF { usleep(10_000) }
        }
        process.waitUntilExit()
        return Output(status: process.terminationStatus, stdout: data)
    }

    /// Operating-system essentials only. Provider API keys, endpoints, and account selectors in the
    /// app's environment must not override the profile being checked.
    static func baseEnvironment() -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        let allowed = ["PATH", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "__CF_USER_TEXT_ENCODING",
                       "SSL_CERT_FILE", "SSL_CERT_DIR", "NODE_EXTRA_CA_CERTS"]
        var env = inherited.filter { allowed.contains($0.key) }
        env["PATH"] = env["PATH"] ?? "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        return env
    }
}
