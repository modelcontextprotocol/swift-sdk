import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// MARK: - Scope Selection Protocol

/// Determines which OAuth scopes to request during token acquisition.
///
/// ``OAuthAuthorizer`` uses this protocol to translate raw scope strings from
/// `WWW-Authenticate` challenges and Protected Resource Metadata into the
/// scope set passed to the token endpoint.
///
/// Override the default ``DefaultOAuthScopeSelector`` to apply custom scope
/// filtering or transformation logic.
///
/// ``OAuthAuthorizer`` calls it from several tasks at once, so a conforming type is `Sendable`.
///
/// Scope tokens follow RFC 6749 §3.3.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#scope-selection-strategy
public protocol OAuthScopeSelecting: Sendable {
    /// Selects the scope set to request for a token.
    ///
    /// Priority order (highest first):
    /// 1. `challengeScopes` — the `scope` parameter from the `WWW-Authenticate` header.
    /// 2. `scopesSupported` — the `scopes_supported` array from Protected Resource Metadata.
    /// 3. `nil` — no scope restriction.
    ///
    /// - Parameters:
    ///   - challengeScopes: Scope set parsed from the `WWW-Authenticate` challenge's `scope`
    ///     parameter, or `nil` when `scope` was absent. A non-`nil` empty set (`[]`) indicates
    ///     an explicit empty `scope=""` parameter and must return `nil` rather than falling
    ///     back to `scopesSupported`.
    ///   - scopesSupported: Array of supported scopes from the resource metadata, or `nil`.
    /// - Returns: The set of scopes to request, or `nil` to omit the `scope` parameter entirely.
    func selectScopes(challengeScopes: Set<String>?, scopesSupported: [String]?) -> Set<String>?

    /// Parses a space-separated OAuth scope string into individual scope tokens.
    /// - Parameter scope: A scope string such as `"read write"`.
    /// - Returns: A set of individual scope strings with whitespace-only tokens removed.
    func parseScopeString(_ scope: String) -> Set<String>

    /// Serializes a set of scopes into a space-separated string suitable for the `scope` parameter.
    /// - Parameter scopes: The scope set to serialize.
    /// - Returns: A sorted, space-separated string, or `nil` if the set is empty.
    func serialize(_ scopes: Set<String>) -> String?
}

extension OAuthScopeSelecting {
    /// Replaced by ``selectScopes(challengeScopes:scopesSupported:)``.
    @available(*, unavailable, message: "Use selectScopes(challengeScopes:scopesSupported:) with Set<String>?")
    public func selectScopes(challengeScope: String?, scopesSupported: [String]?) -> Set<String>? {
        fatalError()
    }
}

// MARK: - Default Scope Selector

/// Default ``OAuthScopeSelecting`` implementation.
///
/// Selects scopes in priority order: challenge scope > `scopes_supported` > `nil`.
/// Serializes scopes sorted alphabetically to produce deterministic `scope` parameters (RFC 6749 §3.3).
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#scope-selection-strategy
public struct DefaultOAuthScopeSelector: OAuthScopeSelecting {
    /// Creates the default scope selector.
    public init() {}

