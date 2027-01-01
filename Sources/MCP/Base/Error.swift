import Foundation

#if HTTPClient && canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Information about a required URL elicitation.
public struct URLElicitationInfo: Hashable, Sendable {
    /// Unique identifier for this elicitation.
    public var elicitationID: String
    /// URL for the user to visit.
    public var url: String
    /// Message describing the elicitation.
    public var message: String

    /// Creates the information for a required URL elicitation.
    ///
    /// - Parameters:
    ///   - elicitationID: See ``elicitationID``.
    ///   - url: See ``url``.
    ///   - message: See ``message``.
    public init(elicitationID: String, url: String, message: String) {
        self.elicitationID = elicitationID
        self.url = url
        self.message = message
    }

    /// Removed in 1.0: a URL elicitation's mode is always `"url"`.
    @available(*, unavailable, message: "A URL elicitation's mode is always \"url\"")
    public var mode: String { fatalError() }

    /// Renamed to ``elicitationID``.
    @available(*, unavailable, renamed: "elicitationID")
    public var elicitationId: String { fatalError() }

    /// Replaced by ``init(elicitationID:url:message:)``.
    @available(*, unavailable, message: "Use init(elicitationID:url:message:)")
    public init(mode: String = "url", elicitationId: String, url: String, message: String) {
        fatalError()
    }
}

extension URLElicitationInfo: Codable {
    private enum CodingKeys: String, CodingKey {
        case mode
        case elicitationID = "elicitationId"
        case url
        case message
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let mode = try container.decode(String.self, forKey: .mode)
        guard mode == "url" else {
            throw DecodingError.dataCorruptedError(
                forKey: .mode, in: container,
                debugDescription: "Expected URL elicitation mode \"url\", got \"\(mode)\"")
        }
        self.elicitationID = try container.decode(String.self, forKey: .elicitationID)
        self.url = try container.decode(String.self, forKey: .url)
        self.message = try container.decode(String.self, forKey: .message)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode("url", forKey: .mode)
        try container.encode(elicitationID, forKey: .elicitationID)
        try container.encode(url, forKey: .url)
        try container.encode(message, forKey: .message)
    }
}

/// A model context protocol error.
///
/// The cases are frozen for 1.x. An error whose code has no case of its own,
/// including a code a later revision adds, is a ``serverError(code:message:data:)``.
/// A received -32021 with unreadable capabilities or -32042 with data that
/// cannot fit ``urlElicitationRequired(message:elicitations:)`` also uses
/// `serverError`; the constants of ``Code`` identify it.
public enum MCPError: Swift.Error, Sendable {
    // Standard JSON-RPC 2.0 errors (-32700 to -32603). The string, if any,
    // is sent as `data.detail`.

    /// The message is not valid JSON: -32700.
    case parseError(String?)
    /// The message is not a valid request: -32600.
    case invalidRequest(String?)
    /// The method does not exist or is not available: -32601.
    case methodNotFound(String?)
    /// The parameters of the request are not valid: -32602.
    case invalidParams(String?)
    /// The receiver failed to handle the request: -32603.
    case internalError(String?)

    /// An implementation-defined error, a received -32021 with unreadable
    /// capabilities, or a received -32042 whose data cannot fit its typed case.
    case serverError(code: Code, message: String, data: Value? = nil)

    // MCP specific errors

    /// The requested resource does not exist (SEP-2164): -32602 with `data.uri`.
    case resourceNotFound(uri: String, message: String? = nil)
    /// HTTP headers are missing, malformed or do not match the request body: -32020.
    case headerMismatch(String?)
    /// The request needs client capabilities it did not declare: -32021.
    case missingRequiredClientCapabilities(Client.Capabilities, message: String? = nil)
    /// The server does not serve the requested protocol version: -32022.
    case unsupportedProtocolVersion(supported: [String], requested: String? = nil)
    /// The server needs the user to complete URL elicitations first: -32042.
    /// A received -32042 with unrepresentable data decodes as `serverError`
    /// with its data available.
    case urlElicitationRequired(message: String, elicitations: [URLElicitationInfo])

    // Transport specific errors

    /// The connection is closed: -32000.
    case connectionClosed
    /// The transport failed with this error: -32001, with a redacted summary as `data.error`.
    case transportError(Swift.Error)

    // Local lifecycle errors (never decoded from the wire; wire code is -32603)

