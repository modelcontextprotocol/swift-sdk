import Foundation

// MARK: - Session ID Generator

/// Generates unique session identifiers for stateful HTTP server transports.
///
/// Conform to this protocol to provide custom session ID generation logic.
/// Session IDs **MUST** contain only visible ASCII characters (0x21–0x7E)
/// per the MCP specification.
///
/// A default implementation using UUID is provided via ``UUIDSessionIDGenerator``.
public protocol SessionIDGenerator: Sendable {
    /// Generates a new unique session identifier.
    ///
    /// - Returns: A unique session identifier containing only visible ASCII characters (0x21–0x7E).
    func makeSessionID() -> String
}

extension SessionIDGenerator {
    /// Renamed to ``makeSessionID()``.
    @available(*, unavailable, renamed: "makeSessionID()")
    public func generateSessionID() -> String { fatalError() }
}

/// Default session ID generator that produces UUID strings.
///
/// UUID strings consist of hexadecimal characters and hyphens,
/// which are all within the valid ASCII range (0x21–0x7E).
public struct UUIDSessionIDGenerator: SessionIDGenerator {
    /// Creates a UUID session ID generator.
    public init() {}

    /// Generates a new random UUID string as a session identifier.
    ///
    /// - Returns: A newly generated UUID string.
    public func makeSessionID() -> String {
        UUID().uuidString
    }
}

// MARK: - HTTP Request

/// A framework-agnostic HTTP request representation.
///
/// This type decouples the transport from any specific HTTP framework.
/// The HTTP framework adapter converts its native request type into this before passing to the transport.
///
/// An adapter should pass the header field lines as received, with
/// ``init(method:headerFields:body:path:)``: the transports then see how many
/// times a header was sent, and refuse a repeated single-valued header such
/// as `MCP-Protocol-Version` or `Mcp-Name` (RFC 9110 §5.3).
///
/// A file that imports both `MCP` and `HTTPTypes` (`swift-http-types`) sees two
/// types named `HTTPRequest`; write `MCP.HTTPRequest`. See
/// <doc:MCP#Name-Collisions>.
///
/// Adapters converting from `HTTPTypes.HTTPRequest` (such as Hummingbird) must
/// copy `authority` into a `Host` header field, because `HTTPTypes` removes the
/// HTTP/1.1 `Host` header from `headerFields` into `authority`; without it,
/// ``OriginValidator`` sees no `Host` header and skips `Host` validation.
public struct HTTPRequest: Sendable {
    /// The HTTP method (e.g., "GET", "POST", "DELETE").
    public let method: String

    /// HTTP headers as key-value pairs.
    ///
    /// Built with ``init(method:headerFields:body:path:)``, it has one key
    /// per field name, spelled as first received, and the values of
    /// repeated field lines joined with `", "` in order (RFC 9110 §5.3).
    /// Built from a dictionary, it is that dictionary: an adapter that
    /// joins repeated lines itself should join them the same way.
    public let headers: [String: String]

    /// The request body data, if any.
    public let body: Data?

    /// The request path (e.g., "/mcp", "/.well-known/oauth-protected-resource").
    /// Used by validators that need to match on specific paths.
    public let path: String?

    /// The header field lines as received, or `nil` when the request was
    /// built from a dictionary.
    private let fieldLines: [(name: String, value: String)]?

    /// `true` when every stored header name is pure ASCII (RFC 9110 §5.1),
    /// allowing `value(forHeader:)` / `values(forHeader:)` to reject length
    /// mismatches in O(1) without scanning non-matching keys for non-ASCII bytes.
    private let hasOnlyASCIIHeaderNames: Bool

    /// Creates an HTTP request from a dictionary of headers.
    ///
    /// The transports cannot tell how many field lines a value came from;
    /// prefer ``init(method:headerFields:body:path:)`` in an adapter.
    ///
    /// - Parameters:
    ///   - method: The HTTP method, such as `"POST"`.
    ///   - headers: The HTTP headers as key-value pairs.
    ///   - body: The request body, if any.
    ///   - path: The request path without the query, such as `"/mcp"`.
    public init(method: String, headers: [String: String] = [:], body: Data? = nil, path: String? = nil) {
        self.method = method
        self.headers = headers
        self.body = body
        self.path = path
        self.fieldLines = nil
        self.hasOnlyASCIIHeaderNames = headers.keys.allSatisfy(Self.isASCII)
    }

