# OAuth client

## Context

MCP authorization uses OAuth 2.1 between an MCP client and the authorization server (AS) that
protects an MCP server. The client discovers the AS from Protected Resource Metadata (PRM,
RFC 9728) and AS metadata (RFC 8414 or OpenID Connect discovery), registers if needed (dynamic
client registration, RFC 7591, or a Client ID Metadata Document, CIMD), obtains a token with PKCE
(RFC 7636) and a resource indicator (RFC 8707), and retries the request.

The SDK implements the client side in `Sources/MCP/Base/Authorization/`. On the server side it
provides HTTP validators: `ProtectedResourceMetadataResponder` serves PRM and
`BearerTokenValidator` checks tokens with an `async` application closure, which may call an
introspection endpoint (RFC 7662).

1.0.0 adds issuer checks (RFC 8414 §3.3, RFC 9207, SEP-2468),
`application_type` (SEP-837), authorization server migration (SEP-2352) and the 2025-03-26
fallback endpoints.

## Goals

- Authorization is opt-in and does not change unauthenticated code paths.
- `HTTPClientTransport` knows only a small protocol; the OAuth logic is replaceable.
- Every network step is a component that tests can replace.
- Reject metadata and responses from a server other than the one discovered (mix-up defense).
- Follow a resource that moves to another AS without a restart.

## Design

### Layers

```swift
public protocol HTTPClientAuthorizer: Sendable {
    var maximumAuthorizationAttempts: Int { get }
    func prepare(for endpoint: URL, session: URLSession) async throws  // default: nothing
    func authorizationHeaders(for url: URL, method: String) async throws -> [String: String]
    func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
        -> HTTPChallengeResult
    func didReceiveResponse(headers: [String: String], for url: URL) async  // default: nothing
}
```

A class, a struct or an actor can conform; an actor declares `maximumAuthorizationAttempts`
`nonisolated`. For each POST and each GET of an SSE stream (the standalone stream and the
resumption of a POST's stream), `HTTPClientTransport(endpoint:authorizer:)` first requires its
endpoint to be `https`, or `http` on a loopback host, without a fragment, and fails the request
with `MCPError.transportError(insecureEndpoint)` (`invalidResourceURI` for a fragment)
before it calls the authorizer: the transport runs the check itself, so an authorizer that
implements `prepare` can't skip it. Then it calls `prepare` (the default does nothing), builds
the request, runs the `requestModifier` (`@Sendable (inout URLRequest) async throws -> Void`),
checks the request's final URL in the same way (the token goes where the request goes, so a
modifier that points it at cleartext `http` gets no token and nothing is sent), and sets the
headers from `authorizationHeaders` for the final URL and
method (DPoP proofs sign both). The modifier and the authorizer may suspend, and the transport is
an actor, so other requests run meanwhile: after the awaits it checks that it is still
connected and sets `Mcp-Session-Id` again from the current state, so a session another response
replaced or a 404 dropped is not sent (the DPoP proof signs only `htm` and `htu`, RFC 9449 §4.2).
On the GET path the awaits run outside the actor, which is held only to build and finish the
request. The transport passes the headers of every response, with the request URL, to
`didReceiveResponse`. On 401 or 403 it calls `handleChallenge` with an
`HTTPAuthorizationChallenge` (status, headers, endpoint, JSON-RPC method, the `Authorization`
header the request carried; its description names no header value) and retries while the
result's `shouldRetry` is `true` and fewer than `maximumAuthorizationAttempts` attempts were made; a
retry the result marks `isDPoPNonceRetry` (`.retryWithDPoPNonce`, a `use_dpop_nonce` challenge)
does not count, and a second one fails the request. The authorizer classifies the challenge, not
the transport. An error from `prepare`, the `requestModifier`, `authorizationHeaders` or
`handleChallenge` fails the request as `MCPError.transportError(error)`, except a
`CancellationError`, which is thrown as is, and a 401 or 403 that is not retried fails it as
`transportError(HTTPStatusError)`. `prepare`, the `requestModifier` and `authorizationHeaders`
of a POST count as authorization time, which `Client` does not count against the discovery
timeout: a modifier that reads a Keychain item behind Face ID waits for the user as an authorizer
does.

`OAuthAuthorizer` is the built-in implementation, configured with `OAuthConfiguration`:

