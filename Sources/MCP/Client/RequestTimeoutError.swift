import Foundation

/// An error thrown when a client operation does not finish within its configured timeout.
///
/// Separate from ``MCPError`` so the protocol error enum stays focused on JSON-RPC,
/// transport, and lifecycle errors.
public struct RequestTimeoutError: LocalizedError, CustomStringConvertible, Hashable, Sendable {
    /// The JSON-RPC method name (for example `"tools/call"`) or operation name
    /// (for example `"connect"` or `"operation"`) that timed out.
    public let method: String

    /// The JSON-RPC request ID, or `nil` when the timed-out operation is not
    /// tied to a single request.
    public let requestID: ID?

    /// The timeout duration that was exceeded.
    public let timeout: Duration

    /// Creates a request timeout error.
    ///
    /// - Parameters:
    ///   - method: The JSON-RPC method or operation name that timed out.
    ///   - requestID: The JSON-RPC request ID, or `nil` when not tied to a single request.
    ///   - timeout: The timeout duration that was exceeded.
    public init(method: String, requestID: ID? = nil, timeout: Duration) {
        self.method = method
        self.requestID = requestID
        self.timeout = timeout
    }

    /// A human-readable description of the timeout error.
    public var description: String {
        if let requestID {
            return "Request '\(method)' (ID: \(requestID)) timed out after \(timeout)"
        }
        return "Request '\(method)' timed out after \(timeout)"
    }

    /// A localized human-readable description of the timeout error.
    public var errorDescription: String? { description }
}