    /// Creates an HTTP request from its header field lines, in the order
    /// received.
    ///
    /// Names are compared case-insensitively (RFC 9110 §5.1). ``headers``
    /// joins the values of repeated lines; ``values(forHeader:)`` returns
    /// each line's value. A SwiftNIO adapter passes `Array(head.headers)`.
    ///
    /// - Parameters:
    ///   - method: The HTTP method, such as `"POST"`.
    ///   - headerFields: The header field lines, as `(name, value)` pairs.
    ///   - body: The request body, if any.
    ///   - path: The request path without the query, such as `"/mcp"`.
    public init(
        method: String, headerFields: [(name: String, value: String)], body: Data? = nil, path: String? = nil
    ) {
        var headers: [String: String] = [:]
        var keys: [String: String] = [:]
        var onlyASCII = true
        for (name, value) in headerFields {
            if onlyASCII && !Self.isASCII(name) {
                onlyASCII = false
            }
            let lower = name.lowercased()
            let key = keys[lower] ?? name
            keys[lower] = key
            headers[key] = headers[key].map { "\($0), \(value)" } ?? value
        }
        self.method = method
        self.headers = headers
        self.body = body
        self.path = path
        self.fieldLines = headerFields
        self.hasOnlyASCIIHeaderNames = onlyASCII
    }

    /// Looks up a header value case-insensitively.
    ///
    /// Keys that differ only in case are one field (RFC 9110 §5.1): their
    /// values are joined with `", "` in the order of their keys, so the
    /// result does not depend on the dictionary's order.
    ///
    /// - Parameter name: The header field name to look up.
    /// - Returns: The header value, or `nil` if no header with that name is present.
    public func value(forHeader name: String) -> String? {
        let fastASCII = hasOnlyASCIIHeaderNames && Self.isASCII(name)
        let lowercasedName = fastASCII ? "" : name.lowercased()
        var firstMatch: (key: String, value: String)?
        var allMatches: [(key: String, value: String)]?
        for (key, value) in headers {
            let matched =
                fastASCII
                ? Self.asciiCaseInsensitiveEquals(key, name)
                : key.lowercased() == lowercasedName
            guard matched else { continue }
            if let existing = firstMatch {
                if allMatches == nil {
                    allMatches = [existing]
                }
                allMatches?.append((key, value))
            } else {
                firstMatch = (key, value)
            }
        }
        guard let allMatches else { return firstMatch?.value }
        return allMatches.sorted { $0.key < $1.key }.map(\.value).joined(separator: ", ")
    }

    /// Renamed to ``value(forHeader:)``.
    @available(*, unavailable, renamed: "value(forHeader:)")
    public func header(_ name: String) -> String? { fatalError() }

    /// Returns the values of all header field lines named `name`, compared
    /// case-insensitively, in the order received.
    ///
    /// For a request built from a dictionary, returns the value of each key that
    /// matches, in the order of the keys: a value the adapter joined from
    /// several lines counts once.
    ///
    /// - Parameter name: The header field name to look up.
    /// - Returns: The matching header values in the order received, or an empty array when there are none.
    public func values(forHeader name: String) -> [String] {
        let fastASCII = hasOnlyASCIIHeaderNames && Self.isASCII(name)
        let lowercasedName = fastASCII ? "" : name.lowercased()
        if let fieldLines {
            return fieldLines.compactMap {
                let matched =
                    fastASCII
                    ? Self.asciiCaseInsensitiveEquals($0.name, name)
                    : $0.name.lowercased() == lowercasedName
                return matched ? $0.value : nil
            }
        }
        return headers
            .filter {
                fastASCII
                    ? Self.asciiCaseInsensitiveEquals($0.key, name)
                    : $0.key.lowercased() == lowercasedName
            }
            .sorted { $0.key < $1.key }
            .map(\.value)
    }

    /// Invokes `body` with each header value whose field name matches `name`
    /// case-insensitively without allocating an intermediate array.
    ///
    /// Return `false` from `body` to stop iterating early. Order is unspecified
    /// for dictionary-backed requests; callers must only rely on order-independent
    /// aggregation.
    func forEachHeaderValue(named name: String, _ body: (String) -> Bool) {
        let fastASCII = hasOnlyASCIIHeaderNames && Self.isASCII(name)
        let lowercasedName = fastASCII ? "" : name.lowercased()
        if let fieldLines {
            for line in fieldLines {
                let matched =
                    fastASCII
                    ? Self.asciiCaseInsensitiveEquals(line.name, name)
                    : line.name.lowercased() == lowercasedName
                if matched, !body(line.value) {
                    return
                }
            }
            return
        }
        for (key, value) in headers {
            let matched =
                fastASCII
                ? Self.asciiCaseInsensitiveEquals(key, name)
                : key.lowercased() == lowercasedName
            if matched, !body(value) {
                return
            }
        }
    }