    /// The client, server or transport is not connected: call `connect(transport:)` or
    /// `start(transport:)` first, or again after `disconnect()`.
    case notConnected
    /// The transport or server is already connected or starting; a transport serves one connection.
    case alreadyConnected
    /// The request this value belongs to has finished: a handler context used after its handler
    /// returned, or a batch used after `withBatch` returned.
    case requestFinished

    /// The JSON-RPC 2.0 error code.
    public var code: Code {
        switch self {
        case .parseError: return .parseError
        case .invalidRequest: return .invalidRequest
        case .methodNotFound: return .methodNotFound
        case .invalidParams: return .invalidParams
        case .internalError: return .internalError
        case .serverError(let code, _, _): return code
        case .resourceNotFound: return .invalidParams
        case .headerMismatch: return .headerMismatch
        case .missingRequiredClientCapabilities: return .missingRequiredClientCapabilities
        case .unsupportedProtocolVersion: return .unsupportedProtocolVersion
        case .urlElicitationRequired: return .urlElicitationRequired
        case .connectionClosed: return .connectionClosed
        case .transportError: return .transportError
        case .notConnected, .alreadyConnected, .requestFinished: return .internalError
        }
    }

    /// The `data` member sent with the error, if any.
    ///
    /// - Complexity: Constructs the ``Value`` on each read, encoding associated
    ///   values through JSON for ``missingRequiredClientCapabilities(_:message:)``
    ///   and ``urlElicitationRequired(message:elicitations:)``.
    public var data: Value? {
        switch self {
        case .parseError(let detail),
            .invalidRequest(let detail),
            .methodNotFound(let detail),
            .invalidParams(let detail),
            .internalError(let detail),
            .headerMismatch(let detail):
            return detail.map { ["detail": .string($0)] }
        case .serverError(_, _, let data):
            return data
        case .resourceNotFound(let uri, _):
            return ["uri": .string(uri)]
        case .missingRequiredClientCapabilities(let capabilities, _):
            return ["requiredCapabilities": (try? Value(encoding: capabilities)) ?? [:]]
        case .unsupportedProtocolVersion(let supported, let requested):
            var data: [String: Value] = ["supported": .array(supported.map { .string($0) })]
            if let requested { data["requested"] = .string(requested) }
            return .object(data)
        case .urlElicitationRequired(_, let elicitations):
            let items = elicitations.map { (try? Value(encoding: $0)) ?? .null }
            return ["elicitations": .array(items)]
        case .connectionClosed, .notConnected, .alreadyConnected, .requestFinished:
            return nil
        case .transportError(let error):
            return ["error": .string(Self.wireTransportErrorMessage(error))]
        }
    }

    /// Returns the `NSURLErrorDomain` code for `URLError`, a `CustomNSError` bridging
    /// `NSURLErrorDomain` (including `FoundationNetworking.URLError` on Linux when `HTTPClient` is
    /// disabled), or an `NSError` in `NSURLErrorDomain`.
    static func urlErrorCode(for error: any Swift.Error) -> Int? {
        #if HTTPClient || !canImport(FoundationNetworking)
            if let urlError = error as? URLError {
                return urlError.code.rawValue
            }
        #endif
        if let custom = error as? any CustomNSError,
            type(of: custom).errorDomain == "NSURLErrorDomain"
        {
            return custom.errorCode
        }
        if type(of: error) is NSError.Type,
            let nsError = (error as Any) as? NSError,
            nsError.domain == "NSURLErrorDomain"
        {
            return nsError.code
        }
        return nil
    }

    /// A redacted summary of an underlying transport error for JSON-RPC wire encoding (`message`
    /// and `data.error`), omitting failing `URLError`, `OAuthAuthorizationError`, and
    /// `ServerCardError` URLs (including through nested `.transportError` and
    /// `ResultDecodingError` wrappers) so internal upstream hosts and paths are not exposed to
    /// downstream peers.
    fileprivate static func wireTransportErrorMessage(_ error: any Swift.Error) -> String {
        if let code = Self.urlErrorCode(for: error) {
            return "URLError(code: \(code))"
        }
        if case .transportError(let nested) = error as? MCPError {
            return "[\(MCPError.Code.transportError)] Transport error: \(Self.wireTransportErrorMessage(nested))"
        }
        if let decoding = error as? ResultDecodingError {
            let typeName = LogRedaction.peerText(decoding.expectedTypeName)
            return LogRedaction.peerText(
                "ResultDecodingError(\(typeName)): \(Self.wireTransportErrorMessage(decoding.underlyingError))",
                limit: 512)
        }
        if let oauth = error as? OAuthAuthorizationError {
            return "OAuthAuthorizationError(code: \(LogRedaction.peerText(oauth.code.rawValue, limit: 128)))"
        }
        if let cardError = error as? ServerCardError {
            return "ServerCardError(\(cardError.reason))"
        }
        return Self.redactedTransportErrorMessage(error)
    }

