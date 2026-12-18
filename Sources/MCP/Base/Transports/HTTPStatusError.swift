import Foundation

/// An HTTP reply that carries no JSON-RPC answer for the request.
///
/// ``HTTPClientTransport`` throws it wrapped in ``MCPError/transportError(_:)``:
///
/// ```swift
/// do {
///     _ = try await client.listTools()
/// } catch MCPError.transportError(let error as HTTPStatusError) where error.statusCode == 429 {
///     let retryAfter = error.value(forHeader: "Retry-After")
/// }
/// ```
///
/// A reply whose body is the JSON-RPC error of the request is delivered as that
/// error instead.
public struct HTTPStatusError: LocalizedError, CustomStringConvertible, Hashable, Sendable {
    /// The HTTP status code.
    public let statusCode: Int

    /// The response headers, as received.
    public let headers: [String: String]

    /// Whether the server ended the session: a 404 for a request that carried
    /// `Mcp-Session-Id`. The transport has dropped the session; connect again.
    public let isSessionExpired: Bool

    /// Creates an HTTP status error.
    ///
    /// - Parameters:
    ///   - statusCode: The HTTP status code of the reply.
    ///   - headers: The response headers as received.
    ///   - isSessionExpired: Whether the server ended the session with a `404` for a request
    ///     that carried `Mcp-Session-Id`.
    public init(statusCode: Int, headers: [String: String] = [:], isSessionExpired: Bool = false) {
        self.statusCode = statusCode
        self.headers = headers
        self.isSessionExpired = isSessionExpired
    }

    /// Looks up a header value case-insensitively.
    ///
    /// - Parameter name: The header field name to look up.
    /// - Returns: The matching header value, or `nil` if the header is absent.
    public func value(forHeader name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// A human-readable description of the HTTP status failure, naming header fields without their values.
    public var description: String { debugDescription }

    public var errorDescription: String? {
        switch statusCode {
        case 400: return "Bad request"
        case 401: return "Authentication required"
        case 403: return "Access forbidden"
        case 404: return isSessionExpired ? "Session expired" : "Endpoint not found"
        case 405: return "Method not allowed"
        case 408: return "Request timeout"
        case 429: return "Too many requests"
        case 500..<600: return "Server error: \(statusCode)"
        default: return "Unexpected HTTP response: \(statusCode)"
        }
    }
}

extension HTTPStatusError {
    /// Whether `error` reports a 400, 404 or 405 reply without a JSON-RPC
    /// answer for the request: how a server that serves only the handshake
    /// refuses a request without a session.
    static func isSessionlessRefusal(_ error: Swift.Error) -> Bool {
        guard case .transportError(let underlying) = error as? MCPError,
            let status = underlying as? HTTPStatusError, !status.isSessionExpired
        else { return false }
        return [400, 404, 405].contains(status.statusCode)
    }
}

extension HTTPStatusError: CustomDebugStringConvertible {
    /// The status code, ``isSessionExpired`` and the names of the headers.
    /// Header values, such as `Set-Cookie` or `WWW-Authenticate`, are left
    /// out, so the error can be logged; read them from ``headers``.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``headers``.
    public var debugDescription: String {
        let names = LogRedaction.sortedHeaderNames(of: headers)
        return
            "HTTPStatusError(statusCode: \(statusCode), isSessionExpired: \(isSessionExpired), headers: \(names))"
    }
}

extension HTTPStatusError: CustomReflectable {
    /// A mirror with the same redactions as ``debugDescription``, for `dump(_:)` and debuggers.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``headers``.
    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "statusCode": statusCode,
                "isSessionExpired": isSessionExpired,
                "headers": LogRedaction.sortedHeaderNames(of: headers),
            ],
            displayStyle: .struct)
    }
}