    @inline(__always)
    private static func isASCII(_ s: String) -> Bool {
        if let fast = s.utf8.withContiguousStorageIfAvailable({ buf -> Bool in
            for b in buf where b >= 0x80 { return false }
            return true
        }) {
            return fast
        }
        return s.utf8.allSatisfy { $0 < 0x80 }
    }

    /// Compares two ASCII strings case-insensitively without allocating.
    @inline(__always)
    private static func asciiCaseInsensitiveEquals(_ lhs: String, _ rhs: String) -> Bool {
        let l = lhs.utf8
        let r = rhs.utf8
        guard l.count == r.count else { return false }
        var li = l.startIndex
        var ri = r.startIndex
        while li < l.endIndex {
            let a = l[li]
            let b = r[ri]
            if a != b, asciiLowercased(a) != asciiLowercased(b) {
                return false
            }
            l.formIndex(after: &li)
            r.formIndex(after: &ri)
        }
        return true
    }

    /// Whether the single-valued header `name` was sent more than once:
    /// on several field lines, or, for a header whose values never contain
    /// a comma, as a comma-joined value.
    func isRepeated(_ name: String, valuesMayContainCommas: Bool = false) -> Bool {
        let values = values(forHeader: name)
        if values.count > 1 { return true }
        return !valuesMayContainCommas && values.first?.contains(",") == true
    }

    /// The literal protocol-version header after HTTP optional-whitespace normalization.
    /// Invalid literal characters return `nil`; the original headers remain unchanged.
    var normalizedProtocolVersion: String? {
        value(forHeader: HTTPHeaderName.protocolVersion).flatMap(MCPRequestHeaders.literalValue)
    }

    /// The `MCP-Protocol-Version` header when it names a revision served
    /// without a session (2026-07-28 and later, or an unknown version).
    /// Ignores surrounding HTTP spaces and tabs; returns `nil` for invalid literal characters.
    ///
    /// Use it to route a request: a non-`nil` value belongs to
    /// ``StatelessHTTPServerTransport``; anything else to the session-based
    /// transport.
    ///
    /// - Complexity: O(*n*), where *n* is the number of entries in ``headers``.
    public var statelessProtocolVersion: String? {
        guard let version = normalizedProtocolVersion, !version.isEmpty,
            !Version.handshake.contains(version)
        else { return nil }
        return version
    }
}

/// Lowercases an ASCII uppercase byte (`A`-`Z`); leaves every other byte unchanged.
@inline(__always)
func asciiLowercased(_ byte: UInt8) -> UInt8 {
    (byte >= 0x41 && byte <= 0x5A) ? (byte &+ 32) : byte
}

extension HTTPRequest: CustomStringConvertible, CustomDebugStringConvertible {
    /// A redacted summary naming the HTTP method, path, header field names, and body byte count.
    ///
    /// Header values (such as `Authorization`, `Cookie`, and `Mcp-Session-Id`) and raw body bytes
    /// are omitted so the request can be logged safely; read them from ``headers`` and ``body``.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``headers``.
    public var description: String {
        let names = sanitizedHeaderNames
        return "HTTPRequest(method: \(LogRedaction.peerText(method)), path: \(redactedPath ?? "nil"), "
            + "headers: \(names), bodyBytes: \(body?.count ?? 0))"
    }

    /// The same redacted summary as ``description``.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``headers``.
    public var debugDescription: String { description }

    fileprivate var sanitizedHeaderNames: [String] {
        LogRedaction.sortedHeaderNames(of: headers)
    }

    fileprivate var redactedPath: String? {
        path.map { raw in
            let scalars = raw.unicodeScalars
            let secondVisible = scalars.dropFirst().drop(while: LogRedaction.isIgnorablePrefixScalar).first
            if raw == "*" || (scalars.first == "/" && secondVisible != "/" && secondVisible != "\\") {
                let stripped =
                    scalars.firstIndex(where: { $0 == "?" || $0 == "#" })
                    .map { String(scalars[..<$0]) } ?? raw
                if LogRedaction.pathContainsEmbeddedURLOrUserInfo(stripped) {
                    return "<url>"
                }
                return LogRedaction.peerText(stripped, limit: 256)
            }
            return LogRedaction.urlString(raw)
        }
    }
}

extension HTTPRequest: CustomReflectable {
    /// A mirror with the same redactions as ``description``, for `dump(_:)` and debuggers.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``headers``.
    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "method": LogRedaction.peerText(method),
                "path": redactedPath as Any,
                "headers": sanitizedHeaderNames,
                "bodyBytes": body?.count ?? 0,
            ],
            displayStyle: .struct)
    }
}