    /// Converts an arbitrary thrown error to an `MCPError` for JSON-RPC wire responses and
    /// task failure messages, redacting unwrapped SDK and network errors (`URLError`,
    /// `NSURLErrorDomain` `NSError`, `ResultDecodingError`, `OAuthAuthorizationError`, and
    /// `ServerCardError`) through ``wireTransportErrorMessage(_:)`` so internal upstream URLs
    /// and raw payloads are not sent to peers.
    static func internalWireError(for error: any Swift.Error) -> MCPError {
        if let mcpError = error as? MCPError {
            return mcpError
        }
        if Self.urlErrorCode(for: error) != nil
            || error is ResultDecodingError
            || error is OAuthAuthorizationError
            || error is ServerCardError
        {
            return .internalError(Self.wireTransportErrorMessage(error))
        }
        return .internalError(error.localizedDescription)
    }

    /// A redacted human-readable summary of an underlying transport error.
    fileprivate static func redactedTransportErrorMessage(_ error: any Swift.Error) -> String {
        switch error {
        case let status as HTTPStatusError:
            return status.errorDescription ?? status.debugDescription
        case let oauth as OAuthAuthorizationError:
            return oauth.description
        case let mcp as MCPError:
            return LogRedaction.displayText(mcp.description, limit: 512)
        default:
            #if canImport(Security)
                if let storage = error as? KeychainOAuthTokenStorage.StorageError {
                    return LogRedaction.displayText(storage.description, limit: 512)
                }
            #endif
            return LogRedaction.error(error)
        }
    }

    /// Replaces literal occurrences of `uri` inside a custom `.resourceNotFound` message with its
    /// redacted form while emitting at most `limit + 1` Unicode scalars so large messages with
    /// short URIs (such as `"?"`) cannot expand unboundedly before truncation.
    fileprivate static func redactedResourceNotFoundMessage(
        uri: String,
        message: String,
        limit: Int = 256
    ) -> String {
        guard !uri.isEmpty else { return message }
        let redactedURI = LogRedaction.urlIfPresent(uri)
        guard redactedURI != uri else { return message }
        let targetScalars = max(0, limit) + 1
        let msgScalars = message.unicodeScalars
        let msgUTF8 = message.utf8
        let uriUTF8 = uri.utf8
        let uriScalarCount = uri.unicodeScalars.count
        let redactedScalars = redactedURI.unicodeScalars

        var out = String.UnicodeScalarView()
        out.reserveCapacity(min(msgUTF8.count, targetScalars))
        var emitted = 0
        var cursor = msgScalars.startIndex

        while cursor < msgScalars.endIndex && emitted < targetScalars {
            let remaining = targetScalars - emitted
            let matchStartLimit =
                msgScalars.index(cursor, offsetBy: remaining, limitedBy: msgScalars.endIndex)
                ?? msgScalars.endIndex
            let searchEnd =
                msgScalars.index(
                    cursor, offsetBy: (remaining - 1) + uriScalarCount, limitedBy: msgScalars.endIndex)
                ?? msgScalars.endIndex

            if let match = firstLiteralUTF8Match(
                of: uriUTF8,
                in: msgUTF8,
                startLimit: matchStartLimit,
                searchEnd: searchEnd,
                from: cursor)
            {
                for scalar in msgScalars[cursor..<match.lowerBound] {
                    guard emitted < targetScalars else { break }
                    out.append(scalar)
                    emitted += 1
                }
                for scalar in redactedScalars {
                    guard emitted < targetScalars else { break }
                    out.append(scalar)
                    emitted += 1
                }
                cursor = match.upperBound
            } else {
                for scalar in msgScalars[cursor..<matchStartLimit] {
                    guard emitted < targetScalars else { break }
                    out.append(scalar)
                    emitted += 1
                }
                cursor = matchStartLimit
            }
        }
        return String(out)
    }

