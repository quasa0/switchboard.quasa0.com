import Foundation
@testable import SwitchboardCore

/// A synthetic in-memory Keychain shared by items that differ only by service.
final class MemoryKeychain {
    var values: [String: Data] = [:]
    var failWrites: Set<String> = []
    /// Writes to these services succeed but store nothing, simulating a CLI that rewrites the item.
    var ignoreWrites: Set<String> = []
    var writes: [String] = []

    func item(_ service: String) -> KeychainItemAccess { Item(owner: self, service: service) }

    private struct Item: KeychainItemAccess {
        let owner: MemoryKeychain
        let service: String
        func read() throws -> Data? { owner.values[service] }
        func write(_ data: Data) throws {
            if owner.failWrites.contains(service) { throw SwitchboardError.message("Synthetic Keychain failure.") }
            owner.writes.append(service)
            if !owner.ignoreWrites.contains(service) { owner.values[service] = data }
        }
        func delete() throws { owner.values.removeValue(forKey: service) }
    }
}

enum Synthetic {
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// An unsigned JWT-shaped string. Claims are display metadata only.
    static func jwt(_ claims: [String: Any]) -> String {
        let header = base64URL(Data(#"{"alg":"none"}"#.utf8))
        let body = base64URL((try? JSONSerialization.data(withJSONObject: claims)) ?? Data())
        return "\(header).\(body).signature"
    }

    /// Writes an executable shell script and returns its URL.
    static func script(_ body: String, in directory: URL, name: String = "fake-cli") throws -> URL {
        let file = directory.appendingPathComponent(name)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }

    static func temporaryDirectory(_ prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