| Setting | Default |
|---|---|
| `grantType` | set by the factory: `.clientCredentials(...)`, `.authorizationCode(...)`, `.jwtBearer(...)` |
| `authentication` | `.clientSecretBasic`, `.clientSecretPost`, `.publicClient(clientID:)`, `.dynamicRegistration`, `.unauthenticated`, `.clientIDMetadataDocument(_:)`, `.privateKeyJWT` |
| `authorizationLimits` | 3 authorization attempts, 2 scope step-ups |
| `endpointOverrides` | `.discovered`; PRM URL, AS issuer, token endpoint, resource |
| `authorizationRedirectURI` | none (`URL?`); required by `.authorizationCode(...)` |
| `clientName`, `applicationType` | `"mcp-swift-sdk"`, inferred |
| `accessTokenProvider` | none; supplies an external token after discovery |
| `assertionProvider` | none; the JWT of the `.jwtBearer` grant |
| `dpop` | none (Bearer); `DPoP.ephemeral()` or `DPoP(key:)` (any `OAuthSigningKey`, e.g. `P256.Signing.PrivateKey` or Secure Enclave) binds tokens to a P-256 key |
| `authorizationDelegate` | none; presents the authorization URL |
| `proactiveRefreshWindow` | `.seconds(60)` |

### Components

| Component | Visibility | Default |
|---|---|---|
| `OAuthTokenStorage` | public | `InMemoryOAuthTokenStorage` (Apple apps can opt into `KeychainOAuthTokenStorage`) |
| `OAuthScopeSelecting` | public | `DefaultOAuthScopeSelector` |
| `OAuthMetadataDiscovering` | public | `DefaultOAuthMetadataDiscovery` (well-known URLs, canonical resource URI, resource matching) |
| `WWWAuthenticateParsing` | internal | `WWWAuthenticateParser` |
| `OAuthURLValidating` | internal | `OAuthURLPolicy` (HTTPS or loopback, private IP checks, redirect URI) |
| `OAuthDiscoveryFetching` | internal | `OAuthDiscoveryClient` |
| `OAuthTokenRequesting` | internal | `OAuthTokenEndpointClient` |
| `OAuthClientRegistering` | internal | `OAuthClientRegistrar` |
| `OAuthAuthorizationCodeFlowing` | internal | `AuthorizationCodeFlow` |

The public convenience initializer takes the public components. The internal initializer takes
all of them; tests use it. Every component protocol refines `Sendable`. Custom
`HTTPClientAuthorizer` implementations read parsed `WWW-Authenticate` challenges through
`HTTPAuthorizationChallenge.bearerChallenge` and `HTTPAuthorizationChallenge.dpopChallenge`.

`OAuthAuthorizer` is a `final class`, checked `Sendable`: its mutable state is one `Mutex<State>`,
and each access takes the lock once (a read-modify-write, such as counting a step-up attempt,
takes it once for both). No lock is held across an `await`, and no `withLock` body calls the
storage or the network. The transport runs each POST in its own task, so calls overlap. Two
`AsyncGate`s order the async work: `gate` runs challenges and proactive renewals one at a time,
and `TokenStore.writes` runs storage writes one at a time. A body holding `gate` may wait for
`writes`, never the reverse, and a `writes` body calls only the storage, so they can't deadlock.
`authorizationHeaders` doesn't wait for `gate`, which can hold an interactive sign-in for
minutes. One authorizer serves one MCP server.

### Token storage