    private static func firstLiteralUTF8Match(
        of needle: String.UTF8View,
        in haystack: String.UTF8View,
        startLimit: String.Index,
        searchEnd: String.Index,
        from start: String.Index
    ) -> Range<String.Index>? {
        guard let firstByte = needle.first else { return nil }
        let needleCount = needle.count
        var i = start
        while i < startLimit {
            if haystack[i] == firstByte,
                let candidateEnd = haystack.index(i, offsetBy: needleCount, limitedBy: searchEnd),
                haystack[i..<candidateEnd].elementsEqual(needle)
            {
                return i..<candidateEnd
            }
            haystack.formIndex(after: &i)
        }
        return nil
    }
}

// MARK: LocalizedError

extension MCPError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .parseError(let detail):
            return "Parse error: Invalid JSON" + (detail.map { ": \($0)" } ?? "")
        case .invalidRequest(let detail):
            return "Invalid Request" + (detail.map { ": \($0)" } ?? "")
        case .methodNotFound(let detail):
            return "Method not found" + (detail.map { ": \($0)" } ?? "")
        case .invalidParams(let detail):
            return "Invalid params" + (detail.map { ": \($0)" } ?? "")
        case .internalError(let detail):
            return "Internal error" + (detail.map { ": \($0)" } ?? "")
        case .serverError(_, let message, _):
            return "Server error: \(message)"
        case .resourceNotFound(let uri, let message):
            return message.map {
                LogRedaction.displayText(
                    Self.redactedResourceNotFoundMessage(uri: uri, message: $0, limit: 256),
                    limit: 256)
            } ?? "Resource not found: \(LogRedaction.urlIfPresent(uri))"
        case .headerMismatch(let detail):
            return "Header mismatch" + (detail.map { ": \($0)" } ?? "")
        case .missingRequiredClientCapabilities(_, let message):
            return message ?? "Missing required client capabilities"
        case .unsupportedProtocolVersion(let supported, let requested):
            let prefix = requested.map { "Unsupported protocol version \($0)" }
                ?? "Unsupported protocol version"
            return prefix + "; supported: " + supported.joined(separator: ", ")
        case .urlElicitationRequired(let message, _):
            return "URL elicitation required: \(message)"
        case .connectionClosed:
            return "Connection closed"
        case .transportError(let error):
            return "Transport error: \(Self.redactedTransportErrorMessage(error))"
        case .notConnected:
            return "Not connected"
        case .alreadyConnected:
            return "Already connected"
        case .requestFinished:
            return "Request finished"
        }
    }

    public var failureReason: String? {
        switch self {
        case .parseError:
            return "The server received invalid JSON that could not be parsed"
        case .invalidRequest:
            return "The JSON sent is not a valid Request object"
        case .methodNotFound:
            return "The method does not exist or is not available"
        case .invalidParams:
            return "Invalid method parameter(s)"
        case .internalError:
            return "Internal JSON-RPC error"
        case .serverError:
            return "Server-defined error occurred"
        case .resourceNotFound:
            return "The requested resource does not exist"
        case .headerMismatch:
            return "The HTTP headers do not match the request body"
        case .missingRequiredClientCapabilities:
            return "The request needs client capabilities that were not declared"
        case .unsupportedProtocolVersion:
            return "The server does not support the requested protocol version"
        case .urlElicitationRequired:
            return "The server requires user authentication or input via external URL"
        case .connectionClosed:
            return "The connection to the server was closed"
        case .transportError(let error):
            if let mcp = error as? MCPError, let reason = mcp.failureReason {
                return LogRedaction.displayText(reason, limit: 512)
            }
            return Self.redactedTransportErrorMessage(error)
        case .notConnected:
            return "The client, server, or transport is not connected"
        case .alreadyConnected:
            return "The transport or server is already connected or starting"
        case .requestFinished:
            return "The request this value belongs to has already finished"
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .parseError:
            return "Verify that the JSON being sent is valid and well-formed"
        case .invalidRequest:
            return "Ensure the request follows the JSON-RPC 2.0 specification format"
        case .methodNotFound:
            return "Check the method name and ensure it is supported by the server"
        case .invalidParams:
            return "Verify the parameters match the method's expected parameters"
        case .unsupportedProtocolVersion(let supported, _):
            return supported.first.map { "Retry with protocol version \($0)" }
        case .urlElicitationRequired(_, let elicitations):
            if let first = elicitations.first {
                return "Visit \(first.url) to complete the required authentication or input"
            }
            return "Complete the required URL-based elicitation"
        case .serverError(let code, _, let data) where code == .urlElicitationRequired:
            let first = data?.objectValue?["elicitations"]?.arrayValue?.first {
                $0.objectValue?["mode"]?.stringValue == "url"
                    && $0.objectValue?["elicitationId"]?.stringValue != nil
                    && $0.objectValue?["url"]?.stringValue != nil
                    && $0.objectValue?["message"]?.stringValue != nil
            }
            if let url = first?.objectValue?["url"]?.stringValue {
                return "Visit \(url) to complete the required authentication or input"
            }
            return "Complete the required URL-based elicitation"
        case .connectionClosed:
            return "Try reconnecting to the server"
        case .notConnected:
            return "Connect the client, server, or transport before sending messages"
        case .alreadyConnected:
            return "Disconnect first, or create a new transport for a new connection"
        case .requestFinished:
            return "Use the value only while its request or batch is in progress"
        default:
            return nil
        }
    }
}

