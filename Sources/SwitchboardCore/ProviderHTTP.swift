import Foundation

/// A fixed-host HTTPS transport for read-only provider requests. Tests inject synthetic responses.
/// Redirects, cookies, and HTTP caches are disabled so a token can only reach the named host.
public struct ProviderHTTP: Sendable {
    public typealias Send = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    public let send: Send

    public init(send: @escaping Send) { self.send = send }

    public static let live = ProviderHTTP { request in
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    /// Sends the request only when it names the expected HTTPS host, and bounds the response size.
    func perform(_ request: URLRequest, host: String, limit: Int = 1_048_576) async throws -> (Data, HTTPURLResponse) {
        guard request.url?.scheme == "https", request.url?.host == host else {
            throw SwitchboardError.message("Switchboard refused to send a login to an unexpected address.")
        }
        let (data, response) = try await send(request)
        guard data.count <= limit else { throw SwitchboardError.message("The provider returned an unexpectedly large response.") }
        return (data, response)
    }

    /// True for a header value that could split a request. Tokens containing control characters are refused.
    static func isSafeHeaderValue(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

enum ProviderJSON {
    /// Provider JSON mixes numbers and numeric strings (protobuf int64 arrives as a string).
    static func number(_ raw: Any?) -> Double? {
        if let number = raw as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else { return nil }
            return number.doubleValue
        }
        if let string = raw as? String, let value = Double(string.trimmingCharacters(in: .whitespaces)), value.isFinite {
            return value
        }
        return nil
    }

    /// Accepts ISO 8601 strings, Unix seconds, and Unix milliseconds. Never invents a time zone.
    static func date(_ raw: Any?) -> Date? {
        if let parsed = SubscriptionDateParser.parse(raw) { return parsed }
        guard let value = number(raw), value > 100_000_000_000, value < 253_402_300_799_000 else { return nil }
        return Date(timeIntervalSince1970: value / 1000)
    }

    /// Decodes a JWT's claims without verifying its signature. Claims are display metadata only; no
    /// authorization decision depends on them.
    static func jwtClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var encoded = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        return Data(base64Encoded: encoded).flatMap(object)
    }

    static func object(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Chooses the weekly or billing-period field from the reported period length, so a monthly pool
    /// is never labelled weekly and a weekly pool never shows a monthly caption.
    static func assign(_ window: UsageWindow, start: Date?, end: Date?, to snapshot: inout UsageSnapshot) {
        if let start, let end, end > start {
            let days = end.timeIntervalSince(start) / 86_400
            if (6...8).contains(days) { snapshot.sevenDay = window; return }
        }
        snapshot.billingPeriod = window
    }
}
