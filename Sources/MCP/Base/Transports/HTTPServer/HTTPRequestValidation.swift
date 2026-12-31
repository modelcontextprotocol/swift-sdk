import Foundation

// MARK: - Validation Protocol

/// Validates an incoming HTTP request before the transport processes it.
///
/// A transport runs its `validators` in order. The first validator that returns a
/// response ends the request with that response, usually an error.
///
/// Conform to this protocol to add custom validation, such as authentication. A
/// validator may suspend, for example to look a key up in a database. Put it after the
/// cheap synchronous checks, such as ``OriginValidator``, so a request they refuse never
/// reaches the lookup, and before ``SessionValidator``:
///
/// ```swift
/// struct APIKeyValidator: HTTPRequestValidator {
///     let keys: KeyStore  // an actor
///
///     func validate(_ request: HTTPRequest, context: HTTPValidationContext) async -> HTTPResponse? {
///         guard let key = request.value(forHeader: "X-API-Key"), await keys.contains(key) else {
///             return .error(statusCode: 401, .invalidRequest("Missing or unknown API key"))
///         }
///         return nil
///     }
/// }
///
/// let transport = StatefulHTTPServerTransport(validators: [
///     OriginValidator.localhost(),
///     AcceptHeaderValidator(mode: .requiresEventStream),
///     ContentTypeValidator(),
///     ProtocolVersionValidator(),
///     APIKeyValidator(keys: keys),
///     SessionValidator(),
/// ])
/// ```
public protocol HTTPRequestValidator: Sendable {
    /// Validates the request.
    ///
    /// A synchronous implementation satisfies this requirement. The transport awaits
    /// validators in order; while one suspends, the transport can handle other requests.
    /// The built-in validators other than ``BearerTokenValidator`` (which awaits its
    /// requirement predicate, token verifier, and challenge scope provider) run without suspending.
    ///
    /// - Parameters:
    ///   - request: The HTTP request.
    ///   - context: The transport's state the request is validated against.
    /// - Returns: The response that ends the request, such as an error, or `nil` to let the
    ///   request through.
    func validate(_ request: HTTPRequest, context: HTTPValidationContext) async -> HTTPResponse?
}

// MARK: - Validation Context

/// Context provided to validators for making validation decisions.
public struct HTTPValidationContext: Sendable {
    /// The HTTP method of the request (GET, POST, DELETE).
    public let method: String

    /// The current session ID, if any (nil in stateless mode or before initialization).
    public let sessionID: String?

    /// Whether the request body contains an `initialize` JSON-RPC request.
    ///
    /// ``SessionValidator`` exempts `initialize` requests from requiring a session header,
    /// and ``ProtocolVersionValidator`` exempts them because the protocol version is
    /// negotiated in the request body.
    public let isInitializeRequest: Bool

    /// The set of protocol versions this server supports.
    public let supportedProtocolVersions: Set<String>

    /// Creates a validation context.
    ///
    /// `supportedProtocolVersions` defaults to the handshake revisions, which
    /// session-based transports serve; a stateless transport passes
    /// `Version.stateless` too.
    ///
    /// - Parameters:
    ///   - method: The HTTP method of the request (for example, `"GET"`, `"POST"`, or `"DELETE"`).
    ///   - sessionID: The current session ID, or `nil` in stateless mode or before initialization.
    ///   - isInitializeRequest: Whether the request body contains an `initialize` JSON-RPC request.
    ///   - supportedProtocolVersions: The set of protocol versions this server supports.
    public init(
        method: String,
        sessionID: String? = nil,
        isInitializeRequest: Bool = false,
        supportedProtocolVersions: Set<String> = Set(Version.handshake)
    ) {
        self.method = method
        self.sessionID = sessionID
        self.isInitializeRequest = isInitializeRequest
        self.supportedProtocolVersions = supportedProtocolVersions
    }

    /// Renamed to ``method``.
    @available(*, unavailable, renamed: "method")
    public var httpMethod: String { fatalError() }

    /// Renamed to ``isInitializeRequest``.
    @available(*, unavailable, renamed: "isInitializeRequest")
    public var isInitializationRequest: Bool { fatalError() }

    /// Renamed to ``init(method:sessionID:isInitializeRequest:supportedProtocolVersions:)``.
    @available(*, unavailable, renamed: "init(method:sessionID:isInitializeRequest:supportedProtocolVersions:)")
    public init(
        httpMethod: String,
        sessionID: String? = nil,
        isInitializationRequest: Bool = false,
        supportedProtocolVersions: Set<String> = Set(Version.handshake)
    ) {
        fatalError()
    }
}

extension HTTPValidationContext: CustomStringConvertible, CustomDebugStringConvertible {
    /// A redacted description that masks ``sessionID`` and sanitizes ``method`` and ``supportedProtocolVersions``.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``supportedProtocolVersions``.
    public var description: String {
        let session = sessionID != nil ? "<redacted>" : "nil"
        return "HTTPValidationContext(method: \(sanitizedMethod), sessionID: \(session), "
            + "isInitializeRequest: \(isInitializeRequest), supportedProtocolVersions: \(sanitizedSupportedProtocolVersions))"
    }

    /// The same redacted summary as ``description``.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``supportedProtocolVersions``.
    public var debugDescription: String { description }

    fileprivate var sanitizedMethod: String {
        LogRedaction.peerText(method)
    }

    fileprivate var sanitizedSupportedProtocolVersions: [String] {
        supportedProtocolVersions.map { LogRedaction.peerText($0) }.sorted()
    }
}

extension HTTPValidationContext: CustomReflectable {
    /// A mirror with the same redactions as ``description``, for `dump(_:)` and debuggers.
    ///
    /// - Complexity: O(*n* log *n*), where *n* is the number of entries in ``supportedProtocolVersions``.
    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "method": sanitizedMethod,
                "sessionID": (sessionID != nil ? "<redacted>" : nil) as Any,
                "isInitializeRequest": isInitializeRequest,
                "supportedProtocolVersions": sanitizedSupportedProtocolVersions,
            ],
            displayStyle: .struct)
    }
}

// MARK: - Accept Header Validator

/// Validates the `Accept` header based on the HTTP method and transport response mode.
///
/// - Stateful (SSE) mode: POST requests must accept both `application/json` and `text/event-stream`
/// - Stateless (JSON) mode: POST requests only need to accept `application/json`
/// - GET requests always require `text/event-stream`
public struct AcceptHeaderValidator: HTTPRequestValidator {
    /// The response mode determines which content types are required.
    ///
    /// Frozen: no case is added in 1.x (the two response modes of the HTTP transports).
    public enum Mode: Sendable {
        /// POST requires both `application/json` and `text/event-stream`.
        case requiresEventStream
        /// POST only requires `application/json`.
        case requiresJSON

        /// Renamed to ``requiresEventStream``.
        @available(*, unavailable, renamed: "requiresEventStream")
        public static var sseRequired: Mode { fatalError() }

        /// Renamed to ``requiresJSON``.
        @available(*, unavailable, renamed: "requiresJSON")
        public static var jsonOnly: Mode { fatalError() }
    }

    /// The content types POST requests must accept.
    public let mode: Mode

    /// Creates a validator for the given response mode.
    ///
    /// - Parameter mode: The response mode determining which media types `POST` requests must accept.
    public init(mode: Mode) {
        self.mode = mode
    }