// MARK: CustomStringConvertible

extension MCPError: CustomStringConvertible {
    /// A human-readable description of the error.
    public var description: String {
        switch self {
        case .transportError(let status as HTTPStatusError):
            return "[\(code)] \(errorDescription ?? "") (\(status))"
        default:
            return "[\(code)] \(errorDescription ?? "")"
        }
    }
}

// MARK: CustomDebugStringConvertible

extension MCPError: CustomDebugStringConvertible {
    /// A debug description of the error with redacted resource URIs and underlying transport error details.
    public var debugDescription: String {
        switch self {
        case .transportError(let status as HTTPStatusError):
            return
                "[\(code)] \(errorDescription ?? "") (Underlying error: \(LogRedaction.error(status)))"
        case .transportError(let error):
            return "[\(code)] Transport error: \(LogRedaction.error(error))"
        default:
            return "[\(code)] \(LogRedaction.displayText(errorDescription ?? "", limit: 512))"
        }
    }
}

// MARK: CustomReflectable

extension MCPError: CustomReflectable {
    /// A mirror that omits raw ``serverError(code:message:data:)`` payloads, redacts
    /// resource and elicitation URLs, and summarizes underlying transport errors,
    /// for `dump(_:)` and debuggers.
    public var customMirror: Mirror {
        switch self {
        case .serverError(let code, let message, let data):
            return Mirror(
                self,
                children: [
                    "code": code,
                    "message": LogRedaction.peerText(message, limit: 256),
                    "hasData": data != nil,
                ],
                displayStyle: .struct)
        case .resourceNotFound(let uri, let message):
            return Mirror(
                self,
                children: [
                    "code": code,
                    "uri": LogRedaction.urlIfPresent(uri),
                    "message": message.map {
                        LogRedaction.peerText(Self.redactedResourceNotFoundMessage(uri: uri, message: $0), limit: 256)
                    } as Any,
                ],
                displayStyle: .struct)
        case .urlElicitationRequired(let message, let elicitations):
            let redacted = elicitations.map {
                (elicitationID: LogRedaction.peerText($0.elicitationID), url: LogRedaction.urlString($0.url))
            }
            return Mirror(
                self,
                children: [
                    "code": code,
                    "message": LogRedaction.peerText(message, limit: 256),
                    "elicitations": redacted,
                ],
                displayStyle: .struct)
        case .transportError(let error):
            return Mirror(
                self,
                children: [
                    "code": code,
                    "underlyingError": LogRedaction.error(error),
                ],
                displayStyle: .struct)
        default:
            return Mirror(
                self,
                children: [
                    "code": code,
                    "description": LogRedaction.peerText(description, limit: 512),
                ],
                displayStyle: .struct)
        }
    }
}

// MARK: Codes