    /// Returns the challenge scopes when the challenge has them, otherwise `scopes_supported`.
    ///
    /// - Parameters:
    ///   - challengeScopes: Scope set parsed from the `WWW-Authenticate` header's `scope`
    ///     parameter, or `nil` when `scope` was absent. A non-`nil` empty set (`[]`) returns
    ///     `nil` without falling back to `scopesSupported`.
    ///   - scopesSupported: Array of supported scopes from Protected Resource Metadata, or `nil`.
    /// - Returns: The set of scopes to request, or `nil` when the chosen source has no scopes.
    public func selectScopes(challengeScopes: Set<String>?, scopesSupported: [String]?) -> Set<String>? {
        if let challengeScopes {
            let parsed = Set(challengeScopes.flatMap(parseScopeString))
            return parsed.isEmpty ? nil : parsed
        }

        if let scopesSupported {
            let parsed = Set(scopesSupported.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
            return parsed.isEmpty ? nil : parsed
        }

        return nil
    }

    /// Splits a scope string on whitespace into individual scope tokens.
    ///
    /// - Parameter scope: A space-separated OAuth scope string.
    /// - Returns: A set of non-empty scope tokens.
    public func parseScopeString(_ scope: String) -> Set<String> {
        Set(
            scope
                .split(whereSeparator: { $0.isWhitespace })
                .map(String.init)
                .filter { !$0.isEmpty }
        )
    }

    /// Joins the scopes in sorted order with spaces.
    ///
    /// - Parameter scopes: The set of scope tokens to serialize.
    /// - Returns: A sorted, space-separated scope string, or `nil` if `scopes` is empty.
    public func serialize(_ scopes: Set<String>) -> String? {
        guard !scopes.isEmpty else { return nil }
        return scopes.sorted().joined(separator: " ")
    }
}

// MARK: - Metadata Discovery Protocol

/// Builds discovery URLs and normalizes resource identifiers for OAuth metadata discovery.
///
/// ``OAuthAuthorizer`` uses this protocol to construct the candidate URL list for both
/// Protected Resource Metadata (RFC 9728 §3, §5) and Authorization Server Metadata
/// (RFC 8414 §3 / OIDC) discovery, and to normalize resource URIs (RFC 3986 §6) for
/// RFC 8707 audience binding.
///
/// Override the default ``DefaultOAuthMetadataDiscovery`` to customise discovery URL
/// construction or resource-matching logic.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#authorization-server-discovery
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#canonical-server-uri
public protocol OAuthMetadataDiscovering: Sendable {
    /// Returns candidate URLs for Protected Resource Metadata, ordered by priority.
    ///
    /// ``OAuthAuthorizer`` tries each URL in order and uses the first successful response.
    ///
    /// - Parameter endpoint: The MCP endpoint URL.
    /// - Returns: An ordered list of discovery URLs (typically `/.well-known/oauth-protected-resource`
    ///   variants).
    func protectedResourceMetadataURLs(for endpoint: URL) -> [URL]

    /// Returns candidate URLs for Authorization Server Metadata, ordered by priority.
    ///
    /// Covers RFC 8414 (`/.well-known/oauth-authorization-server`) and
    /// OIDC Discovery 1.0 (`/.well-known/openid-configuration`), including
    /// path-inserted variants for issuers with non-root paths.
    ///
    /// - Parameter issuer: The authorization server issuer URL.
    /// - Returns: An ordered list of metadata discovery URLs.
    func authorizationServerMetadataURLs(for issuer: URL) -> [URL]

    /// Derives the canonical RFC 8707 resource URI from an endpoint URL.
    ///
    /// ``OAuthAuthorizer`` sends the canonical URI as the `resource` parameter of its
    /// authorization and token requests, stores tokens under it (see
    /// ``OAuthTokenStorage``), and canonicalizes both sides before it compares the
    /// `resource` of protected resource metadata (RFC 9728 §3.3) with the endpoint.
    ///
    /// ``DefaultOAuthMetadataDiscovery`` uses the form the MCP specification's
    /// "Canonical Server URI" prefers, normalized as RFC 3986 §6.2.2 and §6.2.3
    /// describe. It lowercases the scheme, and the ASCII letters of the host in its
    /// encoded form (an internationalized host is punycode, so its Unicode and
    /// punycode spellings give one URI); drops user information, the scheme's
    /// default port (`443` for `https`, `80` for `http`), the query, and every
    /// trailing `/`, also after a path; writes percent-encodings with uppercase hex
    /// digits, decoding those of unreserved characters; and removes `.` and `..`
    /// segments (RFC 3986 §5.2.4). So `https://MCP.Example.com:443/mcp/` becomes
    /// `https://mcp.example.com/mcp`, `https://example.com/` becomes
    /// `https://example.com`, `https://example.com/mcp/../admin` becomes
    /// `https://example.com/admin`, and `https://example.com:8443/mcp` keeps its port.
    /// The result is its own canonical form. It rejects a URL with a fragment, which
    /// a resource indicator must not have (RFC 8707 §2).
    ///
    /// For a server whose trailing slash is significant, pass
    /// ``OAuthAuthorizer/init(configuration:tokenStorage:scopeSelector:metadataDiscovery:)``
    /// a `metadataDiscovery` that wraps the default and puts the slash back in the
    /// URIs it returns here. ``protectedResourceMatches(resource:endpoint:)`` of the
    /// default ignores trailing slashes, so the wrapper changes only the `resource`
    /// the authorizer sends and the key it stores tokens under.
    ///
    /// - Parameter endpoint: The MCP endpoint URL.
    /// - Returns: The canonical resource URI.
    /// - Throws: ``OAuthAuthorizationError/invalidResourceURI`` if the URL has a fragment
    ///   or does not satisfy the HTTPS-or-loopback-HTTP requirement.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#canonical-server-uri
    func canonicalResourceURI(from endpoint: URL) throws -> URL

