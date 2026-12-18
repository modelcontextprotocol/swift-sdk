import Foundation

/// A `401 Unauthorized` or `403 Forbidden` response to a request that
/// ``HTTPClientTransport`` sent, passed to ``HTTPClientAuthorizer/handleChallenge(_:session:)``.
///
/// Its description, and the mirror that `dump(_:)` and debuggers read, name the
/// header fields without their values and leave out ``sentAuthorization``, so
/// logging a challenge reveals no token.
///
/// - SeeAlso: https://www.rfc-editor.org/rfc/rfc6750.html#section-3
/// - SeeAlso: https://www.rfc-editor.org/rfc/rfc9449.html#section-7.1
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#error-handling
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#scope-challenge-handling
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#runtime-insufficient-scope-errors
public struct HTTPAuthorizationChallenge: Hashable, Sendable {
    /// The HTTP status code, `401` or `403`.
    public let statusCode: Int

    /// The response headers, among them `WWW-Authenticate` and, with DPoP, `DPoP-Nonce`.
    public let headers: [String: String]

    /// The MCP endpoint the challenged request was sent to.
    public let endpoint: URL

    /// The JSON-RPC method of the challenged request, followed for `tools/call` by a space
    /// and the tool name (for example `"tools/call fetch"`), or `nil` for a request that
    /// carries none, such as the GET stream.
    ///
    /// ``OAuthAuthorizer`` counts scope step-ups per resource, operation and scope set.
    public let operationKey: String?

    /// The `Authorization` header the challenged request carried, or `nil`.
    ///
    /// Compare it with the current token to tell a challenge for a token another
    /// request has already replaced from one for the current token.
    public let sentAuthorization: String?

    /// Creates a challenge.
    ///
    /// - Parameters:
    ///   - statusCode: The HTTP status code, `401` or `403`.
    ///   - headers: The response headers.
    ///   - endpoint: The MCP endpoint the challenged request was sent to.
    ///   - operationKey: The JSON-RPC method of the challenged request, if any.
    ///   - sentAuthorization: The `Authorization` header the request carried, if any.
    public init(
        statusCode: Int, headers: [String: String], endpoint: URL,
        operationKey: String? = nil, sentAuthorization: String? = nil
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.endpoint = endpoint
        self.operationKey = operationKey
        self.sentAuthorization = sentAuthorization
    }

    /// Returns the value of the header `name`, compared case-insensitively.
    ///
    /// - Parameter name: The header name, such as `WWW-Authenticate`.
    /// - Returns: The header's value, or `nil` when the response has none.
    public func value(forHeader name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

// MARK: - Parsed Challenges

extension HTTPAuthorizationChallenge {
    /// The `Bearer` challenge of the `WWW-Authenticate` header, or `nil` when the response has none.
    ///
    /// Its ``OAuthChallenge/parameters`` hold the auth-params, with quoted values
    /// unescaped and names lowercased; ``OAuthChallenge/scopes``,
    /// ``OAuthChallenge/error``, and ``OAuthChallenge/resourceMetadataURL`` read
    /// the common ones.
    ///
    /// - Complexity: O(*n*), where *n* is the length of the `WWW-Authenticate` header; the
    ///   header is parsed on each access.
    /// - SeeAlso: https://www.rfc-editor.org/rfc/rfc6750.html#section-3
    public var bearerChallenge: OAuthChallenge? {
        WWWAuthenticateParser().parseChallenge(scheme: OAuthTokenType.bearer, from: headers)
    }

    /// The `DPoP` challenge of the `WWW-Authenticate` header, or `nil` when the response has none.
    ///
    /// Its ``OAuthChallenge/parameters`` hold the auth-params, with quoted values
    /// unescaped and names lowercased; ``OAuthChallenge/scopes``,
    /// ``OAuthChallenge/error``, and ``OAuthChallenge/resourceMetadataURL`` read
    /// the common ones.
    ///
    /// - Complexity: O(*n*), where *n* is the length of the `WWW-Authenticate` header; the
    ///   header is parsed on each access.
    /// - SeeAlso: https://www.rfc-editor.org/rfc/rfc9449.html#section-7.1
    public var dpopChallenge: OAuthChallenge? {
        WWWAuthenticateParser().parseChallenge(scheme: OAuthTokenType.dpop, from: headers)
    }
}

// MARK: - Descriptions

extension HTTPAuthorizationChallenge: CustomStringConvertible, CustomDebugStringConvertible {
    /// The status code, the endpoint, the operation and the names of the headers.
    ///
    /// Header values, such as `WWW-Authenticate`, and ``sentAuthorization`` are
    /// left out, so the challenge can be logged; read them from the properties.
    /// The endpoint is shown without user information, query and fragment.
    public var description: String {
        "HTTPAuthorizationChallenge(statusCode: \(statusCode), endpoint: \(redactedEndpoint), "
            + "operationKey: \(sanitizedOperationKey ?? "nil"), headers: \(headerNames))"
    }

    /// The same as ``description``.
    public var debugDescription: String { description }

    /// The names of the headers, without their values.
    private var headerNames: [String] {
        LogRedaction.sortedHeaderNames(of: headers)
    }

    /// The endpoint without user information, query and fragment, which can carry secrets.
    private var redactedEndpoint: String { LogRedaction.url(endpoint) }

    /// The sanitized operation key for safe logging.
    private var sanitizedOperationKey: String? {
        operationKey.map { LogRedaction.peerText($0) }
    }
}

extension HTTPAuthorizationChallenge: CustomReflectable {
    /// A mirror with the same redactions as ``description``, for `dump(_:)` and debuggers.
    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "statusCode": statusCode,
                "endpoint": redactedEndpoint,
                "operationKey": sanitizedOperationKey as Any,
                "headers": headerNames,
            ],
            displayStyle: .struct)
    }
}
