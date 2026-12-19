# Versioning and support policy

What a version number of the `mcp-swift-sdk` package promises. Related:
[DEPENDENCY_POLICY.md](DEPENDENCY_POLICY.md), [ROADMAP.md](ROADMAP.md),
[docs/migration.md](docs/migration.md).

## Version numbers

Releases are git tags `MAJOR.MINOR.PATCH` and follow [Semantic Versioning](https://semver.org).

- **Major**: breaking changes (defined below).
- **Minor**: new features and every non-breaking change.
- **Patch**: bug fixes only.

Depend on the package with `.upToNextMajor(from: "1.0.0")`. Before 1.0 the minor number played
the role of the major number; [docs/migration.md](docs/migration.md) lists the changes from
0.12.1 to 1.0.0.

## Release branches

Each minor version has one branch, `release-MAJOR.MINOR`, and its releases are tags on that
branch: `release-1.0` carries `1.0.0`, `1.0.1`, `1.0.2`. A patch release needs no branch of its
own.

- `main` develops the next minor or major version.
- `release-X.Y` is cut from `main` for `X.Y.0`. After that it takes bug fixes only, released as
  patch versions.
- Before a release, its branch can tag release candidates `X.Y.Z-rc.N` for testing:
  `1.2.0-rc.1`, `1.2.0-rc.2`, then `1.2.0`. SwiftPM leaves a release candidate out of a range such
  as `.upToNextMajor(from: "1.0.0")`, so only a package that names it (`exact: "1.2.0-rc.1"`)
  gets it. A release candidate is not a release: what it adds can still change before `X.Y.Z`.
- A fix lands on `main` first. It is then cherry-picked (`git cherry-pick -x`) onto each release
  branch that ships it, in a pull request into that branch. A fix for code that only a release
  branch has goes straight to that branch, and its pull request says why.
- Releases are tagged on their release branch, `X.Y.0` included. The `api-breakage` job compares
  `release-X.Y` with the newest release of `X.Y` or an earlier minor version, and every other
  branch, `main` included, with the newest release. It never compares with a release candidate.
- CI runs on pull requests into, and pushes to, `main` and every `release-*` branch.

## The public API

Covered:

- Every `public` declaration of the `MCP` module: names, signatures, protocol requirements,
  enum cases, and documented behavior.
- Wire behavior for each negotiated revision: what the SDK sends and what it accepts. For
  extensions, see [Extensions](#extensions).
- Defaults: configuration defaults, default handlers, default validators.
- Supported platforms, the Swift tools versions of the manifests, and the major versions of
  dependencies.

Not covered:

- `internal` and `package` declarations.
- The conformance fixtures (`conformance/`), `Examples/`, `scripts/` and tests.
- The text of log messages and error descriptions. Error cases and codes are covered.

## Breaking changes

Held for a major:

- Removing or renaming a public declaration.
- Changing a signature, a return type, or a protocol requirement, including adding a
  requirement without a default implementation.
- Adding a case to a public enum ([Enums and open types](#enums-and-open-types)). The package is
  built without library evolution, so client `switch` statements are exhaustive and stop
  compiling.
- Changing documented behavior so that working code stops working. For a Beta extension, behavior
  that depends on the wire follows it ([Extensions](#extensions)).
- Changing wire behavior for a revision that already shipped: messages sent, validation applied,
  error codes returned. A Beta extension is the exception ([Extensions](#extensions)).
- Changing a default: `Client.Configuration.protocolMode`, `Server.Configuration.protocolVersions`,
  `Server.init(requestStateProtection:)`, cache hints, validation pipelines.
- Dropping a protocol revision from `Version.handshake`, `Version.stateless` or
  `Version.supported`.
- Raising a platform minimum ([Platforms](#platforms)) or the Swift tools version of a manifest.
- Moving a dependency to a new major version or adding a dependency to the `MCP` target
  ([DEPENDENCY_POLICY.md](DEPENDENCY_POLICY.md)).

Allowed in a minor:

- New declarations, new types, new protocol requirements with default implementations.
- New parameters with default values on functions that are not protocol requirements.
- New members on structs, including new static members of an open type.
- Support for a new protocol revision that leaves the defaults unchanged.
- Bug fixes that make the SDK match its documentation or the specification. When such a fix
  changes wire behavior that clients may rely on, it is called out in the release notes.
- A wire change to a Beta extension that follows its specification, with release notes
  ([Extensions](#extensions)).
- Deprecations.

Allowed in a patch: bug fixes that change no public API.

## Platforms

The SDK supports the three newest macOS releases and the iOS, Mac Catalyst, tvOS, watchOS and
visionOS releases of the same year as the oldest of them. For 1.x that is macOS 15, Mac Catalyst
18, iOS 18, tvOS 18, watchOS 11 and visionOS 2, the minimums in `Package.swift`. Linux needs a
Swift 6.2.3 or later toolchain with glibc or the static musl SDK. 0.12 is the last release line for
macOS 13 and 14 and their matching releases (iOS 16 and 17, for example). On Windows, CI builds
the `MCP` target with Swift 6.2 and later, but without `StdioTransport` and without running the
tests.

The minimums hold for the whole major version: a minor or patch release does not raise them,
even after a newer macOS ships. A later raise follows the same rule, in a major release only:

- It moves every Apple platform together, to the releases of one year, at most to the oldest of
  the three newest macOS releases when the major ships.
- It removes the `@available` and `#available` checks that the new minimums make redundant.
- `CHANGELOG.md` lists it under breaking changes, and [docs/migration.md](docs/migration.md)
  names the last release line that supports the dropped platforms.

## Enums and open types

Every public enum is one of three kinds, and its documentation says which:

| Kind | Promise | When the protocol adds a value |
|---|---|---|
| Frozen enum | No case is added in a minor release; switch exhaustively | Cannot happen: an external definition closes the set |
| Enum with an `unknown` case | No case is added in a minor release | It arrives through the `unknown` case; a minor release may add a typed accessor |
| Open type (a struct) | New static members in minor releases; a `switch` needs a `default` | A new static member |

| Kind | Types |
|---|---|
| Frozen | `ID`, `ProgressToken`, `Value`, `LogLevel`, `Role`, `Resource.Content.Body`, `Sampling.ContextInclusion`, `Sampling.Message.Content`, `OAuthConfiguration.ApplicationType`, `OAuthConfiguration.EnterpriseIdentityProvider.Endpoint`, `Client.ProtocolMode`, `Client.ToolCallSubmission`, `InputRequirement`, `HTTPResponse.Body`, `AcceptHeaderValidator.Mode`, `ServerCard.FetchResult` |
| `unknown` case | `ContentBlock`, `Sampling.Message.Content.ContentBlock`, `InputRequest`, `InputResponse`, `CreateElicitation.Parameters`, `CompletionReference`, `Client.HandlerContext.Origin`; `MCPError`, where `serverError(code:message:data:)` plays that role; `Skill.Resources`, where `unknown(_:)` plays that role |
| Open | `KeychainOAuthTokenStorage.Accessibility`, `OAuthAuthorizationError` and its `Code`, `MCPError.Code`, `OAuthConfiguration.GrantType`, `OAuthConfiguration.TokenEndpointAuthentication`, `OAuthAccessToken.TokenType`, `OAuthTokenExchange.TokenType`, `BearerTokenValidator.Result`, `Elicitation.Mode`, `Elicitation.RequestedSchema.SchemaType`, `CreateElicitation.Result.Action`, `Icon.Theme`, `AESGCMRequestStateCodec.KeyError.Reason`, `Sampling.StopReason`, `CreateSamplingMessage.ToolChoice.Mode`, `ResultType`, `CacheScope`, `Client.Configuration.TaskOptions.Augmentation`, `TaskStatus`, `TaskSupport`, `Tool.HeaderParameter.ParameterType`, `ServerCard.Remote.TransportType`, `ServerCard.Input.Format`, `ServerCardError.Reason`, `ServerCard.Mismatch.Field`, `SkillVerificationError.Reason`, `AppResourceError.Reason`, `GenerationSchema.JSONSchemaError.Reason`, `UIToolMetadata.Visibility`, `Server.Capabilities.Capability`, `Client.Capabilities.Capability`, `Server.Configuration.Option`, `Client.Configuration.Option`, `TaskManager.Configuration.Option`, `UIResourceMetadata.CSP.Directive`, `UIResourceMetadata.Permissions.Permission`, `SubscriptionFilter.Entry`, `Tool.Annotations.Hint`, `XPCTransport.PeerRequirement`, `XPCTransportError.Reason` |

How a type is classified:

1. Its values are closed by an external definition (JSON-RPC 2.0, the JSON data model,
   RFC 5424, OpenID Connect) or by the SDK's own structure: frozen.
2. Otherwise it is extensible when its values grew between 2024-11-05 and 2026-07-28, or a
   registry or a pending SEP adds more.
3. An extensible type without associated values, or one that users only construct: open type.
4. An extensible type that users pattern-match with associated values (errors, content): an
   enum with an `unknown` case, which keeps those patterns working.

Enums without cases (`Version`, `MetaKey`, `HTTPHeaderName`, the `Method` and `Notification` types) are
namespaces; new members are additions. A type added in 1.x for a growing set starts as an open
type.

## Specification revisions and releases

| Change | Release |
|---|---|
| Serve a new revision, opt-in for clients | minor |
| Make a new revision the client default, or add it to `Version.supported` | major |
| Change behavior at an already supported revision to match the specification | minor, with release notes |
| Drop a revision | major |

1.0.0 follows that rule: it serves 2026-07-28, adds it to `Version.supported`, and
makes `ProtocolMode.automatic` the client default ([docs/migration.md](docs/migration.md)).

## Extensions

Extensions are opt-in: code that does not enable one is not affected by it. The Swift API of an
extension is covered like the rest of the `MCP` module, with the exceptions below for a Beta
extension. Its wire behavior depends on the extension's stage in the
[extension lifecycle](https://github.com/modelcontextprotocol/modelcontextprotocol/blob/main/seps/3392-extension-lifecycle.md)
(SEP-3392). The stage is the one the
[extensions page](https://modelcontextprotocol.io/extensions/overview) lists: until every
repository moves to the stage directories, a specification may still sit elsewhere (`ext-tasks`
publishes `specification/2026-07-28/` and `specification/draft/` for a Beta extension).

| Stage | Wire behavior |
|---|---|
| Stable | Covered like the core protocol: fixed for each protocol revision. |
| Beta | Follows the extension's specification as the SDK implements it. A minor release may change it to follow a newer version of that specification, breaking changes included, and its release notes say what changed. |
| Experimental | The SDK implements none. Taking one in needs a change to this policy. |
| Promoted to Core in revision R | At R and later, core protocol behavior. At earlier revisions the extension's final revision applies, which no longer changes, so it is covered like Stable. |
| Archived | The SDK keeps its API working, deprecated, until the next major release. |

For a Beta extension, the Swift API keeps source compatibility: nothing is removed or renamed, and
no enum case is added, in a minor release. Values its specification may grow are open types or
enums with an `unknown` case ([Enums and open types](#enums-and-open-types)), so a new value needs
no new case. What the API reads from or sends on the wire follows the wire: when a minor release
follows a breaking change to the specification, the documented behavior that depends on it may
change, and the release notes say how. An API that the change replaces is deprecated, not
removed. It keeps working while the SDK can map the new wire form to it; otherwise it returns
`nil` or an empty value, or throws, as its documentation then says, until the next major release
removes it.

SEP-3392 asks a Beta extension that makes a breaking change to add or increment a `revision`
string in its settings object, so that a peer can refuse a revision it does not know. The SDK
neither sends nor checks `revision`: two peers that enable a Beta extension from different
revisions of its specification, for example two applications on different 1.x minor releases, are
not detected, and may misread each other's data. Checking it is
[planned](ROADMAP.md#planned).

At 1.0.0, the extensions the SDK implements are at these stages:

| Extension | Stage |
|---|---|
| MCP Apps (`io.modelcontextprotocol/ui`) | Stable |
| OAuth Client Credentials and Enterprise-Managed Authorization (`ext-auth`) | Stable |
| Tasks (`io.modelcontextprotocol/tasks`, SEP-2663) | Beta, to Core |
| Skills (`io.modelcontextprotocol/skills`) | Beta |
| Server Cards | Beta |

The tasks of the 2025-11-25 revision (SEP-1686) are core protocol, not the Tasks extension. The
release notes say when an extension changes stage.

## Support window for older revisions

- Every revision in `Version.handshake` (2024-11-05 through 2025-11-25) stays supported for the
  whole major version.
- A revision is dropped only in a major release, and only after a minor release that announced
  it in the release notes and in [ROADMAP.md](ROADMAP.md).
- Protocol features that the specification deprecates follow the specification's timeline. The
  SDK keeps them working on connections that negotiate a revision that has them. The list:
  [Deprecated by the specification](docs/rough_edges.md#deprecated-by-the-specification).

## Deprecation

- In minor releases, a public API on its way out is marked `@available(*, deprecated, message:)`
  with its replacement (for example, a method renamed in a minor release keeps its old name as a
  deprecated method that calls the new one).
- A deprecated API keeps working for at least one minor release and is removed only in a major.
  A deprecated API of a Beta extension may stop working before then, when the peer no longer
  sends what it reads ([Extensions](#extensions)).
- When a major release (including `0.12.1` to `1.0.0`) removes or replaces a symbol from the
  previous release, the SDK may leave an `@available(*, unavailable, renamed:/message:)` tombstone
  to give callers a targeted compiler diagnostic or fix-it instead of carrying a callable shim
  through the new major.
- Every removal and every breaking change between majors is described in
  [docs/migration.md](docs/migration.md), with before and after code, in the same change.

## Release notes

Each release lists breaking changes first, then features, fixes, dependency changes and
deprecations, in [CHANGELOG.md](CHANGELOG.md). Pull requests with a breaking change say so in their description
([CONTRIBUTING.md](CONTRIBUTING.md#pull-requests)).