/// HTTP status codes for JSON-RPC errors on stateless (2026-07-28) requests.
enum JSONRPCErrorStatus {
    /// -32601 maps to 404; invalid request, invalid params and the
    /// -32020/-32021/-32022 protocol errors map to 400; anything else to 200.
    static func statusCode(for code: Int) -> Int {
        switch code {
        case -32601: 404
        case -32600, -32602, -32020, -32021, -32022: 400
        default: 200
        }
    }
}

// MARK: - HTTP Server Transport

/// A server transport an HTTP adapter feeds with requests.
public protocol HTTPServerTransport: Transport {
    /// Handles one HTTP request and returns the response to write.
    ///
    /// - Parameter request: The incoming HTTP request from the framework adapter.
    /// - Returns: The HTTP response for the adapter to write.
    func handleRequest(_ request: HTTPRequest) async -> HTTPResponse
}

// MARK: - HTTP Response

/// An HTTP response a server transport returns for an adapter to write.
///
/// ```swift
/// let response = await transport.handleRequest(request)
/// switch response.body {
/// case .empty:
///     // Write status and headers with no body
/// case .data(let data):
///     // Write status, headers, and data
/// case .stream(let sseStream):
///     // Pipe the async stream to the HTTP response body
/// }
/// ```
///
/// A file that imports both `MCP` and `HTTPTypes` (`swift-http-types`) sees two
/// types named `HTTPResponse`; write `MCP.HTTPResponse`. See
/// <doc:MCP#Name-Collisions>.
public struct HTTPResponse: Sendable {
    /// The body of a response.
    ///
    /// Frozen: no case is added in 1.x (no body, bytes, or a stream of server-sent events).
    public enum Body: Sendable {
        /// No body.
        case empty
        /// A complete body in memory.
        case data(Data)
        /// A stream of server-sent events.
        case stream(AsyncThrowingStream<Data, any Swift.Error>)
    }

    /// The HTTP status code of the response.
    public var statusCode: Int
    /// The response headers.
    public var headers: [String: String]
    /// The response body.
    public var body: Body {
        didSet { errorContext = nil }
    }

    /// Retained so internal ``withRequestID(_:)`` can re-encode an error body that had no id.
    private var errorContext: (error: MCPError, id: ID?)?

    /// Creates an HTTP response.
    ///
    /// - Parameters:
    ///   - statusCode: The HTTP status code of the response.
    ///   - headers: The response headers.
    ///   - body: The response body.
    public init(statusCode: Int, headers: [String: String] = [:], body: Body = .empty) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
        self.errorContext = nil
    }

    /// Creates a `202 Accepted` response with an empty body.
    ///
    /// Used for notifications and client responses.
    ///
    /// - Parameter headers: The response headers.
    /// - Returns: An HTTP response with status code `202` and an empty body.
    public static func accepted(headers: [String: String] = [:]) -> Self {
        HTTPResponse(statusCode: 202, headers: headers, body: .empty)
    }

    /// Creates a `200 OK` response with an empty body.
    ///
    /// Used for `DELETE` confirmation.
    ///
    /// - Parameter headers: The response headers.
    /// - Returns: An HTTP response with status code `200` and an empty body.
    public static func ok(headers: [String: String] = [:]) -> Self {
        HTTPResponse(statusCode: 200, headers: headers, body: .empty)
    }

    /// Creates an HTTP response with an in-memory data body.
    ///
    /// - Parameters:
    ///   - data: The raw bytes of the response body.
    ///   - statusCode: The HTTP status code. Defaults to `200`.
    ///   - headers: The response headers.
    /// - Returns: An HTTP response carrying `data` as its body.
    public static func data(_ data: Data, statusCode: Int = 200, headers: [String: String] = [:]) -> Self {
        HTTPResponse(statusCode: statusCode, headers: headers, body: .data(data))
    }

    /// Creates a `200 OK` response backed by a server-sent event stream.
    ///
    /// - Parameters:
    ///   - stream: The asynchronous stream of server-sent event chunks to send.
    ///   - headers: The response headers.
    /// - Returns: An HTTP response with status code `200` and a streamed body.
    public static func stream(
        _ stream: AsyncThrowingStream<Data, any Swift.Error>,
        headers: [String: String] = [:]
    ) -> Self {
        HTTPResponse(statusCode: 200, headers: headers, body: .stream(stream))
    }

    /// Creates an HTTP response carrying a JSON-RPC error body.
    ///
    /// Sets `Content-Type: application/json`, includes `MCP-Session-Id` when `sessionID`
    /// is set, and merges `headers`.
    ///
    /// - Parameters:
    ///   - statusCode: The HTTP status code of the response.
    ///   - error: The JSON-RPC error to encode in the response body.
    ///   - id: The JSON-RPC request ID, or `nil` when absent or unknown.
    ///   - sessionID: The session ID to send in `MCP-Session-Id`. Pass it only when
    ///     the request carried the same ID.
    ///   - headers: Additional response headers merged into the response.
    /// - Returns: An HTTP response carrying the encoded JSON-RPC error body.
    public static func error(
        statusCode: Int,
        _ error: MCPError,
        id: ID? = nil,
        sessionID: String? = nil,
        headers: [String: String] = [:]
    ) -> Self {
        var responseHeaders: [String: String] = [HTTPHeaderName.contentType: ContentType.json]
        if let sessionID { responseHeaders[HTTPHeaderName.sessionID] = sessionID }
        responseHeaders.merge(headers) { _, new in new }
        let body: Body = (try? MCPJSON.makeEncoder().encode(ErrorBody(id: id, error: error))).map(Body.data) ?? .empty
        var response = HTTPResponse(statusCode: statusCode, headers: responseHeaders, body: body)
        response.errorContext = (error, id)
        return response
    }

    /// Renamed to ``error(statusCode:_:id:sessionID:headers:)``.
    @available(*, unavailable, renamed: "error(statusCode:_:id:sessionID:headers:)")
    public static func error(
        statusCode: Int,
        _ error: MCPError,
        id: ID? = nil,
        sessionID: String? = nil,
        extraHeaders: [String: String]
    ) -> Self {
        fatalError()
    }

    /// The body's bytes; `nil` for an empty or streamed body.
    public var bodyData: Data? {
        if case .data(let data) = body { return data }
        return nil
    }

    /// Returns the response with `id` as the JSON-RPC id of an error body
    /// that has none. Other responses are returned unchanged.
    func withRequestID(_ id: ID?) -> HTTPResponse {
        guard let id, let ctx = errorContext, ctx.id == nil else {
            return self
        }
        var copy = self
        copy.body = (try? MCPJSON.makeEncoder().encode(ErrorBody(id: id, error: ctx.error))).map(Body.data) ?? .empty
        copy.errorContext = (ctx.error, id)
        return copy
    }

    private struct ErrorBody: Encodable {
        let id: ID?
        let error: MCPError

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("2.0", forKey: .jsonrpc)
            try container.encode(id, forKey: .id)
            try container.encode(error, forKey: .error)
        }

        private enum CodingKeys: String, CodingKey { case jsonrpc, id, error }
    }
}

