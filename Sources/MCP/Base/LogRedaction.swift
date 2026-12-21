import Foundation

#if canImport(FoundationModels) && !os(tvOS)
    import FoundationModels
#endif
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
#if canImport(Network)
    import Network
#endif
#if canImport(System)
    import System
#else
    import SystemPackage
#endif

/// Internal helpers for sanitizing peer-controlled text and redacting sensitive
/// details from errors, URLs, and HTTP headers before logging or formatting.
enum LogRedaction {
    /// Sanitizes peer-controlled text for logs: replaces characters outside
    /// printable ASCII (`0x20...0x7E`) with `?` and truncates to `limit` scalars.
    static func peerText(_ text: String, limit: Int = 128) -> String {
        sanitizeScalars(text, limit: limit) { (0x20...0x7E).contains($0.value) }
    }

    /// Sanitizes user-facing error text: replaces C0/C1 controls, DEL, Unicode
    /// line/paragraph separators, and bidirectional control characters (marks,
    /// embeddings, overrides, and isolates) with `?` while preserving printable
    /// non-ASCII Unicode, truncated to `limit` scalars.
    static func displayText(_ text: String, limit: Int = 512) -> String {
        sanitizeScalars(text, limit: limit) { !isDisallowedDisplayScalar($0) }
    }

    private static func sanitizeScalars(
        _ text: String,
        limit: Int,
        allowing isAllowed: (Unicode.Scalar) -> Bool
    ) -> String {
        guard limit > 0 else { return text.isEmpty ? "" : "..." }
        if text.utf8.count <= limit && text.utf8.allSatisfy({ (0x20...0x7E).contains($0) }) {
            return text
        }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(min(text.utf8.count, limit))
        var iterator = text.unicodeScalars.makeIterator()
        var count = 0
        while count < limit, let scalar = iterator.next() {
            scalars.append(isAllowed(scalar) ? scalar : "?")
            count += 1
        }
        let result = String(scalars)
        return iterator.next() != nil ? result + "..." : result
    }