    /// Derives a fallback authorization server issuer URL from an endpoint URL.
    ///
    /// Used when no authorization server is listed in Protected Resource Metadata.
    /// Typically returns the scheme+host+port of the endpoint with an empty path.
    ///
    /// - Parameter endpoint: The MCP endpoint URL.
    /// - Returns: A candidate issuer URL.
    /// - Throws: ``OAuthAuthorizationError/invalidResourceURI`` if the URL is invalid.
    func authorizationServerFallbackIssuer(from endpoint: URL) throws -> URL

    /// Returns `true` if `resource` is a prefix of `endpoint` in the URL hierarchy.
    ///
    /// A resource matches an endpoint when the two share the same scheme, host, and port,
    /// and the endpoint path starts with the resource path.
    ///
    /// - Parameters:
    ///   - resource: The canonical resource URI from Protected Resource Metadata.
    ///   - endpoint: The canonical endpoint URI being requested.
    /// - Returns: `true` if the endpoint falls within the resource's scope.
    func protectedResourceMatches(resource: URL, endpoint: URL) -> Bool
}

// MARK: - Default Metadata Discovery

/// Default ``OAuthMetadataDiscovering`` implementation following RFC 9728 §3, §5, RFC 8414 §3,
/// and RFC 3986 §6.
///
/// - Builds `/.well-known/oauth-protected-resource` URLs with and without the endpoint path suffix.
/// - Builds RFC 8414 and OIDC discovery URLs with path-inserted and path-appended variants.
/// - Canonicalises resource URIs: lowercases the scheme and host; drops user information, a
///   default port, the query and a trailing slash; normalizes percent-encodings; rejects a
///   fragment (see ``OAuthMetadataDiscovering/canonicalResourceURI(from:)``).
/// - Matches resources using scheme/host/port equality and path prefix rules.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#authorization-server-discovery
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#canonical-server-uri
public struct DefaultOAuthMetadataDiscovery: OAuthMetadataDiscovering {
    /// Creates the default metadata discovery.
    public init() {}

    /// Returns `/.well-known/oauth-protected-resource` followed by the endpoint
    /// path, then at the root (RFC 9728 §3.1).
    ///
    /// - Parameter endpoint: The MCP endpoint URL.
    /// - Returns: Ordered candidate Protected Resource Metadata URLs, or an empty array when
    ///   `endpoint` is neither HTTPS nor loopback HTTP.
    public func protectedResourceMetadataURLs(for endpoint: URL) -> [URL] {
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
            let scheme = components.scheme?.lowercased(),
            let host = components.host?.lowercased(),
            Self.isSecureOAuthScheme(scheme: scheme, host: host)
        else {
            return []
        }

        // User information is a credential: discovery requests don't carry it.
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil

        let endpointPath = components.percentEncodedPath
        let normalizedPath = endpointPath == "/" ? "" : endpointPath

        var urls: [URL] = []

        var pathSpecific = components
        pathSpecific.percentEncodedPath = "\(OAuthWellKnownPath.protectedResource)\(normalizedPath)"
        if let url = pathSpecific.url {
            urls.append(url)
        }

        var root = components
        root.path = OAuthWellKnownPath.protectedResource
        if let url = root.url {
            urls.append(url)
        }

        return urls
    }

