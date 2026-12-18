import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

import Crypto
import Synchronization

/// A P-256 key that signs OAuth proofs and client assertions (ES256).
///
/// `P256.Signing.PrivateKey` conforms, and on Apple platforms so does
/// `SecureEnclave.P256.Signing.PrivateKey`. Conform another type to sign with
/// a key held elsewhere, such as a hardware security module.
///
/// Used by ``OAuthConfiguration/DPoP`` to sign DPoP proofs (RFC 9449 §4, §5, §8) and by
/// ``OAuthConfiguration/TokenEndpointAuthentication/privateKeyJWT(clientID:key:lifetime:)``
/// to sign `private_key_jwt` client assertions (RFC 7523 §3).
///
/// With DPoP enabled, the SDK signs once for every MCP request and every token
/// request, and the request waits for the signature. A key behind a network call
/// delays every request; prefer one that signs locally, such as one in the Secure
/// Enclave.
///
/// - SeeAlso: [RFC 9449 §4](https://www.rfc-editor.org/rfc/rfc9449.html#section-4)
/// - SeeAlso: [RFC 7523 §3](https://www.rfc-editor.org/rfc/rfc7523.html#section-3)
public protocol OAuthSigningKey: Sendable {
    /// The public key, published in each DPoP proof's `jwk` header.
    var publicKey: P256.Signing.PublicKey { get }

    /// Returns an ECDSA signature of `data` with SHA-256.
    ///
    /// - Parameter data: The JWS signing input of a proof or client assertion.
    /// - Returns: The signature.
    /// - Throws: An error of the key, which fails the request.
    func signature(for data: Data) async throws -> P256.Signing.ECDSASignature
}

extension P256.Signing.PrivateKey: OAuthSigningKey {}

/// Per-signer execution queue for offloading `SecureEnclave.P256.Signing.PrivateKey`
/// operations off Swift's cooperative thread pool so one stalled key cannot
/// head-of-line block unrelated connections or keys.
struct SecureEnclaveSigningQueue: Sendable {
    #if canImport(CryptoKit)
        let dispatchQueue: DispatchQueue?
    #endif

    init(for key: any OAuthSigningKey, label: String) {
        #if canImport(CryptoKit)
            self.dispatchQueue =
                key is any OffCooperativePoolSigningKey
                ? SecureEnclaveSigning.makeQueue(label: label)
                : nil
        #endif
    }
}

extension OAuthSigningKey {
    /// Signs `data`, offloading `SecureEnclave.P256.Signing.PrivateKey` onto
    /// `SecureEnclaveSigning` so `secd`/LocalAuthentication IPC cannot block
    /// Swift's cooperative thread pool.
    func signOffCooperativePoolIfNeeded(
        _ data: Data,
        queue: SecureEnclaveSigningQueue? = nil
    ) async throws -> P256.Signing.ECDSASignature {
        #if canImport(CryptoKit)
            if let offPoolKey = self as? any OffCooperativePoolSigningKey {
                return try await SecureEnclaveSigning.sign(
                    data,
                    on: queue?.dispatchQueue ?? SecureEnclaveSigning.queue
                ) { input in
                    try offPoolKey.signatureOffCooperativePool(for: input)
                }
            }
        #endif
        return try await signature(for: data)
    }
}

#if canImport(CryptoKit)
    import CryptoKit
    import Dispatch

    /// Internal protocol for signing keys whose synchronous `signature(for:)`
    /// call can block the calling thread (such as `SecureEnclave.P256.Signing.PrivateKey`)
    /// and must run off Swift's cooperative thread pool.
    protocol OffCooperativePoolSigningKey: OAuthSigningKey {
        func signatureOffCooperativePool(for data: Data) throws -> P256.Signing.ECDSASignature
    }

    /// Runs synchronous Secure Enclave signing on a dedicated non-cooperative
    /// queue so `secd`/LocalAuthentication IPC cannot block Swift's cooperative
    /// thread pool.
    enum SecureEnclaveSigning {
        static func makeQueue(label: String = "com.modelcontextprotocol.mcp.secure-enclave") -> DispatchQueue {
            DispatchQueue(label: label, qos: .userInitiated)
        }

        /// Fallback serial queue when callers do not supply a per-signer queue.
        static let queue = makeQueue()

        private enum State {
            case idle
            case waiting(CheckedContinuation<P256.Signing.ECDSASignature, any Error>)
            case running(CheckedContinuation<P256.Signing.ECDSASignature, any Error>)
            case cancelled
            case completed
        }

        static func sign(
            _ data: Data,
            on queue: DispatchQueue = SecureEnclaveSigning.queue,
            onEnqueued: (@Sendable () -> Void)? = nil,
            using operation: @escaping @Sendable (Data) throws -> P256.Signing.ECDSASignature
        ) async throws -> P256.Signing.ECDSASignature {
            try Task.checkCancellation()
            let state = Mutex<State>(.idle)
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let shouldDispatch = state.withLock { current -> Bool in
                        switch current {
                        case .idle:
                            current = .waiting(continuation)
                            return true
                        case .cancelled:
                            current = .completed
                            return false
                        case .waiting, .running, .completed:
                            return false
                        }
                    }
                    guard shouldDispatch else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    queue.async {
                        let shouldRun = state.withLock { current -> Bool in
                            guard case .waiting(let cont) = current else { return false }
                            current = .running(cont)
                            return true
                        }
                        guard shouldRun else { return }
                        let result = Result { try operation(data) }
                        let continuationToResume = state.withLock {
                            current -> CheckedContinuation<P256.Signing.ECDSASignature, any Error>? in
                            guard case .running(let cont) = current else { return nil }
                            current = .completed
                            return cont
                        }
                        continuationToResume?.resume(with: result)
                    }
                    onEnqueued?()
                }
            } onCancel: {
                let continuationToCancel = state.withLock {
                    current -> CheckedContinuation<P256.Signing.ECDSASignature, any Error>? in
                    switch current {
                    case .idle:
                        current = .cancelled
                        return nil
                    case .waiting(let cont), .running(let cont):
                        current = .completed
                        return cont
                    case .cancelled, .completed:
                        return nil
                    }
                }
                continuationToCancel?.resume(throwing: CancellationError())
            }
        }
    }

    extension SecureEnclave.P256.Signing.PrivateKey: OAuthSigningKey {}

    extension SecureEnclave.P256.Signing.PrivateKey: OffCooperativePoolSigningKey {
        func signatureOffCooperativePool(for data: Data) throws -> P256.Signing.ECDSASignature {
            try signature(for: data)
        }
    }