    /// Validates the request's `Accept` header against the configured response mode.
    ///
    /// - Parameters:
    ///   - request: The incoming HTTP request.
    ///   - context: The transport's state the request is validated against.
    /// - Returns: A `406 Not Acceptable` response when the `Accept` header lacks a required
    ///   content type, or `nil` to allow the request through.
    public func validate(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
        switch context.method {
        case "POST":
            switch mode {
            case .requiresEventStream:
                let (hasJSON, hasSSE) = HTTPMediaType.accepts(
                    ContentType.json, and: ContentType.sse, in: request)
                guard hasJSON, hasSSE else {
                    return .error(
                        statusCode: 406,
                        .invalidRequest(
                            "Not Acceptable: Client must accept both application/json and text/event-stream"
                        ),
                        sessionID: nil
                    )
                }
            case .requiresJSON:
                guard HTTPMediaType.accepts(ContentType.json, in: request) else {
                    return .error(
                        statusCode: 406,
                        .invalidRequest(
                            "Not Acceptable: Client must accept application/json"
                        ),
                        sessionID: nil
                    )
                }
            }
        case "GET":
            guard HTTPMediaType.accepts(ContentType.sse, in: request) else {
                return .error(
                    statusCode: 406,
                    .invalidRequest(
                        "Not Acceptable: Client must accept text/event-stream"
                    ),
                    sessionID: nil
                )
            }
        default:
            break
        }

        return nil
    }
}

// MARK: - Content-Type Validator

/// Validates that POST requests have `Content-Type: application/json`.
public struct ContentTypeValidator: HTTPRequestValidator {
    /// Creates a content type validator.
    public init() {}

    /// Validates that a `POST` request has a `Content-Type` of `application/json`.
    ///
    /// - Parameters:
    ///   - request: The incoming HTTP request.
    ///   - context: The transport's state the request is validated against.
    /// - Returns: A `415 Unsupported Media Type` response when a `POST` request's media type
    ///   is not `application/json`, or `nil` to allow the request through.
    public func validate(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
        guard context.method == "POST" else { return nil }

        guard HTTPMediaType.matchesContentType(ContentType.json, in: request) else {
            return .error(
                statusCode: 415,
                .invalidRequest(
                    "Unsupported Media Type: Content-Type must be application/json"
                ),
                sessionID: nil
            )
        }

        return nil
    }
}

/// Borrows contiguous UTF-8 storage from `string` without allocating when available.
private func withBorrowedUTF8Bytes<R>(_ string: String, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
    if let result = string.utf8.withContiguousStorageIfAvailable(body) {
        return result
    }
    return Array(string.utf8).withUnsafeBufferPointer(body)
}

// MARK: - Media Type & Accept Parsing (RFC 9110 §8.3.1, §12.4.2, §12.5.1)

/// Parses HTTP `Content-Type` media types and `Accept` media ranges per
/// RFC 9110 §8.3.1, §12.4.2, and §12.5.1.
enum HTTPMediaType {
    private enum Quality {
        case zero
        case positive
        case invalid
    }

    /// Whether `request` carries a single valid `Content-Type` header whose
    /// `type/subtype` matches `expectedLowercaseASCII` case-insensitively
    /// (RFC 9110 §8.3.1).
    static func matchesContentType(_ expectedLowercaseASCII: String, in request: HTTPRequest) -> Bool {
        var singleValue: String?
        var matchCount = 0
        request.forEachHeaderValue(named: HTTPHeaderName.contentType) { value in
            matchCount += 1
            if matchCount == 1 {
                singleValue = value
                return true
            }
            return false
        }
        guard matchCount == 1, let raw = singleValue else { return false }
        return withBorrowedUTF8Bytes(raw) { bytes in
            let semiIndex = bytes.firstIndex(of: 0x3B) ?? bytes.endIndex
            let typeRange = trimOWS(bytes, start: 0, end: semiIndex)
            guard asciiCaseInsensitiveEquals(bytes, range: typeRange, lowercaseASCII: expectedLowercaseASCII) else {
                return false
            }
            guard semiIndex < bytes.endIndex else { return true }
            return hasValidContentTypeParameters(bytes, from: semiIndex + 1)
        }
    }

    /// Whether a response `Content-Type` field value matches `expectedLowercaseASCII`
    /// case-insensitively per RFC 9110 §8.3.1.
    ///
    /// Matches the `type/subtype` token before any `;` parameters (trimmed of HTTP OWS)
    /// leniently without enforcing strict RFC 9110 §5.6.6 parameter syntax. When
    /// repeated `Content-Type` headers are joined with `,` by `URLSession` or a proxy,
    /// every comma-separated member outside quoted strings must match
    /// `expectedLowercaseASCII`; conflicting or empty members return `false`.
    ///
    /// `expectedLowercaseASCII` must be a pre-lowercased ASCII `type/subtype` string.
    static func matchesResponseContentType(_ expectedLowercaseASCII: String, value raw: String) -> Bool {
        withBorrowedUTF8Bytes(raw) { bytes in
            guard !bytes.isEmpty else { return false }
            var pos = 0
            while true {
                let segStart = pos
                var inQuotes = false
                while pos < bytes.endIndex {
                    let b = bytes[pos]
                    if inQuotes {
                        if b == 0x5C {  // '\'
                            pos += 1
                            if pos < bytes.endIndex { pos += 1 }
                            continue
                        }
                        if b == 0x22 {  // '"'
                            inQuotes = false
                        }
                        pos += 1
                    } else if b == 0x22 {
                        inQuotes = true
                        pos += 1
                    } else if b == 0x2C {  // ','
                        break
                    } else {
                        pos += 1
                    }
                }
                let segEnd = pos
                var semiIndex = segStart
                while semiIndex < segEnd && bytes[semiIndex] != 0x3B {  // ';'
                    semiIndex += 1
                }
                let typeRange = trimOWS(bytes, start: segStart, end: semiIndex)
                guard asciiCaseInsensitiveEquals(bytes, range: typeRange, lowercaseASCII: expectedLowercaseASCII) else {
                    return false
                }
                if pos == bytes.endIndex {
                    return true
                }
                pos += 1
            }
        }
    }

    /// Whether `request`'s `Accept` header(s) accept `expectedLowercaseASCII`
    /// with a positive quality value (RFC 9110 §12.5.1).
    ///
    /// Matches exact `type/subtype` tokens case-insensitively (not wildcards),
    /// matching the MCP Streamable HTTP requirement.
    static func accepts(_ expectedLowercaseASCII: String, in request: HTTPRequest) -> Bool {
        acceptsMediaTypes(in: request, checking: expectedLowercaseASCII, second: nil).first
    }

    /// Checks whether `request`'s `Accept` header(s) accept `firstLowercaseASCII`
    /// and `secondLowercaseASCII` in a single scan of the `Accept` field lines.
    ///
    /// Both targets must be pre-lowercased ASCII `type/subtype` strings.
    static func accepts(
        _ firstLowercaseASCII: String, and secondLowercaseASCII: String, in request: HTTPRequest
    ) -> (first: Bool, second: Bool) {
        if secondLowercaseASCII == firstLowercaseASCII {
            let accepted = acceptsMediaTypes(in: request, checking: firstLowercaseASCII, second: nil).first
            return (accepted, accepted)
        }
        return acceptsMediaTypes(in: request, checking: firstLowercaseASCII, second: secondLowercaseASCII)
    }