    /// Returns the RFC 8414 and OpenID Connect Discovery 1.0 metadata URLs of
    /// an issuer.
    ///
    /// For an issuer with a path, the order is
    /// `/.well-known/oauth-authorization-server/<path>`,
    /// `/.well-known/openid-configuration/<path>`, then
    /// `/<path>/.well-known/openid-configuration`; for one without, the two
    /// well-known paths at the root.
    ///
    /// - Parameter issuer: The authorization server issuer URL.
    /// - Returns: Ordered candidate Authorization Server Metadata URLs, or an empty array when
    ///   `issuer` is neither HTTPS nor loopback HTTP.
    public func authorizationServerMetadataURLs(for issuer: URL) -> [URL] {
        guard var components = URLComponents(url: issuer, resolvingAgainstBaseURL: false),
            let scheme = components.scheme?.lowercased(),
            let host = components.host?.lowercased(),
            Self.isSecureOAuthScheme(scheme: scheme, host: host)
        else {
            return []
        }

        // User information is a credential: discovery requests don't carry it.
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil

        let path = components.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let hasPath = !path.isEmpty

        var urls: [URL] = []

        if hasPath {
            var oauthInserted = components
            oauthInserted.percentEncodedPath = "\(OAuthWellKnownPath.authorizationServer)/\(path)"
            if let url = oauthInserted.url {
                urls.append(url)
            }

            var oidcInserted = components
            oidcInserted.percentEncodedPath = "\(OAuthWellKnownPath.openIDConfiguration)/\(path)"
            if let url = oidcInserted.url {
                urls.append(url)
            }

            var oidcAppended = components
            oidcAppended.percentEncodedPath = "/\(path)\(OAuthWellKnownPath.openIDConfiguration)"
            if let url = oidcAppended.url {
                urls.append(url)
            }
        } else {
            var oauth = components
            oauth.path = OAuthWellKnownPath.authorizationServer
            if let url = oauth.url {
                urls.append(url)
            }

            var oidc = components
            oidc.path = OAuthWellKnownPath.openIDConfiguration
            if let url = oidc.url {
                urls.append(url)
            }
        }

        return urls
    }

    /// Returns the canonical RFC 8707 resource URI for `endpoint`.
    ///
    /// Lowercases the scheme and the ASCII letters of the host, drops user
    /// information, a default port, the query and trailing slashes, normalizes
    /// percent-encodings, and removes dot segments.
    ///
    /// - Parameter endpoint: The MCP endpoint URL to canonicalize.
    /// - Returns: The canonical resource URI.
    /// - Throws: ``OAuthAuthorizationError/invalidResourceURI`` if `endpoint` contains a
    ///   fragment, is neither HTTPS nor loopback HTTP, or cannot be normalized into a URL.
    public func canonicalResourceURI(from endpoint: URL) throws -> URL {
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
            let scheme = components.scheme?.lowercased(),
            let host = components.host?.lowercased(),
            Self.isSecureOAuthScheme(scheme: scheme, host: host)
        else {
            throw OAuthAuthorizationError.makeInvalidResourceURI(
                "Resource URI must use https or loopback http"
            )
        }

        if components.fragment != nil {
            throw OAuthAuthorizationError.makeInvalidResourceURI("Resource URI must not contain a fragment")
        }

        components.scheme = scheme
        // RFC 3986 §6.2.2.1: the host in its encoded (IDNA) form, with only
        // its ASCII letters lowercased, so a Unicode and a punycode spelling
        // of one host give one key.
        if let encodedHost = components.encodedHost {
            components.encodedHost = Self.asciiLowercased(encodedHost)
        }
        // User information is credentials, not part of the resource's
        // identity (RFC 3986 §3.2.1, §7.5): it must not reach the
        // authorization server, a storage key or an error message.
        components.user = nil
        components.password = nil
        // RFC 3986 §6.2.3: the scheme's default port is the same as none.
        if components.port == Self.defaultPort(for: scheme) {
            components.port = nil
        }
        components.query = nil
        components.fragment = nil

        // RFC 3986 §6.2.2.1, §6.2.2.2, §6.2.2.3 (dot segments, so that
        // `/mcp/../admin` is `/admin` and no resource `/mcp` covers it);
        // then MCP 2025-11-25 "Canonical Server URI": the form without a
        // trailing slash. Every trailing slash goes, so that the canonical
        // form of a canonical URI is itself.
        var path = Self.removingDotSegments(
            from: Self.normalizingPercentEncodings(in: components.percentEncodedPath))
        while path.hasSuffix("/") {
            path.removeLast()
        }
        components.percentEncodedPath = path

        guard let url = components.url else {
            throw OAuthAuthorizationError.makeInvalidResourceURI("Failed to normalize resource URI")
        }

        return url
    }