#endif

extension OAuthConfiguration {
    /// Sender-constrained access tokens with DPoP (RFC 9449 §4, §5, §8; SEP-1932).
    ///
    /// With DPoP set, ``OAuthAuthorizer`` signs a proof with the key for
    /// every token request and every MCP request. The authorization server
    /// binds the tokens it issues to the key, and the client presents them
    /// with `Authorization: DPoP`. An authorization server that does not
    /// support DPoP answers with a Bearer token, which is then used as one.
    ///
    /// Only ES256 is supported. Tokens are bound to the key: a token in
    /// ``OAuthTokenStorage`` bound to another key is discarded, so persist the key
    /// together with the tokens.
    ///
    /// - SeeAlso: [RFC 9449 §4](https://www.rfc-editor.org/rfc/rfc9449.html#section-4)
    /// - SeeAlso: [RFC 9449 §5](https://www.rfc-editor.org/rfc/rfc9449.html#section-5)
    /// - SeeAlso: [RFC 9449 §8](https://www.rfc-editor.org/rfc/rfc9449.html#section-8)
    public struct DPoP: Sendable {
        let key: any OAuthSigningKey

        /// Creates a DPoP configuration that signs with `key`.
        ///
        /// - Parameter key: The signing key, for example a `P256.Signing.PrivateKey` or
        ///   `SecureEnclave.P256.Signing.PrivateKey`.
        public init(key: some OAuthSigningKey) {
            self.key = key
        }

        /// Returns a DPoP configuration with a new software key that lives as long as the configuration.
        ///
        /// - Returns: An ``OAuthConfiguration/DPoP`` configuration backed by a freshly generated P-256 private key.
        public static func ephemeral() -> DPoP {
            DPoP(key: P256.Signing.PrivateKey())
        }

        /// The RFC 7638 JWK thumbprint of the public key (the `jkt` that
        /// DPoP-bound tokens carry).
        public var keyThumbprint: String {
            DPoPProofSigner.thumbprint(of: key.publicKey)
        }
    }
}

extension OAuthConfiguration.DPoP: CustomStringConvertible, CustomDebugStringConvertible {
    /// A redacted summary naming only ``keyThumbprint`` without exposing the private signing key.
    public var description: String {
        "DPoP(keyThumbprint: \(keyThumbprint))"
    }

    /// The same redacted summary as ``description``.
    public var debugDescription: String { description }
}

extension OAuthConfiguration.DPoP: CustomReflectable {
    /// A mirror with the same redactions as ``description``, for `dump(_:)` and debuggers.
    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "keyThumbprint": keyThumbprint
            ],
            displayStyle: .struct)
    }
}

/// Signs DPoP proofs (RFC 9449 §4) and remembers server nonces (§8, §9).
///
/// Nonces are kept per origin, separately for authorization servers and
/// resource servers.
final class DPoPProofSigner: Sendable {
    enum ServerKind: String {
        case authorizationServer = "as"
        case resourceServer = "rs"
    }

    static let algorithm = "ES256"
    static let proofType = "dpop+jwt"

    private let key: any OAuthSigningKey
    let signingQueue: SecureEnclaveSigningQueue
    private let jwk: [String: String]
    let thumbprint: String

    /// The last nonce of each server, keyed by `nonceKey(_:_:)`.
    private let nonces = Mutex<[String: String]>([:])