extension HTTPResponse {
    /// Whether a validator's response answers a method the transport does not
    /// serve, including responder replies and authentication challenges.
    var answersUnsupportedMethod: Bool {
        (200..<300).contains(statusCode) || statusCode == 304
            || statusCode == 401 || statusCode == 403 || statusCode == 405
            || statusCode == 421 || statusCode == 500 || statusCode == 503
            || (statusCode == 400 && headers.keys.contains {
                $0.caseInsensitiveCompare(HTTPHeaderName.wwwAuthenticate) == .orderedSame
            })
    }
}

extension HTTPResponse: CustomStringConvertible, CustomDebugStringConvertible {
    /// A redacted summary naming the HTTP status code, header field names, and body kind.
    ///
    /// Header values (such as `Set-Cookie`, `WWW-Authenticate`, and `MCP-Session-Id`) and raw
    /// body bytes are omitted so the response can be logged safely; read them from ``headers``
    /// and ``body``.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``headers``.
    public var description: String {
        let names = LogRedaction.sortedHeaderNames(of: headers)
        return "HTTPResponse(statusCode: \(statusCode), headers: \(names), body: \(bodySummary))"
    }

    /// The same redacted summary as ``description``.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``headers``.
    public var debugDescription: String { description }

    fileprivate var bodySummary: String {
        switch body {
        case .empty: "empty"
        case .data(let data): "data(\(data.count) bytes)"
        case .stream: "stream"
        }
    }
}

extension HTTPResponse: CustomReflectable {
    /// A mirror with the same redactions as ``description``, for `dump(_:)` and debuggers.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``headers``.
    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "statusCode": statusCode,
                "headers": LogRedaction.sortedHeaderNames(of: headers),
                "body": bodySummary,
            ],
            displayStyle: .struct)
    }
}

// MARK: - HTTP Header Names