    private static func isDisallowedDisplayScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0000...0x001F,  // C0 controls
            0x007F,  // DEL
            0x0080...0x009F,  // C1 controls
            0x061C,  // Arabic Letter Mark
            0x200E...0x200F,  // LRM, RLM
            0x2028...0x2029,  // Line / Paragraph Separator
            0x202A...0x202E,  // Bidi embeddings / overrides
            0x2066...0x2069:  // Bidi isolates
            return true
        default:
            return false
        }
    }

    /// Sanitizes a JSON-RPC request or response identifier for logs.
    static func peerID(_ id: ID) -> String {
        peerText("\(id)")
    }

    /// Strips user information, query, and fragment from hierarchical network `URLComponents`
    /// with a non-empty scheme and non-empty host; returns `"<url>"` for non-network schemes
    /// (`file`, `data`, `javascript`, `blob`), missing scheme/host, or paths containing embedded
    /// URLs or userinfo-like segments.
    static func redactedURLComponents(_ components: URLComponents) -> String {
        guard let scheme = components.scheme, !scheme.isEmpty,
            let host = components.host, !host.isEmpty
        else {
            return "<url>"
        }
        switch scheme.lowercased() {
        case "file", "data", "javascript", "blob":
            return "<url>"
        default:
            break
        }
        if pathContainsEmbeddedURLOrUserInfo(components.path)
            || pathContainsEmbeddedURLOrUserInfo(components.percentEncodedPath)
        {
            return "<url>"
        }
        var copy = components
        copy.user = nil
        copy.password = nil
        copy.query = nil
        copy.fragment = nil
        return copy.string ?? "<url>"
    }

    /// Formats `url` without user information, query, or fragment.
    static func url(_ url: URL) -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return "<url>"
        }
        return peerText(redactedURLComponents(components), limit: 256)
    }

    /// Parses and redacts a hierarchical URL string without user information, query, or fragment.
    ///
    /// Returns `""` for an empty string and `"<url>"` for strings containing controls, whitespace,
    /// or RFC 3986 invalid delimiters, or for opaque, schemeless, hostless, non-network (`file:`,
    /// `data:`, `javascript:`, `blob:`), embedded-URL, or unparseable strings.
    static func urlString(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        if raw == "<url>" { return "<url>" }
        guard !raw.unicodeScalars.contains(where: isDisallowedRawURLScalar),
            let components = URLComponents(string: raw)
        else {
            return "<url>"
        }
        return peerText(redactedURLComponents(components), limit: 256)
    }

    /// Whether `scalar` is a control, whitespace, or RFC 3986 invalid delimiter that
    /// `URLComponents(string:)` would silently percent-encode into the path or query.
    private static func isDisallowedRawURLScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.value <= 0x20 || scalar.value == 0x7F
            || (0x80...0x9F).contains(scalar.value)
            || scalar.properties.isWhitespace
            || isDisallowedDisplayScalar(scalar)
        {
            return true
        }
        switch scalar.value {
        case 0x22,  // "
            0x3C,  // <
            0x3E,  // >
            0x5C,  // \
            0x5E,  // ^
            0x60,  // `
            0x7B,  // {
            0x7C,  // |
            0x7D:  // }
            return true
        default:
            return false
        }
    }

    /// Whether `path` contains an embedded scheme separator (`://`) or a `/`-delimited segment
    /// with `:` before `@` (userinfo-like `user:pass@host` syntax).
    private static func pathContainsEmbeddedURLOrUserInfo(_ path: String) -> Bool {
        if path.contains("://") {
            return true
        }
        for segment in path.split(separator: "/") {
            if let lastAt = segment.lastIndex(of: "@"), segment[..<lastAt].contains(":") {
                return true
            }
        }
        return false
    }

    /// Redacts a client identifier when it looks like a URL (such as a Client ID Metadata Document),
    /// and sanitizes plain client identifiers for logging.
    static func clientID(_ raw: String) -> String {
        looksLikeRedactedURL(raw) ? urlString(raw) : peerText(raw)
    }

    /// Redacts a string value if it looks like a URL; sanitizes non-URL values for logging.
    static func urlIfPresent(_ raw: String) -> String {
        looksLikeRedactedURL(raw) ? urlString(raw) : peerText(raw, limit: 256)
    }

    /// Whether `scalar` is a control, whitespace, format, default-ignorable, or combining mark
    /// scalar that should be skipped when inspecting URL or HTTP path prefixes.
    static func isIgnorablePrefixScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value <= 0x20
            || (0x7F...0x9F).contains(scalar.value)
            || scalar.properties.isDefaultIgnorableCodePoint
            || scalar.properties.isWhitespace
            || scalar.properties.generalCategory == .format
            || scalar.properties.generalCategory == .nonspacingMark
            || scalar.properties.generalCategory == .enclosingMark
            || scalar.properties.generalCategory == .spacingMark
    }

    static func looksLikeRedactedURL(_ raw: String) -> Bool {
        let trimmedScalars = raw.unicodeScalars.drop(while: isIgnorablePrefixScalar)
        if let first = trimmedScalars.first, first == "/" || first == "\\" {
            let second = trimmedScalars.dropFirst().drop(while: isIgnorablePrefixScalar).first
            if second == "/" || second == "\\" {
                return true
            }
        }
        let bytes = Substring(trimmedScalars).utf8
        if bytes.contains(UInt8(ascii: "?")) || bytes.contains(UInt8(ascii: "#")) {
            return true
        }
        var index = bytes.startIndex
        while index < bytes.endIndex {
            if bytes[index] == UInt8(ascii: ":"), bytes[index...].starts(with: "://".utf8) {
                return true
            }
            bytes.formIndex(after: &index)
        }
        if hasCaseInsensitiveASCIIPrefix(bytes, "data:")
            || hasCaseInsensitiveASCIIPrefix(bytes, "file:")
            || hasCaseInsensitiveASCIIPrefix(bytes, "javascript:")
            || hasCaseInsensitiveASCIIPrefix(bytes, "blob:")
        {
            return true
        }
        if let lastAt = bytes.lastIndex(of: UInt8(ascii: "@")),
            bytes[..<lastAt].contains(UInt8(ascii: ":"))
        {
            return true
        }
        if let nonLeadingAt = bytes.dropFirst().firstIndex(of: UInt8(ascii: "@")),
            bytes[nonLeadingAt...].contains(UInt8(ascii: "/"))
                || bytes[nonLeadingAt...].contains(UInt8(ascii: "\\"))
                || bytes[nonLeadingAt...].contains(UInt8(ascii: ":"))
        {
            return true
        }
        return false
    }

    /// Case-insensitive ASCII prefix match ignoring embedded ASCII tab/CR/LF bytes
    /// (matching WHATWG URL pre-parse stripping).
    private static func hasCaseInsensitiveASCIIPrefix(
        _ bytes: Substring.UTF8View,
        _ lowercasedPrefix: String
    ) -> Bool {
        let prefixBytes = lowercasedPrefix.utf8
        var b = bytes.startIndex
        var p = prefixBytes.startIndex
        while p < prefixBytes.endIndex {
            while b < bytes.endIndex, bytes[b] == 0x09 || bytes[b] == 0x0A || bytes[b] == 0x0D {
                bytes.formIndex(after: &b)
            }
            guard b < bytes.endIndex else { return false }
            let byte = bytes[b]
            let lower = (0x41...0x5A).contains(byte) ? byte + 32 : byte
            if lower != prefixBytes[p] { return false }
            bytes.formIndex(after: &b)
            prefixBytes.formIndex(after: &p)
        }
        return true
    }

    /// Returns the sanitized names of HTTP headers sorted case-insensitively with
    /// deterministic lexicographical tie-breaking, without values.
    static func sortedHeaderNames(of headers: [String: String]) -> [String] {
        headers.keys
            .map { key -> (sanitized: String, lower: String) in
                let sanitized = peerText(key)
                return (sanitized, sanitized.lowercased())
            }
            .sorted { $0.lower != $1.lower ? $0.lower < $1.lower : $0.sanitized < $1.sanitized }
            .map(\.sanitized)
    }

    /// Formats a `CodingKey` path using dot/bracket notation (for example, `contents[0].text`),
    /// redacting URL-like keys and capping the total length.
    static func formatCodingPath(_ codingPath: [any CodingKey]) -> String {
        let limit = 256
        var path = ""
        for key in codingPath {
            if let index = key.intValue {
                path += "[\(index)]"
            } else {
                let segment = urlIfPresent(key.stringValue)
                path += path.isEmpty ? segment : ".\(segment)"
            }
            if path.unicodeScalars.count > limit {
                return peerText(path, limit: limit)
            }
        }
        return peerText(path, limit: limit)
    }

    /// Formats an error for logs and debug descriptions without leaking failing `URLError`
    /// credentials or queries, HTTP header values, OAuth secrets, or raw error payloads.
    static func error(_ error: any Error) -> String {
        switch error {
        case let mcpError as MCPError:
            return peerText(mcpError.description, limit: 512)
        case let oauthError as OAuthAuthorizationError:
            return peerText(oauthError.description, limit: 512)
        case let statusError as HTTPStatusError:
            return peerText(statusError.debugDescription, limit: 512)
        case let decodingError as ResultDecodingError:
            let typeName = peerText(decodingError.expectedTypeName)
            let underlying = self.error(decodingError.underlyingError)
            return peerText("ResultDecodingError(\(typeName)): \(underlying)", limit: 512)
        case let urlError as URLError:
            if let failingURL = urlError.failingURL {
                return "URLError(code: \(urlError.code.rawValue), url: \(url(failingURL)))"
            }
            if let failureURLString = urlError.failureURLString, !failureURLString.isEmpty {
                return "URLError(code: \(urlError.code.rawValue), url: \(urlString(failureURLString)))"
            }
            // Only surface SDK-authored OAuthRedirectGuard timeout/size messages; never echo arbitrary
            // NSLocalizedDescriptionKey strings that may carry proxy or libcurl URLs.
            if let detail = urlError.errorUserInfo[NSLocalizedDescriptionKey] as? String,
                detail.hasPrefix("OAuth HTTP ")
            {
                return "URLError(code: \(urlError.code.rawValue), \(peerText(detail, limit: 256)))"
            }
            return "URLError(code: \(urlError.code.rawValue))"
        case let decodingError as DecodingError:
            return peerText(decodingSummary(decodingError), limit: 256)
        case let encodingError as EncodingError:
            return peerText(encodingSummary(encodingError), limit: 256)
        case is CancellationError:
            return "CancellationError"
        case let errno as Errno:
            return "Errno(\(errno.rawValue))"
        case let timeout as RequestTimeoutError:
            return peerText(timeout.description, limit: 512)
        case let cancelled as TaskCancelledError:
            return peerText(cancelled.description, limit: 512)
        case let cardError as ServerCardError:
            return peerText("ServerCardError(\(cardError.reason)): \(cardError.message)", limit: 512)
        case let stateError as InvalidRequestStateError:
            return peerText(stateError.errorDescription ?? "InvalidRequestStateError", limit: 512)
        case let annotationError as Tool.HeaderParameter.AnnotationError:
            return peerText(annotationError.description, limit: 512)
        default:
            #if canImport(Security)
                if let storageError = error as? KeychainOAuthTokenStorage.StorageError {
                    return peerText(storageError.description, limit: 512)
                }
            #endif
            #if canImport(FoundationModels) && !os(tvOS)
                if #available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *),
                    let schemaError = error as? GenerationSchema.JSONSchemaError
                {
                    return peerText("JSONSchemaError(\(schemaError.reason)): \(schemaError.description)", limit: 256)
                }
            #endif
            return fallbackErrorSummary(error)
        }
    }

    private static func fallbackErrorSummary(_ error: any Error) -> String {
        #if canImport(Network)
            if let nwError = error as? NWError {
                return peerText("\(nwError)", limit: 256)
            }
        #endif
        if type(of: error) is NSError.Type, let nsError = (error as Any) as? NSError {
            if nsError.domain == NSPOSIXErrorDomain {
                return "POSIXError(\(nsError.code))"
            }
            if nsError.domain == NSCocoaErrorDomain {
                return "CocoaError(\(nsError.code))"
            }
            return "NSError(domain: \(peerText(nsError.domain, limit: 128)), code: \(nsError.code))"
        }
        if let posix = error as? POSIXError {
            return "POSIXError(\(posix.code.rawValue))"
        }
        if let cocoa = error as? CocoaError {
            return "CocoaError(\(cocoa.code.rawValue))"
        }
        return String(describing: type(of: error))
    }

    /// A safe summary of a `DecodingError` naming its kind and coding path without raw values.
    private static func decodingSummary(_ error: DecodingError) -> String {
        let kind: String
        let context: DecodingError.Context
        switch error {
        case .typeMismatch(_, let ctx):
            kind = "typeMismatch"
            context = ctx
        case .valueNotFound(_, let ctx):
            kind = "valueNotFound"
            context = ctx
        case .keyNotFound(let key, let ctx):
            kind = "keyNotFound(\(peerText(urlIfPresent(key.stringValue))))"
            context = ctx
        case .dataCorrupted(let ctx):
            kind = "dataCorrupted"
            context = ctx
        @unknown default:
            return "DecodingError"
        }
        let path = formatCodingPath(context.codingPath)
        return path.isEmpty ? "DecodingError.\(kind)" : "DecodingError.\(kind) at \(path)"
    }

    /// A safe summary of an `EncodingError` naming its kind and coding path without raw values.
    private static func encodingSummary(_ error: EncodingError) -> String {
        switch error {
        case .invalidValue(_, let ctx):
            let path = formatCodingPath(ctx.codingPath)
            return path.isEmpty ? "EncodingError.invalidValue" : "EncodingError.invalidValue at \(path)"
        @unknown default:
            return "EncodingError"
        }
    }
}