extension MCPError {
    /// A JSON-RPC error code. A later revision's codes are added as constants in a minor
    /// release, not as cases of ``MCPError``.
    ///
    /// Comparable by `rawValue`, so a switch on ``MCPError/code`` can match a range such as
    /// `-32099 ... -32000` (JSON-RPC 2.0 §5.1 reserves -32768 to -32000; -32099 to -32000 are
    /// implementation-defined server errors). The only `Comparable` open type in the SDK.
    public struct Code: RawRepresentable, Hashable, Comparable, Codable, Sendable, CustomStringConvertible,
        ExpressibleByIntegerLiteral
    {
        public let rawValue: Int

        public init(rawValue: Int) {
            self.rawValue = rawValue
        }

        public init(integerLiteral value: Int) {
            self.rawValue = value
        }

        public var description: String { String(rawValue) }

        /// Returns a Boolean value indicating whether the first code is less than the second
        /// by numeric ``rawValue``.
        ///
        /// - Parameters:
        ///   - lhs: A code to compare.
        ///   - rhs: Another code to compare.
        /// - Returns: `true` if `lhs.rawValue` is less than `rhs.rawValue`; otherwise, `false`.
        public static func < (lhs: Code, rhs: Code) -> Bool {
            lhs.rawValue < rhs.rawValue
        }

        /// Invalid JSON: -32700.
        public static let parseError: Code = -32700
        /// The JSON is not a valid request: -32600.
        public static let invalidRequest: Code = -32600
        /// The method does not exist or is not available: -32601.
        public static let methodNotFound: Code = -32601
        /// Invalid method parameters, and a missing resource (SEP-2164): -32602.
        public static let invalidParams: Code = -32602
        /// An internal JSON-RPC error: -32603.
        public static let internalError: Code = -32603
        /// The SDK's ``MCPError/connectionClosed``; an implementation-defined server error
        /// on the wire: -32000.
        public static let connectionClosed: Code = -32000
        /// The SDK's ``MCPError/transportError(_:)``; an implementation-defined server error
        /// on the wire: -32001.
        public static let transportError: Code = -32001
        /// Missing or mismatched HTTP headers: -32020.
        public static let headerMismatch: Code = -32020
        /// Undeclared client capabilities: -32021.
        public static let missingRequiredClientCapabilities: Code = -32021
        /// An unsupported protocol version: -32022.
        public static let unsupportedProtocolVersion: Code = -32022
        /// URL elicitations to complete first: -32042.
        public static let urlElicitationRequired: Code = -32042
    }

    /// Removed in 1.0: transports handle `EAGAIN` internally.
    @available(*, unavailable, message: "Transports handle EAGAIN internally; Client and Server no longer retry receive() after it")
    public static func isResourceTemporarilyUnavailable(_ error: Swift.Error) -> Bool {
        fatalError()
    }
}

extension MCPError.Code {
    /// Returns whether `error` is an ``MCPError`` with code `code`, so that
    /// `catch MCPError.Code.unsupportedProtocolVersion` matches by code.
    ///
    /// - Parameters:
    ///   - code: The error code to match.
    ///   - error: The error to check.
    /// - Returns: `true` if `error` is an ``MCPError`` whose ``MCPError/code`` equals `code`;
    ///   otherwise, `false`.
    public static func ~= (code: Self, error: any Swift.Error) -> Bool {
        (error as? MCPError)?.code == code
    }
}

// MARK: Codable

extension MCPError: Codable {
    private enum CodingKeys: String, CodingKey {
        case code, message, data
    }