    /// `path` with the hex digits of each percent-encoding in uppercase, and the
    /// percent-encodings of unreserved characters decoded (RFC 3986 §6.2.2.1,
    /// §6.2.2.2). A `%` without two hex digits after it is kept as is.
    static func normalizingPercentEncodings(in path: String) -> String {
        guard path.contains("%") else { return path }
        var bytes = Array(path.utf8)[...]
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        while let byte = bytes.popFirst() {
            guard byte == UInt8(ascii: "%"), bytes.count >= 2,
                let high = Self.hexValue(bytes[bytes.startIndex]),
                let low = Self.hexValue(bytes[bytes.startIndex + 1])
            else {
                result.append(byte)
                continue
            }
            bytes.removeFirst(2)
            let decoded = high << 4 | low
            if Self.isUnreserved(decoded) {
                result.append(decoded)
            } else {
                let digits = Array("0123456789ABCDEF".utf8)
                result += [UInt8(ascii: "%"), digits[Int(high)], digits[Int(low)]]
            }
        }
        return String(decoding: result, as: UTF8.self)
    }

    /// `path` without `.` and `..` segments, as RFC 3986 §5.2.4 removes them.
    static func removingDotSegments(from path: String) -> String {
        guard path.contains(".") else { return path }
        var input = Substring(path)
        var output: [Substring] = []
        while !input.isEmpty {
            if input.hasPrefix("../") {
                input = input.dropFirst(3)
            } else if input.hasPrefix("./") {
                input = input.dropFirst(2)
            } else if input.hasPrefix("/./") {
                input = input.dropFirst(2)
            } else if input == "/." {
                input = "/"
            } else if input.hasPrefix("/../") {
                input = input.dropFirst(3)
                _ = output.popLast()
            } else if input == "/.." {
                input = "/"
                _ = output.popLast()
            } else if input == "." || input == ".." {
                input = ""
            } else {
                // The first segment, with its leading `/`, up to the next `/`.
                let start = input.hasPrefix("/") ? input.index(after: input.startIndex) : input.startIndex
                let end = input[start...].firstIndex(of: "/") ?? input.endIndex
                output.append(input[..<end])
                input = input[end...]
            }
        }
        return output.joined()
    }

    /// `string` with only its ASCII letters lowercased.
    static func asciiLowercased(_ string: String) -> String {
        String(
            decoding: string.utf8.map { (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) ? $0 + 32 : $0 },
            as: UTF8.self)
    }