    private static func acceptsMediaTypes(
        in request: HTTPRequest, checking first: String, second: String?
    ) -> (first: Bool, second: Bool) {
        var firstPositive = false
        var firstBareZero = false
        var secondPositive = false
        var secondBareZero = false

        request.forEachHeaderValue(named: HTTPHeaderName.accept) { line in
            withBorrowedUTF8Bytes(line) { bytes in
                var pos = 0
                while pos < bytes.endIndex {
                    let rangeStart = pos
                    var inQuotes = false
                    while pos < bytes.endIndex {
                        let b = bytes[pos]
                        if inQuotes {
                            if b == 0x5C {  // '\'
                                pos += 1
                                if pos < bytes.endIndex { pos += 1 }
                                continue
                            }
                            if b == 0x22 {  // '"'
                                inQuotes = false
                            }
                            pos += 1
                        } else if b == 0x22 {
                            inQuotes = true
                            pos += 1
                        } else if b == 0x2C {  // ','
                            break
                        } else {
                            pos += 1
                        }
                    }
                    let rangeEnd = pos
                    if pos < bytes.endIndex && bytes[pos] == 0x2C {
                        pos += 1
                    }
                    guard !inQuotes else { continue }

                    var semiIndex = rangeStart
                    while semiIndex < rangeEnd && bytes[semiIndex] != 0x3B {
                        semiIndex += 1
                    }
                    let typeRange = trimOWS(bytes, start: rangeStart, end: semiIndex)
                    guard !typeRange.isEmpty else { continue }

                    let matchesFirst = asciiCaseInsensitiveEquals(
                        bytes, range: typeRange, lowercaseASCII: first)
                    let matchesSecond =
                        !matchesFirst
                        && second.map {
                            asciiCaseInsensitiveEquals(bytes, range: typeRange, lowercaseASCII: $0)
                        } ?? false
                    guard matchesFirst || matchesSecond else { continue }

                    let parsed: (quality: Quality, hasMediaTypeParams: Bool)
                    if semiIndex < rangeEnd {
                        parsed = parseAcceptRangeParameters(bytes, from: semiIndex + 1, end: rangeEnd)
                    } else {
                        parsed = (.positive, false)
                    }

                    switch parsed.quality {
                    case .positive:
                        if matchesFirst { firstPositive = true } else { secondPositive = true }
                    case .zero:
                        if !parsed.hasMediaTypeParams {
                            if matchesFirst { firstBareZero = true } else { secondBareZero = true }
                        }
                    case .invalid:
                        break
                    }
                }
            }
            return true
        }

        return (firstPositive && !firstBareZero, secondPositive && !secondBareZero)
    }