    /// The `message` member sent on the wire.
    var wireMessage: String {
        switch self {
        case .serverError(_, let message, _), .urlElicitationRequired(let message, _):
            return message
        case .resourceNotFound(let uri, let message):
            return message ?? "Resource not found: \(uri)"
        case .transportError(let error):
            return "Transport error: \(Self.wireTransportErrorMessage(error))"
        default:
            return errorDescription ?? "Unknown error"
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(code.rawValue, forKey: .code)
        try container.encode(wireMessage, forKey: .message)
        try container.encodeIfPresent(data, forKey: .data)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let code = try container.decode(Int.self, forKey: .code)
        let message = try container.decode(String.self, forKey: .message)
        let data = try container.decodeIfPresent(Value.self, forKey: .data)
        let fields = data?.objectValue

        // The detail the standard cases put in `data`, else the message.
        let detail: (String?) -> String? = { fallback in
            fields?["detail"]?.stringValue ?? fallback
        }
        // Without `data.detail`, the message less the text the case adds
        // itself, so a decoded error encodes the message it was sent with.
        let detailOrMessage: (String) -> String? = { text in
            if message == text { return detail(nil) }
            if message.hasPrefix(text + ": ") {
                return detail(String(message.dropFirst(text.count + 2)))
            }
            return detail(message)
        }
        // A message equal to the case's own text for `message: nil` is `nil`.
        let customMessage: (String) -> String? = { text in message == text ? nil : message }

        switch code {
        case -32700:
            self = .parseError(detailOrMessage("Parse error: Invalid JSON"))
        case -32600:
            self = .invalidRequest(detailOrMessage("Invalid Request"))
        case -32601:
            self = .methodNotFound(detailOrMessage("Method not found"))
        case -32602, -32002:
            if fields?["detail"] == nil, let uri = fields?["uri"]?.stringValue {
                self = .resourceNotFound(
                    uri: uri, message: customMessage("Resource not found: \(uri)"))
            } else if code == -32602 {
                self = .invalidParams(detailOrMessage("Invalid params"))
            } else {
                self = .serverError(code: Code(rawValue: code), message: message, data: data)
            }
        case -32603:
            self = .internalError(detailOrMessage("Internal error"))
        case -32020:
            self = .headerMismatch(detailOrMessage("Header mismatch"))
        case -32021:
            // Without a readable `requiredCapabilities`, the error keeps its
            // data: an empty set would read as nothing to declare.
            if let required = fields?["requiredCapabilities"].flatMap({
                try? JSONDecoder().decode(Client.Capabilities.self, from: MCPJSON.makeEncoder().encode($0))
            }) {
                self = .missingRequiredClientCapabilities(
                    required, message: customMessage("Missing required client capabilities"))
            } else {
                self = .serverError(code: Code(rawValue: code), message: message, data: data)
            }
        case -32022:
            let supported = fields?["supported"]?.arrayValue?.compactMap(\.stringValue) ?? []
            self = .unsupportedProtocolVersion(
                supported: supported, requested: fields?["requested"]?.stringValue)
        case -32042:
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            if let fields, fields.count == 1,
                let items = fields["elicitations"]?.arrayValue,
                let original = try? encoder.encode(items),
                let elicitations = try? JSONDecoder().decode(
                    [URLElicitationInfo].self, from: original),
                let roundTrip = try? encoder.encode(elicitations),
                roundTrip == original
            {
                self = .urlElicitationRequired(message: message, elicitations: elicitations)
            } else {
                self = .serverError(code: Code(rawValue: code), message: message, data: data)
            }
        default:
            // -32000 and -32001 are used by the SDK for local transport errors
            // only; on the wire they are implementation-defined server errors.
            self = .serverError(code: Code(rawValue: code), message: message, data: data)
        }
    }
}

// MARK: Equatable

extension MCPError: Equatable {
    public static func == (lhs: MCPError, rhs: MCPError) -> Bool {
        switch (lhs, rhs) {
        case (.parseError(let a), .parseError(let b)): return a == b
        case (.invalidRequest(let a), .invalidRequest(let b)): return a == b
        case (.methodNotFound(let a), .methodNotFound(let b)): return a == b
        case (.invalidParams(let a), .invalidParams(let b)): return a == b
        case (.internalError(let a), .internalError(let b)): return a == b
        case (.serverError(let c1, let m1, let d1), .serverError(let c2, let m2, let d2)):
            return c1 == c2 && m1 == m2 && d1 == d2
        case (.resourceNotFound(let u1, let m1), .resourceNotFound(let u2, let m2)):
            return u1 == u2 && m1 == m2
        case (.headerMismatch(let a), .headerMismatch(let b)): return a == b
        case (.missingRequiredClientCapabilities(let c1, let m1),
            .missingRequiredClientCapabilities(let c2, let m2)):
            return c1 == c2 && m1 == m2
        case (.unsupportedProtocolVersion(let s1, let r1), .unsupportedProtocolVersion(let s2, let r2)):
            return s1 == s2 && r1 == r2
        case (.urlElicitationRequired(let m1, let e1), .urlElicitationRequired(let m2, let e2)):
            return m1 == m2 && e1 == e2
        case (.connectionClosed, .connectionClosed): return true
        case (.transportError(let a), .transportError(let b)):
            return a.localizedDescription == b.localizedDescription
        case (.notConnected, .notConnected): return true
        case (.alreadyConnected, .alreadyConnected): return true
        case (.requestFinished, .requestFinished): return true
        default: return false
        }
    }
}

// MARK: Hashable

extension MCPError: Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(code)
        switch self {
        case .parseError(let detail):
            hasher.combine(detail)
        case .invalidRequest(let detail):
            hasher.combine(detail)
        case .methodNotFound(let detail):
            hasher.combine(detail)
        case .invalidParams(let detail):
            hasher.combine(detail)
        case .internalError(let detail):
            hasher.combine(detail)
        case .serverError(_, let message, let data):
            hasher.combine(message)
            hasher.combine(data)
        case .resourceNotFound(let uri, let message):
            hasher.combine(uri)
            hasher.combine(message)
        case .headerMismatch(let detail):
            hasher.combine(detail)
        case .missingRequiredClientCapabilities(let capabilities, let message):
            hasher.combine(capabilities)
            hasher.combine(message)
        case .unsupportedProtocolVersion(let supported, let requested):
            hasher.combine(supported)
            hasher.combine(requested)
        case .urlElicitationRequired(let message, let elicitations):
            hasher.combine(message)
            hasher.combine(elicitations)
        case .connectionClosed:
            break
        case .transportError(let error):
            hasher.combine(error.localizedDescription)
        case .notConnected:
            hasher.combine(1 as UInt8)
        case .alreadyConnected:
            hasher.combine(2 as UInt8)
        case .requestFinished:
            hasher.combine(3 as UInt8)
        }
    }
}

