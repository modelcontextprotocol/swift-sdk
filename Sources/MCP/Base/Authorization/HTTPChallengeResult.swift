import Foundation

/// How ``HTTPClientTransport`` answers an authorization challenge: the result of
/// ``HTTPClientAuthorizer/handleChallenge(_:session:)``.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization#step-up-authorization-flow
/// - SeeAlso: https://www.rfc-editor.org/rfc/rfc9449.html#section-8
/// - SeeAlso: https://www.rfc-editor.org/rfc/rfc9449.html#section-9
public struct HTTPChallengeResult: Hashable, Sendable {
    /// Whether to send the challenged request again, with the authorizer's new headers.
    public let shouldRetry: Bool

    /// Whether the retry only answers a resource server's DPoP `use_dpop_nonce`
    /// challenge with the nonce it sent, keeping the token (RFC 9449 §9).
    ///
    /// ``HTTPClientTransport`` allows one such retry per request without
    /// counting it against ``HTTPClientAuthorizer/maximumAuthorizationAttempts``;
    /// a second one fails the request. The transport ignores this value when
    /// ``shouldRetry`` is `false`.
    public let isDPoPNonceRetry: Bool

    /// Creates a challenge result.
    ///
    /// When `shouldRetry` is `false`, ``isDPoPNonceRetry`` is set to `false`.
    ///
    /// - Parameters:
    ///   - shouldRetry: Whether to send the challenged request again.
    ///   - isDPoPNonceRetry: Whether the retry only answers a DPoP nonce challenge.
    public init(shouldRetry: Bool, isDPoPNonceRetry: Bool = false) {
        self.shouldRetry = shouldRetry
        self.isDPoPNonceRetry = shouldRetry && isDPoPNonceRetry
    }

    /// A result that sends the request again, because the authorizer has a token for it.
    public static let retry = HTTPChallengeResult(shouldRetry: true)

    /// A result that sends the request again with the resource server's DPoP
    /// nonce, keeping the token (RFC 9449 §9).
    ///
    /// The transport allows one such retry per request, not counted against
    /// ``HTTPClientAuthorizer/maximumAuthorizationAttempts``.
    public static let retryWithDPoPNonce = HTTPChallengeResult(shouldRetry: true, isDPoPNonceRetry: true)

    /// A result that doesn't send the request again: the request fails with the
    /// challenge's ``HTTPStatusError``.
    public static let unhandled = HTTPChallengeResult(shouldRetry: false)
}