    /// Validates `;`-delimited `Content-Type` parameters per RFC 9110 §5.6.6
    /// (rejecting unquoted commas, unterminated quotes, and malformed tokens).
    private static func hasValidContentTypeParameters(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Bool {
        var i = start
        while i < bytes.endIndex {
            while i < bytes.endIndex && isOWS(bytes[i]) { i += 1 }
            if i == bytes.endIndex { break }
            if bytes[i] == 0x3B {  // empty parameter (RFC 9110 §5.6.6)
                i += 1
                continue
            }

            let nameStart = i
            while i < bytes.endIndex && bytes[i] != 0x3D && bytes[i] != 0x3B
                && bytes[i] != 0x2C && bytes[i] != 0x22
            {
                i += 1
            }
            guard i < bytes.endIndex, bytes[i] == 0x3D, i > nameStart else { return false }
            for idx in nameStart..<i {
                guard isTokenChar(bytes[idx]) else { return false }
            }
            i += 1  // skip '='

            guard i < bytes.endIndex else { return false }
            if bytes[i] == 0x22 {  // quoted-string
                guard let afterQuote = scanQuotedString(bytes, from: i, end: bytes.endIndex) else {
                    return false
                }
                i = afterQuote
            } else {
                let valueStart = i
                while i < bytes.endIndex && isTokenChar(bytes[i]) {
                    i += 1
                }
                guard i > valueStart else { return false }
            }

            while i < bytes.endIndex && isOWS(bytes[i]) { i += 1 }
            if i < bytes.endIndex {
                guard bytes[i] == 0x3B else { return false }
                i += 1
            }
        }
        return true
    }

    /// Parses `;`-delimited parameters on a matching `Accept` media range
    /// per RFC 9110 §12.5.1 and §12.4.2.
    private static func parseAcceptRangeParameters(
        _ bytes: UnsafeBufferPointer<UInt8>, from start: Int, end: Int
    ) -> (quality: Quality, hasMediaTypeParams: Bool) {
        var i = start
        var quality: Quality?
        var hasMediaTypeParams = false

        while i < end {
            while i < end && isOWS(bytes[i]) { i += 1 }
            if i == end { break }
            if bytes[i] == 0x3B {  // empty parameter (RFC 9110 §5.6.6)
                i += 1
                continue
            }

            let nameStart = i
            while i < end && bytes[i] != 0x3D && bytes[i] != 0x3B && bytes[i] != 0x22 {
                i += 1
            }
            let nameEnd = i
            let trimmedName = trimOWS(bytes, start: nameStart, end: nameEnd)
            let isQName = asciiCaseInsensitiveEquals(bytes, range: trimmedName, lowercaseASCII: "q")

            if i == end || bytes[i] == 0x3B {
                // Bare tokens without '=' are valid only as accept-ext after weight.
                guard !isQName, quality != nil, !trimmedName.isEmpty else {
                    return (.invalid, hasMediaTypeParams)
                }
                for idx in trimmedName {
                    guard isTokenChar(bytes[idx]) else { return (.invalid, hasMediaTypeParams) }
                }
                if i < end { i += 1 }
                continue
            }

            guard bytes[i] == 0x3D, nameEnd > nameStart else {
                return (.invalid, hasMediaTypeParams)
            }
            for idx in nameStart..<nameEnd {
                guard isTokenChar(bytes[idx]) else { return (.invalid, hasMediaTypeParams) }
            }
            i += 1  // skip '='

            guard i < end else { return (.invalid, hasMediaTypeParams) }

            if isQName {
                guard quality == nil else { return (.invalid, hasMediaTypeParams) }
                let valueStart = i
                while i < end && !isOWS(bytes[i]) && bytes[i] != 0x3B {
                    i += 1
                }
                let parsed = parseQValue(bytes, start: valueStart, end: i)
                guard parsed != .invalid else { return (.invalid, hasMediaTypeParams) }
                quality = parsed
            } else {
                if quality == nil {
                    hasMediaTypeParams = true
                }
                if bytes[i] == 0x22 {
                    guard let afterQuote = scanQuotedString(bytes, from: i, end: end) else {
                        return (.invalid, hasMediaTypeParams)
                    }
                    i = afterQuote
                } else {
                    let valueStart = i
                    while i < end && isTokenChar(bytes[i]) {
                        i += 1
                    }
                    guard i > valueStart else { return (.invalid, hasMediaTypeParams) }
                }
            }

            while i < end && isOWS(bytes[i]) { i += 1 }
            if i < end {
                guard bytes[i] == 0x3B else { return (.invalid, hasMediaTypeParams) }
                i += 1
            }
        }

        return (quality ?? .positive, hasMediaTypeParams)
    }

    /// Parses an RFC 9110 §12.4.2 `qvalue`:
    /// `qvalue = ( "0" [ "." 0*3DIGIT ] ) / ( "1" [ "." 0*3("0") ] )`.
    private static func parseQValue(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Quality {
        let count = end - start
        guard count >= 1, count <= 5 else { return .invalid }
        let first = bytes[start]
        if first == 0x30 {  // '0'
            if count == 1 { return .zero }
            guard bytes[start + 1] == 0x2E else { return .invalid }  // '.'
            var hasNonZero = false
            for idx in (start + 2)..<end {
                let d = bytes[idx]
                guard d >= 0x30 && d <= 0x39 else { return .invalid }
                if d != 0x30 { hasNonZero = true }
            }
            return hasNonZero ? .positive : .zero
        }
        if first == 0x31 {  // '1'
            if count == 1 { return .positive }
            guard bytes[start + 1] == 0x2E else { return .invalid }  // '.'
            for idx in (start + 2)..<end {
                guard bytes[idx] == 0x30 else { return .invalid }
            }
            return .positive
        }
        return .invalid
    }

    /// Scans an RFC 9110 §5.6.4 `quoted-string` starting at `quoteStart`,
    /// returning the index immediately past the closing `"`, or `nil` if malformed.
    private static func scanQuotedString(
        _ bytes: UnsafeBufferPointer<UInt8>, from quoteStart: Int, end: Int
    ) -> Int? {
        guard quoteStart < end, bytes[quoteStart] == 0x22 else { return nil }
        var i = quoteStart + 1
        while i < end {
            let b = bytes[i]
            if b == 0x22 {
                return i + 1
            }
            if b == 0x5C {  // '\' quoted-pair
                i += 1
                guard i < end else { return nil }
                let escaped = bytes[i]
                guard escaped == 0x09 || escaped == 0x20
                    || (escaped >= 0x21 && escaped <= 0x7E) || escaped >= 0x80
                else {
                    return nil
                }
                i += 1
                continue
            }
            guard b == 0x09 || b == 0x20 || (b >= 0x21 && b <= 0x7E) || b >= 0x80 else {
                return nil
            }
            i += 1
        }
        return nil
    }

    /// HTTP OWS: SP (0x20) or HTAB (0x09) per RFC 9110 §5.6.3.
    @inline(__always)
    private static func isOWS(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09
    }

    /// HTTP `tchar` per RFC 9110 §5.6.2.
    @inline(__always)
    private static func isTokenChar(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A,
            0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2A, 0x2B,
            0x2D, 0x2E, 0x5E, 0x5F, 0x60, 0x7C, 0x7E:
            return true
        default:
            return false
        }
    }

    private static func trimOWS(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Range<Int> {
        var s = start
        var e = end
        while s < e && isOWS(bytes[s]) { s += 1 }
        while e > s && isOWS(bytes[e - 1]) { e -= 1 }
        return s..<e
    }

    private static func asciiCaseInsensitiveEquals(
        _ bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>, lowercaseASCII: String
    ) -> Bool {
        let target = lowercaseASCII.utf8
        guard range.count == target.count else { return false }
        var i = range.lowerBound
        for expected in target {
            if asciiLowercased(bytes[i]) != expected { return false }
            i += 1
        }
        return true
    }
}

// MARK: - Protocol Version Validator

/// Validates the `MCP-Protocol-Version` header against supported versions.
///
/// Per spec:
/// - If the header is absent, the server assumes the default negotiated version
/// - If the header is present but unsupported, the server returns 400 Bad Request
/// - Initialization requests are exempt (protocol version comes from the request body)
public struct ProtocolVersionValidator: HTTPRequestValidator {
    /// Creates a protocol version validator.
    public init() {}

    /// Validates the `MCP-Protocol-Version` header against supported protocol versions.
    ///
    /// - Parameters:
    ///   - request: The incoming HTTP request.
    ///   - context: The transport's state the request is validated against.
    /// - Returns: A `400 Bad Request` response with
    ///   ``MCPError/unsupportedProtocolVersion(supported:requested:)`` when the header names
    ///   a version outside ``HTTPValidationContext/supportedProtocolVersions``; a `400 Bad Request`
    ///   response with ``MCPError/headerMismatch(_:)`` when it was sent more than once and
    ///   names a revision that defines that error (2026-07-28 and later); or `nil` to allow
    ///   the request through.
    public func validate(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
        // Skip for initialization requests (version is in the body, not the header)
        guard !context.isInitializeRequest else { return nil }

        // Skip for non-POST methods (GET/DELETE don't carry protocol version)
        // Actually, per spec, all subsequent requests should include it
        guard let rawVersion = request.value(forHeader: HTTPHeaderName.protocolVersion) else {
            // Per spec: if not received, assume default version
            return nil
        }
        // Normalize valid HTTP literals; malformed ones retain the existing unsupported-version response.
        let version = MCPRequestHeaders.literalValue(rawVersion) ?? rawVersion

        // The header is single-valued. A repeated one arrives on several
        // field lines or joined with commas (RFC 9110 §5.3); at revisions
        // that define HeaderMismatch it is a header failure, not an
        // unsupported version.
        if request.isRepeated(HTTPHeaderName.protocolVersion) {
            let versions = request.values(forHeader: HTTPHeaderName.protocolVersion)
                .flatMap { $0.split(separator: ",", omittingEmptySubsequences: false) }
                .compactMap { MCPRequestHeaders.literalValue(String($0)) }
            if versions.contains(where: { Version.profile(for: $0).usesStandardHeaders }) {
                return .error(
                    statusCode: 400,
                    .headerMismatch("\(HTTPHeaderName.protocolVersion) appears more than once"),
                    sessionID: nil
                )
            }
        }

        guard context.supportedProtocolVersions.contains(version) else {
            return .error(
                statusCode: 400,
                .unsupportedProtocolVersion(
                    supported: context.supportedProtocolVersions.sorted(by: >),
                    requested: version),
                sessionID: nil
            )
        }

        return nil
    }
}

// MARK: - Session Validator

/// Validates the `Mcp-Session-Id` header for stateful transports.
///
/// - Initialization requests are exempt (no session exists yet)
/// - Non-initialization requests must include the session ID header
/// - The session ID must match the active session
public struct SessionValidator: HTTPRequestValidator {
    /// Creates a session validator.
    public init() {}

    /// Validates the `Mcp-Session-Id` header against the active session.
    ///
    /// - Parameters:
    ///   - request: The incoming HTTP request.
    ///   - context: The transport's state the request is validated against.
    /// - Returns: A `400 Bad Request` response when no session exists or the header is missing,
    ///   a `404 Not Found` response when the session ID does not match, or `nil` to allow
    ///   the request through.
    public func validate(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
        // Skip validation for initialization requests
        guard !context.isInitializeRequest else { return nil }

        // Non-initialization requests require an established session.
        guard let expectedSessionID = context.sessionID else {
            return .error(
                statusCode: 400,
                .invalidRequest("Bad Request: Session not initialized"),
                sessionID: nil
            )
        }

        let requestSessionID = request.value(forHeader: HTTPHeaderName.sessionID)

        guard let requestSessionID else {
            return .error(
                statusCode: 400,
                .invalidRequest("Bad Request: Missing \(HTTPHeaderName.sessionID) header"),
                sessionID: nil
            )
        }

        guard requestSessionID.isExactly(expectedSessionID) else {
            return .error(
                statusCode: 404,
                .invalidRequest("Not Found: Invalid or expired session ID"),
                sessionID: nil
            )
        }

        return nil
    }
}

// MARK: - Origin Validator

/// DNS rebinding protection: validates `Origin` and `Host` headers.
///
/// Per spec, servers MUST validate the `Origin` header to prevent DNS rebinding attacks.
/// This is particularly important for servers running on localhost.
///
/// Matching is ASCII case-insensitive (RFC 3986 §3.1 and §3.2.2), and a trailing `:*`
/// wildcard matches one or more ASCII digits `0`-`9` (RFC 3986 §3.2.3) or no port.
///
/// Use ``localhost(port:)`` for local development servers.
/// Use ``disabled`` to skip both `Host` and `Origin` validation (only when every request
/// is authenticated and no browser can reach the server, or when an upstream proxy rejects
/// disallowed `Host` and `Origin` values itself).
/// Use ``init(allowedHosts:allowedOrigins:)`` for custom configurations.
public struct OriginValidator: HTTPRequestValidator {
    /// The allowed `Host` values, matched ASCII case-insensitively; a trailing `:*` matches
    /// any port of one or more ASCII digits `0`-`9`, or no port.
    public let allowedHosts: [String]
    /// The allowed `Origin` values, matched ASCII case-insensitively; a trailing `:*` matches
    /// any port of one or more ASCII digits `0`-`9`, or no port. Do not allow-list the opaque
    /// origin `"null"`.
    public let allowedOrigins: [String]
    private let enabled: Bool

    /// Creates a validator that allows the given hosts and origins.
    ///
    /// - Parameters:
    ///   - allowedHosts: The allowed `Host` header values, matched ASCII case-insensitively;
    ///     a trailing `:*` matches any port of one or more ASCII digits `0`-`9`, or no port.
    ///   - allowedOrigins: The allowed `Origin` header values, matched ASCII case-insensitively;
    ///     a trailing `:*` matches any port of one or more ASCII digits `0`-`9`, or no port.
    ///     Do not allow-list the opaque origin `"null"`.
    public init(allowedHosts: [String], allowedOrigins: [String]) {
        self.allowedHosts = allowedHosts
        self.allowedOrigins = allowedOrigins
        self.enabled = true
    }

    private init(disabled: Void) {
        self.allowedHosts = []
        self.allowedOrigins = []
        self.enabled = false
    }

    /// Creates a validator configured for localhost-bound servers.
    ///
    /// Allows requests from `localhost`, `127.0.0.1`, and `[::1]` on the given port.
    /// Port 80 also accepts a request with no port.
    ///
    /// - Parameter port: The localhost port to allow, or `nil` to allow any port (including none).
    /// - Returns: An origin validator restricted to loopback hosts and origins.
    public static func localhost(port: Int? = nil) -> OriginValidator {
        let portPattern = port.map { String($0) } ?? "*"
        // A request without a port uses the scheme's default (RFC 9110 §4.2.1): 80 for `http`.
        let withoutPort = port == 80 ? ["127.0.0.1", "localhost", "[::1]"] : []
        return OriginValidator(
            allowedHosts: [
                "127.0.0.1:\(portPattern)",
                "localhost:\(portPattern)",
                "[::1]:\(portPattern)",
            ] + withoutPort,
            allowedOrigins: [
                "http://127.0.0.1:\(portPattern)",
                "http://localhost:\(portPattern)",
                "http://[::1]:\(portPattern)",
            ] + withoutPort.map { "http://\($0)" }
        )
    }

    /// Disables both `Host` and `Origin` validation, turning off DNS rebinding protection.
    ///
    /// Use only when every request is authenticated and no browser can reach the server,
    /// or when an upstream proxy rejects disallowed `Host` and `Origin` values itself.
    public static var disabled: OriginValidator {
        OriginValidator(disabled: ())
    }

    /// Validates the request's `Host` and `Origin` headers against the allowed lists.
    ///
    /// A request without either header passes that check, and repeated `Host` headers are
    /// rejected with `421`. Framework adapters built on `HTTPTypes` (`swift-http-types`),
    /// such as Hummingbird, move the HTTP/1.1 `Host` header (and HTTP/2 `:authority`) out of
    /// `headerFields` into `authority`; copy `authority` into a `Host` header field when
    /// building ``HTTPRequest`` so `Host` validation runs.
    ///
    /// - Parameters:
    ///   - request: The incoming HTTP request.
    ///   - context: The transport's state the request is validated against.
    /// - Returns: A `421 Misdirected Request` response for a disallowed or repeated `Host`,
    ///   a `403 Forbidden` response for a disallowed `Origin`, or `nil` to allow
    ///   the request through.
    public func validate(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
        guard enabled else { return nil }

        // Validate Host header (reject repeated Host field lines explicitly).
        var singleHost: String?
        var hostCount = 0
        request.forEachHeaderValue(named: HTTPHeaderName.host) { value in
            hostCount += 1
            if hostCount == 1 {
                singleHost = value
                return true
            }
            return false
        }
        if hostCount > 1 {
            return .error(
                statusCode: 421,
                .invalidRequest("Misdirected Request: Host header not allowed"),
                sessionID: nil
            )
        }
        if let host = singleHost {
            let hostAllowed = allowedHosts.contains { pattern in
                matchesPattern(host, pattern: pattern)
            }
            if !hostAllowed {
                return .error(
                    statusCode: 421,
                    .invalidRequest("Misdirected Request: Host header not allowed"),
                    sessionID: nil
                )
            }
        }

        // Validate Origin header (only if present — non-browser clients won't send it)
        if let origin = request.value(forHeader: HTTPHeaderName.origin) {
            let originAllowed = allowedOrigins.contains { pattern in
                matchesPattern(origin, pattern: pattern)
            }
            if !originAllowed {
                return .error(
                    statusCode: 403,
                    .invalidRequest("Forbidden: Origin not allowed"),
                    sessionID: nil
                )
            }
        }

        return nil
    }

    /// Matches a value against a pattern that may contain a port wildcard `:*`.
    ///
    /// Comparison is ASCII case-insensitive on UTF-8 bytes (RFC 3986 §3.1, §3.2.2) so
    /// non-ASCII confusables cannot alias ASCII hostnames or schemes, and wildcard ports
    /// require one or more ASCII digits `0`-`9` (RFC 3986 §3.2.3).
    ///
    /// Examples:
    /// - `"localhost:*"` matches `"localhost:8080"`, `"LOCALHOST:3000"`, and `"localhost"`
    /// - `"http://localhost:*"` matches `"http://localhost:8080"`, `"HTTP://LOCALHOST:8080"`, and `"http://localhost"`
    /// - `"localhost:8080"` matches `"localhost:8080"` and `"LOCALHOST:8080"`
    private func matchesPattern(_ value: String, pattern: String) -> Bool {
        withBorrowedUTF8Bytes(value) { v in
            withBorrowedUTF8Bytes(pattern) { p in
                let hasPortWildcard = p.count >= 2 && p[p.count - 2] == 0x3A && p[p.count - 1] == 0x2A
                guard hasPortWildcard else {
                    return v.count == p.count
                        && Self.asciiCaseInsensitivePrefixEquals(v, p, count: p.count)
                }

                let prefixLength = p.count - 2
                // A value without a port uses the scheme's default port (RFC 9110 §4.2.1),
                // which the wildcard covers.
                if v.count == prefixLength {
                    return Self.asciiCaseInsensitivePrefixEquals(v, p, count: prefixLength)
                }

                // Require ":" followed by one or more ASCII digits 0-9 (RFC 3986 §3.2.3).
                guard v.count > prefixLength + 1, v[prefixLength] == 0x3A else {
                    return false
                }
                guard Self.asciiCaseInsensitivePrefixEquals(v, p, count: prefixLength) else {
                    return false
                }
                for idx in (prefixLength + 1)..<v.count {
                    let b = v[idx]
                    guard b >= 0x30 && b <= 0x39 else { return false }
                }
                return true
            }
        }
    }

    private static func asciiCaseInsensitivePrefixEquals(
        _ lhs: UnsafeBufferPointer<UInt8>,
        _ rhs: UnsafeBufferPointer<UInt8>,
        count: Int
    ) -> Bool {
        guard lhs.count >= count, rhs.count >= count else { return false }
        for i in 0..<count {
            let a = lhs[i]
            let b = rhs[i]
            if a != b, asciiLowercased(a) != asciiLowercased(b) {
                return false
            }
        }
        return true
    }
}

// MARK: - Protected Resource Metadata Responder

/// Serves the RFC 9728 Protected Resource Metadata document for discovery.
///
/// Per the MCP authorization specification, servers **MUST** serve Protected Resource
/// Metadata at `/.well-known/oauth-protected-resource` so that clients can discover
/// authorization server endpoints automatically.
///
/// Place this responder **before** ``BearerTokenValidator`` in a transport's validators so
/// that unauthenticated metadata discovery requests succeed, or call ``response(to:)``
/// directly in your HTTP router before session lookup.
///
/// ```swift
/// let prmResponder = ProtectedResourceMetadataResponder(
///     metadata: OAuthProtectedResourceMetadata(
///         resource: "https://api.example.com",
///         authorizationServers: ["https://auth.example.com"],
///         scopesSupported: ["mcp:read", "mcp:write"]
///     )
/// )
/// ```
public struct ProtectedResourceMetadataResponder: HTTPRequestValidator {
    private let encodedMetadata: Result<Data, any Swift.Error>

    /// Creates a responder serving the given RFC 9728 metadata as sorted JSON.
    /// Encoding failures produce HTTP 500 instead of an empty successful response.
    ///
    /// - Parameter metadata: The RFC 9728 Protected Resource Metadata document to serve.
    public init(metadata: OAuthProtectedResourceMetadata) {
        self.init(encoding: metadata)
    }

    init(encoding metadata: some Encodable) {
        encodedMetadata = Result { try MCPJSON.makeSortedEncoder().encode(metadata) }
    }

    /// Answers GET, HEAD and OPTIONS for the protected resource discovery path.
    /// HEAD preserves the GET Content-Length and has an empty body. OPTIONS has
    /// an empty 204 body; other methods get 405. Both include Allow.
    ///
    /// - Parameter request: The incoming HTTP request.
    /// - Returns: A discovery response, or `nil` for another path. Encoding failures
    ///   on GET or HEAD return HTTP 500.
    public func response(to request: HTTPRequest) -> HTTPResponse? {
        guard let path = request.path,
            path == OAuthWellKnownPath.protectedResource
                || path.hasPrefix("\(OAuthWellKnownPath.protectedResource)/")
        else { return nil }
        let allow = [HTTPHeaderName.allow: "GET, HEAD, OPTIONS"]
        switch request.method.uppercased() {
        case "OPTIONS":
            return HTTPResponse(statusCode: 204, headers: allow, body: .empty)
        case "GET", "HEAD":
            let isHead = request.method.uppercased() == "HEAD"
            let response: HTTPResponse
            if case .success(let data) = encodedMetadata {
                response = HTTPResponse(
                    statusCode: 200, headers: [HTTPHeaderName.contentType: ContentType.json], body: .data(data))
            } else {
                response = .error(statusCode: 500, .internalError("Protected resource metadata encoding failed"))
            }
            guard isHead else { return response }
            // HEAD: GET's headers and its body's length, without the body (RFC 9110 §9.3.2),
            // as ServerCardResponder does.
            var headers = response.headers
            headers["Content-Length"] = String(response.bodyData?.count ?? 0)
            return HTTPResponse(statusCode: response.statusCode, headers: headers, body: .empty)
        default:
            return .error(statusCode: 405, .invalidRequest("Method Not Allowed"), headers: allow)
        }
    }

    /// Delegates matching discovery requests to ``response(to:)``.
    ///
    /// - Parameters:
    ///   - request: The incoming HTTP request.
    ///   - context: The transport's validation context.
    /// - Returns: The discovery response, or `nil` for another path.
    public func validate(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
        response(to: request)
    }
}

/// Renamed to ``ProtectedResourceMetadataResponder``.
@available(*, unavailable, renamed: "ProtectedResourceMetadataResponder")
public typealias ProtectedResourceMetadataValidator = ProtectedResourceMetadataResponder

// MARK: - OAuth Bearer Validator

/// Renamed to ``BearerTokenValidator/Result``.
@available(*, unavailable, renamed: "BearerTokenValidator.Result")
public typealias BearerTokenValidationResult = BearerTokenValidator.Result

/// Validates OAuth 2.1 Bearer authorization for protected MCP HTTP endpoints.
///
/// This validator implements resource-server error semantics aligned with the MCP auth spec:
/// - `401` with `WWW-Authenticate: Bearer ...` for missing/invalid tokens, and for credentials
///   of another scheme
/// - `403` with `error="insufficient_scope"` for insufficient permissions
/// - `400` with `error="invalid_request"` for malformed Bearer authorization requests
///
/// Include this validator early in a transport's validators, before ``SessionValidator``, so
/// unauthenticated initialization requests can return a challenge.
///
/// ## Audience Validation (MUST)
///
/// Per the MCP authorization specification, **the resource server MUST validate the audience
/// (`aud` claim) of the access token** to ensure it matches the resource server's own identifier.
/// Failure to validate the audience allows token substitution attacks where a token intended
/// for a different resource is replayed against your server.
///
/// Your ``TokenVerifier`` closure **MUST** verify the audience. Example:
///
/// ```swift
/// let validator = BearerTokenValidator(
///     resourceMetadataURL: metadataURL,
///     resourceIdentifier: URL(string: "https://api.example.com")!,
///     tokenVerifier: { token, request, context in
///         guard let claims = await verifier.verifyAndDecode(token) else {
///             return .invalidToken(errorDescription: "Token verification failed")
///         }
///         // MUST: Verify token audience matches this resource server
///         guard claims.audience.contains("https://api.example.com") else {
///             return .invalidToken(errorDescription: "Token audience mismatch")
///         }
///         return .valid(BearerTokenInfo(audience: claims.audience, expiresAt: claims.expiry))
///     }
/// )
/// ```
public struct BearerTokenValidator: HTTPRequestValidator {
    /// Result produced by ``TokenVerifier`` when verifying an access token.
    ///
    /// Create one with a static member, such as ``valid(_:)``. New results can appear in a minor
    /// release.
    public struct Result: Sendable, Equatable {
        enum Outcome: Sendable, Equatable {
            case valid(BearerTokenInfo)
            case insufficientScope(requiredScopes: Set<String>, errorDescription: String?)
            case invalidToken(errorDescription: String?)
            case malformedRequest(errorDescription: String?)
        }

        let outcome: Outcome

        /// The claims of a ``valid(_:)`` result; `nil` for every other result.
        public var tokenInfo: BearerTokenInfo? {
            if case .valid(let info) = outcome { return info }
            return nil
        }

        /// Creates a result indicating the access token is valid for this request.
        ///
        /// Supply a ``BearerTokenInfo`` with `audience` and `expiresAt` populated so that
        /// ``BearerTokenValidator`` can enforce expiry and audience checks automatically.
        /// Pass `BearerTokenInfo()` (all `nil`) to delegate all enforcement to the caller.
        ///
        /// - Parameter info: The extracted token claims for audience and expiry enforcement.
        /// - Returns: A valid token verification result.
        public static func valid(_ info: BearerTokenInfo) -> Self {
            Self(outcome: .valid(info))
        }

        /// Creates a result indicating the access token lacks required scopes.
        ///
        /// - Parameters:
        ///   - requiredScopes: The scopes required to authorize the request.
        ///   - errorDescription: An optional human-readable description included in the `WWW-Authenticate` challenge.
        /// - Returns: An insufficient-scope verification result.
        public static func insufficientScope(requiredScopes: Set<String>, errorDescription: String? = nil) -> Self {
            Self(outcome: .insufficientScope(requiredScopes: requiredScopes, errorDescription: errorDescription))
        }

        /// Creates a result indicating the access token is invalid or expired.
        ///
        /// - Parameter errorDescription: An optional human-readable description included in the `WWW-Authenticate` challenge.
        /// - Returns: An invalid-token verification result.
        public static func invalidToken(errorDescription: String? = nil) -> Self {
            Self(outcome: .invalidToken(errorDescription: errorDescription))
        }

        /// Creates a result indicating the authorization request is malformed.
        ///
        /// - Parameter errorDescription: An optional human-readable description included in the `WWW-Authenticate` challenge and error body.
        /// - Returns: A malformed-request verification result.
        public static func malformedRequest(errorDescription: String? = nil) -> Self {
            Self(outcome: .malformedRequest(errorDescription: errorDescription))
        }
    }

    /// Verifies a bearer token and returns token info for audience and expiry enforcement.
    ///
    /// The closure may suspend: it can verify a JWT with keys it fetches, or ask the
    /// authorization server's introspection endpoint (RFC 7662). While it suspends, the
    /// transport handles other requests. It must check the token's audience, and map a
    /// failed verification or introspection call to a result, usually
    /// ``Result/invalidToken(errorDescription:)``. A synchronous
    /// closure also converts to this type.
    public typealias TokenVerifier = @Sendable (
        _ token: String,
        _ request: HTTPRequest,
        _ context: HTTPValidationContext
    ) async -> Result

    /// Renamed to ``TokenVerifier``.
    @available(*, unavailable, renamed: "TokenVerifier")
    public typealias TokenValidator = TokenVerifier

    /// Closure that returns the scopes to advertise in `WWW-Authenticate` challenge headers.
    ///
    /// Return `nil` to omit the `scope` parameter from the challenge. A synchronous
    /// closure also converts to this type.
    public typealias ChallengeScopeProvider = @Sendable (
        _ request: HTTPRequest,
        _ context: HTTPValidationContext
    ) async -> Set<String>?

    /// Closure that decides whether a request requires Bearer authentication.
    ///
    /// Return `false` to allow a request through unauthenticated (e.g., public health-check endpoints).
    /// Defaults to requiring authentication on all requests. A synchronous
    /// closure also converts to this type.
    public typealias RequirementPredicate = @Sendable (
        _ request: HTTPRequest,
        _ context: HTTPValidationContext
    ) async -> Bool

    /// The RFC 9728 Protected Resource Metadata URL, sent as `resource_metadata`
    /// in `WWW-Authenticate` challenges.
    public let resourceMetadataURL: URL
    /// The canonical URI of this resource server, matched against token audiences.
    public let resourceIdentifier: URL
    private let tokenVerifier: TokenVerifier
    private let challengeScopeProvider: ChallengeScopeProvider?
    private let requiresAuthentication: RequirementPredicate
    private let metadataDiscovery: any OAuthMetadataDiscovering

    /// Creates a `BearerTokenValidator`.
    ///
    /// - Parameters:
    ///   - resourceMetadataURL: Included in `WWW-Authenticate` challenge headers as the
    ///     `resource_metadata` parameter, pointing to the RFC 9728 Protected Resource Metadata document.
    ///   - resourceIdentifier: The canonical URI of this resource server. Used to validate the
    ///     `aud` claim in tokens that supply audience information via ``BearerTokenInfo``.
    ///   - tokenVerifier: Verifies the Bearer token and returns ``BearerTokenInfo`` with
    ///     claims for SDK-side expiry and audience enforcement.
    ///   - challengeScopeProvider: Optional closure supplying scopes to include in challenge headers.
    ///   - requiresAuthentication: Predicate controlling which requests require a Bearer token.
    ///     Defaults to requiring authentication on all requests.
    ///   - metadataDiscovery: Used for audience URL matching. Defaults to ``DefaultOAuthMetadataDiscovery``.
    public init(
        resourceMetadataURL: URL,
        resourceIdentifier: URL,
        tokenVerifier: @escaping TokenVerifier,
        challengeScopeProvider: ChallengeScopeProvider? = nil,
        requiresAuthentication: @escaping RequirementPredicate = { _, _ in true },
        metadataDiscovery: any OAuthMetadataDiscovering = DefaultOAuthMetadataDiscovery()
    ) {
        self.resourceMetadataURL = resourceMetadataURL
        self.resourceIdentifier = resourceIdentifier
        self.tokenVerifier = tokenVerifier
        self.challengeScopeProvider = challengeScopeProvider
        self.requiresAuthentication = requiresAuthentication
        self.metadataDiscovery = metadataDiscovery
    }

    /// Renamed to ``init(resourceMetadataURL:resourceIdentifier:tokenVerifier:challengeScopeProvider:requiresAuthentication:metadataDiscovery:)``.
    @available(
        *, unavailable,
        renamed: "init(resourceMetadataURL:resourceIdentifier:tokenVerifier:challengeScopeProvider:requiresAuthentication:metadataDiscovery:)"
    )
    public init(
        resourceMetadataURL: URL,
        resourceIdentifier: URL,
        tokenValidator: @escaping TokenVerifier,
        challengeScopeProvider: ChallengeScopeProvider? = nil,
        requiresAuthentication: @escaping RequirementPredicate = { _, _ in true },
        metadataDiscovery: any OAuthMetadataDiscovering = DefaultOAuthMetadataDiscovery()
    ) {
        fatalError()
    }

    /// Checks the Bearer token of a request that requires authentication.
    ///
    /// Awaits `requiresAuthentication` on every request, `tokenVerifier` when Bearer
    /// credentials are present, and `challengeScopeProvider` when building a challenge response.
    ///
    /// - Parameters:
    ///   - request: The incoming HTTP request.
    ///   - context: The transport's state the request is validated against.
    /// - Returns: A `401 Unauthorized` response with a `WWW-Authenticate` challenge for a
    ///   request without Bearer credentials (no `Authorization` header, or another scheme) or
    ///   with an invalid, expired, or wrong-audience token; a `403 Forbidden` response for
    ///   insufficient scope; a `400 Bad Request` response with an `error="invalid_request"`
    ///   challenge for a malformed Bearer `Authorization` header (RFC 6750 §3.1); or `nil`
    ///   when authentication is not required or succeeds.
    public func validate(_ request: HTTPRequest, context: HTTPValidationContext) async -> HTTPResponse? {
        guard await requiresAuthentication(request, context) else { return nil }

        let parsedToken: String
        switch bearerCredentials(in: request.value(forHeader: HTTPHeaderName.authorization)) {
        case .token(let token):
            parsedToken = token
        case .none:
            // RFC 6750 §3.1: a request without Bearer credentials gets the
            // challenge without an error code.
            return unauthorizedResponse(
                challengeScope: await challengeScopeProvider?(request, context),
                error: nil,
                errorDescription: nil
            )
        case .malformed(let message):
            return invalidRequestResponse(
                message: message, challengeScope: await challengeScopeProvider?(request, context))
        }

        switch await tokenVerifier(parsedToken, request, context).outcome {
        case .valid(let info):
            // Expiry check
            if let exp = info.expiresAt, exp <= Date() {
                return unauthorizedResponse(
                    challengeScope: await challengeScopeProvider?(request, context),
                    error: "invalid_token",
                    errorDescription: "Token has expired"
                )
            }
            // Audience check — skipped for opaque tokens (audience == nil)
            if let audience = info.audience {
                let matches = audience.contains { audString in
                    guard let audURL = URL(string: audString) else { return false }
                    return metadataDiscovery.protectedResourceMatches(
                        resource: audURL, endpoint: resourceIdentifier)
                }
                if !matches {
                    return unauthorizedResponse(
                        challengeScope: await challengeScopeProvider?(request, context),
                        error: "invalid_token",
                        errorDescription: "Token audience mismatch"
                    )
                }
            }
            return nil

        case .invalidToken(let errorDescription):
            return unauthorizedResponse(
                challengeScope: await challengeScopeProvider?(request, context),
                error: "invalid_token",
                errorDescription: errorDescription
            )

        case .insufficientScope(let requiredScopes, let errorDescription):
            return forbiddenInsufficientScopeResponse(
                requiredScopes: requiredScopes,
                errorDescription: errorDescription
            )

        case .malformedRequest(let errorDescription):
            return invalidRequestResponse(
                message: errorDescription ?? "Malformed authorization request",
                challengeScope: await challengeScopeProvider?(request, context))
        }
    }

    /// 400 with a Bearer challenge carrying `error="invalid_request"`
    /// (RFC 6750 §3.1), so the client still learns `resource_metadata`.
    private func invalidRequestResponse(
        message: String, challengeScope: Set<String>?
    ) -> HTTPResponse {
        let challenge = makeBearerChallenge(
            resourceMetadataURL: resourceMetadataURL,
            scope: challengeScope,
            error: "invalid_request",
            errorDescription: message
        )
        return .error(
            statusCode: 400,
            .invalidRequest("Bad Request: \(message)"),
            headers: [HTTPHeaderName.wwwAuthenticate: challenge]
        )
    }

    private func unauthorizedResponse(
        challengeScope: Set<String>?,
        error: String?,
        errorDescription: String?
    ) -> HTTPResponse {
        let challenge = makeBearerChallenge(
            resourceMetadataURL: resourceMetadataURL,
            scope: challengeScope,
            error: error,
            errorDescription: errorDescription
        )
        return .error(
            statusCode: 401,
            .invalidRequest("Unauthorized"),
            headers: [HTTPHeaderName.wwwAuthenticate: challenge]
        )
    }

    private func forbiddenInsufficientScopeResponse(
        requiredScopes: Set<String>,
        errorDescription: String?
    ) -> HTTPResponse {
        let challenge = makeBearerChallenge(
            resourceMetadataURL: resourceMetadataURL,
            scope: requiredScopes,
            error: "insufficient_scope",
            errorDescription: errorDescription
        )
        return .error(
            statusCode: 403,
            .invalidRequest("Forbidden: Insufficient scope"),
            headers: [HTTPHeaderName.wwwAuthenticate: challenge]
        )
    }

    private func makeBearerChallenge(
        resourceMetadataURL: URL,
        scope: Set<String>?,
        error: String?,
        errorDescription: String?
    ) -> String {
        var parameters: [String] = []
        parameters.append("resource_metadata=\"\(escapeAuthParameter(resourceMetadataURL.absoluteString))\"")

        if let scope, !scope.isEmpty {
            let serializedScope = scope.sorted().joined(separator: " ")
            parameters.append("scope=\"\(escapeAuthParameter(serializedScope))\"")
        }

        if let error {
            parameters.append("error=\"\(escapeAuthParameter(error))\"")
        }

        if let errorDescription, !errorDescription.isEmpty {
            parameters.append("error_description=\"\(escapeAuthParameter(errorDescription))\"")
        }

        return "\(OAuthTokenType.bearer) " + parameters.joined(separator: ", ")
    }

    private func escapeAuthParameter(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// What the `Authorization` header of a request holds.
    private enum BearerCredentials {
        case token(String)
        /// No Bearer credentials: no header, an empty one, or another scheme.
        case none
        /// A Bearer header that is malformed, for example without a token
        /// or with two of them.
        case malformed(String)
    }

    private func bearerCredentials(in authorizationHeader: String?) -> BearerCredentials {
        let trimmed = (authorizationHeader ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        guard let scheme = parts.first,
            String(scheme).caseInsensitiveCompare(OAuthTokenType.bearer) == .orderedSame
        else {
            return .none
        }

        let token = parts.count == 2 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
        guard !token.isEmpty else {
            return .malformed("Bearer token is empty")
        }

        // Also two Authorization lines joined into `Bearer a, Bearer b`.
        if token.contains(where: \.isWhitespace) {
            return .malformed("Bearer token must not contain whitespace")
        }

        return .token(token)
    }
}

// MARK: - Standard Validation Pipeline

/// A validator that runs other validators in order and returns the first response.
///
/// Use it to group validators into one, for example to reuse them on several transports.
/// The HTTP server transports take an array of validators and run them the same way.
public struct StandardValidationPipeline: HTTPRequestValidator {
    /// The validators in order, with nested pipelines expanded into their members.
    private let validators: [any HTTPRequestValidator]

    /// Creates a validator that runs `validators` in the order given.
    ///
    /// - Parameter validators: The validators to run in order.
    public init(validators: [any HTTPRequestValidator]) {
        // Running a nested pipeline's members in its place gives the same
        // responses, and lets `validateInline` see each member.
        self.validators = validators.flatMap { validator -> [any HTTPRequestValidator] in
            (validator as? StandardValidationPipeline)?.validators ?? [validator]
        }
    }

    /// Runs each validator in order until one produces a response.
    ///
    /// Validators after the one that responds do not run.
    ///
    /// - Parameters:
    ///   - request: The incoming HTTP request.
    ///   - context: The transport's state the request is validated against.
    /// - Returns: The first response returned by a validator, or `nil` when every
    ///   validator lets the request through.
    public func validate(_ request: HTTPRequest, context: HTTPValidationContext) async -> HTTPResponse? {
        for validator in validators {
            if let response = await validator.validate(request, context: context) {
                return response
            }
        }
        return nil
    }

    /// Runs the validators as `validate(_:context:)` does, on the caller's
    /// actor: a `SynchronousRequestValidator` runs without a suspension
    /// point, and only the other validators are awaited.
    ///
    /// With synchronous validators only, the HTTP server transports handle a
    /// request from its arrival to its hand-off to the server without
    /// suspending, so no other request runs in between.
    func validateInline(
        _ request: HTTPRequest, context: HTTPValidationContext,
        isolation: isolated (any Actor)? = #isolation
    ) async -> HTTPResponse? {
        for validator in validators {
            if let synchronous = validator as? any SynchronousRequestValidator {
                if let response = synchronous.validateSynchronously(request, context: context) {
                    return response
                }
            } else if let response = await validator.validate(request, context: context) {
                return response
            }
        }
        return nil
    }
}

// MARK: - Synchronous Validators

/// A validator that never suspends, which the HTTP server transports run
/// without leaving their actor.
protocol SynchronousRequestValidator: HTTPRequestValidator {
    /// Validates the request, as `validate(_:context:)` does.
    func validateSynchronously(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse?
}

extension AcceptHeaderValidator: SynchronousRequestValidator {
    func validateSynchronously(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
        validate(request, context: context)
    }
}

extension ContentTypeValidator: SynchronousRequestValidator {
    func validateSynchronously(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
        validate(request, context: context)
    }
}

extension ProtocolVersionValidator: SynchronousRequestValidator {
    func validateSynchronously(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
        validate(request, context: context)
    }
}

extension SessionValidator: SynchronousRequestValidator {
    func validateSynchronously(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
        validate(request, context: context)
    }
}

extension OriginValidator: SynchronousRequestValidator {
    func validateSynchronously(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
        validate(request, context: context)
    }
}

extension ProtectedResourceMetadataResponder: SynchronousRequestValidator {
    func validateSynchronously(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
        validate(request, context: context)
    }
}

extension ServerCardResponder: SynchronousRequestValidator {
    func validateSynchronously(_ request: HTTPRequest, context: HTTPValidationContext) -> HTTPResponse? {
        response(to: request)
    }
}

/// Removed in 1.0: pass `[any HTTPRequestValidator]` directly to `validators:` instead.
@available(*, unavailable, message: "Pass [any HTTPRequestValidator] directly to validators: instead")
public protocol HTTPRequestValidationPipeline: Sendable {}