`OAuthTokenStorage` is `Sendable` and `async throws`, and keyed by resource:
`load(for:)`, `save(_:for:)`, `clear(for:)`. The key is the canonical URI the authorizer sends as
the RFC 8707 `resource`: `endpointOverrides.resource`, else the PRM `resource` when it matches the
endpoint, else the canonical endpoint (`canonicalResource(for:)`). The canonical form follows the
MCP "Canonical Server URI" (the form without a trailing slash) and RFC 3986 §6.2.2-6.2.3:
lowercase scheme, and the ASCII letters of the host in its encoded (punycode) form; no user
information, default port (`:443`, `:80`), query, fragment (refused, RFC 8707 §2) or trailing
`/` (all of them, so the form is idempotent); percent-encodings with uppercase hex digits,
unreserved characters decoded; no `.` or `..` segments (RFC 3986 §5.2.4), since matching is a
path prefix and `/mcp/../admin` must not lie under `/mcp`. Matching compares the percent-encoded
paths, so `%2F` is not a separator. User information is dropped, not refused: it is a
credential, not part of the server's identity (RFC 3986 §3.2.1, §7.5), and must not reach the
authorization server, a storage key or an error message; the URL validator's errors drop it and
the query too, and discovery URLs carry neither. The trailing slash is always dropped, also from
`endpointOverrides.resource`; a server whose slash is significant gets it back from an
`OAuthMetadataDiscovering` that wraps the default (`OAuthAuthorizer.init(metadataDiscovery:)`),
since the default's matching ignores trailing slashes. Saves use the `resource` of
the token request that obtained the token; loads and clears use `canonicalResource(for:)` of the
request URL. So one store serves authorizers for several servers, and a token is attached only to
a URL its resource covers: after discovery, `authorizationHeaders` for a URL outside the PRM
`resource` throws `protectedResourceMismatch`. When neither the configuration nor the PRM names a
resource (a 2025-03-26 server without metadata, or a PRM without `resource`), the resource is the
endpoint the authorizer serves (recorded by `prepare` and each challenge), whose canonical URI the
token requests sent: every URL on the endpoint's origin, such as one a `requestModifier` gives
another path, loads under the endpoint's key, so save and load agree, and after discovery a URL
on another origin throws `protectedResourceMismatch`.

The key can change at discovery: before the PRM is cached it is the endpoint (or the override),
after it the PRM `resource`. A persisted token saved after discovery isn't found by the first
request after a relaunch. The 401 path reads the PRM, recomputes the key, and when it differs
loads the token under the new key. It retries with that token, before any refresh or grant, when
the token is valid, isn't the one the request sent, is bound to the configured DPoP key (or to
none), and was issued by an AS the current PRM lists in `authorization_servers` (or by the
configured `endpointOverrides.authorizationServer`), and not by another AS than the selected
one. A token that records no AS is not used. Without a usable token under the new key, the
refresh of step 3 uses that key's token, or, when it has no refresh token, the token found
under the old key, refreshed for the new key and saved under it. In each of these outcomes, and
before a new grant, the token under the old key, which no request reads any more, is cleared
with a compare-then-clear; an error that fails the challenge leaves it. That clear is best
effort: a storage error there doesn't fail a request that has a usable token, and the token
stays until a challenge after the next launch, which starts from the old key again. A token
saved under the old key meanwhile is not the one compared, so it stays. Applications that
persist tokens set `endpointOverrides.resource` to send the token on the first request. The
clears on an AS change use the key in use before the metadata is replaced.

Writes go through `TokenStore.writes`. A save waits there with `ignoringCancellation: true`: the
token endpoint has issued the token, and may have rotated the refresh token it replaces (OAuth 2.1
§4.3.1). `authorizationHeaders` clears a token from another AS, or bound to another DPoP key, with
a compare-then-clear in one `writes` body: it loads the token again, and clears it only while it
is still that token and still unusable. A save from a concurrent challenge waits and lands after
the clear. Before, the compare and the clear were two storage calls outside the gate, and a token
saved between them was removed: the next request started the flow again. The gates don't
serialize two authorizers sharing a key in one store, or another process sharing a Keychain item.

A storage error fails the request (`MCPError.transportError`). A challenge whose save fails
records the error like any other: challenges that waited for it fail with it, and a later
challenge runs the flow again. `prepare` rethrows a load error and `CancellationError`, and
ignores a failed renewal.

### Challenge handling

401:

`handleChallenge` and `prepare` run through `gate`, one at a time. The token a request was sent
with is the one in its `Authorization` header, which `HTTPClientTransport` passes as
`HTTPAuthorizationChallenge.sentAuthorization`. (Two internal overloads keep the older calling
shapes for tests; the one without `sentAuthorization` reads the stored token before waiting.)
When another challenge replaced it meanwhile, the request retries with the new token. A waiter
whose task is cancelled leaves the gate's queue and throws `CancellationError`.

The authorizer counts the challenges that ran to the end and keeps the error of the last one. A
challenge that waited while another ended with an error, and finds no unexpired token, throws
that error instead of running the same flow again: one prompt for an authorization the user
cancelled. A cancelled challenge is not counted.

0. With DPoP, a `DPoP-Nonce` header is stored for the MCP server's origin (`didReceiveResponse`
   stores it for the origin each request went to). A `DPoP` challenge
   with `error="use_dpop_nonce"` while a valid DPoP token is stored retries with the nonce and
   keeps the token; the result is `.retryWithDPoPNonce`, parsed from `WWW-Authenticate`. The
   transport retries a request once for such a challenge without counting it; a second one
   fails the request.