    /// The value of an ASCII hex digit, or `nil` for another byte.
    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        default: nil
        }
    }

    /// Whether `byte` is an unreserved character: ALPHA, DIGIT, `-`, `.`, `_`
    /// or `~` (RFC 3986 §2.3).
    private static func isUnreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"),
            UInt8(ascii: "~"):
            true
        default:
            false
        }
    }

    /// Returns the endpoint's scheme, host, and port without a path.
    ///
    /// - Parameter endpoint: The MCP endpoint URL.
    /// - Returns: The fallback authorization server issuer URL.
    /// - Throws: ``OAuthAuthorizationError/invalidResourceURI`` if `endpoint` is neither
    ///   HTTPS nor loopback HTTP, or cannot be normalized into a URL.
    public func authorizationServerFallbackIssuer(from endpoint: URL) throws -> URL {
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
            let scheme = components.scheme?.lowercased(),
            let host = components.host?.lowercased(),
            Self.isSecureOAuthScheme(scheme: scheme, host: host)
        else {
            throw OAuthAuthorizationError.makeInvalidResourceURI(
                "Resource URI must use https or loopback http"
            )
        }

        components.scheme = scheme
        components.host = host
        // User information is a credential, not part of an issuer.
        components.user = nil
        components.password = nil
        components.path = ""
        components.query = nil
        components.fragment = nil

        guard let url = components.url else {
            throw OAuthAuthorizationError.makeInvalidResourceURI("Failed to derive issuer URI")
        }
        return url
    }

    /// Returns whether `resource` covers `endpoint` by origin and path prefix.
    ///
    /// Compares scheme, host, and port (with the scheme's default port), then
    /// requires the endpoint path to equal the resource path or lie under it.
    /// The paths are compared percent-encoded, so `%2F` is not a `/`: `/a%2Fb`
    /// doesn't cover `/a/b/mcp`. Trailing slashes are ignored, and a resource
    /// without a path matches every endpoint on its origin. Pass canonical URIs
    /// (``canonicalResourceURI(from:)``), whose dot segments are removed.
    ///
    /// - Parameters:
    ///   - resource: The canonical resource URI from Protected Resource Metadata.
    ///   - endpoint: The canonical endpoint URI being requested.
    /// - Returns: `true` if `endpoint` shares `resource`'s origin and falls within its path prefix.
    public func protectedResourceMatches(resource: URL, endpoint: URL) -> Bool {
        guard let resourceComponents = URLComponents(
            url: resource,
            resolvingAgainstBaseURL: false
        ),
            let endpointComponents = URLComponents(
                url: endpoint,
                resolvingAgainstBaseURL: false
            )
        else {
            return false
        }

        guard let resourceScheme = resourceComponents.scheme?.lowercased(), !resourceScheme.isEmpty,
            let endpointScheme = endpointComponents.scheme?.lowercased(), !endpointScheme.isEmpty,
            let resourceHost = resourceComponents.encodedHost.map(Self.asciiLowercased), !resourceHost.isEmpty,
            let endpointHost = endpointComponents.encodedHost.map(Self.asciiLowercased), !endpointHost.isEmpty
        else {
            return false
        }
        let resourcePort = resourceComponents.port ?? Self.defaultPort(for: resourceScheme)
        let endpointPort = endpointComponents.port ?? Self.defaultPort(for: endpointScheme)

        guard resourceScheme == endpointScheme,
            resourceHost == endpointHost,
            resourcePort == endpointPort
        else {
            return false
        }

        let resourcePath = Self.normalizedResourcePath(resourceComponents.percentEncodedPath)
        let endpointPath = Self.normalizedResourcePath(endpointComponents.percentEncodedPath)
        if resourcePath.isEmpty {
            return true
        }
        if endpointPath == resourcePath {
            return true
        }
        return endpointPath.hasPrefix(resourcePath + "/")
    }

    /// Whether `lhs` and `rhs` have the same origin (RFC 6454 §4): the same
    /// scheme, host and port, compared as ``canonicalResourceURI(from:)``
    /// writes them (lowercase, a default port written or not). `http` and
    /// `https` on one host are two origins.
    static func haveSameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let lhs = URLComponents(url: lhs, resolvingAgainstBaseURL: false),
            let rhs = URLComponents(url: rhs, resolvingAgainstBaseURL: false)
        else { return false }
        let lhsScheme = lhs.scheme?.lowercased()
        let rhsScheme = rhs.scheme?.lowercased()
        guard let lhsScheme, lhsScheme == rhsScheme,
            let lhsHost = lhs.encodedHost.map(asciiLowercased), !lhsHost.isEmpty,
            lhsHost == rhs.encodedHost.map(asciiLowercased)
        else { return false }
        return (lhs.port ?? defaultPort(for: lhsScheme)) == (rhs.port ?? defaultPort(for: rhsScheme))
    }

    /// `encodedPath` with its percent-encodings normalized, dot segments
    /// collapsed, and without trailing slashes; a root path is empty.
    private static func normalizedResourcePath(_ encodedPath: String) -> String {
        var path = removingDotSegments(from: normalizingPercentEncodings(in: encodedPath))
        while path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    static func defaultPort(for scheme: String?) -> Int? {
        switch scheme?.lowercased() {
        case OAuthURLScheme.http:
            return OAuthDefaultPort.http
        case OAuthURLScheme.https:
            return OAuthDefaultPort.https
        default:
            return nil
        }
    }

    static func isSecureOAuthScheme(scheme: String, host: String) -> Bool {
        guard !host.isEmpty else { return false }
        if scheme == OAuthURLScheme.https {
            return true
        }
        if scheme == OAuthURLScheme.http {
            return OAuthLoopbackHost.isLoopback(host)
        }
        return false
    }
}

