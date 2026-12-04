import Foundation
import Synchronization

// MARK: - Token Storage Protocol

/// Keeps the OAuth access tokens of ``OAuthAuthorizer``, one per protected resource.
///
/// ``OAuthAuthorizer`` stores each token under the canonical URI of the resource it
/// requested the token for, the value it sends as the `resource` parameter
/// (RFC 8707 §2): the configured ``OAuthConfiguration/EndpointOverrides/resource``,
/// else the `resource` of the server's protected resource metadata when it covers
/// the endpoint, else the endpoint itself, each canonicalized by
/// ``OAuthMetadataDiscovering/canonicalResourceURI(from:)``. So one storage can serve
/// authorizers for several servers, and a token is loaded only for the resource it
/// was issued for. Compare keys with `==`; they are already canonical. With
/// ``DefaultOAuthMetadataDiscovery``, a key has a lowercase scheme and host, no user
/// information, no default port, no query, fragment, dot segments or trailing `/`,
/// and percent-encodings in uppercase: `https://mcp.example.com/mcp`, also for an endpoint
/// `https://MCP.example.com:443/mcp/`, while `https://mcp.example.com:8443/mcp` is
/// another key.
///
/// The key can change once the authorizer has read the server's protected
/// resource metadata, for example from `https://mcp.example.com/mcp` to
/// `https://mcp.example.com`. The authorizer looks the token up again under the
/// new key before it starts a sign-in, and uses it when an authorization server
/// that the metadata lists issued it. It clears the token under the old key,
/// after trying its refresh token when the new key has none. For a store that
/// keeps tokens across launches, set ``OAuthConfiguration/EndpointOverrides/resource``
/// to the server's resource, so the first request after a launch finds its token.
///
/// The key follows the URL of each request. When the configuration or the metadata
/// names a resource, a URL that resource covers uses its key, and after discovery a
/// URL it doesn't cover fails with
/// ``OAuthAuthorizationError/protectedResourceMismatch``. When
/// nothing names one, the resource is the MCP endpoint the authorizer serves, and
/// every URL on the endpoint's origin, such as one a `requestModifier` gives another
/// path, uses the endpoint's key; after discovery a URL on another origin fails with
/// the same error. Before discovery, a request to another server's URL uses that
/// server's key. Two endpoints whose metadata names the same `resource` share one
/// token, since the token was issued for that resource (RFC 8707 §2).
///
/// A stored token carries its refresh token. Keep it where your platform keeps
/// secrets, such as the Keychain (`kSecClassGenericPassword`, with
/// `resource.absoluteString` as the account and an explicit `kSecAttrAccessible`),
/// never in `UserDefaults` or a plain file. With DPoP, persist the signing key with
/// the tokens (see ``OAuthConfiguration/DPoP``).
///
/// An authorizer calls the storage from several tasks at once, for every request.
/// It writes one token at a time, but loads concurrently with its writes. Two
/// authorizers that share a store and a resource don't coordinate their writes;
/// use one authorizer per server. Don't block the calling thread: run a
/// synchronous store, such as `SecItemCopyMatching`, off the cooperative pool.
/// Don't call the authorizer or its transport from the storage: the authorizer
/// may be waiting for the storage.
///
/// Throw when the store fails, for example when the Keychain is locked: the
/// request that needed the token fails with the error. Finish a
/// ``save(_:for:)`` even when the calling task is cancelled: the authorization
/// server may already have replaced the refresh token it supersedes, so a token
/// that isn't saved can cost the user another sign-in.
///
/// The default ``InMemoryOAuthTokenStorage`` loses its tokens when the process exits.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#token-handling
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#resource-parameter-implementation
public protocol OAuthTokenStorage: Sendable {
    /// Returns the token stored for `resource`, or `nil` when there is none.
    ///
    /// - Parameter resource: The canonical resource URI the token was requested for.
    /// - Returns: The stored token, with its refresh token.
    /// - Throws: An error of the underlying store.
    func load(for resource: URL) async throws -> OAuthAccessToken?

    /// Stores `token` for `resource`, replacing any token stored for it.
    ///
    /// - Parameters:
    ///   - token: The token to store, with its refresh token.
    ///   - resource: The canonical resource URI the token was requested for.
    /// - Throws: An error of the underlying store.
    func save(_ token: OAuthAccessToken, for resource: URL) async throws

    /// Removes the token stored for `resource`, if any. Tokens of other resources stay.
    ///
    /// - Parameter resource: The canonical resource URI whose token to remove.
    /// - Throws: An error of the underlying store; removing a missing token is not one.
    func clear(for resource: URL) async throws
}

// MARK: - In-Memory Implementation

/// An ``OAuthTokenStorage`` that keeps tokens in memory, one per resource.
///
/// The tokens are lost when the process exits. Its methods are synchronous and
/// never throw; they can be called from several tasks at once.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#token-handling
public final class InMemoryOAuthTokenStorage: OAuthTokenStorage {
    private let tokens = Mutex<[URL: OAuthAccessToken]>([:])

    /// Creates an empty storage.
    public init() {}

    /// Returns the token stored for `resource`, if any.
    ///
    /// - Parameter resource: The canonical resource URI the token was requested for.
    /// - Returns: The stored token, or `nil`.
    public func load(for resource: URL) -> OAuthAccessToken? {
        tokens.withLock { $0[resource] }
    }

    /// Stores `token` for `resource`, replacing any token stored for it.
    ///
    /// - Parameters:
    ///   - token: The token to store.
    ///   - resource: The canonical resource URI the token was requested for.
    public func save(_ token: OAuthAccessToken, for resource: URL) {
        tokens.withLock { $0[resource] = token }
    }

    /// Removes the token stored for `resource`, if any.
    ///
    /// - Parameter resource: The canonical resource URI whose token to remove.
    public func clear(for resource: URL) {
        tokens.withLock { _ = $0.removeValue(forKey: resource) }
    }
}

/// Replaced by ``OAuthTokenStorage``.
@available(
    *, unavailable, renamed: "OAuthTokenStorage",
    message: "OAuthTokenStorage is not class-bound and keys tokens by canonical resource URL with async throws load(for:), save(_:for:), and clear(for:)"
)
public protocol TokenStorage: AnyObject, Sendable {}

/// Replaced by ``InMemoryOAuthTokenStorage``.
@available(*, unavailable, renamed: "InMemoryOAuthTokenStorage")
public typealias InMemoryTokenStorage = InMemoryOAuthTokenStorage