1. If the stored token has a refresh token, the challenge names no other PRM URL, the token is
   not the one the last refresh returned, and AS metadata is cached: refresh at that AS.
   Success → retry.
2. Re-read the PRM (`refresh: true` when a token is stored, or when the AS is not pinned by
   `endpointOverrides.authorizationServer` and either a rejected registration is cached or PRM is
   cached while AS metadata is absent). A failed re-read keeps the cached PRM; a PRM that no longer
   lists the selected AS resets the selection and clears the token. When the PRM changes the storage
   key, load the token under the new key; a usable one that the request didn't send, from an AS the
   PRM lists → retry, and clear the token under the old key (see [Token storage](#token-storage)).
3. If a token is still stored (the PRM still lists its AS) and its refresh was not tried in step
   1, refresh at the selected AS, also when it is the token the last refresh returned; after a
   key change, the new key's token, or the old key's when the new key's has no refresh token.
   Success → retry. AS
   metadata that is unavailable (`OAuthAuthorizationError.metadataUnavailable`: a network error, an unexpected
   status) or a cancelled read fails the challenge and keeps the stored tokens.
4. Clear the token. Select scopes (challenge `scope`, else `scopes_supported`).
5. If `accessTokenProvider` returns a token, store it and retry.
6. Resolve AS metadata, register if needed, run the grant, store the token with its AS.

`refreshAccessToken` refreshes only when the token's AS equals the selected AS; a token without
an AS only when an AS or token endpoint override is configured. After a relaunch, when dynamically
registered credentials are not in memory (`.dynamicRegistration`, empty `.publicClient`, or
`.clientIDMetadataDocument` after DCR fallback), it refreshes as `.publicClient(clientID:)` using
the token's stored `clientID` unless the AS metadata's `token_endpoint_auth_methods_supported` is
non-empty and excludes `none` (an empty `[]` does not exclude `none`), falling back to
re-registration when skipped or refused with 4xx.

403 is handled only with `error="insufficient_scope"` (refreshing unpinned PRM under the same
registration-state rule as 401 so step-up recovers from an AS switch after a rejected registration).
When another challenge stored an unexpired token with the required scopes while this one waited, the
request retries with it. Otherwise the requested scopes are the union of the token's scopes and the
challenge's. Attempts are counted per resource, operation (the JSON-RPC method) and scope set, up to
`maximumScopeUpgradeAttempts`. A 403 can run the first discovery and change the storage key too: as
on the 401 path, a token under the new key counts only when an AS the PRM lists issued it, the old
key's token gives its scopes to the union, and it is cleared (best effort) once the step-up obtains
a token (so a failed or cancelled elevation keeps the narrower token, and a retry recovers it via
`pendingSuperseded`).

`OAuthAuthorizer.prepare` checks the endpoint again with its URL validator (its error fails the
request), then refreshes a token that
expires within `proactiveRefreshWindow`, when a refresh token and AS metadata are known.
It checks the expiry again once it holds the gate, so concurrent requests refresh once. A failed
renewal is ignored, except a cancelled one, which is tried again by the next request.

### Discovery order

PRM candidates, first 2xx response with non-empty `authorization_servers` wins:

1. `resource_metadata` from the `WWW-Authenticate` challenge (must be HTTPS or loopback, not a
   private IP, and on a loopback host only when the endpoint is);
2. `endpointOverrides.protectedResourceMetadataURL`;
3. `/.well-known/oauth-protected-resource<endpoint path>`;
4. `/.well-known/oauth-protected-resource`.

A candidate that answers 404 or 410 is absent. Any other outcome (network error, timeout, other
status, invalid body) makes the fetch unavailable: `OAuthAuthorizationError.metadataUnavailable` is thrown if no
candidate succeeds, and cancellation is rethrown. Only when every candidate is absent, and only on
first discovery, a synthetic PRM names the endpoint's origin as the AS and is marked `isFallback`
(2025-03-26 servers). A PRM `resource` must match the endpoint's canonical resource
URI, else `protectedResourceMismatch`. Both sides are canonicalized before the comparison (scheme,
host and port equal, the endpoint path equal to or under the resource path), so a PRM that names
`https://mcp.example.com/mcp/` or `https://mcp.example.com:443/mcp` matches the endpoint
`https://mcp.example.com/mcp`, and the `resource` sent is the canonical
`https://mcp.example.com/mcp`. RFC 9728 §3.3 asks for an identical value; the prefix match is the
MCP practice that lets a server publish one PRM at its origin. A new challenge URL drops the
cached PRM, AS selection and AS metadata.

AS candidates: `endpointOverrides.authorizationServer`, else the selected AS, else the PRM's
`authorization_servers` in order. Candidates that fail validation or are private IPs are skipped
without a request, and so are loopback candidates unless the endpoint is on loopback or the
candidate is the override. When every candidate is skipped, discovery throws the first refusal
(`insecureAuthorizationServerEndpoint` or `privateIPAddressBlocked`), not
`authorizationServerMetadataDiscoveryFailed`, except for the origin of the
[2025-03-26 fallback](#2025-03-26-fallback).
Metadata URLs per candidate:

| Issuer | URLs, in order |
|---|---|
| with path `/p` | `/.well-known/oauth-authorization-server/p`, `/.well-known/openid-configuration/p`, `/p/.well-known/openid-configuration` |
| root | `/.well-known/oauth-authorization-server`, `/.well-known/openid-configuration` |

### Issuer checks

- **AS metadata (RFC 8414 §3.3, SEP-2468).** Metadata is used only when its `issuer` matches
  the candidate it was fetched for. `OAuthIssuer.matches` is a string comparison, except that a
  root issuer may differ by a trailing slash (`https://as.example` and `https://as.example/`). If
  the only metadata found names another issuer, discovery throws
  `authorizationServerIssuerMismatch`. The old fallback that accepted another issuer is removed.
- **Authorization response (RFC 9207).** `perform` and `extractCode` take an
  `AuthorizationCodeFlow.ExpectedIssuer(issuer:isRequired:)`. The issuer is the metadata
  `issuer` (or the selected AS). An `iss` parameter must appear once and equal it
  exactly (`authorizationResponseIssuerMismatch`); a repeated or valueless `iss` is rejected. A missing `iss` is rejected only when the metadata has
  `authorization_response_iss_parameter_supported: true` (`authorizationResponseMissingIssuer`).

### Registration: DCR and CIMD

Registration runs only for `.dynamicRegistration`, `.publicClient(clientID: "")`, or
`.clientIDMetadataDocument(_:)`, once per AS:

| Condition | Action |
|---|---|
| `.clientIDMetadataDocument(url)` is not `https` with a path | `invalidClientIDMetadataURL` |
| `.clientIDMetadataDocument(url)` is `https` with a path and AS supports CIMD | no registration; the URL is the client id |
| `.publicClient(clientID:)` with non-empty `clientID` | no registration; a pre-registered public client |
| no `registration_endpoint`, `.clientIDMetadataDocument(_:)` | `clientIDMetadataDocumentNotSupported` |
| no `registration_endpoint`, `.dynamicRegistration` or `.publicClient(clientID: "")` | `registrationInformationRequired` |
| `registration_endpoint` present (`.dynamicRegistration`, `.publicClient(clientID: "")`, or `.clientIDMetadataDocument(_:)` when AS does not support CIMD) | DCR |

The DCR body has `client_name`, `application_type`, `grant_types`, `token_endpoint_auth_method`
(negotiated from `token_endpoint_auth_methods_supported` and the grant: `none` then
`client_secret_basic` then `client_secret_post` for authorization code; `client_secret_basic` then
`client_secret_post` and never `none` for client credentials), and for the authorization code grant
`response_types: ["code"]` and `redirect_uris`. When `token_endpoint_auth_methods_supported` is
non-empty and contains no method eligible for the grant (including on CIMD fallback), registration
fails early without a request, throwing `registrationInformationRequired` with a detail naming the
grant and advertised methods. An empty `[]` omits `token_endpoint_auth_method`.

The returned `client_id`, `token_endpoint_auth_method`, and `client_secret` replace the configured
authentication. `client_secret_expires_at` is tracked only for secret-bearing methods
(`client_secret_basic` / `client_secret_post`) and ignored for `.publicClient` (`none`): `0` means
non-expiring, negative values fail closed as already expired, and an expired secret blocks
`refreshAccessToken` and triggers re-registration from the configured authentication (preserving the
refresh guard until re-registration returns `.registered` or `.notNeeded`, such as when a CIMD
client's server starts supporting CIMD). Failing closed on a negative or already-past timestamp
intentionally trades re-registering (and re-signing in for `authorization_code`) on each token
expiry—potentially leaving orphaned clients against a misbehaving server—over treating an invalid
timestamp as non-expiring and reusing an expired secret.

Transient failures, non-2xx errors, 2xx decode failures, and empty `client_id` responses reset the
attempt so the next flow retries. Metadata-driven refusals (`clientIDMetadataDocumentNotSupported`,
`registrationInformationRequired`, and `registration_endpoint` URL-validation failures:
`privateIPAddressBlocked`, `insecureAuthorizationServerEndpoint`, `invalidResourceURI`) also clear
cached AS metadata so the next flow re-reads fresh AS metadata (and unpinned PRM). A decoded 2xx response that returned a non-empty `client_id` but an
unsupported `token_endpoint_auth_method` or missing `client_secret` returns `.rejectedClient`
(`registrationResponseInvalid`): the error is cached per issuer for a monotonic cooldown (default
60s) so repeated challenges do not create orphaned clients; once the cooldown elapses,
`resolveAuthorizationServerMetadata` clears both the cached rejection and AS metadata so the retry
observes updated server metadata. A server without a registration endpoint whose client needs none
is not asked again.

`application_type` (SEP-837): `OAuthConfiguration.applicationType` when set. Otherwise `web` for
the authorization code grant with an `https` redirect URI on a non-loopback host, and `native` in
every other case (the Python SDK's default).

### JWT bearer grant and enterprise-managed authorization

`.jwtBearer` (RFC 7523 §2.1) sends `grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer`, the
`assertion`, `resource` and `scope`, with the configured client authentication. The
`assertionProvider` gets an `AssertionContext`: the AS issuer (metadata `issuer`, else the selected
AS) as `audience`, the resource, the token endpoint and the requested scopes. It runs for each
token request; assertions are not cached. There is no registration for this grant. A failed
request throws `tokenRequestFailed`; nothing is retried and no other grant is tried (the
conformance `wif-no-retry` and `wif-grant-fallback` checks).

Enterprise-managed authorization (SEP-990) has two legs:

```mermaid
sequenceDiagram
    participant App
    participant IdP as Identity provider
    participant AS as MCP authorization server
    participant RS as MCP server
    App->>RS: request
    RS-->>App: 401
    App->>AS: GET metadata (pinned issuer or from PRM)
    App->>IdP: token exchange, subject_token = ID token
    IdP-->>App: ID-JAG (issued_token_type id-jag)
    App->>AS: jwt-bearer grant, assertion = ID-JAG
    AS-->>App: access token
    App->>RS: request with Bearer token
```

`OAuthConfiguration.enterpriseManaged` builds a `.jwtBearer` configuration whose assertion
provider asks the application for the ID token and runs `OAuthTokenExchange.exchange` with
`audience` = AS issuer and `resource` = the MCP server. `authorizationServer` sets
`endpointOverrides.authorizationServer`, so the PRM cannot choose the AS; its metadata must
name it as `issuer`. `nil` follows the PRM, which the conformance harness needs: it names the AS
only there.

`OAuthTokenExchange.exchange` (RFC 8693): form POST with `grant_type`
`urn:ietf:params:oauth:grant-type:token-exchange`, `subject_token`, `subject_token_type`,
`requested_token_type`, optional `audience`, `resource`, `scope`, and the client authentication.
`https` (or allowed loopback) and no private IP literal; no redirects. The response must carry
`issued_token_type` equal to the requested type (`issuedTokenTypeMismatch`); `token_type` is
not checked (`N_A` for an ID-JAG). `OAuthTokenExchange.discoverTokenEndpoint(forIssuer:)` reads the token
endpoint from the issuer's metadata, with the same issuer check as AS discovery, and checks it as
`exchange` does; it also refuses a loopback host while the issuer is not on loopback.

Comparison: the Python SDK implements leg 2 (`IdentityAssertionOAuthProvider`, configured issuer,
no PRM) and leaves leg 1 to the application; the Go SDK has both legs (`EnterpriseHandler`,
`oauthex.ExchangeToken`) and an OIDC login helper. Neither has the workload identity grant.

### DPoP (RFC 9449, SEP-1932)

`DPoPProofSigner` (internal, checked `Sendable`) holds the key (`any OAuthSigningKey`:
`publicKey` and an `async throws` `signature(for:)`; `P256.Signing.PrivateKey` and, with
CryptoKit, `SecureEnclave.P256.Signing.PrivateKey` conform, their synchronous methods witnessing
the requirement), its JWK and RFC 7638 thumbprint, and the nonces, keyed by kind (authorization
server or resource server) and origin, in a `Mutex`. Each request awaits its proof; a signing
error fails it.

- Proof: compact JWS, header `typ` `dpop+jwt`, `alg` `ES256`, `jwk` (EC P-256 `x`, `y`); claims
  `jti` (16 random bytes), `htm`, `htu` (scheme and host lowercased, no user information, query
  or fragment),
  `iat`, `ath` (base64url SHA-256 of the access token) on resource requests, and `nonce` when
  one is stored. The signature is the raw `r‖s` form, as for `private_key_jwt`.
- Token endpoint: `OAuthTokenEndpointClient.request(…, dpop:)` adds the proof to every grant.
  A 400 `use_dpop_nonce` with a `DPoP-Nonce` header is retried once; any `DPoP-Nonce` is
  stored. `token_type` is trimmed when decoded, so acceptance and storage see the same value;
  `DPoP` is accepted only for a request that carried a proof. The SEP-990
  identity provider exchange carries no proof: its result is an assertion, not an access token.
- Storage: a `DPoP` token is stored with `tokenType` `DPoP` and `keyThumbprint`. A `Bearer`
  answer (an AS without DPoP) is stored and used as Bearer. `authorizationHeaders` discards a
  DPoP token whose thumbprint differs from the configured key's, or any DPoP token when DPoP
  is off, expired or not; such a token's refresh token is never sent (RFC 9449 §5).
- Metadata: with DPoP, AS `dpop_signing_alg_values_supported` without `ES256` throws
  `dpopAlgorithmUnsupported`; without DPoP, PRM `dpop_bound_access_tokens_required: true`
  throws `dpopRequired`. Both are checked before registration and the grant. With DPoP, a `Bearer`
  answer for such a resource is not stored, since the resource would reject it: a grant throws
  `dpopRequired`, and a refresh returns `false`, so the challenge goes on to a full grant.
- The parser reads any scheme (`parseChallenge(scheme:from:)`); `handleChallenge` uses the
  challenge of the scheme the request was sent with (RFC 9449 §7.2), `Bearer` when it carried
  no token, else the other one, for `resource_metadata`, `scope` and `error`. A
  `resource_metadata` missing from it is taken from the other challenge. A `use_dpop_nonce`
  retry needs a stored DPoP token bound to the configured key.

Comparison: the Python and Go SDKs declare the DPoP metadata fields only.

### PKCE and the authorization code grant

- The AS metadata must list `S256` in `code_challenge_methods_supported`; a missing list or one
  without S256 throws.
- The verifier has 64 characters from the RFC 7636 unreserved set, drawn without modulo bias.
- The authorization URL carries `response_type=code`, `client_id`, `redirect_uri`, `state` (a
  UUID), `resource`, `code_challenge`, `code_challenge_method=S256` and `scope`.
- With an `authorizationDelegate`, the delegate presents the URL and returns the redirect URL.
  Without one, the flow sends a GET without following redirects and reads `Location`. The
  delegate, like `accessTokenProvider`, runs under the gate: it must not send requests through the
  transport it authorizes, since they would wait for the challenge it is part of.
- `extractCode` checks the redirect base (scheme, host, port, path), `state`, `iss`, rejects a
  non-empty `error` query parameter with `authorizationRequestFailed` (`oauthError` and optional
  sanitized `detail` from `error_description`, RFC 6749 §4.1.2.1), then reads `code`.
- Every token request carries `resource`.

### Authorization server migration (SEP-2352)

- A 401 with a stored token refreshes first, and re-reads PRM when the refresh is refused or the
  refreshed token is rejected again. After that re-read, a refreshed token is refreshed again when
  the PRM still lists its AS.
- If the selected AS is no longer listed, the selection and AS metadata are reset and the stored
  token is cleared, unless `endpointOverrides.authorizationServer` configures the AS: the
  override decides the AS whatever the PRM lists.
- `authorizationHeaders` clears a stored token whose AS differs from the selected one, with the
  compare-then-clear of [Token storage](#token-storage).
- A refresh token is used only at the AS that issued it.
- Registered credentials are bound to `registrationIssuer`. When the AS changes, authentication
  returns to the configured value and registration runs again at the new AS.
- Pre-registered credentials (`.publicClient`, `.clientSecretBasic`, `.clientSecretPost`, `.privateKeyJWT`) are kept, as in the Python SDK.

### 2025-03-26 fallback

When every PRM candidate is absent, the synthetic PRM is `isFallback`. If every AS metadata URL
is then absent too (404 or 410), or the origin is refused as an AS candidate (loopback `http`, a
private IP), and no AS override is set and the grant is not `.jwtBearer`, `OAuthAuthorizationServerMetadata.defaultEndpoints(issuer:)`
supplies `/authorize`, `/token` and `/register` at the origin, with S256. Each endpoint is
validated when it is used, so a refused origin still works with a `tokenEndpoint` override.

### URL safety

The MCP endpoint, discovery URLs, AS endpoints and an identity provider's token endpoint must be
HTTPS or loopback HTTP. A challenge's PRM URL, AS candidates, the authorization, token and
registration endpoints, and the token endpoint an identity provider's metadata names are rejected
when the host is a private or link-local IP literal (`isPrivateIPHost`). A URL a server names is
also rejected when its host is loopback (`localhost`, a name under `.localhost`, `127.0.0.0/8`,
`::1`, `OAuthURLPolicy.isLoopbackHost`) and the server that named it is not: the challenge's
PRM URL and the PRM's `authorization_servers` follow the MCP endpoint, and the authorization,
token and registration endpoints follow the selected AS. This is the rule `OAuthRedirectGuard`
applies to redirect hops (RFC 9728 §7.7). URLs in `endpointOverrides` are not checked for
loopback, but the servers a configured `protectedResourceMetadataURL` lists still follow the MCP
endpoint. The token endpoint an identity provider's metadata names
(`OAuthTokenExchange.discoverTokenEndpoint(forIssuer:)`, used by `enterpriseManaged` with `.issuer`) follows
the provider's issuer. `AccessTokenProviderContext` passes the AS-named endpoints to the
application unchecked. Host names are not resolved, so DNS rebinding is not covered. The redirect
URI is validated before the flow starts.

## Alternatives considered

- **Accept AS metadata with a different issuer.** The previous code did. It allows an AS mix-up,
  and SEP-2468 forbids it. Removed.
- **Normalized `iss` comparison.** RFC 9207 requires simple string comparison. Only the metadata
  check allows the root trailing slash, as Python's `issuers_match` does.
- **Reset all credentials on AS change.** Rejected for pre-registered credentials: the
  application configured them on purpose. Registered credentials are reset because they belong
  to the old AS.
- **Always `native`.** Rejected: OpenID Connect Dynamic Client Registration limits `native`
  clients to custom-scheme or loopback redirect URIs, so an `https` redirect on a public host
  belongs to a `web` client.
- **An actor for `OAuthAuthorizer`.** Rejected, although the protocol is now `async` and would
  allow one. A `Mutex` class keeps the in-memory path synchronous (an `InMemoryOAuthTokenStorage`
  load and the header building need no actor hop per request), and it avoids actor reentrancy
  across the long flows: a sign-in suspends for minutes, and an actor would let every other call
  interleave with its state at each `await`. The gates already order the flows, and the `Mutex`
  makes each state access atomic. Conformers may still be actors.
- **Storage keyed by the canonical endpoint always.** Rejected: the token is requested for the
  `resource` sent, which the PRM may set to another URI; keying by it keeps the token where
  RFC 8707 bound it. The cost is the key change at discovery, handled by the recheck.
- **A shadow copy of the token in memory when a save fails.** Rejected: it would diverge from
  the store. A failed save fails the challenge.
- **Keep `authorizationHeader(for:) -> String?` and add the proof elsewhere.** Rejected: a DPoP
  proof signs the method and URL, and a second header needs a second return value. The new
  requirement returns all headers; the major version allows the break.
- **Enable DPoP from metadata alone.** Rejected: the key must be persisted with the tokens, which
  only the application can do, so DPoP is opt-in (`dpop`).

## Open questions

- Storage is keyed by resource, so one store serves several servers; one authorizer still serves
  one MCP server, and two authorizers for the same server don't coordinate their sign-ins.
- DPoP: only ES256; tokens from `accessTokenProvider` are Bearer only.
- No OpenID Connect sign-in helper produces the ID token for `enterpriseManaged` (the Go SDK has
  `PerformOIDCLogin`).