/// Standard header names used by the MCP Streamable HTTP transport.
public enum HTTPHeaderName {
    /// A DPoP proof (RFC 9449).
    public static let dpop = "DPoP"
    /// A server-provided DPoP nonce (RFC 9449 §8).
    public static let dpopNonce = "DPoP-Nonce"
    /// `MCP-Session-Id`: the session of a handshake-era request.
    public static let sessionID = "MCP-Session-Id"
    /// `MCP-Protocol-Version`: the protocol revision of a request.
    public static let protocolVersion = "MCP-Protocol-Version"
    /// `Mcp-Method`: the JSON-RPC method of a 2026-07-28 POST (SEP-2243).
    public static let mcpMethod = "Mcp-Method"
    /// `Mcp-Name`: the tool or prompt name, resource URI, or task ID of a 2026-07-28 POST (SEP-2243).
    public static let mcpName = "Mcp-Name"
    /// `Mcp-Param-`: the prefix of custom tool-argument headers (SEP-2243).
    public static let mcpParameterPrefix = "Mcp-Param-"
    /// `Last-Event-ID`: the last SSE event a client received, for resuming a stream.
    public static let lastEventID = "Last-Event-ID"
    /// `Accept`: the media types a client accepts.
    public static let accept = "Accept"
    /// `Content-Type`: the media type of a body.
    public static let contentType = "Content-Type"
    /// `Authorization`: the credentials of a request.
    public static let authorization = "Authorization"
    /// `WWW-Authenticate`: the authentication challenge of a 401 or 403 response.
    public static let wwwAuthenticate = "WWW-Authenticate"
    /// `Origin`: the origin a browser request comes from.
    public static let origin = "Origin"
    /// `Host`: the host and port a request is addressed to.
    public static let host = "Host"
    /// `Cache-Control`: caching directives; SSE responses send `no-cache, no-transform`.
    public static let cacheControl = "Cache-Control"
    /// `Connection`: connection options; SSE responses send `keep-alive`.
    public static let connection = "Connection"
    /// `Allow`: the methods an endpoint accepts, sent with 405 responses.
    public static let allow = "Allow"
    /// `ETag`: the entity tag of a response, for revalidation.
    public static let etag = "ETag"
    /// `If-None-Match`: the entity tags a client has; 304 when one still matches.
    public static let ifNoneMatch = "If-None-Match"
}

// MARK: - Content Types

enum ContentType {
    static let json = "application/json"
    static let sse = "text/event-stream"
}

// MARK: - SSE Event

/// A Server-Sent Event (SSE) data structure.
///
/// Formats according to the SSE specification:
/// https://html.spec.whatwg.org/multipage/server-sent-events.html
struct SSEEvent: Sendable {
    var id: String?
    var event: String?
    var data: Data
    var retry: Int?

    /// Formats the event as SSE wire data directly into a byte buffer.
    func formatted() -> Data {
        let retryString = retry.map(String.init)
        let capacity =
            (id.map { 5 + $0.utf8.count } ?? 0)
            + (event.map { 8 + $0.utf8.count } ?? 0)
            + (retryString.map { 8 + $0.utf8.count } ?? 0)
            + 6 + data.count + 2
        var result = Data()
        result.reserveCapacity(capacity)
        if let id {
            result.append(contentsOf: "id: ".utf8)
            result.append(contentsOf: id.utf8)
            result.append(0x0A)
        }
        if let event {
            result.append(contentsOf: "event: ".utf8)
            result.append(contentsOf: event.utf8)
            result.append(0x0A)
        }
        if let retryString {
            result.append(contentsOf: "retry: ".utf8)
            result.append(contentsOf: retryString.utf8)
            result.append(0x0A)
        }
        if data.firstByteIndex(of: 0x0A) == nil && data.firstByteIndex(of: 0x0D) == nil {
            result.append(contentsOf: "data: ".utf8)
            result.append(data)
            result.append(contentsOf: "\n\n".utf8)
        } else {
            // WHATWG SSE §9.2.6: split data on CRLF, LF, or CR into separate `data:` lines.
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let count = raw.count
                var lineStart = 0
                var i = 0
                while i < count {
                    let b = base[i]
                    if b == 0x0A || b == 0x0D {
                        result.append(contentsOf: "data: ".utf8)
                        if i > lineStart {
                            result.append(base.advanced(by: lineStart), count: i - lineStart)
                        }
                        result.append(0x0A)
                        if b == 0x0D && i + 1 < count && base[i + 1] == 0x0A {
                            i += 2
                        } else {
                            i += 1
                        }
                        lineStart = i
                    } else {
                        i += 1
                    }
                }
                result.append(contentsOf: "data: ".utf8)
                if count > lineStart {
                    result.append(base.advanced(by: lineStart), count: count - lineStart)
                }
                result.append(contentsOf: "\n\n".utf8)
            }
        }
        return result
    }

    /// Creates a priming event with an empty data field.
    /// Per spec, this is sent immediately to prime the client for reconnection.
    static func priming(id: String, retry: Int? = nil) -> SSEEvent {
        SSEEvent(id: id, event: nil, data: Data(), retry: retry)
    }

    /// Creates a message event wrapping JSON-RPC data.
    static func message(data: Data, id: String? = nil) -> SSEEvent {
        SSEEvent(
            id: id,
            event: "message",
            data: data
        )
    }
}