    init(configuration: OAuthConfiguration.DPoP) {
        key = configuration.key
        signingQueue = SecureEnclaveSigningQueue(
            for: configuration.key,
            label: "com.modelcontextprotocol.mcp.secure-enclave.dpop"
        )
        jwk = Self.jwk(of: configuration.key.publicKey)
        thumbprint = Self.thumbprint(of: configuration.key.publicKey)
    }

    /// A compact JWS proof for one HTTP request.
    ///
    /// - Parameters:
    ///   - method: The HTTP method (`htm`).
    ///   - url: The request URL; `htu` drops its query and fragment.
    ///   - accessToken: The token the request presents (`ath`), if any.
    ///   - server: Which nonce to include.
    ///   - now: The `iat` claim.
    /// - Throws: An error of the key, `invalidResourceURI` for a URL
    ///   without a target URI, or `EncodingError.invalidValue` for a `now`
    ///   that has no NumericDate.
    func proof(
        method: String,
        url: URL,
        accessToken: String?,
        server: ServerKind,
        now: Date = Date()
    ) async throws -> String {
        // NumericDate (RFC 7519 §2) as Int64: `Int` is 32 bits on watchOS.
        let issuedAt = try now.jwtNumericDate()
        let header: [String: Any] = [
            JWTClaimName.type: Self.proofType,
            JWTClaimName.algorithm: Self.algorithm,
            "jwk": jwk,
        ]
        var claims: [String: Any] = [
            JWTClaimName.jwtID: Self.randomIdentifier(),
            "htm": method.uppercased(),
            "htu": try Self.targetURI(url),
            JWTClaimName.issuedAt: issuedAt,
        ]
        if let accessToken {
            claims["ath"] = Data(SHA256.hash(data: Data(accessToken.utf8))).base64URLEncodedString()
        }
        if let nonce = nonce(for: url, server: server) {
            claims["nonce"] = nonce
        }
        let headerData = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        let claimsData = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
        let signingInput =
            "\(headerData.base64URLEncodedString()).\(claimsData.base64URLEncodedString())"
        let signature = try await key.signOffCooperativePoolIfNeeded(
            Data(signingInput.utf8),
            queue: signingQueue
        ).rawRepresentation
        return "\(signingInput).\(signature.base64URLEncodedString())"
    }

    func nonce(for url: URL, server: ServerKind) -> String? {
        guard let key = Self.nonceKey(url, server) else { return nil }
        return nonces.withLock { $0[key] }
    }

    func setNonce(_ nonce: String, for url: URL, server: ServerKind) {
        guard let key = Self.nonceKey(url, server) else { return }
        nonces.withLock { $0[key] = nonce }
    }

    /// Records the `DPoP-Nonce` response header, if present. Returns the nonce.
    @discardableResult
    func recordNonce(from headers: [String: String], for url: URL, server: ServerKind) -> String? {
        guard
            let nonce = headers.first(where: {
                $0.key.caseInsensitiveCompare(HTTPHeaderName.dpopNonce) == .orderedSame
            })?.value.trimmingCharacters(in: .whitespaces),
            !nonce.isEmpty
        else { return nil }
        setNonce(nonce, for: url, server: server)
        return nonce
    }

    // MARK: - Helpers

    /// `htu`: the URL without user information, query and fragment
    /// (RFC 9449 §4.2).
    static func targetURI(_ url: URL) throws -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw OAuthAuthorizationError.makeInvalidResourceURI("no DPoP target URI")
        }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        guard let target = components.url?.absoluteString else {
            throw OAuthAuthorizationError.makeInvalidResourceURI("no DPoP target URI")
        }
        return target
    }

    static func jwk(of key: P256.Signing.PublicKey) -> [String: String] {
        let raw = key.rawRepresentation
        return [
            "kty": "EC",
            "crv": "P-256",
            "x": raw.prefix(32).base64URLEncodedString(),
            "y": raw.suffix(32).base64URLEncodedString(),
        ]
    }

    /// RFC 7638: SHA-256 over the required members in lexicographic order.
    static func thumbprint(of key: P256.Signing.PublicKey) -> String {
        let jwk = jwk(of: key)
        let canonical =
            #"{"crv":"P-256","kty":"EC","x":"\#(jwk["x"]!)","y":"\#(jwk["y"]!)"}"#
        return Data(SHA256.hash(data: Data(canonical.utf8))).base64URLEncodedString()
    }

    private static func nonceKey(_ url: URL, _ server: ServerKind) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let scheme = components.scheme?.lowercased(), !scheme.isEmpty,
            let host = components.encodedHost.map(DefaultOAuthMetadataDiscovery.asciiLowercased), !host.isEmpty
        else { return nil }
        let defaultPort = DefaultOAuthMetadataDiscovery.defaultPort(for: scheme)
        let port = components.port.flatMap { $0 == defaultPort ? nil : ":\($0)" } ?? ""
        return "\(server.rawValue)|\(scheme)://\(host)\(port)"
    }

    private static func randomIdentifier() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes).base64URLEncodedString()
    }
}