/// A peer response could not be decoded as the result type of a request.
public struct ResultDecodingError: LocalizedError, Sendable, CustomStringConvertible {
    /// The name of the result type the request expected.
    public let expectedTypeName: String
    /// The result received from the peer.
    public let rawResult: Value
    /// The error raised while decoding the result.
    public let underlyingError: any Swift.Error

    /// Creates the error for a result that did not decode as `expectedTypeName`.
    ///
    /// - Parameters:
    ///   - expectedTypeName: See ``expectedTypeName``.
    ///   - rawResult: See ``rawResult``.
    ///   - underlyingError: See ``underlyingError``.
    public init(expectedTypeName: String, rawResult: Value, underlyingError: any Swift.Error) {
        self.expectedTypeName = expectedTypeName
        self.rawResult = rawResult
        self.underlyingError = underlyingError
    }

    /// The expected type and the decoding error, without the result.
    public var description: String {
        "Could not decode the result as \(expectedTypeName): \(Self.summary(of: underlyingError))"
    }

    /// The same summary for `localizedDescription`.
    public var errorDescription: String? { description }

    /// A `DecodingError` as its sanitized coding path and debug description, such as
    /// `content[0].text: Expected to decode String but found a number instead.`;
    /// a non-`NSError` `CustomStringConvertible` error via its sanitized description;
    /// any other error (including `URLError`, `NSError`, `CocoaError`, `POSIXError`,
    /// `InvalidRequestStateError`, `MCPError`, `OAuthAuthorizationError`,
    /// `HTTPStatusError`, and `ResultDecodingError`) via ``LogRedaction``.
    private static func summary(of error: any Swift.Error) -> String {
        guard let error = error as? DecodingError else {
            if MCPError.urlErrorCode(for: error) != nil
                || error is MCPError || error is OAuthAuthorizationError
                || error is HTTPStatusError || error is ResultDecodingError
                || error is CocoaError || error is POSIXError || error is InvalidRequestStateError
                || type(of: error) is NSError.Type
            {
                return LogRedaction.error(error)
            }
            if let convertible = (error as Any) as? any CustomStringConvertible {
                return LogRedaction.displayText(convertible.description, limit: 512)
            }
            return LogRedaction.error(error)
        }
        let context: DecodingError.Context
        switch error {
        case .typeMismatch(_, let c), .valueNotFound(_, let c), .keyNotFound(_, let c), .dataCorrupted(let c):
            context = c
        @unknown default:
            return LogRedaction.error(error)
        }
        let path = LogRedaction.formatCodingPath(context.codingPath)
        let summary = path.isEmpty ? context.debugDescription : "\(path): \(context.debugDescription)"
        return LogRedaction.displayText(summary, limit: 512)
    }
}

extension ResultDecodingError: CustomDebugStringConvertible {
    /// The same redacted summary as ``description``, omitting ``rawResult``.
    public var debugDescription: String { description }
}

extension ResultDecodingError: CustomReflectable {
    /// A mirror that omits ``rawResult`` and redacts ``underlyingError``, for `dump(_:)` and debuggers.
    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "expectedTypeName": expectedTypeName,
                "underlyingError": LogRedaction.error(underlyingError),
            ],
            displayStyle: .struct)
    }
}