// MARK: - JSON-RPC Message Classification

/// Classifies a raw JSON-RPC message for routing purposes.
///
/// Used by transports to determine where to route outgoing messages:
/// - Responses are routed to the originating request's stream
/// - Notifications and server requests are routed to the standalone GET stream
package enum JSONRPCMessageKind: Decodable {
    case request(id: ID, method: String)
    case notification(method: String)
    /// A response; `id` is `nil` for an error response whose `id` is
    /// `null`, which answers a request whose `id` could not be read and
    /// names no request (JSON-RPC 2.0 §5). A response may also carry a
    /// `method`, which is ignored.
    case response(id: ID?)
    /// An answer (a `result` or an `error`) whose `id` is a string or an
    /// integer but whose `jsonrpc` is not `"2.0"`. It is answered with
    /// -32600 and `"id": null`, and still given to the server, which fails
    /// the request it names instead of leaving it waiting.
    case invalidResponse(id: ID)
    /// A message with a string `method` that is neither a valid request
    /// nor a valid notification: its `id` is not a string or an integer,
    /// its `jsonrpc` is not `"2.0"`, or it has an `id` and also a `result`
    /// or an `error` that do not read as a response. It must be answered
    /// with -32600, using `id` when it is a string or an integer and `null`
    /// otherwise.
    case invalid(method: String, id: ID?, reason: String)

    private enum CodingKeys: String, CodingKey {
        case jsonrpc, id, method, result, error
    }

    /// Attempts to classify raw JSON-RPC data.
    /// Returns `nil` if the data cannot be parsed or classified.
    package init?(data: Data) {
        guard let decoded = try? JSONDecoder().decode(Self.self, from: data) else {
            return nil
        }
        self = decoded
    }

    /// Classifies raw JSON-RPC data and, for non-initialize requests, also extracts
    /// `params._meta["io.modelcontextprotocol/protocolVersion"]` in the same decode pass.
    static func classifyWithMetaProtocolVersion(
        _ data: Data
    ) -> (kind: JSONRPCMessageKind, metaProtocolVersion: String?)? {
        struct Combined: Decodable {
            let kind: JSONRPCMessageKind
            let metaProtocolVersion: String?

            private enum Keys: String, CodingKey {
                case params, _meta
                case protocolVersion = "io.modelcontextprotocol/protocolVersion"
            }

            init(from decoder: Decoder) throws {
                let kind = try JSONRPCMessageKind(from: decoder)
                self.kind = kind
                if case .request = kind, !kind.isInitializeRequest,
                    let container = try? decoder.container(keyedBy: Keys.self),
                    let params = try? container.nestedContainer(keyedBy: Keys.self, forKey: .params),
                    let meta = try? params.nestedContainer(keyedBy: Keys.self, forKey: ._meta),
                    let version = try? meta.decodeIfPresent(String.self, forKey: .protocolVersion),
                    !version.isEmpty
                {
                    self.metaProtocolVersion = version
                } else {
                    self.metaProtocolVersion = nil
                }
            }
        }
        guard let decoded = try? JSONDecoder().decode(Combined.self, from: data) else {
            return nil
        }
        return (decoded.kind, decoded.metaProtocolVersion)
    }

    /// The error for data that could not be classified as a JSON-RPC message.
    static func classificationError(for data: Data) -> MCPError {
        // JSON-RPC 2.0 §5.1 reserves -32700 for invalid JSON. Scalars and arrays
        // are valid JSON, but are not single messages on the HTTP transport.
        // JSONDecoder, unlike JSONSerialization, reads a number out of range
        // such as `1e400` as valid JSON.
        struct AnyJSON: Decodable { init(from decoder: Decoder) {} }
        do {
            _ = try JSONDecoder().decode(AnyJSON.self, from: data)
            return .invalidRequest("Invalid JSON-RPC message")
        } catch {
            return .parseError("Invalid JSON-RPC message")
        }
    }

    /// Classifies a JSON-RPC object.
    ///
    /// A message with a string `method` is a request when it has an `id`
    /// member and a notification when it has none, whatever the type of
    /// the `id`: an `id` that is not a string or an integer makes it
    /// ``invalid(method:id:reason:)``, not a notification (JSON-RPC 2.0 §5).
    /// A `result` or an `error` beside a readable `id` makes it a response
    /// when it reads as one, ignoring `method`, as `Server` and `Client`
    /// read a single message; it answers a request of the receiver. One
    /// that does not read as a response is invalid: it would be both a
    /// request and a response.
    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let isNull = (try? container.decodeNil(forKey: .id)) == true
        let id = isNull ? nil : try? container.decode(ID.self, forKey: .id)

        if let method = try? container.decode(String.self, forKey: .method) {
            if (try? container.decode(String.self, forKey: .jsonrpc)) != "2.0" {
                self = .invalid(method: method, id: id, reason: InvalidRequestReason.jsonrpc)
            } else if !container.contains(.id) {
                self = .notification(method: method)
            } else if let id, container.contains(.result) || container.contains(.error) {
                // Read as `Server` and `Client` read it: a response first.
                if (try? Response<AnyMethod>(from: decoder)) != nil {
                    self = .response(id: id)
                } else {
                    self = .invalid(method: method, id: id, reason: InvalidRequestReason.resultOrError)
                }
            } else if let id {
                self = .request(id: id, method: method)
            } else {
                // Reject object/array IDs directly without materializing a `Value` tree,
                // so deeply nested container IDs report a type error rather than "out of range".
                enum EmptyKey: CodingKey {}
                let reason: String
                if (try? container.nestedContainer(keyedBy: EmptyKey.self, forKey: .id)) != nil
                    || (try? container.nestedUnkeyedContainer(forKey: .id)) != nil
                {
                    reason = InvalidRequestReason.id(.array([]))
                } else {
                    // A number too large to decode as a `Value` is `nil` here.
                    reason = InvalidRequestReason.id(try? container.decode(Value.self, forKey: .id))
                }
                self = .invalid(method: method, id: nil, reason: reason)
            }
        } else if container.contains(.result) || container.contains(.error),
            id != nil || (isNull && container.contains(.error) && !container.contains(.result))
        {
            // JSON-RPC 2.0 §5 requires the version on responses too.
            guard (try? container.decode(String.self, forKey: .jsonrpc)) == "2.0" else {
                guard let id else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .jsonrpc, in: container, debugDescription: InvalidRequestReason.jsonrpc)
                }
                self = .invalidResponse(id: id)
                return
            }
            self = .response(id: id)
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath, debugDescription: "Not a JSON-RPC message"))
        }
    }

    /// Whether this message is a JSON-RPC response (success or error).
    var isResponse: Bool {
        if case .response = self { return true }
        return false
    }

    /// Whether this message is an `initialize` request.
    package var isInitializeRequest: Bool {
        if case .request(_, let method) = self {
            return method == "initialize"
        }
        return false
    }

    /// A message's `id`; `nil` when absent or not a string or an integer
    /// that fits `Int`. The id `1` and the id `"1"` are different ids.
    static func extractID(from json: [String: Any]) -> ID? {
        switch json["id"] {
        case let string as String:
            return .string(string)
        // A JSON boolean is an `NSNumber` too, and `true as? Int` is 1 on
        // Darwin. A number `Int` does not hold exactly, such as one above
        // 2^31 on a 32-bit platform, is `nil`.
        case let number as NSNumber where !isBoolean(number):
            return (number as? Int).map(ID.number)
        default:
            return nil
        }
    }

    /// Whether `number` came from a JSON `true` or `false`.
    static func isBoolean(_ number: NSNumber) -> Bool {
        String(cString: number.objCType) == "c"
    }

    /// The `requestId` of a `notifications/cancelled` message, read like a
    /// request's ID, or `nil` for any other message.
    static func cancelledRequestID(in data: Data) -> ID? {
        struct Probe: Decodable {
            struct Params: Decodable {
                let requestId: ID?
            }

            let method: String
            let params: Params?
        }

        guard let probe = try? JSONDecoder().decode(Probe.self, from: data),
            probe.method == CancelledNotification.name
        else { return nil }
        return probe.params?.requestId
    }
}

/// Why a message with a `method` is not a valid request or notification,
/// for the message of the -32600 answer.
enum InvalidRequestReason {
    /// `jsonrpc` is missing or not `"2.0"`.
    static let jsonrpc = "jsonrpc must be \"2.0\""

    /// A request with a readable `id` also has a `result` or an `error`.
    static let resultOrError = "result and error must not appear in a request"

    /// The problem with an `id` that is not a string or an integer, as
    /// decoded into a ``Value``; `nil` is a number too large to decode.
    static func id(_ value: Value?) -> String {
        switch value {
        case .null?: return null
        case .double(let double)?: return double.rounded() == double ? outOfRange : type
        case nil: return outOfRange
        default: return type
        }
    }

    private static let null = "id must not be null"
    private static let outOfRange = "id is out of range"
    private static let type = "id must be a string or an integer"
}

/// Removed in 1.0: implement ``Transport/httpRequest(for:)`` instead.
@available(*, unavailable, message: "Implement Transport.httpRequest(for:) instead")
public protocol HTTPContextProviding: Sendable {}
