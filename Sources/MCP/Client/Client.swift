import Logging
import Synchronization

import struct Foundation.Data
import struct Foundation.UUID
import struct Foundation.Date
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder

/// Model Context Protocol client
///
/// A connected client must be disconnected: its receive loop and inbound
/// queue keep it, and its transport, alive until ``disconnect()`` or until
/// the transport closes the connection. Dropping the last reference to a
/// connected client does not end the connection.
public actor Client {
    /// The client configuration
    public struct Configuration: Hashable, Codable, Sendable {
        /// The default configuration.
        public static let `default` = Configuration(isStrict: false)

        /// The strict configuration.
        public static let strict = Configuration(isStrict: true)

        /// When strict mode is enabled, the client:
        /// - Requires server capabilities to be initialized before making requests
        /// - Rejects all requests that require capabilities before initialization
        ///
        /// While the MCP specification requires servers to respond to initialize requests
        /// with their capabilities, some implementations may not follow this.
        /// Disabling strict mode allows the client to be more lenient with non-compliant
        /// servers, though this may lead to undefined behavior.
        public var isStrict: Bool

        /// How the client opens a connection.
        public var protocolMode: ProtocolMode

        /// The lowest log level to request on stateless (2026-07-28) connections,
        /// sent in each request's `_meta`. `nil` requests no log notifications.
        /// ``Client/connect(transport:)`` initializes ``Client/logLevel`` from this value;
        /// call ``Client/setLoggingLevel(_:)`` to change it during a connection.
        ///
        /// > Important: Logging is deprecated by the specification (SEP-2577) and can be removed in
        ///   the first revision released on or after 2027-07-28. It works on every revision that has
        ///   it. To migrate, log to stderr (stdio) or use OpenTelemetry.
        public var logLevel: LogLevel?

        /// How long ``ProtocolMode/automatic`` waits for the answer to
        /// `server/discover` before it falls back to `initialize`. `nil`
        /// waits indefinitely. Time ``HTTPClientTransport`` spends
        /// authorizing the request, such as a user signing in, does not
        /// count: the timeout starts again when authorization ends. See
        /// ``connectTimeout`` and ``requestTimeout`` for overall connection
        /// and per-request timeouts.
        public var discoveryTimeout: Duration? {
            didSet { discoveryTimeout = discoveryTimeout.map { max(.zero, $0) } }
        }

        /// How the client answers input-required results (SEP-2322).
        public var multiRoundTrip: MultiRoundTripOptions

        /// The most server-to-client requests (sampling, elicitation, roots)
        /// whose handlers run at once. Up to 64 more wait; beyond that a
        /// request is refused with -32603.
        public var maximumConcurrentServerRequests: Int {
            didSet { maximumConcurrentServerRequests = max(1, maximumConcurrentServerRequests) }
        }

        /// Whether the client uses tasks (SEP-1686, SEP-2663); `nil`, the
        /// default, uses none.
        ///
        /// When set, the client declares the `io.modelcontextprotocol/tasks`
        /// extension in each 2026-07-28 request, so a server may run a tool
        /// call as a task. ``Client/callTool(name:arguments:meta:)`` drives a
        /// task it gets back to its result either way.
        public var tasks: TaskOptions?

        /// The highest `includeContext` level the client passes to a
        /// `sampling/createMessage` handler. When a server asks for more, such
        /// as ``Sampling/ContextInclusion/allServers``, the client lowers the
        /// request to this level before the handler runs; a request without
        /// `includeContext` is left as it is. The default is
        /// ``Sampling/ContextInclusion/none``, so a server cannot ask the
        /// handler to share context from other MCP servers unless the app
        /// raises the cap.
        ///
        /// The cap applies on every revision, to requests sent on the
        /// connection and to input requests (2026-07-28) alike.
        ///
        /// > Important: `thisServer` and `allServers` are deprecated by the
        ///   specification (SEP-2596).
        public var maximumContextInclusion: Sampling.ContextInclusion

        /// Maximum time ``Client/connect(transport:)`` waits to connect the
        /// transport and negotiate the protocol connection, or `nil` to wait
        /// indefinitely. Time ``HTTPClientTransport`` spends authorizing a
        /// discovery or handshake request (such as an interactive sign-in)
        /// does not count against this limit. Defaults to `nil`.
        public var connectTimeout: Duration? {
            didSet { connectTimeout = connectTimeout.map { max(.zero, $0) } }
        }

        /// Per-request timeout applied automatically by ``Client/perform(_:)``
        /// and the typed request convenience methods on ``Client`` (excluding
        /// blocking `tasks/result` waits in ``Client/waitForTaskResult(id:)``,
        /// `subscriptions/listen` acknowledgements in ``Client/listen(for:)``,
        /// and stateless `2026-07-28` ``Client/subscribeToResource(uri:)``
        /// waits), or `nil` for no automatic timeout. Defaults to `nil`.
        public var requestTimeout: RequestTimeout?

        /// Automatic retry policy applied by ``Client/perform(_:)`` and the
        /// typed request convenience methods on ``Client``. Defaults to
        /// ``RetryPolicy/none``.
        public var retryPolicy: RetryPolicy

        /// Creates a client configuration with default settings.
        public init() {
            self.isStrict = false
            self.protocolMode = .automatic
            self.logLevel = nil
            self.discoveryTimeout = .seconds(10)
            self.multiRoundTrip = .init()
            self.maximumConcurrentServerRequests = 4
            self.tasks = nil
            self.maximumContextInclusion = .none
            self.connectTimeout = nil
            self.requestTimeout = nil
            self.retryPolicy = .none
        }

        /// Creates a client configuration.
        ///
        /// - Parameters:
        ///   - isStrict: Whether to reject requests whose required server
        ///     capabilities were not declared; defaults to `false`.
        ///   - protocolMode: How the client opens a connection; defaults to
        ///     ``ProtocolMode/automatic``.
        ///   - logLevel: The initial lowest log level requested on stateless
        ///     connections, or `nil` for none.
        ///   - discoveryTimeout: How long ``ProtocolMode/automatic`` waits for
        ///     `server/discover` before falling back to `initialize`, or `nil`
        ///     to wait indefinitely; defaults to 10 seconds.
        ///   - multiRoundTrip: Options controlling automatic retries for
        ///     input-required results.
        ///   - maximumConcurrentServerRequests: The maximum number of
        ///     server-to-client request handlers run concurrently; defaults to 4.
        ///   - tasks: Task options, or `nil` to disable task support.
        ///   - maximumContextInclusion: The highest `includeContext` level
        ///     passed to a sampling handler; defaults to
        ///     ``Sampling/ContextInclusion/none``.
        ///   - connectTimeout: Maximum time ``Client/connect(transport:)`` waits
        ///     before disconnecting and throwing ``RequestTimeoutError``, or
        ///     `nil` to wait indefinitely; defaults to `nil`.
        ///   - requestTimeout: Default per-request timeout for
        ///     ``Client/perform(_:)`` and typed convenience methods, or `nil`
        ///     for none; defaults to `nil`.
        ///   - retryPolicy: Automatic retry policy for ``Client/perform(_:)``
        ///     and typed convenience methods; defaults to ``RetryPolicy/none``.
        public init(
            isStrict: Bool = false,
            protocolMode: ProtocolMode = .automatic,
            logLevel: LogLevel? = nil,
            discoveryTimeout: Duration? = .seconds(10),
            multiRoundTrip: MultiRoundTripOptions = .enabled,
            maximumConcurrentServerRequests: Int = 4,
            tasks: TaskOptions? = nil,
            maximumContextInclusion: Sampling.ContextInclusion = .none,
            connectTimeout: Duration? = nil,
            requestTimeout: RequestTimeout? = nil,
            retryPolicy: RetryPolicy = .none
        ) {
            self.isStrict = isStrict
            self.protocolMode = protocolMode
            self.logLevel = logLevel
            self.discoveryTimeout = discoveryTimeout.map { max(.zero, $0) }
            self.multiRoundTrip = multiRoundTrip
            self.maximumConcurrentServerRequests = max(1, maximumConcurrentServerRequests)
            self.tasks = tasks
            self.maximumContextInclusion = maximumContextInclusion
            self.connectTimeout = connectTimeout.map { max(.zero, $0) }
            self.requestTimeout = requestTimeout
            self.retryPolicy = retryPolicy
        }

        /// Replaced by ``init(isStrict:protocolMode:logLevel:discoveryTimeout:multiRoundTrip:maximumConcurrentServerRequests:tasks:maximumContextInclusion:connectTimeout:requestTimeout:retryPolicy:)``.
        @available(*, unavailable, renamed: "init(isStrict:)")
        public init(strict: Bool = false) { fatalError() }

        private enum CodingKeys: String, CodingKey {
            case isStrict = "strict"
            case protocolMode, logLevel, discoveryTimeoutMs, multiRoundTrip
            case maximumConcurrentServerRequests
            case tasks
            case maximumContextInclusion
            case connectTimeoutMs, requestTimeout, retryPolicy
            // The `Duration` form of prereleases, still read.
            case discoveryTimeout
        }

        /// Decodes a saved configuration, keeping the 0.12 `strict` key.
        ///
        /// Missing keys take their Swift defaults. `discoveryTimeoutMs: null`
        /// waits indefinitely; absent means 10 seconds. `connectTimeoutMs` is
        /// `nil` when absent or null. Present durations must be non-negative,
        /// finite milliseconds. Counts must satisfy their field's minimum: zero
        /// for input requests, one for rounds and concurrency. Invalid values
        /// throw `DecodingError`. Prerelease `discoveryTimeout` values in
        /// `Duration`'s own `Codable` form still decode.
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            isStrict = try container.decodeIfPresent(Bool.self, forKey: .isStrict) ?? false
            protocolMode = try container.decodeIfPresent(ProtocolMode.self, forKey: .protocolMode) ?? .automatic
            logLevel = try container.decodeIfPresent(LogLevel.self, forKey: .logLevel)
            if container.contains(.discoveryTimeoutMs) || container.contains(.discoveryTimeout) {
                discoveryTimeout = try container.decodeConfigurationDuration(
                    forKey: .discoveryTimeoutMs, legacyKey: .discoveryTimeout)
            } else {
                discoveryTimeout = .seconds(10)
            }
            multiRoundTrip =
                try container.decodeIfPresent(MultiRoundTripOptions.self, forKey: .multiRoundTrip) ?? .init()
            maximumConcurrentServerRequests =
                try container.decodeConfigurationCount(forKey: .maximumConcurrentServerRequests, defaultValue: 4)
            tasks = try container.decodeIfPresent(TaskOptions.self, forKey: .tasks)
            maximumContextInclusion =
                try container.decodeIfPresent(Sampling.ContextInclusion.self, forKey: .maximumContextInclusion) ?? .none
            connectTimeout = try container.decodeConfigurationDuration(forKey: .connectTimeoutMs)
            requestTimeout = try container.decodeIfPresent(RequestTimeout.self, forKey: .requestTimeout)
            retryPolicy = try container.decodeIfPresent(RetryPolicy.self, forKey: .retryPolicy) ?? .none
        }

        /// Encodes the configuration, with ``discoveryTimeout`` in whole
        /// milliseconds under `discoveryTimeoutMs` (`null` for no timeout),
        /// optional ``connectTimeout`` under `connectTimeoutMs` (omitted when
        /// `nil`), optional ``requestTimeout`` under `requestTimeout` (omitted
        /// when `nil`), and ``retryPolicy`` under `retryPolicy` (omitted when
        /// equal to ``RetryPolicy/none``).
        ///
        /// A duration is rounded down to whole milliseconds, a positive one
        /// shorter than a millisecond is written as 1, and a negative one as
        /// 0.
        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(isStrict, forKey: .isStrict)
            try container.encode(protocolMode, forKey: .protocolMode)
            try container.encodeIfPresent(logLevel, forKey: .logLevel)
            try container.encodeMillisecondsOrNull(discoveryTimeout, forKey: .discoveryTimeoutMs)
            try container.encode(multiRoundTrip, forKey: .multiRoundTrip)
            try container.encode(maximumConcurrentServerRequests, forKey: .maximumConcurrentServerRequests)
            try container.encodeIfPresent(tasks, forKey: .tasks)
            try container.encode(maximumContextInclusion, forKey: .maximumContextInclusion)
            try container.encodeMilliseconds(connectTimeout, forKey: .connectTimeoutMs)
            try container.encodeIfPresent(requestTimeout, forKey: .requestTimeout)
            if retryPolicy != .none {
                try container.encode(retryPolicy, forKey: .retryPolicy)
            }
        }

        /// How the client uses tasks.
        ///
        /// Its `Codable` form holds each duration in whole milliseconds:
        /// `minimumPollIntervalMs`, `maximumPollIntervalMs`,
        /// `defaultPollIntervalMs` and `requestedTimeToLiveMs`. A duration is
        /// rounded down to whole milliseconds, a positive one shorter than a
        /// millisecond is written as 1, and a negative one as 0.
        public struct TaskOptions: Hashable, Codable, Sendable {
            /// The shortest wait between two polls of a task, whatever the
            /// server suggests. Values below 10 milliseconds are clamped up to
            /// a 10-millisecond effective floor to prevent tight polling loops.
            public var minimumPollInterval: Duration {
                didSet { minimumPollInterval = max(.zero, minimumPollInterval) }
            }
            /// The longest wait between two polls of a task. If shorter than
            /// the effective minimum poll interval (at least 10 milliseconds),
            /// it is clamped up to that minimum.
            public var maximumPollInterval: Duration {
                didSet { maximumPollInterval = max(.zero, maximumPollInterval) }
            }
            /// The wait between polls when the server suggests none.
            public var defaultPollInterval: Duration {
                didSet { defaultPollInterval = max(.zero, defaultPollInterval) }
            }
            /// When to ask for a task at 2025-11-25, where the client decides.
            public var augmentation: Augmentation
            /// The lifetime to ask for at 2025-11-25; `nil` leaves it to the server.
            public var requestedTimeToLive: Duration? {
                didSet { requestedTimeToLive = requestedTimeToLive.map { max(.zero, $0) } }
            }

            /// When the client asks the server to run a tool call as a task
            /// (2025-11-25). It asks only when the server declares
            /// `tasks.requests.tools.call` and lists the tool with an
            /// `execution.taskSupport` that allows it; a tool the client has
            /// not listed on this connection is called without a task.
            ///
            /// Open to values this SDK does not know, which act as
            /// ``whenRequired``.
            public struct Augmentation: RawRepresentable, Hashable, Codable, Sendable,
                ExpressibleByStringLiteral, CustomStringConvertible
            {
                public let rawValue: String

                public init(rawValue: String) {
                    self.rawValue = rawValue
                }

                public init(stringLiteral value: String) {
                    self.rawValue = value
                }

                public var description: String { rawValue }

                /// Only for tools that require tasks. The default.
                public static let whenRequired: Augmentation = "whenRequired"
                /// For every tool that may run as a task.
                public static let whenSupported: Augmentation = "whenSupported"
                /// Never: a tool that requires tasks then fails with -32601.
                public static let never: Augmentation = "never"

                /// Whether to ask for a task for a tool with `support`.
                func augments(_ support: TaskSupport) -> Bool {
                    switch self {
                    case .never: return false
                    case .whenSupported: return support == .optional || support == .required
                    default: return support == .required
                    }
                }
            }

            /// Creates task options.
            ///
            /// - Parameters:
            ///   - minimumPollInterval: The shortest wait between task polls
            ///     (clamped to at least 10 milliseconds at runtime); defaults to
            ///     100 milliseconds.
            ///   - maximumPollInterval: The longest wait between task polls
            ///     (clamped up to the effective minimum if smaller); defaults to
            ///     30 seconds.
            ///   - defaultPollInterval: The wait between polls when the server
            ///     suggests none; defaults to 1 second.
            ///   - augmentation: When to request task execution for tool calls
            ///     at 2025-11-25; defaults to ``Augmentation/whenRequired``.
            ///   - requestedTimeToLive: The task lifetime to request at
            ///     2025-11-25, or `nil` to leave it to the server.
            public init(
                minimumPollInterval: Duration = .milliseconds(100),
                maximumPollInterval: Duration = .seconds(30),
                defaultPollInterval: Duration = .seconds(1),
                augmentation: Augmentation = .whenRequired,
                requestedTimeToLive: Duration? = nil
            ) {
                self.minimumPollInterval = max(.zero, minimumPollInterval)
                self.maximumPollInterval = max(.zero, maximumPollInterval)
                self.defaultPollInterval = max(.zero, defaultPollInterval)
                self.augmentation = augmentation
                self.requestedTimeToLive = requestedTimeToLive.map { max(.zero, $0) }
            }

            private enum CodingKeys: String, CodingKey {
                case minimumPollIntervalMs, maximumPollIntervalMs, defaultPollIntervalMs, augmentation
                case requestedTimeToLiveMs
                // The `Duration` form of prereleases, still read.
                case minimumPollInterval, maximumPollInterval, defaultPollInterval
                case legacyRequestedTimeToLive = "requestedTTL"
            }

            public func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encodeMilliseconds(minimumPollInterval, forKey: .minimumPollIntervalMs)
                try container.encodeMilliseconds(maximumPollInterval, forKey: .maximumPollIntervalMs)
                try container.encodeMilliseconds(defaultPollInterval, forKey: .defaultPollIntervalMs)
                try container.encode(augmentation, forKey: .augmentation)
                try container.encodeMilliseconds(requestedTimeToLive, forKey: .requestedTimeToLiveMs)
            }

            /// Decodes the options; missing keys take defaults, and invalid
            /// present durations throw `DecodingError`. Options saved by a
            /// prerelease, with durations in `Duration`'s own `Codable` form
            /// under the property names, still decode.
            public init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                let defaults = TaskOptions()
                minimumPollInterval =
                    try container.decodeConfigurationDuration(forKey: .minimumPollIntervalMs, legacyKey: .minimumPollInterval)
                    ?? defaults.minimumPollInterval
                maximumPollInterval =
                    try container.decodeConfigurationDuration(forKey: .maximumPollIntervalMs, legacyKey: .maximumPollInterval)
                    ?? defaults.maximumPollInterval
                defaultPollInterval =
                    try container.decodeConfigurationDuration(forKey: .defaultPollIntervalMs, legacyKey: .defaultPollInterval)
                    ?? defaults.defaultPollInterval
                augmentation =
                    try container.decodeIfPresent(Augmentation.self, forKey: .augmentation) ?? defaults.augmentation
                requestedTimeToLive = try container.decodeConfigurationDuration(
                    forKey: .requestedTimeToLiveMs, legacyKey: .legacyRequestedTimeToLive)
            }

            /// The lowest effective poll interval ``pollInterval(suggested:)`` returns,
            /// preventing tight CPU spin loops when misconfigured or when a server
            /// suggests zero or a negative duration.
            static let pollIntervalFloor: Duration = .milliseconds(10)

            /// The wait before the next poll, from the server's suggestion.
            func pollInterval(suggested: Duration?) -> Duration {
                let lower = max(minimumPollInterval, Self.pollIntervalFloor)
                let upper = max(maximumPollInterval, lower)
                let suggested = suggested ?? defaultPollInterval
                return min(max(suggested, lower), upper)
            }
        }

        /// How the client answers input-required results (SEP-2322).
        ///
        /// When enabled, ``Client/send(_:)`` fulfills the input requests of a
        /// `tools/call`, `prompts/get` or `resources/read` result with the
        /// registered sampling, elicitation and roots handlers, and retries
        /// the request with the responses and the echoed `requestState`
        /// until the result is complete.
        public struct MultiRoundTripOptions: Hashable, Codable, Sendable {
            /// Whether the client retries by itself. When `false`, ``Client/send(_:)``
            /// returns input-required results, and the convenience methods
            /// `callTool`, `getPrompt` and `readResource` throw for them.
            public var isEnabled: Bool
            /// The most retries before the request fails. Clamped to at least one.
            /// Set ``isEnabled`` to false to disable automatic round trips.
            public var maximumRounds: Int {
                didSet { maximumRounds = max(1, maximumRounds) }
            }
            /// The most input requests one result may carry. A result with
            /// more fails the request before any handler runs. Zero permits no
            /// input requests; negative values clamp to zero.
            public var maximumInputRequests: Int {
                didSet { maximumInputRequests = max(0, maximumInputRequests) }
            }

            /// Creates multi round-trip options.
            ///
            /// - Parameters:
            ///   - isEnabled: Whether the client automatically answers
            ///     input-required results and retries; defaults to `true`.
            ///   - maximumRounds: The maximum number of retry rounds before
            ///     failing; defaults to 10.
            ///   - maximumInputRequests: The maximum number of input requests
            ///     accepted in a single result; defaults to 16.
            public init(isEnabled: Bool = true, maximumRounds: Int = 10, maximumInputRequests: Int = 16) {
                self.isEnabled = isEnabled
                self.maximumRounds = max(1, maximumRounds)
                self.maximumInputRequests = max(0, maximumInputRequests)
            }

            private enum CodingKeys: String, CodingKey {
                case isEnabled
                case maximumRounds
                case maximumInputRequests
            }

            /// Decodes the options; missing keys take their defaults.
            public init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                let defaults = MultiRoundTripOptions()
                isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? defaults.isEnabled
                maximumRounds =
                    try container.decodeConfigurationCount(forKey: .maximumRounds, defaultValue: defaults.maximumRounds)
                maximumInputRequests =
                    try container.decodeConfigurationCount(
                        forKey: .maximumInputRequests, defaultValue: defaults.maximumInputRequests, minimumValue: 0)
            }
        }
    }

    /// How the client opens a connection.
    ///
    /// Frozen: no case is added in 1.x (a new protocol era is a major release).
    public enum ProtocolMode: Hashable, Codable, Sendable {
        /// Uses the `initialize` handshake (2025-11-25 and earlier).
        case handshake
        /// Sends `server/discover` at the newest stateless revision, retries
        /// once with a version the server lists on -32022, and falls back to
        /// `initialize` when the server does not serve a stateless revision:
        /// it answers with a JSON-RPC error, lists only handshake revisions,
        /// refuses the request with HTTP 400, 404 or 405, or does not answer
        /// within ``Configuration/discoveryTimeout``. Other transport errors,
        /// such as authorization failures, 429 or 5xx, are rethrown.
        /// The default.
        case automatic
        /// Uses one stateless revision; fails with
        /// ``MCPError/unsupportedProtocolVersion(supported:requested:)`` if the
        /// server does not serve it. Never retries or falls back.
        case stateless(version: String)

        private enum StatelessCodingKeys: String, CodingKey {
            case version = "_0"
        }
    }

    /// Renamed to ``Implementation``.
    @available(*, unavailable, renamed: "Implementation")
    public typealias Info = Implementation

    /// The client capabilities
    public struct Capabilities: Hashable, Codable, Sendable {
        /// The roots capabilities
        public struct Roots: Hashable, Codable, Sendable {
            /// Whether the client declares support for `notifications/roots/list_changed`
            /// when the list of roots changes.
            ///
            /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/roots
            public var listChanged: Bool

            /// Creates a roots capability.
            ///
            /// - Parameter listChanged: Whether the client declares support for
            ///   `notifications/roots/list_changed`; defaults to `false`.
            public init(listChanged: Bool = false) {
                self.listChanged = listChanged
            }

            private enum CodingKeys: String, CodingKey {
                case listChanged
            }

            public init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                listChanged = try container.decodeFlag(forKey: .listChanged)
            }

            public func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encodeFlag(listChanged, forKey: .listChanged)
            }
        }

        /// The sampling capabilities
        public struct Sampling: Hashable, Sendable {
            /// Tools sub-capability for sampling
            public struct Tools: Hashable, Codable, Sendable {
                /// Creates a sampling tools sub-capability.
                public init() {}
            }

            /// Context sub-capability for sampling
            public struct Context: Hashable, Codable, Sendable {
                /// Creates a sampling context sub-capability.
                public init() {}
            }

            /// Whether tools are supported in sampling
            public var tools: Tools?
            /// Whether context is supported in sampling
            public var context: Context?

            /// Creates a sampling capability.
            ///
            /// - Parameters:
            ///   - tools: Non-`nil` if the client supports tools in sampling.
            ///   - context: Non-`nil` if the client supports context inclusion in sampling.
            public init(tools: Tools? = nil, context: Context? = nil) {
                self.tools = tools
                self.context = context
            }
        }

        /// The elicitation capabilities
        public struct Elicitation: Hashable, Sendable {
            /// Form-based elicitation sub-capability
            public struct Form: Hashable, Codable, Sendable {
                /// Creates a form elicitation sub-capability.
                public init() {}
            }

            /// URL-based elicitation sub-capability
            public struct URLMode: Hashable, Codable, Sendable {
                /// Creates a URL elicitation sub-capability.
                public init() {}
            }

            /// Renamed to ``URLMode``. This unavailable alias shadows `Foundation.URL` inside `Client.Capabilities.Elicitation`.
            @available(*, unavailable, renamed: "URLMode")
            public typealias URL = URLMode

            /// Whether form-based elicitation is supported
            public var form: Form?
            /// Whether URL-based elicitation is supported
            public var url: URLMode?

            /// Creates an elicitation capability.
            ///
            /// By default only form-based elicitation is declared.
            ///
            /// - Parameters:
            ///   - form: Non-`nil` if the client supports form-based elicitation;
            ///     defaults to an empty ``Form``.
            ///   - url: Non-`nil` if the client supports URL-based elicitation.
            public init(form: Form? = .enabled, url: URLMode? = nil) {
                self.form = form
                self.url = url
            }
        }

        /// Whether the client supports sampling
        ///
        /// > Important: Sampling is deprecated by the specification (SEP-2577) and can be removed
        ///   in the first revision released on or after 2027-07-28. It works on every revision that
        ///   has it. To migrate, call the API of an LLM provider from the server.
        public var sampling: Sampling?
        /// Whether the client supports elicitation
        public var elicitation: Elicitation?
        /// Experimental features supported by the client
        public var experimental: [String: Value]?
        /// Whether the client supports roots
        ///
        /// > Important: Roots is deprecated by the specification (SEP-2577) and can be removed in
        ///   the first revision released on or after 2027-07-28. It works on every revision that has
        ///   it. To migrate, pass directories or files in tool arguments, resource URIs or server
        ///   configuration.
        public var roots: Capabilities.Roots?
        /// Protocol extensions supported by the client, keyed by extension
        /// identifier (for example `io.modelcontextprotocol/tasks`), with
        /// extension-defined settings (SEP-2133).
        public var extensions: [String: Value]?

        /// Creates empty client capabilities.
        public init() {
            self.sampling = nil
            self.elicitation = nil
            self.experimental = nil
            self.roots = nil
            self.extensions = nil
        }

        /// Creates client capabilities.
        ///
        /// - Parameters:
        ///   - sampling: Sampling capabilities, if supported.
        ///   - elicitation: Elicitation capabilities, if supported.
        ///   - experimental: Experimental capabilities keyed by feature name.
        ///   - roots: Roots capabilities, if supported.
        ///   - extensions: Protocol extensions keyed by extension identifier.
        public init(
            sampling: Sampling? = nil,
            elicitation: Elicitation? = nil,
            experimental: [String: Value]? = nil,
            roots: Capabilities.Roots? = nil,
            extensions: [String: Value]? = nil
        ) {
            self.sampling = sampling
            self.elicitation = elicitation
            self.experimental = experimental
            self.roots = roots
            self.extensions = extensions
        }
    }

    /// The connection to the server
    private var connection: (any Transport)?
    /// The logger for the client
    var logger: Logger? { connection?.logger }

    /// The client's implementation information.
    public nonisolated let info: Implementation
    /// Replaced by ``info``.
    @available(*, unavailable, message: "Use info.name")
    public nonisolated var name: String { fatalError() }
    /// Replaced by ``info``.
    @available(*, unavailable, message: "Use info.title")
    public nonisolated var title: String? { fatalError() }
    /// Replaced by ``info``.
    @available(*, unavailable, message: "Use info.version")
    public nonisolated var version: String { fatalError() }

    /// The client capabilities.
    public private(set) var capabilities: Client.Capabilities
    /// The client configuration
    public nonisolated let configuration: Configuration

    /// What ``connect(transport:)`` learned about the server, or `nil` while
    /// disconnected or before ``connect(transport:)`` returns.
    public private(set) var connectionInfo: ConnectionInfo?
    /// Whether the client has an open connection.
    public var isConnected: Bool { connectionInfo != nil }

    /// The server capabilities, known after negotiation.
    var serverCapabilities: Server.Capabilities?
    /// The negotiated protocol version, known after negotiation.
    var negotiatedProtocolVersion: String?
    /// The server implementation, known after negotiation.
    private var serverInfo: Implementation?
    /// The lowest log level the server should send, carried in the `_meta` of
    /// every 2026-07-28 request: ``Configuration/logLevel``, until
    /// ``setLoggingLevel(_:)`` changes it. ``connect(transport:)`` starts from
    /// `configuration.logLevel` again.
    public private(set) var logLevel: LogLevel?
    /// Callers of ``waitUntilDisconnected()`` waiting for the current connection to end.
    private var disconnectWaiters: [CheckedContinuation<Void, any Swift.Error>] = []
    /// The ``waitUntilDisconnected()`` calls waiting for the connection to end. Tests wait on it.
    var disconnectWaiterCount: Int { disconnectWaiters.count }
    /// The server instructions
    private var instructions: String?
    /// The background `subscriptions/listen` stream (2026-07-28): the list
    /// changes the client has handlers for, and the subscribed resources.
    private(set) var notificationStream: Subscription?
    /// The filter requested for `notificationStream`.
    private var notificationStreamRequest: SubscriptionFilter?
    /// The filter of the stream being opened, or of the open one; `nil` when none.
    private var notificationStreamFilter: SubscriptionFilter?
    /// Incremented on each change, so stale openings are discarded.
    private var notificationStreamGeneration = 0
    /// Failures in a row to open or keep the stream; sets the retry delay.
    private(set) var notificationStreamFailures = 0
    /// When the background stream, or the one it replaced, was opened.
    private var notificationStreamSince: ContinuousClock.Instant?
    /// The pending reopen of a stream that failed.
    private(set) var notificationStreamRetry: Task<Void, Never>?
    /// In-flight background `openNotificationStream` tasks keyed by
    /// `notificationStreamGeneration`, cancelled when superseded (once a
    /// working stream is open or none is wanted) or when the connection closes.
    private var pendingNotificationStreamOpens: [Int: Task<Void, Never>] = [:]
    /// Whether any background notification stream open task is in flight (for tests).
    var hasPendingNotificationStreamOpens: Bool { !pendingNotificationStreamOpens.isEmpty }
    /// Whether a background notification stream retry timer is scheduled (for tests).
    var hasScheduledNotificationStreamRetry: Bool { notificationStreamRetry != nil }
    /// The current connection generation (for deterministic tests).
    var currentConnectionGeneration: Int { connectionGeneration }
    /// Replaced background streams that have not ended yet. Their
    /// notifications are delivered while the client still wants them: one
    /// the server sent before it registered the successor exists only on
    /// the replaced stream, so a notification sent during the overlap may
    /// arrive twice.
    private var retiredNotificationStreams: Set<ID> = []
    /// Resource URIs subscribed at 2026-07-28, in subscription order.
    private(set) var subscribedResources: [String] = []
    /// The subscribed URIs that `subscribeToResource` added and no stream has
    /// served yet; one is dropped when the last call waiting for it is cancelled.
    private var unservedResources: Set<ExactString> = []
    /// Resource URIs whose `resources/subscribe` succeeded on this handshake
    /// connection and that were not unsubscribed. Keyed by `ExactString` so
    /// canonically equivalent spellings stay distinct.
    private var handshakeSubscriptions: Set<ExactString> = []
    /// `subscribeToResource` calls waiting for a stream that names their URI.
    private(set) var resourceWaiters: [(id: UUID, uri: String, continuation: CheckedContinuation<Void, Swift.Error>)] = []
    /// An active multi round-trip exchange, uniquely identified by `token` so
    /// delayed cleanup of a cancelled exchange cannot clear a newer exchange
    /// that reuses the same root request ID.
    private struct ActiveRoundTrip {
        let token: UUID
        var currentID: ID
    }

    /// Multi round-trip exchanges in progress: first request id to its active state.
    private var roundTrips: [ID: ActiveRoundTrip] = [:]
    /// All wire request IDs and dispatch instants sent for each multi round-trip exchange,
    /// keyed by the first request id.
    private var roundTripRequestDispatches: [ID: [(id: ID, dispatchedAt: ContinuousClock.Instant)]] = [:]
    /// Cancels the task that runs an exchange's rounds, by first request id.
    private var roundTripCancellers: [ID: @Sendable () -> Void] = [:]
    /// Root request IDs of multi-round-trip exchanges currently suspended in
    /// `withRoundTrips` waiting for their first round to finish (for deterministic tests).
    private var roundTripsWaitingOnFirst: Set<ID> = []

    /// An `[start, end]` interval spent running local client input handlers
    /// (`fulfillInputRequests`) for a multi-round-trip request.
    private struct LocalInputInterval {
        let start: ContinuousClock.Instant
        let end: ContinuousClock.Instant
    }

    /// Tracks active and completed local input-handler waits for a multi-round-trip
    /// exchange (keyed by its root request ID), so `requestTimeout` excludes time
    /// waiting on user elicitation or local sampling.
    private struct LocalInputState {
        var active = 0
        var intervals: [LocalInputInterval] = []
        var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []

        mutating func resumeWaiters() {
            let pending = waiters
            waiters.removeAll()
            for waiter in pending {
                waiter.continuation.resume()
            }
        }
    }

    /// Local input-handler execution intervals and active waiters by root request ID.
    private var roundTripInputStates: [ID: LocalInputState] = [:]
    /// Waiters for `subscriptions/listen` acknowledgements, by request id.
    private var listenAcknowledgements:
        [ID: AsyncStream<Result<SubscriptionFilter, Swift.Error>>.Continuation] = [:]
    /// `x-mcp-header` arguments of listed tools, by tool name.
    private(set) var toolHeaderParameters: [String: [Tool.HeaderParameter]] = [:]
    /// The `execution.taskSupport` of each listed tool, for 2025-11-25 augmentation.
    private(set) var toolTaskSupport: [String: TaskSupport] = [:]
    /// Tool names logged as invalid (SEP-986).
    private var toolNameWarnings = ToolNameWarnings()
    /// Task pollers waiting for the next poll, by task id then token; a task
    /// notification with the same code points wakes them early.
    private var taskWakeups: [ExactString: [Int: ResponseSlot<Void>]] = [:]
    private var nextTaskWakeup = 0
    /// Active ``perform(_:)`` retry backoff sleeps, keyed by token; resumed with
    /// the disconnect/close error when the connection detaches.
    private var retryBackoffWakeups: [Int: ResponseSlot<Void>] = [:]
    private var nextRetryBackoffWakeup = 0
    /// `tools/call` requests awaiting their response.
    private(set) var pendingToolCalls: Set<ID> = []
    /// `tools/call` requests cancelled before their response arrived, oldest
    /// first: a late response that creates a task gets `tasks/cancel`.
    private var abandonedToolCalls: [ID] = []
    /// Currently tracked abandoned tool call IDs (for deterministic tests).
    var abandonedToolCallIDs: [ID] { abandonedToolCalls }
    /// Number of abandoned tool call responses that triggered `tasks/cancel` (for deterministic tests).
    private(set) var abandonedToolTaskCancelCount = 0
    /// Number of abandoned tool call responses whose payload finished inspection (for deterministic tests).
    private(set) var abandonedToolTaskInspectionCount = 0
    /// Number of off-actor abandoned task extractions that reached `finishAbandonedTaskExtraction`
    /// (incremented before the generation guard, for deterministic tests).
    private(set) var abandonedToolTaskFinishCount = 0
    /// Number of off-actor abandoned task extractions whose `finishAbandonedTaskExtraction` call
    /// returned so the extraction task can exit and release `resultData` (for deterministic tests).
    private(set) var abandonedToolTaskExitCount = 0
    /// Number of large abandoned tool call responses processed via the saturated inline backpressure
    /// branch (`abandonedTaskExtractions.count >= maxConcurrentAbandonedTaskExtractions`, for tests).
    private(set) var abandonedToolTaskSaturatedCount = 0
    /// Bounded pool of in-flight off-actor tasks extracting `taskId` from large abandoned tool responses.
    private static let maxConcurrentAbandonedTaskExtractions = 4
    private var abandonedTaskExtractions: [UInt64: Task<Void, Never>] = [:]
    private var nextAbandonedTaskExtractionToken: UInt64 = 0
    /// Optional test hook invoked after off-actor abandoned `taskId` extraction completes and
    /// before resuming on the `Client` actor (for deterministic generation-guard tests).
    private var afterAbandonedTaskExtraction: (@Sendable () async -> Void)?

    /// Installs a hook awaited after off-actor abandoned `taskId` extraction (for tests).
    func setAfterAbandonedTaskExtraction(_ hook: (@Sendable () async -> Void)?) {
        self.afterAbandonedTaskExtraction = hook
    }
    /// Tasks notified while no poller waited, oldest first, at most
    /// ``maxNotifiedTasks``: the next wait for one ends at once.
    private var notifiedTasks: [ExactString] = []
    private static let maxNotifiedTasks = 256
    /// Whether the connection uses a stateless revision (2026-07-28 and later),
    /// where every request carries its `_meta` envelope.
    var isStateless: Bool {
        negotiatedProtocolVersion.map { Version.profile(for: $0).usesRequestMeta } ?? false
    }

    /// A dictionary of type-erased notification handlers, keyed by method
    /// name; a message selects them only by the same code points.
    private var notificationHandlers: [ExactString: [(id: UUID, box: NotificationHandlerBox)]] = [:]
    /// Method handlers for server-to-client requests, by method name
    /// (`ExactString`, as above).
    private var methodHandlers: [ExactString: RequestHandlerBox<HandlerContext>] = [:]
    /// The task for the message handling loop
    private var task: Task<Void, Never>?
    /// Changes on every connect, disconnect and close of the connection. A
    /// message loop or a batch only acts on the connection while the
    /// generation it captured is current.
    private var connectionGeneration = 0

    /// A pending request paired with its per-registration identity token so
    /// delayed cancellation or send-failure cleanup cannot touch a newer
    /// request that reused the same ID on the same connection.
    private struct PendingRequestEntry {
        let token: UUID
        let request: AnyPendingRequest
    }

    /// A dictionary of type-erased pending requests, keyed by request ID
    private var pendingRequests: [ID: PendingRequestEntry] = [:]
    /// Registered requests not yet handed to the transport, mapped to their
    /// per-registration token. A request cancelled while here is never sent,
    /// and a stale `OutgoingRequest` whose token no longer matches is ignored.
    private var unsentRequests: [ID: UUID] = [:]
    /// The batches whose `withBatch` body is running, by batch id: the
    /// connection generation each was opened on and the requests added so far.
    private var openBatches: [Int: (generation: Int, requests: [OutgoingRequest])] = [:]
    private var nextBatchID = 0
    /// A running handler of a server-to-client request.
    private struct IncomingHandler {
        /// Tells this run from a later request that reuses the id.
        let token: UUID
        let task: Task<Void, Never>
    }

    /// Handlers of server-to-client requests that are still running.
    private var incomingRequests: [ID: IncomingHandler] = [:]
    /// Handlers that were cancelled, or whose connection closed, and have not
    /// returned yet. They keep their slot: a handler that reconnects is not
    /// cancelled, but it still runs.
    private var drainingIncomingRequests: Set<UUID> = []
    /// Server-to-client requests waiting for a free handler slot.
    private var queuedIncomingRequests: [Request<AnyMethod>] = []
    /// The most server-to-client requests that wait for a slot.
    static let incomingRequestBacklog = 64
    /// Tracks active and draining tasks for one class of out-of-band server
    /// response (`ping` replies or error refusals).
    private struct ImmediateResponsePool {
        var active: [UUID: Task<Void, Never>] = [:]
        var draining: Set<UUID> = []
        var didLogDrop = false
        var count: Int { active.count + draining.count }

        mutating func detach(sparing caller: UUID?) {
            for (token, task) in active where token != caller {
                task.cancel()
            }
            draining.formUnion(active.keys)
            active = [:]
            didLogDrop = false
        }
    }

    private enum ImmediateResponseKind {
        case ping
        case refusal

        var limit: Int {
            switch self {
            case .ping: Client.incomingPingLimit
            case .refusal: Client.incomingRefusalLimit
            }
        }

        var label: String {
            switch self {
            case .ping: "ping"
            case .refusal: "refusal"
            }
        }
    }

    /// Out-of-band `ping` replies in flight or draining.
    private var pingResponses = ImmediateResponsePool()
    /// Out-of-band error refusals in flight or draining.
    private var refusalResponses = ImmediateResponsePool()
    /// The most `ping` replies allowed in flight at once.
    static let incomingPingLimit = 64
    /// The most error refusals allowed in flight at once.
    static let incomingRefusalLimit = 64
    /// Active plus draining `ping` response tasks (for tests).
    var inFlightPingResponseCount: Int { pingResponses.count }
    /// Active plus draining refusal response tasks (for tests).
    var inFlightRefusalResponseCount: Int { refusalResponses.count }
    /// Timeout-cancellation tasks currently in flight (for tests).
    private var inFlightTimeoutCancellations = 0
    var inFlightTimeoutCancellationCount: Int { inFlightTimeoutCancellations }
    /// Optional hook run inside spawned timeout-cancellation tasks before
    /// `sendTimeoutCancellation` executes (for deterministic race tests).
    private var beforeTimeoutCancellationHook: (@Sendable () async -> Void)?
    func setBeforeTimeoutCancellationHook(_ hook: (@Sendable () async -> Void)?) {
        beforeTimeoutCancellationHook = hook
    }
    /// Number of stale `transmit` failures ignored because generation or token changed (for tests).
    private(set) var ignoredStaleTransmitFailureCount = 0
    /// Number of stale `sendBatch` failure cleanups ignored because generation or token changed (for tests).
    private(set) var ignoredStaleBatchFailureCount = 0
    /// Number of stale `cancelCancelledTask` calls ignored because generation or token changed (for tests).
    private(set) var ignoredStaleCancelTaskCount = 0
    /// Number of stale identity-guarded `cancelRequest` calls ignored because the request was no longer active (for tests).
    private(set) var ignoredStaleCancelRequestCount = 0
    /// Number of responses ignored because the request ID was still in `unsentRequests` (for tests).
    private(set) var ignoredUnsentResponseCount = 0

    /// The most notifications buffered on each client notification queue (`inboundQueue`
    /// and `progressInboundQueue`) while handlers drain slowly, before newer notifications
    /// are dropped with a rate-limited warning.
    static let notificationQueueCapacity = 1024

    /// The most wire bytes buffered on each client notification queue while handlers
    /// drain slowly (an empty queue always accepts at least one notification).
    static let notificationQueueByteCapacity = 16 << 20

    private var liveNotificationQueueByteCapacity = Client.notificationQueueByteCapacity

    func setNotificationQueueByteCapacity(_ limit: Int) {
        liveNotificationQueueByteCapacity = max(1, limit)
    }

    private struct QueuedNotification: Sendable {
        enum Payload: Sendable {
            /// Used when the queue was empty on arrival so normal non-backed-up
            /// traffic never decodes twice.
            case decoded(Message<AnyNotification>)
            /// Used while notifications back up in the queue so retained memory
            /// stays proportional to `byteCount` (wire bytes) instead of holding
            /// up to 1,024 expanded `Value` trees simultaneously.
            case raw(Data)
        }

        let payload: Payload
        let byteCount: Int
        let progressToken: ProgressToken?
    }

    /// Notifications in arrival order. Their handlers run one at a time.
    private var inboundQueue: AsyncStream<QueuedNotification>.Continuation?
    private var inboundTask: Task<Void, Never>?
    /// `notifications/progress` messages in arrival order, dispatched on a
    /// dedicated serial queue so slow unrelated notification handlers cannot
    /// head-of-line block progress delivery or parked RPC responses.
    private var progressInboundQueue: AsyncStream<QueuedNotification>.Continuation?
    private var progressInboundTask: Task<Void, Never>?
    /// Total wire bytes currently queued in `inboundQueue`.
    private var queuedGeneralNotificationBytes = 0
    /// Total wire bytes currently queued in `progressInboundQueue`.
    private var queuedProgressNotificationBytes = 0
    /// Consecutive notifications dropped from `inboundQueue` in the current overflow burst.
    private var droppedGeneralNotificationsInBurst = 0
    /// Consecutive progress notifications dropped from `progressInboundQueue` in the current overflow burst.
    private var droppedProgressNotificationsInBurst = 0
    /// Total notifications dropped from `inboundQueue` (for deterministic tests).
    private(set) var droppedInboundNotificationCount = 0
    /// Total progress notifications dropped from `progressInboundQueue` (for deterministic tests).
    private(set) var droppedProgressNotificationCount = 0
    /// Number of stale `progressHandled` calls ignored because the connection
    /// generation changed (for deterministic tests).
    private(set) var staleProgressHandledCount = 0
    /// Requests sent from a progress notification handler. Their responses never
    /// wait for queued progress notifications, so that the handler can wait for them.
    private var immediateResponses: Set<ID> = []
    /// The progress tokens of requests in flight, recorded while progress
    /// handlers are registered.
    private var progressTokens: [ID: ProgressToken] = [:]
    /// Progress notifications queued and not yet handled, by token.
    private var queuedProgress: [ProgressToken: Int] = [:]
    /// Responses that arrived while progress notifications for the same request
    /// are still queued in `progressInboundQueue`.
    private enum IncomingResponse: Sendable {
        case decoded(Response<AnyMethod>)
        case rawSuccess(id: ID, resultData: Data)
    }

    /// A parked response paired with the originating request's registration token
    /// so draining `parkedResponses` can never resolve a newer request reusing the same ID.
    private struct ParkedResponse: Sendable {
        let incoming: IncomingResponse
        let id: ID
        let pendingToken: UUID
    }

    /// Responses that wait for the queued progress notifications of their
    /// request, by token.
    private var parkedResponses: [ProgressToken: [ParkedResponse]] = [:]
    /// Total number of responses currently parked behind queued progress (for tests).
    var parkedResponseCount: Int { parkedResponses.values.reduce(0) { $0 + $1.count } }
    /// Per-request progress streams backing ``RequestHandle/progress``, keyed by progress token.
    private var progressStreams:
        [ProgressToken: (owner: ID, continuation: AsyncStream<ProgressNotification.Parameters>.Continuation)] = [:]
    /// Reverse index from owning request ID to its active progress token.
    private var progressStreamTokens: [ID: ProgressToken] = [:]
    /// Progress token owners tracked for ``RequestTimeout/resetsOnProgress`` without
    /// consuming ``RequestHandle/progress``.
    private var progressTokenOwners: [ProgressToken: ID] = [:]
    /// Reverse index from owning request ID to its progress token for timeout tracking.
    private var requestProgressTokens: [ID: ProgressToken] = [:]
    /// Last monotonic instant a `notifications/progress` arrived for a pending request.
    private var lastProgressInstant: [ID: ContinuousClock.Instant] = [:]
    /// Discovery and initialize request IDs and dispatch instants sent while
    /// `connect(transport:)` is negotiating, in order, so `connectTimeout` can
    /// exclude transport authorization time across `server/discover` retries and
    /// `initialize` fallback.
    private var connectRequestDispatches: [(id: ID, dispatchedAt: ContinuousClock.Instant)] = []
    /// Injectable clock/sleep seam for deterministic timeout and retry tests.
    var sleeper: AsyncSleeper = .live

    private enum NotificationQueueKind: Equatable, Sendable {
        case general
        case progress
    }

    private struct NotificationQueueContext: Equatable, Sendable {
        let clientID: ObjectIdentifier
        let kind: NotificationQueueKind
        let generation: Int
    }

    /// Identifies which client, notification queue, and connection generation are currently running a handler.
    @TaskLocal private static var handlingNotificationQueue: NotificationQueueContext?
    /// The slot of the server-to-client request whose handler runs.
    @TaskLocal private static var incomingHandlerToken: UUID?

    /// Notifications the client itself handles inside the receive loop,
    /// before later messages: it only updates its state. Handlers registered
    /// for them run in the inbound queue, like any other.
    private static let inlineNotifications: Set<String> = [
        CancelledNotification.name, SubscriptionsAcknowledgedNotification.name,
        TaskStatusNotification.name, TaskUpdatedNotification.name,
        ProgressNotification.name,
    ]
    // Add reusable JSON encoder/decoder
    private let encoder = MCPJSON.makeEncoder()
    private let decoder = MCPJSON.makeDecoder()
    /// Whether the active transport consumes SEP-2243 HTTP headers in `TransportSendOptions.headers`.
    private var transportUsesHTTPHeaders = true
    /// Pre-encoded `Value` for immutable `info`, reused across stateless requests.
    private let encodedInfoValue: Value?
    /// Cached `Value` for `capabilities` (and whether the tasks extension was injected),
    /// avoiding repeated `Value(encoding:)` round-trips on stateless requests.
    private var cachedCapabilitiesValue: (capabilities: Capabilities, tasksExtension: Bool, value: Value)?
    /// Cached immutable base `_meta` envelope for stateless requests when callers pass no custom `_meta`.
    private var cachedBaseRequestMeta:
        (version: String, capabilities: Capabilities, tasksExtension: Bool, logLevel: LogLevel?, meta: Metadata)?

    /// Creates a client with its name, version, capabilities, and configuration.
    ///
    /// Prefer passing array literals for `capabilities` and `configuration`:
    /// ```swift
    /// let client = Client(
    ///     name: "my-client",
    ///     version: "1.0.0",
    ///     capabilities: [.elicitation],
    ///     configuration: [.strict, .tasks]
    /// )
    /// ```
    ///
    /// For additional implementation metadata (`title`, `description`,
    /// `websiteURL`, or `icons`), use ``init(info:capabilities:configuration:)``.
    ///
    /// - Parameters:
    ///   - name: The client's implementation name.
    ///   - version: The client's implementation version.
    ///   - capabilities: The capabilities the client declares to servers.
    ///   - configuration: Options controlling protocol negotiation, strictness,
    ///     concurrency, and tasks.
    public init(
        name: String,
        version: String,
        capabilities: Capabilities = [],
        configuration: Configuration = .default
    ) {
        self.init(
            info: Implementation(name: name, version: version),
            capabilities: capabilities,
            configuration: configuration
        )
    }

    /// Creates a client with its implementation information, capabilities,
    /// and configuration.
    ///
    /// - Parameters:
    ///   - info: The client's implementation information sent to servers.
    ///   - capabilities: The capabilities the client declares to servers.
    ///   - configuration: Options controlling protocol negotiation, strictness,
    ///     concurrency, and tasks.
    public init(
        info: Implementation,
        capabilities: Capabilities = [],
        configuration: Configuration = .default
    ) {
        self.info = info
        self.encodedInfoValue = try? Value(encoding: info)
        self.capabilities = capabilities
        self.configuration = configuration
        self.logLevel = configuration.logLevel
    }

    /// Replaced by ``init(info:capabilities:configuration:)``.
    @available(
        *, unavailable,
        message: "Pass title, description, websiteURL, or icons through Implementation: Client(info: Implementation(...), ...)"
    )
    public init(
        name: String,
        version: String,
        title: String? = nil,
        description: String? = nil,
        websiteUrl: String? = nil,
        icons: [Icon]? = nil,
        capabilities: Capabilities = Capabilities(),
        configuration: Configuration = .default
    ) {
        fatalError()
    }

    /// Replaced by ``connect(transport:)``.
    @available(*, unavailable, message: "connect(transport:) performs the initialize handshake")
    public func initialize() async throws -> Initialize.Result {
        fatalError()
    }

    /// What ``connect(transport:)`` learned about the server.
    public struct ConnectionInfo: Hashable, Sendable {
        /// The negotiated protocol version.
        public let protocolVersion: String
        /// The server's capabilities.
        public let capabilities: Server.Capabilities
        /// The server's implementation: from `initialize`, or from the
        /// `io.modelcontextprotocol/serverInfo` of `server/discover`. `nil` when
        /// a 2026-07-28 server does not send it.
        public let serverInfo: Implementation?
        /// The server's instructions, if any.
        public let instructions: String?
        /// Whether the connection is at 2026-07-28, without a handshake.
        public let isStateless: Bool

        /// Creates connection information.
        ///
        /// - Parameters:
        ///   - protocolVersion: The negotiated protocol version.
        ///   - capabilities: The server's declared capabilities.
        ///   - serverInfo: The server's implementation information, if provided.
        ///   - isStateless: Whether the connection uses a stateless revision
        ///     (2026-07-28 or later).
        ///   - instructions: Optional server instructions for the client.
        public init(
            protocolVersion: String,
            capabilities: Server.Capabilities,
            serverInfo: Implementation?,
            isStateless: Bool,
            instructions: String? = nil
        ) {
            self.protocolVersion = protocolVersion
            self.capabilities = capabilities
            self.serverInfo = serverInfo
            self.isStateless = isStateless
            self.instructions = instructions
        }
    }

    /// Connects to the server with `transport` and opens the protocol
    /// connection: `server/discover` or `initialize`, depending on
    /// ``Configuration/protocolMode``.
    ///
    /// The client calls the transport's ``Transport/connect()``, so pass one
    /// that is not connected yet: a transport serves one connection.
    ///
    /// If the client is already connected, it first disconnects the previous
    /// transport, and that connection's pending requests fail as they do with
    /// ``disconnect()``.
    ///
    /// If the transport later closes the connection, which it signals by
    /// finishing its receive stream, the client does what ``disconnect()``
    /// does and fails every pending request with ``MCPError/connectionClosed``.
    /// If the stream ended with an error, requests fail with that error
    /// instead, wrapped in ``MCPError/transportError(_:)`` unless it is an
    /// ``MCPError``. Call `connect(transport:)` again with a new transport to
    /// reconnect.
    ///
    /// - Parameter transport: The transport to connect with. Pass a transport
    ///   that is not connected yet.
    /// - Returns: What the client learned about the server.
    /// - Throws: The error the pending requests fail with when the connection
    ///   closes before the server answered; ``RequestTimeoutError`` if
    ///   ``Configuration/connectTimeout`` expires; ``MCPError/connectionClosed``
    ///   if ``disconnect()`` or another `connect(transport:)` runs while the
    ///   previous transport disconnects or this one connects;
    ///   ``MCPError/internalError(_:)`` if the server answers `initialize` with
    ///   a version that is not in ``Version/handshake``; or any error from
    ///   connecting the transport or opening the protocol connection. A
    ///   `connect(transport:)` that throws leaves the client disconnected: it
    ///   disconnects `transport` and stops the receive loop itself, so the
    ///   caller need not call ``disconnect()``.
    @discardableResult
    public func connect(transport: any Transport) async throws -> ConnectionInfo {
        // Release the previous connection, so that its transport and message
        // loop stop and its requests don't wait for a response.
        if connection != nil {
            let released = await releaseConnection()
            guard connectionGeneration == released else {
                throw MCPError.connectionClosed
            }
        }
        connectionGeneration += 1
        let generation = connectionGeneration
        // A reconnect negotiates afresh; requests must not carry the
        // previous connection's stateless `_meta`.
        connectionInfo = nil
        serverCapabilities = nil
        negotiatedProtocolVersion = nil
        serverInfo = nil
        instructions = nil
        self.connection = transport
        self.transportUsesHTTPHeaders = transport.consumesHTTPHeaders
        toolHeaderParameters = [:]
        logLevel = configuration.logLevel
        toolNameWarnings = ToolNameWarnings()
        connectRequestDispatches = []
        do {
            if let connectTimeout = configuration.connectTimeout {
                return try await runWithConnectTimeout(connectTimeout, transport: transport) {
                    try await self.openConnection(transport, generation: generation)
                }
            }
            return try await openConnection(transport, generation: generation)
        } catch {
            // Stop what the connection started, as disconnect() does, so that
            // nothing keeps the client and the transport alive. A disconnect()
            // or connect(transport:) that ran meanwhile has released it.
            if connectionGeneration == generation {
                let loop = task
                _ = await releaseConnection()
                _ = await loop?.value
            }
            throw error
        }
    }

    /// Connects `transport` and opens the protocol connection, for
    /// ``connect(transport:)``.
    private func openConnection(_ transport: any Transport, generation: Int) async throws -> ConnectionInfo {
        try Task.checkCancellation()
        guard connectionGeneration == generation else {
            throw MCPError.connectionClosed
        }
        try await transport.connect()
        if Task.isCancelled {
            await transport.disconnect()
            throw CancellationError()
        }
        guard connectionGeneration == generation else {
            await transport.disconnect()
            throw MCPError.connectionClosed
        }

        logger?.debug(
            "Client connected", metadata: ["name": "\(info.name)", "version": "\(info.version)"])

        // Notification handlers run in arrival order, outside the receive
        // loop, so that a handler may await a request on this client.
        // Progress notifications run on their own serial queue so slow
        // unrelated notification handlers cannot block progress delivery or
        // responses parked behind queued progress.
        let clientID = ObjectIdentifier(self)
        queuedGeneralNotificationBytes = 0
        queuedProgressNotificationBytes = 0
        droppedGeneralNotificationsInBurst = 0
        droppedProgressNotificationsInBurst = 0
        let (inbound, queue) = AsyncStream<QueuedNotification>.makeStream(
            bufferingPolicy: .bufferingOldest(Self.notificationQueueCapacity)
        )
        inboundQueue = queue
        inboundTask = Task {
            await Client.$handlingNotificationQueue.withValue(nil) {
                await Client.$incomingHandlerToken.withValue(nil) {
                    for await item in inbound {
                        // A handler that reconnected is not cancelled; the
                        // notifications queued behind it belong to the old connection.
                        if connectionGeneration != generation { break }
                        await Client.$handlingNotificationQueue.withValue(
                            NotificationQueueContext(clientID: clientID, kind: .general, generation: generation)
                        ) {
                            await self.handleQueuedNotification(item, kind: .general, generation: generation)
                        }
                    }
                }
            }
        }
        // `.bufferingOldest` is required for `progressInboundQueue`: when full, only the
        // incoming notification is dropped rather than evicting an already-queued message
        // whose `queuedProgress[token]` count was already incremented.
        let (progressInbound, progressQueue) = AsyncStream<QueuedNotification>.makeStream(
            bufferingPolicy: .bufferingOldest(Self.notificationQueueCapacity)
        )
        progressInboundQueue = progressQueue
        progressInboundTask = Task {
            await Client.$handlingNotificationQueue.withValue(nil) {
                await Client.$incomingHandlerToken.withValue(nil) {
                    for await item in progressInbound {
                        if connectionGeneration != generation { break }
                        await Client.$handlingNotificationQueue.withValue(
                            NotificationQueueContext(clientID: clientID, kind: .progress, generation: generation)
                        ) {
                            await self.handleQueuedNotification(item, kind: .progress, generation: generation)
                        }
                        if let token = item.progressToken {
                            await self.progressHandled(token, generation: generation)
                        }
                    }
                }
            }
        }

        // Start message handling loop
        task = Task {
            await Client.$handlingNotificationQueue.withValue(nil) {
                await Client.$incomingHandlerToken.withValue(nil) {
                    let connection = transport
                    var streamError: (any Swift.Error)?
                    // Read until the stream finishes, which means the transport is
                    // closed: receive() would return the same, finished stream.
                    do {
                        // Stop if cancelled, or if this connection was closed or replaced.
                        if !Task.isCancelled && connectionGeneration == generation {
                            let stream = await connection.receive()
                            for try await data in stream {
                                if Task.isCancelled || connectionGeneration != generation { break }

                                // Dispatch by first non-whitespace byte: skip batch decoding for single JSON objects,
                                // and decode clean success responses directly into their typed `M.Result` without
                                // materializing an intermediate `Value` tree. Include 0xEF for UTF-8 BOM-prefixed batches.
                                let firstByte = MCPJSON.firstNonWhitespaceByte(in: data)
                                if (firstByte == 0x5B || firstByte == 0xEF),
                                    let batchResponse = decodeBatchResponse(from: data)
                                {
                                    if batchResponse.malformedCount > 0 || batchResponse.invalidCount > 0 {
                                        var metadata: Logger.Metadata = [
                                            "malformedCount": "\(batchResponse.malformedCount)",
                                            "invalidCount": "\(batchResponse.invalidCount)",
                                        ]
                                        if !batchResponse.malformedIDSample.isEmpty {
                                            metadata["sampleIDs"] = .string(
                                                batchResponse.malformedIDSample.joined(separator: ", "))
                                        }
                                        logger?.warning(
                                            "Malformed or unexpected elements in batch received by client",
                                            metadata: metadata)
                                    }
                                    if batchResponse.nullIDErrorCount > 0 {
                                        logger?.warning(
                                            "Received response with null ID",
                                            metadata: ["count": "\(batchResponse.nullIDErrorCount)"]
                                        )
                                    }
                                    if batchResponse.ignoredResponseCount > 0 {
                                        logger?.warning(
                                            "Ignored unmatched or duplicate batch response(s)",
                                            metadata: ["count": "\(batchResponse.ignoredResponseCount)"]
                                        )
                                    }
                                    for response in batchResponse.responses {
                                        await deliver(.decoded(response))
                                    }
                                    for id in batchResponse.invalidAnswerIDs {
                                        await failInvalidResponse(for: id)
                                    }
                                } else if firstByte == 0x7B,
                                    let scanned = TopLevelJSONScanner.scan(data),
                                    scanned.jsonrpcIs2_0, !scanned.hasMethod, !scanned.hasError,
                                    let id = scanned.id, let resultRange = scanned.resultValueRange
                                {
                                    let base = data.startIndex
                                    let resultSlice = data[(base + resultRange.lowerBound)..<(base + resultRange.upperBound)]
                                    await deliver(.rawSuccess(id: id, resultData: resultSlice))
                                } else if let validated = try? decoder.decode(ValidatedResponse.self, from: data) {
                                    await deliver(.decoded(validated.response))
                                } else if let request = try? decoder.decode(AnyRequest.self, from: data) {
                                    startIncomingRequest(request, on: connection)
                                } else if let message = try? decoder.decode(AnyMessage.self, from: data) {
                                    if Self.inlineNotifications.contains(message.method) {
                                        await handleBuiltIn(message)
                                    }
                                    if notificationHandlers[ExactString(message.method)]?.isEmpty == false {
                                        if message.method == ProgressNotification.name {
                                            enqueueProgressNotification(message, rawData: data)
                                        } else {
                                            enqueueGeneralNotification(message, rawData: data)
                                        }
                                    }
                                } else {
                                    // An answer that does not decode (an error whose
                                    // code is missing or a string, neither `result`
                                    // nor `error`, no `jsonrpc`) fails the request it
                                    // names, which would otherwise wait for its timeout.
                                    let probe = try? decoder.decode(ResponseIDProbe.self, from: data)
                                    await failInvalidResponse(for: probe?.isAnswer == true ? probe?.id : nil)
                                    logUnexpectedMessage(data)
                                }
                            }
                        }
                    } catch {
                        logger?.error(
                            "Error in message handling loop", metadata: ["error": "\(LogRedaction.error(error))"])
                        streamError = error
                    }
                    self.logger?.debug("Client message handling loop task is terminating.")
                    await connectionDidClose(generation: generation, error: streamError)
                }
            }
        }

        // Open the protocol connection
        defer {
            if connectionGeneration == generation {
                connectRequestDispatches = []
            }
        }
        switch configuration.protocolMode {
        case .handshake:
            try await _initialize(generation: generation)
        case .automatic:
            try await discoverOrInitialize(Version.stateless[0], fallback: true, generation: generation)
        case .stateless(let version):
            try await discoverOrInitialize(version, fallback: false, generation: generation)
        }
        try Task.checkCancellation()
        guard connectionGeneration == generation else {
            throw MCPError.connectionClosed
        }
        let connectionInfo = ConnectionInfo(
            protocolVersion: negotiatedProtocolVersion ?? "",
            capabilities: serverCapabilities ?? .init(),
            serverInfo: serverInfo,
            isStateless: isStateless,
            instructions: instructions)
        self.connectionInfo = connectionInfo
        refreshNotificationStream()
        return connectionInfo
    }

    /// Waits until the current connection ends, and throws the error it ended with.
    ///
    /// Returns at once when the client is not connected. Otherwise, returns when
    /// ``disconnect()`` finishes, when another ``connect(transport:)`` replaces the
    /// connection, when the transport finishes its receive stream, or when the stream
    /// throws ``MCPError/connectionClosed``.
    ///
    /// The wait does not end when the calling task is cancelled: to close the connection
    /// on cancellation, call ``disconnect()`` from a cancellation handler.
    ///
    /// - Throws: Any error other than ``MCPError/connectionClosed`` that the
    ///   transport's receive stream threw, wrapped in
    ///   ``MCPError/transportError(_:)`` unless it is already an ``MCPError``.
    public func waitUntilDisconnected() async throws {
        guard isConnected else { return }
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, any Swift.Error>) in
            disconnectWaiters.append(continuation)
        }
    }

    /// Default maximum time ``disconnect()`` waits for best-effort cancellation
    /// of an active background `subscriptions/listen` stream before proceeding
    /// to disconnect the transport.
    static let defaultDisconnectStreamCancelTimeout: Duration = .milliseconds(500)
    /// Effective timeout for background listen-stream cancellation during
    /// ``disconnect()`` (injectable via ``setDisconnectStreamCancelTimeout(_:)``
    /// for deterministic tests).
    private var disconnectStreamCancelTimeout: Duration = Client.defaultDisconnectStreamCancelTimeout

    /// Overrides the timeout ``disconnect()`` waits for best-effort cancellation
    /// of an active background `subscriptions/listen` stream (for tests).
    func setDisconnectStreamCancelTimeout(_ timeout: Duration) {
        self.disconnectStreamCancelTimeout = timeout
    }

    /// Disconnects the client and cancels all pending requests.
    ///
    /// Call this when done with a connected client: until then, or until the
    /// transport closes the connection, the client's receive loop keeps the
    /// client and its transport alive.
    public func disconnect() async {
        let log = logger
        log?.debug("Initiating client disconnect...")
        // Capture the active listen stream and detach the connection
        // synchronously BEFORE any `await`, so a concurrent `connect(transport:)`
        // cannot be clobbered when teardown resumes.
        let wasStateless = isStateless
        let usesStandardHeaders =
            transportUsesHTTPHeaders
            && (negotiatedProtocolVersion.map { Version.profile(for: $0).usesStandardHeaders } ?? false)
        let activeStream = notificationStream
        let streamCancelTimeout = disconnectStreamCancelTimeout
        let closed = detachConnection(sparingCaller: true)

        // Resume continuations synchronously before any suspension point.
        closed.fail(with: MCPError.connectionClosed)
        log?.debug("Pending requests cancelled.")

        // Best-effort bounded cancellation of the background listen stream on
        // the captured transport so a wedged send() cannot hang disconnect().
        // The calling handler task (if any) is spared until this step finishes
        // so it does not trip the cancellation handler before sending.
        if let stream = activeStream, let conn = closed.transport {
            await cancelNotificationStreamOnDisconnect(
                streamID: stream.id,
                on: conn,
                isStateless: wasStateless,
                usesStandardHeaders: usesStandardHeaders,
                timeout: streamCancelTimeout,
                logger: log
            )
        }

        // Cancel the task
        closed.task?.cancel()
        log?.debug("Message loop task cancellation requested.")

        // Disconnect the transport *before* awaiting the task
        // This should ensure the transport stream is finished, unblocking the loop.
        if let conn = closed.transport {
            await conn.disconnect()
            log?.debug("Transport disconnected.")
        } else {
            log?.debug("No active transport connection to disconnect.")
        }

        // Await the task completion *after* transport disconnect
        _ = await closed.task?.value
        log?.debug("Client message loop task finished.")

        // Cancel spared caller tasks only after transport teardown completes so
        // `conn.disconnect()` never runs under `Task.isCancelled == true`.
        for spared in closed.sparedTasks {
            spared.cancel()
        }

        closed.resumeDisconnectWaiters(with: .success(()))
        log?.debug("Client disconnect complete.")
    }

    /// Best-effort bounded cancellation of an active background listen stream
    /// during ``disconnect()`` on the detached transport `transport`.
    private nonisolated func cancelNotificationStreamOnDisconnect(
        streamID: ID,
        on transport: any Transport,
        isStateless: Bool,
        usesStandardHeaders: Bool,
        timeout: Duration,
        logger: Logger?
    ) async {
        let slot = ResponseSlot<Void>()
        let clampedTimeout = AsyncSleeper.clamp(timeout)
        let sendTask = Task {
            guard !Task.isCancelled else { return }
            if isStateless, await transport.abandonRequest(streamID) {
                slot.resolve(.success(()))
                return
            }
            guard !Task.isCancelled else { return }
            let notification = CancelledNotification.message(
                .init(requestID: streamID, reason: "Subscription cancelled")
            )
            guard let data = try? MCPJSON.makeEncoder().encode(notification) else {
                slot.resolve(.success(()))
                return
            }
            let options =
                usesStandardHeaders
                ? TransportSendOptions(headers: [HTTPHeaderName.mcpMethod: CancelledNotification.name])
                : TransportSendOptions()
            guard !Task.isCancelled else { return }
            do {
                try await transport.send(data, options: options)
            } catch MCPError.notConnected, MCPError.connectionClosed {
                // Transport already closed during disconnect; nothing to log.
            } catch is CancellationError {
                // Disconnect stream cancellation timed out or caller was cancelled.
            } catch {
                logger?.debug(
                    "Failed to send cancellation notification on disconnect",
                    metadata: ["requestId": "\(LogRedaction.peerID(streamID))", "error": "\(LogRedaction.error(error))"])
            }
            slot.resolve(.success(()))
        }
        let timerTask = Task {
            do {
                try await Task.sleep(for: clampedTimeout)
                if slot.resolve(.success(())) {
                    logger?.debug(
                        "Timed out cancelling notification stream on disconnect",
                        metadata: ["requestId": "\(LogRedaction.peerID(streamID))", "timeout": "\(clampedTimeout)"])
                }
            } catch {
                // Cancelled before timeout; sendTask or caller cancellation resolves the slot.
            }
        }
        defer {
            sendTask.cancel()
            timerTask.cancel()
        }
        _ = try? await withTaskCancellationHandler {
            try await slot.value()
        } onCancel: {
            sendTask.cancel()
            timerTask.cancel()
            slot.resolve(.success(()))
        }
    }

    /// What is left to finish once the state of a connection is cleared.
    private struct ClosedConnection {
        let transport: (any Transport)?
        let task: Task<Void, Never>?
        let sparedTasks: [Task<Void, Never>]
        let pendingRequests: [AnyPendingRequest]
        let roundTripCancellers: [@Sendable () -> Void]
        let resourceWaiters: [CheckedContinuation<Void, Swift.Error>]
        let listenAcknowledgements: [AsyncStream<Result<SubscriptionFilter, Swift.Error>>.Continuation]
        let taskWakeups: [ResponseSlot<Void>]
        let retryBackoffWakeups: [ResponseSlot<Void>]
        let disconnectWaiters: [CheckedContinuation<Void, any Swift.Error>]

        /// Fails the requests, `subscribeToResource` calls, task pollers, and
        /// sleeping retry backoffs that waited for the connection.
        func fail(with error: Swift.Error) {
            for request in pendingRequests {
                request.resume(throwing: error)
            }
            // Cancel multi-round-trip loops after pending requests are failed so
            // an in-flight round receives `error` rather than `CancellationError`,
            // while any between-round input handlers are still cancelled.
            for cancel in roundTripCancellers {
                cancel()
            }
            for waiter in resourceWaiters {
                waiter.resume(throwing: error)
            }
            for ack in listenAcknowledgements {
                ack.yield(.failure(error))
                ack.finish()
            }
            for slot in taskWakeups {
                slot.resolve(.failure(error))
            }
            for slot in retryBackoffWakeups {
                slot.resolve(.failure(error))
            }
        }

        /// Resumes callers of ``Client/waitUntilDisconnected()``.
        func resumeDisconnectWaiters(with outcome: Result<Void, any Swift.Error>) {
            for waiter in disconnectWaiters {
                waiter.resume(with: outcome)
            }
        }
    }

    /// Forgets the background stream and its retry, and takes the
    /// `subscribeToResource` calls waiting for it, for the caller to fail.
    private func closeNotificationStream() -> (
        stream: Subscription?, waiters: [CheckedContinuation<Void, Swift.Error>]
    ) {
        let stream = notificationStream
        notificationStream = nil
        notificationStreamRequest = nil
        notificationStreamFilter = nil
        notificationStreamGeneration += 1
        notificationStreamFailures = 0
        notificationStreamSince = nil
        notificationStreamRetry?.cancel()
        notificationStreamRetry = nil
        for openTask in pendingNotificationStreamOpens.values {
            openTask.cancel()
        }
        pendingNotificationStreamOpens = [:]
        retiredNotificationStreams = []
        subscribedResources = []
        unservedResources = []
        let waiters = resourceWaiters.map(\.continuation)
        resourceWaiters = []
        return (stream, waiters)
    }

    /// Clears the state of the current connection and stops its handlers.
    /// There is no suspension point, so nothing registers on the connection
    /// in between. The caller disconnects the transport and fails what the
    /// connection leaves.
    ///
    /// - Parameter sparingCaller: Whether the handler that calls this, to
    ///   reconnect, keeps running. Its task is not cancelled.
    private func detachConnection(sparingCaller: Bool) -> ClosedConnection {
        let detachedGeneration = connectionGeneration
        connectionGeneration += 1
        let transport = connection
        let loopTask = task
        let pendingRequestsList = pendingRequests.values.map(\.request)
        let roundTripCancellersList = Array(roundTripCancellers.values)
        let resourceWaitersList = closeNotificationStream().waiters
        let listenAcknowledgementsList = Array(listenAcknowledgements.values)
        let taskWakeupsList = taskWakeups.values.flatMap(\.values)
        let retryBackoffWakeupsList = Array(retryBackoffWakeups.values)
        let disconnectWaitersList = disconnectWaiters

        self.disconnectWaiters = []
        self.listenAcknowledgements = [:]
        self.connectionInfo = nil
        self.serverCapabilities = nil
        self.negotiatedProtocolVersion = nil
        self.serverInfo = nil
        self.instructions = nil
        self.task = nil
        self.connection = nil
        self.transportUsesHTTPHeaders = true
        self.pendingRequests = [:]
        handshakeSubscriptions = []
        pendingToolCalls = []
        abandonedToolCalls = []
        for extraction in abandonedTaskExtractions.values {
            extraction.cancel()
        }
        abandonedTaskExtractions = [:]
        roundTripCancellers = [:]
        roundTrips = [:]
        roundTripRequestDispatches = [:]
        roundTripsWaitingOnFirst = []
        for var state in roundTripInputStates.values {
            state.resumeWaiters()
        }
        roundTripInputStates = [:]
        self.toolHeaderParameters = [:]
        // The next server may declare other tools, and sends its own task
        // notifications.
        toolTaskSupport = [:]
        taskWakeups = [:]
        retryBackoffWakeups = [:]
        notifiedTasks = []
        self.unsentRequests = [:]

        // Stop the handlers. They are not awaited: disconnect may be called
        // from one of them.
        var sparedTasks: [Task<Void, Never>] = []
        let caller = sparingCaller ? Client.incomingHandlerToken : nil
        for handler in incomingRequests.values {
            if handler.token == caller {
                sparedTasks.append(handler.task)
            } else {
                handler.task.cancel()
            }
        }
        // They keep their slots until they return, also on the next connection.
        drainingIncomingRequests.formUnion(incomingRequests.values.map(\.token))
        incomingRequests = [:]
        queuedIncomingRequests = []
        if let caller {
            if let pingTask = pingResponses.active[caller] { sparedTasks.append(pingTask) }
            if let refusalTask = refusalResponses.active[caller] { sparedTasks.append(refusalTask) }
        }
        pingResponses.detach(sparing: caller)
        refusalResponses.detach(sparing: caller)
        immediateResponses = []
        progressTokens = [:]
        queuedProgress = [:]
        parkedResponses = [:]
        let streamsToFinish = progressStreams.values.map(\.continuation)
        progressStreams = [:]
        progressStreamTokens = [:]
        progressTokenOwners = [:]
        requestProgressTokens = [:]
        lastProgressInstant = [:]
        connectRequestDispatches = []
        for continuation in streamsToFinish {
            continuation.finish()
        }
        let transportLogger = transport?.logger
        flushDroppedNotificationSummary(for: .general, logger: transportLogger)
        flushDroppedNotificationSummary(for: .progress, logger: transportLogger)
        queuedGeneralNotificationBytes = 0
        queuedProgressNotificationBytes = 0
        inboundQueue?.finish()
        inboundQueue = nil
        let clientID = ObjectIdentifier(self)
        if sparingCaller
            && Client.handlingNotificationQueue
                == NotificationQueueContext(clientID: clientID, kind: .general, generation: detachedGeneration)
        {
            if let inboundTask { sparedTasks.append(inboundTask) }
        } else {
            inboundTask?.cancel()
        }
        inboundTask = nil
        progressInboundQueue?.finish()
        progressInboundQueue = nil
        if sparingCaller
            && Client.handlingNotificationQueue
                == NotificationQueueContext(clientID: clientID, kind: .progress, generation: detachedGeneration)
        {
            if let progressInboundTask { sparedTasks.append(progressInboundTask) }
        } else {
            progressInboundTask?.cancel()
        }
        progressInboundTask = nil
        return ClosedConnection(
            transport: transport,
            task: loopTask,
            sparedTasks: sparedTasks,
            pendingRequests: pendingRequestsList,
            roundTripCancellers: roundTripCancellersList,
            resourceWaiters: resourceWaitersList,
            listenAcknowledgements: listenAcknowledgementsList,
            taskWakeups: taskWakeupsList,
            retryBackoffWakeups: retryBackoffWakeupsList,
            disconnectWaiters: disconnectWaitersList)
    }

    /// Releases the current connection before `connect(transport:)` uses a
    /// new one. Unlike ``disconnect()``, this does not cancel the handler
    /// that called it nor wait for the message loop, which stops at its next
    /// message because the connection generation changed.
    ///
    /// - Returns: The connection generation after the release.
    private func releaseConnection() async -> Int {
        let closed = detachConnection(sparingCaller: true)
        let released = connectionGeneration
        closed.task?.cancel()
        await closed.transport?.disconnect()
        closed.fail(with: MCPError.connectionClosed)
        closed.resumeDisconnectWaiters(with: .success(()))
        return released
    }

    /// Handles the end of the message loop when the transport finished its
    /// stream, normally or by throwing: does what ``disconnect()`` does and
    /// fails what waited for the connection with the stream's error, or
    /// ``MCPError/connectionClosed``. Does nothing if ``disconnect()`` or a
    /// later ``connect(transport:)`` already closed this connection.
    private func connectionDidClose(generation: Int, error: (any Swift.Error)?) async {
        guard connectionGeneration == generation else { return }

        let failure: MCPError
        if let error = error as? MCPError {
            failure = error
        } else if let error {
            failure = .transportError(error)
        } else {
            failure = .connectionClosed
        }
        let disconnectOutcome: Result<Void, any Swift.Error> =
            if case .connectionClosed = failure {
                .success(())
            } else {
                .failure(failure)
            }
        let closed = detachConnection(sparingCaller: false)

        // Close the transport before resuming the callers, so that a caller
        // that retries with the same transport gets its connect() error at once.
        await closed.transport?.disconnect()
        closed.fail(with: failure)
        closed.resumeDisconnectWaiters(with: disconnectOutcome)
        closed.transport?.logger.warning(
            "Client connection closed by the transport",
            metadata: [
                "error": "\(LogRedaction.error(failure))",
                "failedRequests": "\(closed.pendingRequests.count)",
            ])
    }

    // MARK: - Handler Context

    /// The server-to-client request a handler serves.
    public struct HandlerContext: Sendable {
        /// Where a request a client handler serves came from.
        ///
        /// No other case is added in 1.x: an origin added in a later revision is ``unknown(_:)``.
        public enum Origin: Hashable, Sendable {
            /// A request the server sent (handshake revisions).
            case request(ID)
            /// An input request of an input-required result (SEP-2322): its key and the ID of
            /// the client's request that returned it.
            case inputRequest(key: String, requestID: ID)
            /// An input request of a task (SEP-2663): its key and the task's ID.
            case taskInput(key: String, taskID: String)
            /// An origin introduced in a later revision (for example, a view-host bridge).
            case unknown(String)
        }

        /// Where the request came from.
        public let origin: Origin

        /// The server's request ID for ``Origin/request(_:)``; `nil` otherwise.
        public var requestID: ID? {
            if case .request(let id) = origin { return id }
            return nil
        }

        /// The JSON-RPC method name of the request (for example `sampling/createMessage`),
        /// or `""` when constructed without one.
        public let method: String

        /// The protocol version of the connection.
        public let protocolVersion: String?

        /// The request's `_meta`.
        public let meta: Metadata?

        /// The capabilities the server declared during discovery or `initialize`, if known.
        public let serverCapabilities: Server.Capabilities?

        /// The server implementation, if it identified itself.
        public let serverInfo: Implementation?

        /// The feature profile of ``protocolVersion``.
        public var profile: ProtocolProfile? { protocolVersion.map(Version.profile(for:)) }

        /// Creates a handler context, for testing a client handler without a connection.
        ///
        /// - Parameters:
        ///   - origin: Where the request came from.
        ///   - method: The JSON-RPC method name of the request. Defaults to `""`.
        ///   - protocolVersion: The protocol version of the connection, if any.
        ///   - meta: The request's `_meta`, if any.
        ///   - serverCapabilities: The server's declared capabilities, if known.
        ///   - serverInfo: The server's implementation details, if known.
        public init(
            origin: Origin,
            method: String = "",
            protocolVersion: String? = nil,
            meta: Metadata? = nil,
            serverCapabilities: Server.Capabilities? = nil,
            serverInfo: Implementation? = nil
        ) {
            self.origin = origin
            self.method = method
            self.protocolVersion = protocolVersion
            self.meta = meta
            self.serverCapabilities = serverCapabilities
            self.serverInfo = serverInfo
        }
    }

    // MARK: - Registration

    /// Adds a handler for `notification`; handlers of one notification run in the order added.
    ///
    /// Notification handlers run one at a time, in arrival order; progress
    /// notifications (`notifications/progress`) run on their own serial queue so
    /// slow unrelated notification handlers do not block progress delivery or
    /// responses waiting on queued progress. Each queue buffers up to 1,024
    /// notifications and 16 MiB of wire payloads (always accepting at least one
    /// notification on an empty queue); if a slow handler lets a queue fill,
    /// newer notifications are dropped with a rate-limited warning while built-in
    /// protocol handling (cancellation, `RequestHandle.progress`, progress
    /// timeouts, task wakeups, and subscription acknowledgements) continues inline. A request with a
    /// progress token is answered only after its queued progress notifications
    /// that arrived first were handled, so a progress handler must not await a
    /// request with a progress token sent outside a progress notification
    /// handler: when its progress is queued behind the handler, its response
    /// waits for it and the handler waits forever. Start a `Task` for that wait
    /// instead.
    ///
    /// At 2026-07-28, adding or removing a list-changed handler updates the
    /// background `subscriptions/listen` stream.
    ///
    /// - Parameters:
    ///   - notification: The notification type to observe.
    ///   - handler: A closure called for each received notification of type `N`.
    /// - Returns: A ``NotificationHandlerRegistration`` whose
    ///   ``NotificationHandlerRegistration/remove()`` removes the handler.
    @discardableResult
    public func addNotificationHandler<N: Notification>(
        for notification: N.Type,
        _ handler: @escaping @Sendable (Message<N>) async throws -> Void
    ) -> NotificationHandlerRegistration {
        let key = ExactString(N.name)
        let id = UUID()
        let affectsStream = Self.listChangeMethods.contains(N.name)
        notificationHandlers[key, default: []].append((id: id, box: NotificationHandlerBox(handler)))
        if affectsStream {
            refreshNotificationStream()
        }
        return NotificationHandlerRegistration { [weak self] in
            await self?.removeNotificationHandler(for: key, id: id, refreshesStream: affectsStream)
        }
    }

    private func removeNotificationHandler(for key: ExactString, id: UUID, refreshesStream: Bool) {
        guard var entries = notificationHandlers[key] else { return }
        let before = entries.count
        entries.removeAll { $0.id == id }
        guard entries.count != before else { return }
        if entries.isEmpty {
            notificationHandlers.removeValue(forKey: key)
        } else {
            notificationHandlers[key] = entries
        }
        if refreshesStream {
            refreshNotificationStream()
        }
    }

    /// Replaced by ``addNotificationHandler(for:_:)``.
    @available(*, unavailable, message: "Use addNotificationHandler(for:_:), which returns a registration")
    @discardableResult
    public func onNotification<N: Notification>(
        _ type: N.Type,
        handler: @escaping @Sendable (Message<N>) async throws -> Void
    ) async -> Self {
        fatalError()
    }

    /// Sets the handler for server-to-client requests of `method`, replacing any existing handler.
    ///
    /// The handler also fulfills input requests of the same method at
    /// 2026-07-28. Before a `sampling/createMessage` handler runs, the client
    /// refuses the request with -32602 when it has `tools` or `toolChoice` and
    /// ``capabilities`` has no `sampling.tools`, or when its messages break the
    /// rules for tool uses and tool results. It lowers an `includeContext`
    /// above ``Configuration/maximumContextInclusion`` to that level. Elicitation requests
    /// and input requests for undeclared modes are refused with -32602 before the handler runs.
    ///
    /// - Parameters:
    ///   - method: The request method type to handle.
    ///   - handler: A closure that receives the decoded parameters and
    ///     ``HandlerContext`` and returns the method's result.
    public func setHandler<M: Method>(
        for method: M.Type,
        _ handler: @escaping @Sendable (M.Parameters, HandlerContext) async throws -> M.Result
    ) {
        methodHandlers[ExactString(M.name)] = RequestHandlerBox {
            [weak self] (request: Request<M>, context: HandlerContext) -> Response<M> in
            var params = request.params
            if let sampling = params as? CreateSamplingMessage.Parameters {
                try await self?.checkSamplingRequest(sampling)
                if let capped = await self?.cappingContext(of: sampling) as? M.Parameters {
                    params = capped
                }
            }
            if let elicitation = params as? CreateElicitation.Parameters {
                try await self?.checkElicitationRequest(elicitation)
            }
            let result = try await handler(params, context)
            return Response(id: request.id, result: result)
        }
    }

    /// Replaced by ``setHandler(for:_:)``.
    @available(*, unavailable, message: "Use setHandler(for:_:); the handler takes (parameters, context)")
    @discardableResult
    public func withMethodHandler<M: Method>(
        _ type: M.Type,
        handler: @escaping @Sendable (M.Parameters) async throws -> M.Result
    ) -> Self {
        fatalError()
    }

    /// Refuses elicitation modes the client did not declare, before any handler runs.
    private func checkElicitationRequest(_ params: CreateElicitation.Parameters) throws {
        guard InputRequest.elicitation(params).isSupported(by: capabilities) else {
            let mode = switch params {
            case .form(let params): params.mode ?? .form
            case .url(let params): params.mode
            case .unknown(let mode, _): mode
            }
            throw MCPError.invalidParams("The client did not declare elicitation mode '\(mode.rawValue)'")
        }
        // 2025-11-25 requires `elicitationId`; 2026-07-28 removed it.
        if !isStateless, case .url(let url) = params, url.elicitationID.isEmpty {
            throw MCPError.invalidParams("URL-mode elicitation requires elicitationId at this protocol version")
        }
    }

    /// Refuses a sampling request the client must not receive (SEP-1577).
    private func checkSamplingRequest(_ params: CreateSamplingMessage.Parameters) throws {
        if params.usesTools, capabilities.sampling?.tools == nil {
            throw MCPError.invalidParams(
                "The client did not declare sampling.tools, so the request cannot have tools or toolChoice")
        }
        if let problem = params.toolMessageProblem() {
            throw MCPError.invalidParams(problem)
        }
    }

    /// The sampling request with `includeContext` lowered to
    /// ``Configuration/maximumContextInclusion``.
    private func cappingContext(of params: CreateSamplingMessage.Parameters) -> CreateSamplingMessage.Parameters {
        params.capping(includeContext: configuration.maximumContextInclusion)
    }

    /// Sends a notification to the server.
    ///
    /// - Parameter notification: The notification message to send.
    /// - Throws: ``MCPError/notConnected`` when the client is not connected, or
    ///   any error from encoding or sending the notification.
    public func notify<N: Notification>(_ notification: Message<N>) async throws {
        guard let connection = connection else {
            throw MCPError.notConnected
        }

        let notificationData = try encoder.encode(notification)
        if transportUsesHTTPHeaders, let version = negotiatedProtocolVersion,
            Version.profile(for: version).usesStandardHeaders
        {
            try await connection.send(
                notificationData,
                options: TransportSendOptions(headers: [HTTPHeaderName.mcpMethod: notification.method]))
        } else {
            try await connection.send(notificationData)
        }
    }

    /// Send a response back to the server for a server-to-client request, on
    /// the transport the request came from
    private func send<M: Method>(_ response: Response<M>, on transport: any Transport) async throws {
        let responseData = try encoder.encode(response)
        try await transport.send(responseData)
    }

    // MARK: - Requests

    /// Sends a request and returns a ``RequestHandle`` that wraps both the request ID and the task.
    ///
    /// Use ``perform(_:)`` when you only need the response and do not need to
    /// inspect `id`, read ``RequestHandle/progress``, or call
    /// ``RequestHandle/cancel(reason:)``.
    ///
    /// Cancel the request with ``cancelRequest(_:reason:)``, passing the
    /// handle's `id`, or by cancelling the task that awaits its `value`.
    ///
    /// Example:
    /// ```swift
    /// let handle = try await client.send(request)
    /// // Later, to cancel:
    /// try await client.cancelRequest(handle.id, reason: "User cancelled")
    /// // Await the result:
    /// let result = try await handle.value
    /// ```
    ///
    /// - Parameter request: The request to send.
    /// - Returns: A ``RequestHandle`` containing the request ID and task.
    /// - Throws: ``MCPError/notConnected`` when the client is not connected,
    ///   ``MCPError/invalidRequest(_:)`` when another request with the same
    ///   `id` is already in flight, or an encoding error.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/cancellation
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/cancellation#transport-specific-cancellation
    public func send<M: Method>(_ request: Request<M>) throws -> RequestHandle<M.Result> {
        let (first, progress, registration) = try dispatch(request, trackProgressStream: true)
        let (task, identity) = withRoundTrips(request, first: first, registration: registration)
        return RequestHandle(
            id: request.id,
            method: request.method,
            task: task,
            progress: progress,
            client: self,
            registrationIdentity: identity
        )
    }

    /// Wraps an error from an attempt that must not be auto-retried (for example,
    /// a failure after a multi-round-trip exchange already entered an input-required
    /// round).
    private struct NonRetryableAttemptError: Swift.Error {
        let underlying: any Swift.Error
    }

    /// Per-attempt flag box shared between `performOnce` and `resolveInputRequests`
    /// so `detachConnection()` can never wipe an in-flight attempt's input-round state.
    private final class AttemptFlag: Sendable {
        private let state = Mutex(false)

        func mark() {
            state.withLock { $0 = true }
        }

        var isSet: Bool {
            state.withLock { $0 }
        }
    }

    /// Whether `request` already carries caller-supplied Round 2+ MRTR state
    /// (`inputResponses` or `requestState`).
    static func carriesInputRoundState<M: Method>(for request: Request<M>) -> Bool {
        if let responding = request.params as? any InputRespondingParameters {
            return responding.inputResponses != nil || responding.requestState != nil
        }
        guard MRTR.carriers.contains(request.method) else {
            return false
        }
        if let value = request.params as? Value {
            return hasNonNullInputRoundState(in: value)
        }
        // Custom `Method` types targeting an MRTR carrier cannot adopt internal
        // `InputRespondingParameters`; inspect their encoded JSON representation
        // and fail closed if encoding fails.
        guard let encoded = try? Value(encoding: request.params) else {
            return true
        }
        return hasNonNullInputRoundState(in: encoded)
    }

    private static func hasNonNullInputRoundState(in value: Value) -> Bool {
        guard let object = value.objectValue else { return false }
        let hasResponses = object["inputResponses"].map { $0 != .null } ?? false
        let hasState = object["requestState"].map { $0 != .null } ?? false
        return hasResponses || hasState
    }

    /// Sends a request and awaits its response, applying ``Configuration/requestTimeout``
    /// and ``Configuration/retryPolicy``.
    ///
    /// Cancelling the calling task cancels the in-flight request. Use ``send(_:)``
    /// instead when you need the ``RequestHandle`` for explicit cancellation,
    /// per-call timeout overrides, or ``RequestHandle/progress``.
    ///
    /// When ``Configuration/retryPolicy`` permits retries for `M`, each retry
    /// sends a fresh JSON-RPC request ID. If a `resources/read` or `prompts/get`
    /// request already carries `inputResponses` or `requestState`, or a
    /// multi-round-trip exchange fails after entering an input-required round
    /// (Round 2+), it is not automatically retried unless
    /// ``RetryPolicy/retriesNonIdempotentMethods`` is `true`.
    ///
    /// - Parameter request: The request to send.
    /// - Returns: The decoded result of `request`.
    /// - Throws: ``RequestTimeoutError`` if ``Configuration/requestTimeout``
    ///   expires, `CancellationError` if the request is cancelled, ``MCPError``
    ///   if the client is not connected or the server responds with an error,
    ///   ``ResultDecodingError`` if the response cannot be decoded as
    ///   `M.Result`, or a transport error.
    public func perform<M: Method>(_ request: Request<M>) async throws -> M.Result {
        let allowsMethodRetry = configuration.retryPolicy.allowsRetry(forMethod: request.method)
        let allowsRetry =
            allowsMethodRetry
            && (configuration.retryPolicy.retriesNonIdempotentMethods
                || !Self.carriesInputRoundState(for: request))
        let policy = allowsRetry ? configuration.retryPolicy : .none
        let requestTimeout = configuration.requestTimeout
        let sleeper = self.sleeper

        guard policy.maximumAttempts > 1 else {
            return try await performOnce(request, timeout: requestTimeout)
        }

        let initialGeneration = connectionGeneration
        let gateInputRoundRetries =
            !policy.retriesNonIdempotentMethods
            && MRTR.carriers.contains(request.method)
            && configuration.multiRoundTrip.isEnabled
        let attemptCounter = AttemptCounter()
        let logger = self.logger
        let method = request.method
        let retrySleeper = AsyncSleeper(
            now: sleeper.now,
            sleepUntil: sleeper.sleepUntil,
            sleepFor: { [weak self] duration in
                guard let self else { throw MCPError.connectionClosed }
                try await self.sleepForRetryBackoff(duration, generation: initialGeneration)
            },
            wallClock: sleeper.wallClock,
            randomUnit: sleeper.randomUnit
        )
        do {
            return try await Client.withRetry(
                policy: policy,
                sleeper: retrySleeper,
                shouldRetry: { error, _ in
                    if error is NonRetryableAttemptError {
                        return false
                    }
                    return RetryPolicy.isTransientError(error)
                },
                onRetry: { attempt, delay, error in
                    logger?.debug(
                        "Retrying client request after transient failure",
                        metadata: [
                            "method": "\(LogRedaction.peerText(method))",
                            "attempt": "\(attempt)",
                            "delay": "\(delay)",
                            "error": "\(LogRedaction.error(error))",
                        ]
                    )
                }
            ) {
                let attemptNumber = attemptCounter.next()
                let attemptRequest =
                    attemptNumber == 1
                    ? request
                    : Request<M>(method: request.method, params: request.params, meta: request.meta)
                return try await self.performOnce(
                    attemptRequest,
                    timeout: requestTimeout,
                    expectedGeneration: initialGeneration,
                    gateInputRoundRetries: gateInputRoundRetries
                )
            }
        } catch let wrapped as NonRetryableAttemptError {
            throw wrapped.underlying
        }
    }

    /// Sleeps for `duration` during a ``perform(_:)`` retry backoff while
    /// binding the wait to `generation` so ``disconnect()``, reconnect, or
    /// transport closure wakes the wait immediately instead of sleeping on a
    /// dead connection.
    private func sleepForRetryBackoff(_ duration: Duration, generation: Int) async throws {
        try Task.checkCancellation()
        guard connectionGeneration == generation, connection != nil else {
            throw MCPError.connectionClosed
        }
        let token = nextRetryBackoffWakeup
        nextRetryBackoffWakeup += 1
        let slot = ResponseSlot<Void>()
        retryBackoffWakeups[token] = slot
        let sleeper = self.sleeper
        let sleepTask = Task {
            do {
                try await sleeper.sleepFor(duration)
                slot.resolve(.success(()))
            } catch {
                slot.resolve(.failure(error))
            }
        }
        defer {
            sleepTask.cancel()
            retryBackoffWakeups.removeValue(forKey: token)
        }
        do {
            try await withTaskCancellationHandler {
                try await slot.value()
            } onCancel: {
                sleepTask.cancel()
                slot.resolve(.failure(CancellationError()))
            }
        } catch where Task.isCancelled {
            throw CancellationError()
        }
        try Task.checkCancellation()
        guard connectionGeneration == generation, connection != nil else {
            throw MCPError.connectionClosed
        }
    }

    /// Executes a single attempt of `request` with an optional per-attempt timeout.
    private func performOnce<M: Method>(
        _ request: Request<M>,
        timeout: RequestTimeout?,
        expectedGeneration: Int? = nil,
        gateInputRoundRetries: Bool = false
    ) async throws -> M.Result {
        try Task.checkCancellation()
        if let expectedGeneration, connectionGeneration != expectedGeneration {
            throw NonRetryableAttemptError(underlying: MCPError.connectionClosed)
        }
        let enteredInputRound = gateInputRoundRetries ? AttemptFlag() : nil
        let (first, _, registration) = try dispatch(request, trackProgressStream: false)
        let (task, identity) = withRoundTrips(
            request, first: first, registration: registration, enteredInputRound: enteredInputRound)
        do {
            if let timeout {
                let handle = RequestHandle(
                    id: request.id,
                    method: request.method,
                    task: task,
                    progress: .empty,
                    client: self,
                    registrationIdentity: identity
                )
                return try await awaitResult(
                    handle,
                    method: request.method,
                    timeout: timeout,
                    cancelsOnTimeout: true
                )
            }
            return try await Self.result(of: task)
        } catch {
            if !(error is CancellationError) {
                let inputRoundEntered = enteredInputRound?.isSet == true
                let connectionLost =
                    expectedGeneration.map { connectionGeneration != $0 || connection == nil } ?? false
                if inputRoundEntered || connectionLost {
                    throw NonRetryableAttemptError(underlying: error)
                }
            }
            throw error
        }
    }

    /// Returns the active transport for timeout authorization checks.
    func currentConnection() -> (any Transport)? {
        connection
    }

    /// Returns the discovery and initialize request IDs and dispatch instants
    /// sent during the current `connect(transport:)` negotiation, in order.
    func currentConnectRequestDispatches() -> [(id: ID, dispatchedAt: ContinuousClock.Instant)] {
        connectRequestDispatches
    }

    /// Sets the injectable sleeper used by timeout and retry tests.
    func setSleeper(_ sleeper: AsyncSleeper) {
        self.sleeper = sleeper
    }

    /// Returns the active `(connectionGeneration, token)` identity of `id`
    /// (its `ActiveRoundTrip.token` for multi-round-trip exchanges, or its
    /// `PendingRequestEntry.token` for single-round requests), or `nil` if `id`
    /// is no longer active.
    func activeRequestIdentity(for id: ID) -> (generation: Int, token: UUID)? {
        if let entry = roundTrips[id] {
            return (connectionGeneration, entry.token)
        }
        if let pending = pendingRequests[id] {
            return (connectionGeneration, pending.token)
        }
        return nil
    }

    /// Whether the request identified by `id` (or its active multi-round-trip exchange)
    /// is still in flight.
    func isRequestActive(id: ID) -> Bool {
        if roundTrips[id] != nil { return true }
        return pendingRequests[id] != nil
    }

    /// Whether the exact request registration identified by `(id, expectedGeneration, expectedToken)`
    /// is still in flight.
    func isRequestActive(id: ID, expectedGeneration: Int, expectedToken: UUID) -> Bool {
        guard connectionGeneration == expectedGeneration else { return false }
        if let entry = roundTrips[id] {
            return entry.token == expectedToken
        }
        return pendingRequests[id]?.token == expectedToken
    }

    /// Whether the request's response task (and any multi-round-trip wrapper)
    /// has installed its cancellation handler and suspended awaiting its slot.
    func isRequestWaiterReady(id: ID) -> Bool {
        guard pendingRequests[id]?.request.isWaiting == true else { return false }
        if roundTrips[id] != nil {
            return roundTripsWaitingOnFirst.contains(id)
        }
        return true
    }

    /// Returns all wire request IDs and dispatch instants sent for `id`
    /// (including all rounds of a multi-round-trip exchange).
    func requestDispatches(
        for id: ID,
        defaultDispatchedAt: ContinuousClock.Instant
    ) -> [(id: ID, dispatchedAt: ContinuousClock.Instant)] {
        roundTripRequestDispatches[id] ?? [(id: id, dispatchedAt: defaultDispatchedAt)]
    }

    /// Returns the most recent progress notification timestamp recorded for `id`.
    func lastProgress(for id: ID) -> ContinuousClock.Instant? {
        lastProgressInstant[id]
    }

    /// Atomically claims and expires a pending request when its deadline elapses.
    ///
    /// If the response or a parent cancellation already claimed the request,
    /// this does nothing so no duplicate resume or spurious cancellation occurs.
    func expirePendingRequest(
        id: ID,
        method: String,
        timeout: Duration,
        cancelsOnTimeout: Bool,
        didTimeout: TimeoutState,
        expectedGeneration: Int? = nil,
        expectedToken: UUID? = nil
    ) async {
        guard !Task.isCancelled else { return }
        if let expectedGeneration, connectionGeneration != expectedGeneration {
            return
        }
        let generation = connectionGeneration
        let timeoutError = RequestTimeoutError(method: method, requestID: id, timeout: timeout)

        if let entry = roundTrips[id] {
            if let expectedToken, entry.token != expectedToken {
                return
            }
            let current = entry.currentID
            let cancel = roundTripCancellers[id]
            let wasToolCall = pendingToolCalls.contains(current)
            if let pending = removePendingRequest(id: current) {
                let claimedByTimeout = pending.resume(throwing: timeoutError)
                if wasToolCall {
                    abandonedToolCalls.append(current)
                    if abandonedToolCalls.count > 256 { abandonedToolCalls.removeFirst() }
                }
                if claimedByTimeout {
                    didTimeout.record(timeout)
                    logger?.debug(
                        "Client request timed out",
                        metadata: [
                            "method": "\(LogRedaction.peerText(method))",
                            "requestID": "\(LogRedaction.peerID(id))",
                            "timeout": "\(timeout)",
                        ]
                    )
                }
                clearRoundTrip(id, token: entry.token)
                cancel?()
                guard unsentRequests.removeValue(forKey: current) == nil else { return }
                scheduleTimeoutCancellation(
                    requestID: current,
                    method: method,
                    reason: claimedByTimeout ? "Request timed out" : "Cancelled",
                    cancelsOnTimeout: claimedByTimeout ? cancelsOnTimeout : true,
                    generation: generation
                )
            } else {
                // Between rounds (e.g. awaiting input handler or state-only backoff).
                didTimeout.record(timeout)
                logger?.debug(
                    "Client request timed out",
                    metadata: [
                        "method": "\(LogRedaction.peerText(method))",
                        "requestID": "\(LogRedaction.peerID(id))",
                        "timeout": "\(timeout)",
                    ]
                )
                clearRoundTrip(id, token: entry.token)
                cancel?()
            }
            return
        }

        guard let pendingEntry = pendingRequests[id] else { return }
        if let expectedToken, pendingEntry.token != expectedToken {
            return
        }
        let wasToolCall = pendingToolCalls.contains(id)
        guard let pending = removePendingRequest(id: id) else { return }
        let wasUnsent = unsentRequests.removeValue(forKey: id) != nil

        if !cancelsOnTimeout {
            // Discovery timeout: abandon the transport work before resuming
            // so fallback sees the abandoned state cleanly.
            if !wasUnsent, connectionGeneration == generation {
                await connection?.abandonRequest(id)
            }
            if pending.resume(throwing: timeoutError) {
                logger?.debug(
                    "Client request timed out",
                    metadata: [
                        "method": "\(LogRedaction.peerText(method))",
                        "requestID": "\(LogRedaction.peerID(id))",
                        "timeout": "\(timeout)",
                    ]
                )
            }
            return
        }

        let claimedByTimeout = pending.resume(throwing: timeoutError)
        if claimedByTimeout {
            logger?.debug(
                "Client request timed out",
                metadata: [
                    "method": "\(LogRedaction.peerText(method))",
                    "requestID": "\(LogRedaction.peerID(id))",
                    "timeout": "\(timeout)",
                ]
            )
        }
        if wasToolCall {
            abandonedToolCalls.append(id)
            if abandonedToolCalls.count > 256 { abandonedToolCalls.removeFirst() }
        }
        guard !wasUnsent else { return }
        scheduleTimeoutCancellation(
            requestID: id,
            method: method,
            reason: claimedByTimeout ? "Request timed out" : "Cancelled",
            cancelsOnTimeout: true,
            generation: generation
        )
    }

    /// Spawns an uncancelled task to deliver the protocol-appropriate
    /// cancellation signal after a request times out or races with task
    /// cancellation, so cancelling the timeout watchdog immediately after
    /// resuming the pending request cannot abort `abandonRequest(_:)` or the
    /// outgoing `notifications/cancelled`.
    private func scheduleTimeoutCancellation(
        requestID: ID,
        method: String,
        reason: String,
        cancelsOnTimeout: Bool,
        generation: Int
    ) {
        guard connectionGeneration == generation else { return }
        inFlightTimeoutCancellations += 1
        let hook = beforeTimeoutCancellationHook
        Task { [weak self] in
            if let hook {
                await hook()
            }
            await self?.sendTimeoutCancellation(
                requestID: requestID,
                method: method,
                reason: reason,
                cancelsOnTimeout: cancelsOnTimeout,
                generation: generation
            )
        }
    }

    private func sendTimeoutCancellation(
        requestID: ID,
        method: String,
        reason: String,
        cancelsOnTimeout: Bool,
        generation: Int
    ) async {
        defer { inFlightTimeoutCancellations -= 1 }
        guard connectionGeneration == generation,
            pendingRequests[requestID] == nil,
            unsentRequests[requestID] == nil,
            roundTripOwner(of: requestID) == nil
        else { return }
        guard cancelsOnTimeout else {
            await connection?.abandonRequest(requestID)
            return
        }
        guard method != Initialize.name else { return }
        if method == DiscoverServer.name && negotiatedProtocolVersion == nil {
            await connection?.abandonRequest(requestID)
            return
        }
        if isStateless, let connection {
            let abandoned = await connection.abandonRequest(requestID)
            guard connectionGeneration == generation,
                pendingRequests[requestID] == nil,
                unsentRequests[requestID] == nil,
                roundTripOwner(of: requestID) == nil
            else { return }
            if abandoned {
                return
            }
        }
        let notification = CancelledNotification.message(
            .init(requestID: requestID, reason: reason)
        )
        try? await notify(notification)
    }

    /// Runs the multi round-trip loop on the result of `first` when the
    /// method can return an input-required result (SEP-2322).
    private func withRoundTrips<M: Method>(
        _ request: Request<M>,
        first: Task<M.Result, Error>,
        registration: (generation: Int, token: UUID),
        enteredInputRound: AttemptFlag? = nil
    ) -> (task: Task<M.Result, Error>, identity: (generation: Int, token: UUID)) {
        let options = configuration.multiRoundTrip
        guard MRTR.carriers.contains(M.name), options.isEnabled else {
            return (first, registration)
        }
        let generation = connectionGeneration
        let exchangeToken = UUID()
        // Registered before the first response can arrive, so a
        // cancelRequest always finds the exchange.
        roundTrips[request.id] = ActiveRoundTrip(token: exchangeToken, currentID: request.id)
        roundTripRequestDispatches[request.id] = [(id: request.id, dispatchedAt: sleeper.now())]
        let task = Task<M.Result, Error> {
            defer { self.endRoundTrips(request.id, token: exchangeToken, generation: generation) }
            let firstResult = try await self.awaitFirstRound(
                request.id, token: exchangeToken, first: first, generation: generation)
            return try await self.resolveInputRequests(
                request,
                first: firstResult,
                options: options,
                token: exchangeToken,
                generation: generation,
                enteredInputRound: enteredInputRound)
        }
        roundTripCancellers[request.id] = { task.cancel() }
        return (task, (generation: generation, token: exchangeToken))
    }

    /// Awaits the first round of a multi-round-trip exchange while forwarding
    /// cancellation and recording readiness for deterministic race tests.
    private func awaitFirstRound<T>(
        _ id: ID, token: UUID, first: Task<T, Error>, generation: Int
    ) async throws -> T {
        try await withTaskCancellationHandler {
            if connectionGeneration == generation, roundTrips[id]?.token == token {
                roundTripsWaitingOnFirst.insert(id)
            }
            defer {
                if connectionGeneration == generation, roundTrips[id]?.token == token {
                    roundTripsWaitingOnFirst.remove(id)
                }
            }
            return try await first.value
        } onCancel: {
            first.cancel()
        }
    }

    /// Fulfills input requests and retries until the result is complete (SEP-2322).
    private func resolveInputRequests<M: Method>(
        _ request: Request<M>,
        first: M.Result,
        options: Configuration.MultiRoundTripOptions,
        token: UUID,
        generation: Int,
        enteredInputRound: AttemptFlag? = nil
    ) async throws -> M.Result {
        var result = first
        var params = request.params
        var rounds = 0
        var stateOnlyDelay = MRTR.stateOnlyInitialDelay
        while let asking = result as? any InputRequiringResult, asking.isInputRequired,
            let current = params as? any InputRespondingParameters
        {
            try Task.checkCancellation()
            guard connectionGeneration == generation else { throw MCPError.connectionClosed }
            guard roundTrips[request.id]?.token == token else { throw CancellationError() }
            rounds += 1
            enteredInputRound?.mark()
            guard rounds <= options.maximumRounds else {
                throw MCPError.internalError(
                    "\(M.name): the server asked for input more than \(options.maximumRounds) times")
            }
            var responses: [String: InputResponse]?
            if let requests = asking.inputRequests, requests.count > options.maximumInputRequests {
                throw MCPError.internalError(
                    "\(M.name): the server asked for \(requests.count) inputs at once, more than \(options.maximumInputRequests)")
            }
            if let requests = asking.inputRequests, !requests.isEmpty {
                stateOnlyDelay = MRTR.stateOnlyInitialDelay
                let requestID = request.id
                responses = try await trackingLocalInput(for: requestID, token: token, generation: generation) {
                    try await self.fulfillInputRequests(requests) { key in
                        .inputRequest(key: key, requestID: requestID)
                    }
                }
            } else {
                // Only state, or neither: the server is not done yet.
                try await Task.sleep(for: stateOnlyDelay)
                stateOnlyDelay = min(stateOnlyDelay * 2, MRTR.stateOnlyMaximumDelay)
            }
            try Task.checkCancellation()
            guard connectionGeneration == generation else { throw MCPError.connectionClosed }
            guard roundTrips[request.id]?.token == token else { throw CancellationError() }
            params = current.retrying(inputResponses: responses, requestState: asking.requestState) as! M.Parameters
            let retry = Request<M>(method: M.name, params: params, meta: request.meta)
            let (retryTask, _, _) = try dispatch(retry, trackProgressStream: false, trackProgressOwner: false)
            roundTrips[request.id]?.currentID = retry.id
            let retryDispatchedAt = sleeper.now()
            roundTripRequestDispatches[request.id, default: [(id: request.id, dispatchedAt: retryDispatchedAt)]]
                .append((id: retry.id, dispatchedAt: retryDispatchedAt))
            result = try await Self.result(of: retryTask)
        }
        return result
    }

    /// Runs `body` while recording its `[start, end]` interval under `requestID`
    /// so `requestTimeout` excludes local client input-handler execution time.
    private func trackingLocalInput<T: Sendable>(
        for requestID: ID,
        token: UUID,
        generation: Int,
        _ body: () async throws -> T
    ) async rethrows -> T {
        let started = sleeper.now()
        if connectionGeneration == generation, roundTrips[requestID]?.token == token {
            roundTripInputStates[requestID, default: LocalInputState()].active += 1
        }
        defer {
            if connectionGeneration == generation, roundTrips[requestID]?.token == token {
                let ended = max(started, sleeper.now())
                if var state = roundTripInputStates[requestID] {
                    state.active -= 1
                    state.intervals.append(LocalInputInterval(start: started, end: ended))
                    if state.active == 0 {
                        state.resumeWaiters()
                    }
                    roundTripInputStates[requestID] = state
                }
            }
        }
        return try await body()
    }

    /// Waits for any in-flight local input-handler execution on `id` to finish
    /// and returns the total elapsed duration spent in local input handlers for
    /// `id` at or after `start`.
    func localInputDuration(for id: ID, since start: ContinuousClock.Instant) async -> Duration {
        await waitForActiveLocalInput(for: id)
        let intervals = roundTripInputStates[id]?.intervals ?? []
        var total = Duration.zero
        for interval in intervals where interval.end > start {
            let clampedStart = max(interval.start, start)
            if interval.end > clampedStart {
                total += interval.end - clampedStart
            }
        }
        return total
    }

    private func waitForActiveLocalInput(for id: ID) async {
        while !Task.isCancelled, roundTripInputStates[id]?.active ?? 0 > 0 {
            let waiter = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    guard !Task.isCancelled, roundTripInputStates[id]?.active ?? 0 > 0 else {
                        continuation.resume()
                        return
                    }
                    roundTripInputStates[id]?.waiters.append((waiter, continuation))
                }
            } onCancel: {
                Task { await self.stopWaitingForLocalInput(waiter, for: id) }
            }
        }
    }

    private func stopWaitingForLocalInput(_ waiter: UUID, for id: ID) {
        guard let index = roundTripInputStates[id]?.waiters.firstIndex(where: { $0.id == waiter }) else { return }
        roundTripInputStates[id]?.waiters.remove(at: index).continuation.resume()
    }

    /// The number of timeout watchdogs currently waiting on active local input
    /// handlers (for deterministic tests).
    var localInputWaiterCount: Int {
        roundTripInputStates.values.reduce(0) { $0 + $1.waiters.count }
    }

    /// The value of `task`; cancelling the caller cancels `task`.
    private static func result<T>(of task: Task<T, Error>) async throws -> T {
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func clearRoundTrip(_ id: ID, token: UUID) {
        guard roundTrips[id]?.token == token else { return }
        roundTrips[id] = nil
        roundTripRequestDispatches[id] = nil
        roundTripCancellers[id] = nil
        roundTripsWaitingOnFirst.remove(id)
        if var state = roundTripInputStates.removeValue(forKey: id) {
            state.resumeWaiters()
        }
        finishProgressStream(for: id)
        clearProgressTracking(for: id)
    }

    private func endRoundTrips(_ id: ID, token: UUID, generation: Int) {
        guard connectionGeneration == generation else { return }
        clearRoundTrip(id, token: token)
    }

    private func finishProgressStream(for id: ID) {
        guard let token = progressStreamTokens.removeValue(forKey: id) else { return }
        if let entry = progressStreams[token], entry.owner == id {
            progressStreams.removeValue(forKey: token)
            entry.continuation.finish()
        }
    }

    private func clearProgressTracking(for id: ID) {
        lastProgressInstant.removeValue(forKey: id)
        guard let token = requestProgressTokens.removeValue(forKey: id) else { return }
        if progressTokenOwners[token] == id {
            progressTokenOwners.removeValue(forKey: token)
        }
    }

    /// Runs the registered handlers for input requests, concurrently.
    func fulfillInputRequests(
        _ requests: [String: InputRequest],
        origin: (String) -> HandlerContext.Origin
    ) async throws -> [String: InputResponse] {
        let protocolVersion = negotiatedProtocolVersion
        let serverCapabilities = self.serverCapabilities
        let serverInfo = self.serverInfo
        var calls: [(String, InputRequest, RequestHandlerBox<HandlerContext>, AnyRequest, HandlerContext)] = []
        for (key, request) in requests {
            guard let handler = methodHandlers[ExactString(request.method)] else {
                throw MCPError.methodNotFound("No handler registered for \(request.method)")
            }
            if case .elicitation(let elicitation) = request {
                try checkElicitationRequest(elicitation)
            }
            let paramsValue = try request.params()
            let meta: Metadata? = paramsValue.objectValue?["_meta"].flatMap { value in
                try? decoder.decode(Metadata.self, from: encoder.encode(value))
            }
            let context = HandlerContext(
                origin: origin(key),
                method: request.method,
                protocolVersion: protocolVersion,
                meta: meta,
                serverCapabilities: serverCapabilities,
                serverInfo: serverInfo
            )
            calls.append((key, request, handler, Request(method: request.method, params: paramsValue, meta: meta), context))
        }
        return try await withThrowingTaskGroup(of: (String, InputResponse).self) { group in
            for (key, request, handler, anyRequest, context) in calls {
                group.addTask {
                    let response = try await handler(anyRequest, context: context)
                    switch response.result {
                    case .success(let value):
                        return (key, try InputResponse(method: request.method, result: value))
                    case .failure(let error):
                        throw error
                    }
                }
            }
            var responses: [String: InputResponse] = [:]
            for try await (key, response) in group {
                responses[key] = response
            }
            return responses
        }
    }

    /// The `Mcp-Name` value of `request` (SEP-2243), or `nil` when the method has none.
    private static func headerNameValue<M: Method>(for request: Request<M>) -> String? {
        switch request.params {
        case let params as CallTool.Parameters:
            return params.name
        case let params as GetPrompt.Parameters:
            return params.name
        case let params as ReadResource.Parameters:
            return params.uri
        case let params as GetTask.Parameters:
            return params.taskID
        case let params as UpdateTask.Parameters:
            return params.taskID
        case let params as CancelTask.Parameters:
            return params.taskID
        default:
            switch request.method {
            case CallTool.name, GetPrompt.name, ReadResource.name,
                GetTask.name, UpdateTask.name, CancelTask.name:
                return MCPRequestHeaders.nameValue(
                    method: request.method, params: try? Value(encoding: request.params))
            default:
                return nil
            }
        }
    }

    private static let progressTokenKeyBytes = Data("\"progressToken\"".utf8)

    /// A request encoded and registered, ready to be handed to the transport.
    struct OutgoingRequest: Sendable {
        let id: ID
        /// Per-registration identity matching `unsentRequests[id]` so a stale
        /// cancelled entry in an open batch cannot claim a reused request ID.
        let token: UUID
        let data: Data
        /// SEP-2243 standard and parameter headers, for HTTP.
        let headers: [String: String]
    }

    /// Adds the 2026-07-28 envelope, encodes the request and registers its
    /// response slot. The request is not sent: it is in `unsentRequests`.
    ///
    /// Registration happens before this returns, so a response or a
    /// `cancelRequest(_:reason:)` that follows always finds the request.
    private func register<M: Method>(
        _ request: Request<M>,
        trackProgressStream: Bool = false,
        trackProgressOwner: Bool = true
    ) throws -> (OutgoingRequest, Task<M.Result, Error>, RequestHandle<M.Result>.Progress) {
        guard pendingRequests[request.id] == nil,
            unsentRequests[request.id] == nil,
            roundTripOwner(of: request.id) == nil
        else {
            throw MCPError.invalidRequest("A request with id \(request.id) is already in progress")
        }
        var request = request
        var headers: [String: String] = [:]
        if isStateless, let version = negotiatedProtocolVersion {
            request.meta = requestMeta(version: version, merging: request.meta)
        }
        let effectiveVersion = request.meta?.protocolVersion ?? negotiatedProtocolVersion
        let usesStandardHeaders = effectiveVersion.map { Version.profile(for: $0).usesStandardHeaders } ?? false
        if usesStandardHeaders && transportUsesHTTPHeaders {
            headers[HTTPHeaderName.mcpMethod] = request.method
            if let name = Self.headerNameValue(for: request) {
                headers[HTTPHeaderName.mcpName] = MCPRequestHeaders.encode(name)
            }
            if let call = request.params as? CallTool.Parameters,
                let parameters = toolHeaderParameters[call.name]
            {
                let paramHeaders = MCPRequestHeaders.parameterHeaders(
                    parameters, arguments: call.arguments.map(Value.object))
                headers.merge(paramHeaders) { _, new in new }
            }
        }
        let data = try encoder.encode(request)
        let firstToolPage = (request.params as? ListTools.Parameters).map { $0.cursor == nil } ?? false

        let slot = ResponseSlot<M.Result>()
        let registrationToken = UUID()
        abandonedToolCalls.removeAll { $0 == request.id }
        pendingRequests[request.id] = PendingRequestEntry(token: registrationToken, request: AnyPendingRequest(slot))
        unsentRequests[request.id] = registrationToken
        if M.name == CallTool.name { pendingToolCalls.insert(request.id) }
        if Client.handlingNotificationQueue
            == NotificationQueueContext(
                clientID: ObjectIdentifier(self), kind: .progress, generation: connectionGeneration)
        {
            immediateResponses.insert(request.id)
        }
        let hasProgressHandlers =
            notificationHandlers[ExactString(ProgressNotification.name)]?.isEmpty == false
        let token: ProgressToken? =
            if data.range(of: Self.progressTokenKeyBytes) != nil {
                Self.progressToken(ofRequest: data)
            } else {
                nil
            }
        if trackProgressOwner, let token {
            if let previousOwner = progressTokenOwners.updateValue(request.id, forKey: token),
                previousOwner != request.id
            {
                requestProgressTokens.removeValue(forKey: previousOwner)
            }
            requestProgressTokens[request.id] = token
        }
        if hasProgressHandlers, let token {
            progressTokens[request.id] = token
        }
        let progress: RequestHandle<M.Result>.Progress
        if trackProgressStream, let token {
            let (stream, continuation) = AsyncStream<ProgressNotification.Parameters>.makeStream(
                bufferingPolicy: .bufferingNewest(64)
            )
            if let previous = progressStreams.updateValue(
                (owner: request.id, continuation: continuation), forKey: token)
            {
                progressStreamTokens.removeValue(forKey: previous.owner)
                previous.continuation.finish()
            }
            progressStreamTokens[request.id] = token
            progress = RequestHandle<M.Result>.Progress(stream)
        } else {
            progress = .empty
        }

        let id = request.id
        let isInitialize = M.name == Initialize.name
        let isPreNegotiationDiscovery = M.name == DiscoverServer.name && negotiatedProtocolVersion == nil
        let isListen = M.name == OpenSubscriptionStream.name
        let generation = connectionGeneration
        let task = Task<M.Result, Error> {
            // Cancelling the task cancels the request. `initialize` and
            // pre-negotiation `server/discover` must not send
            // `notifications/cancelled` on the wire.
            let value: M.Result
            do {
                value = try await withTaskCancellationHandler {
                    try await slot.value()
                } onCancel: {
                    slot.resolve(.failure(CancellationError()))
                    Task {
                        if isInitialize {
                            await self.forgetRequest(id, token: registrationToken, generation: generation)
                        } else if isPreNegotiationDiscovery {
                            await self.abandonPreNegotiationRequest(
                                id, token: registrationToken, generation: generation)
                        } else {
                            await self.cancelCancelledTask(id, token: registrationToken, generation: generation)
                        }
                    }
                }
            } catch {
                if isListen {
                    self.listenRequestSettled(id, generation: generation, error: error)
                }
                throw error
            }
            if isListen {
                self.listenRequestSettled(
                    id,
                    generation: generation,
                    error: MCPError.internalError("\(OpenSubscriptionStream.name) ended before it was acknowledged")
                )
            }
            if let listed = value as? ListTools.Result,
                let filtered = self.recordTools(
                    listed,
                    firstPage: firstToolPage,
                    generation: generation,
                    usesStandardHeaders: usesStandardHeaders
                )
            {
                return filtered as! M.Result
            }
            return value
        }
        return (
            OutgoingRequest(id: request.id, token: registrationToken, data: data, headers: headers),
            task,
            progress
        )
    }

    /// Removes `request` from `unsentRequests` only if its registration token
    /// still matches the active unsent entry for `request.id`.
    private func takeUnsent(_ request: OutgoingRequest) -> Bool {
        guard unsentRequests[request.id] == request.token else { return false }
        unsentRequests.removeValue(forKey: request.id)
        return true
    }

    /// A transport error raised while sending a request, as opposed to the
    /// peer's answer.
    private struct SendFailure: Swift.Error {
        let error: Swift.Error
    }

    /// Sends one request and returns the task for its result and its progress sequence. With
    /// `markingSendFailures`, transport errors are wrapped in ``SendFailure``.
    private func dispatch<M: Method>(
        _ request: Request<M>,
        markingSendFailures: Bool = false,
        trackProgressStream: Bool = false,
        trackProgressOwner: Bool = true
    ) throws -> (Task<M.Result, Error>, RequestHandle<M.Result>.Progress, (generation: Int, token: UUID)) {
        guard let connection = connection else {
            throw MCPError.notConnected
        }
        let generation = connectionGeneration
        let (outgoing, task, progress) = try register(
            request,
            trackProgressStream: trackProgressStream,
            trackProgressOwner: trackProgressOwner
        )
        Task {
            await self.transmit(
                outgoing, on: connection, generation: generation, markingSendFailures: markingSendFailures)
        }
        return (task, progress, (generation: generation, token: outgoing.token))
    }

    /// Hands a registered request to the transport, unless it was cancelled
    /// first. A failed send fails the request.
    private func transmit(
        _ outgoing: OutgoingRequest,
        on connection: any Transport,
        generation: Int,
        markingSendFailures: Bool = false
    ) async {
        guard connectionGeneration == generation else { return }
        guard takeUnsent(outgoing) else { return }
        do {
            try await connection.send(outgoing.data, options: TransportSendOptions(headers: outgoing.headers))
        } catch {
            guard connectionGeneration == generation, pendingRequests[outgoing.id]?.token == outgoing.token else {
                ignoredStaleTransmitFailureCount += 1
                return
            }
            if let entry = roundTrips[outgoing.id], entry.currentID == outgoing.id {
                clearRoundTrip(outgoing.id, token: entry.token)
            }
            removePendingRequest(id: outgoing.id)?.resume(
                throwing: markingSendFailures ? SendFailure(error: error) : error)
        }
    }

    // MARK: - Subscriptions (2026-07-28)

    /// An open `subscriptions/listen` stream.
    ///
    /// Notifications on the stream are delivered to the handlers registered
    /// with ``Client/addNotificationHandler(for:_:)``.
    public struct Subscription: Sendable {
        /// The JSON-RPC id of the listen request; notifications on the
        /// stream carry it in `_meta["io.modelcontextprotocol/subscriptionId"]`.
        public let id: ID
        /// The notification types the server agreed to send.
        public let notifications: SubscriptionFilter

        private let client: Client
        private let request: RequestHandle<OpenSubscriptionStream.Result>

        init(
            id: ID, notifications: SubscriptionFilter, client: Client,
            request: RequestHandle<OpenSubscriptionStream.Result>
        ) {
            self.id = id
            self.notifications = notifications
            self.client = client
            self.request = request
        }

        /// Closes the stream.
        public func cancel() async {
            await request.cancel(reason: "Subscription cancelled")
        }

        /// Waits for the stream to end.
        ///
        /// Returns normally when the server closes the stream gracefully.
        ///
        /// - Throws: `CancellationError` if the stream is cancelled,
        ///   ``MCPError/connectionClosed`` if the connection closes, or any
        ///   ``MCPError`` or transport error the stream ends with.
        public func waitUntilFinished() async throws {
            _ = try await request.value
        }
    }

    private static let listChangeMethods: Set<String> = [
        ToolListChangedNotification.name, PromptListChangedNotification.name,
        ResourceListChangedNotification.name,
    ]

    /// What the background stream listens for: the list changes the server
    /// sends and the client has a handler for, and the subscribed resources.
    private var wantedNotifications: SubscriptionFilter {
        func wants(_ method: String, _ declared: Bool?) -> Bool {
            declared == true && notificationHandlers[ExactString(method)]?.isEmpty == false
        }
        return SubscriptionFilter(
            toolsListChanged: wants(ToolListChangedNotification.name, serverCapabilities?.tools?.listChanged),
            promptsListChanged: wants(
                PromptListChangedNotification.name, serverCapabilities?.prompts?.listChanged),
            resourcesListChanged: wants(
                ResourceListChangedNotification.name, serverCapabilities?.resources?.listChanged),
            resourceSubscriptions: subscribedResources.isEmpty ? nil : subscribedResources)
    }

    /// The first delay before a background stream that ended is reopened; it
    /// doubles while streams keep ending, up to ``notificationStreamMaxDelay``.
    static let notificationStreamBaseDelay: Duration = .seconds(1)
    static let notificationStreamMaxDelay: Duration = .seconds(60)

    /// Whether two subscription filters request the same list-change flags and
    /// the same sets of resource URIs and task IDs (by exact Unicode scalars,
    /// independent of array order).
    private static func filtersAreEquivalent(_ lhs: SubscriptionFilter, _ rhs: SubscriptionFilter) -> Bool {
        lhs.toolsListChanged == rhs.toolsListChanged
            && lhs.promptsListChanged == rhs.promptsListChanged
            && lhs.resourcesListChanged == rhs.resourcesListChanged
            && Set((lhs.resourceSubscriptions ?? []).map(ExactString.init))
                == Set((rhs.resourceSubscriptions ?? []).map(ExactString.init))
            && Set((lhs.taskIDs ?? []).map(ExactString.init))
                == Set((rhs.taskIDs ?? []).map(ExactString.init))
    }

    /// Opens, replaces or closes the background stream so that it matches
    /// the registered handlers and subscribed resources (2026-07-28). The
    /// stream opens in the background; a replaced stream closes once its
    /// successor is acknowledged, and stays open when the successor fails.
    private func refreshNotificationStream() {
        guard isStateless, connection != nil else { return }
        reconcileServedResourceWaiters()
        let wanted = wantedNotifications
        let none = SubscriptionFilter()
        let hasUnservedWaiters = !resourceWaiters.isEmpty && pendingNotificationStreamOpens.isEmpty
        let needsClose =
            wanted == none
            && (notificationStream != nil || !pendingNotificationStreamOpens.isEmpty || notificationStreamRetry != nil)
        guard hasUnservedWaiters || needsClose || !Self.filtersAreEquivalent(wanted, notificationStreamFilter ?? none)
        else { return }
        notificationStreamRetry?.cancel()
        notificationStreamRetry = nil
        notificationStreamGeneration += 1
        let generation = notificationStreamGeneration
        let connGeneration = connectionGeneration
        guard wanted != none else {
            for openTask in pendingNotificationStreamOpens.values {
                openTask.cancel()
            }
            pendingNotificationStreamOpens = [:]
            if let previous = notificationStream {
                retire(previous, connectionGeneration: connGeneration)
            }
            notificationStream = nil
            notificationStreamRequest = nil
            notificationStreamFilter = nil
            notificationStreamSince = nil
            return
        }
        // Once a working stream is open, any superseded in-flight replacement
        // would be discarded on acknowledgement anyway, so cancel it now. When
        // no stream is open yet, keep an earlier opening alive as a fallback in
        // case the replacement fails before acknowledgement.
        if notificationStream != nil {
            for openTask in pendingNotificationStreamOpens.values {
                openTask.cancel()
            }
            pendingNotificationStreamOpens = [:]
        }
        notificationStreamFilter = wanted
        pendingNotificationStreamOpens[generation] = Task {
            await self.openNotificationStream(
                wanted, generation: generation, connectionGeneration: connGeneration)
        }
    }

    private func openNotificationStream(
        _ wanted: SubscriptionFilter,
        generation: Int,
        connectionGeneration expectedConnectionGeneration: Int
    ) async {
        defer {
            if connectionGeneration == expectedConnectionGeneration {
                pendingNotificationStreamOpens.removeValue(forKey: generation)
            }
        }
        let opened: Subscription
        do {
            opened = try await listen(for: wanted)
        } catch {
            guard connectionGeneration == expectedConnectionGeneration else { return }
            pendingNotificationStreamOpens.removeValue(forKey: generation)
            guard generation == notificationStreamGeneration else { return }
            logger?.warning(
                "Could not open the notification stream", metadata: ["error": "\(LogRedaction.error(error))"])
            // Keep the stream that works.
            notificationStreamFilter = notificationStreamRequest
            failResourceWaiters(requested: wanted, error: error)
            reconcileServedResourceWaiters()
            notificationStreamFailures += 1
            scheduleNotificationStreamRetry()
            return
        }
        installOpenedNotificationStream(
            opened,
            wanted: wanted,
            generation: generation,
            connectionGeneration: expectedConnectionGeneration
        )
    }

    /// Installs an acknowledged background listen stream if still current or
    /// eligible as an uncancelled fallback, otherwise cancels it.
    func installOpenedNotificationStream(
        _ opened: Subscription,
        wanted: SubscriptionFilter,
        generation: Int,
        connectionGeneration expectedConnectionGeneration: Int
    ) {
        guard connectionGeneration == expectedConnectionGeneration else {
            // The old connection has already been detached; never install its
            // stream or send its cancellation on a newer connection.
            return
        }
        pendingNotificationStreamOpens.removeValue(forKey: generation)
        let current = generation == notificationStreamGeneration
        // A superseded opening still serves until its successor is
        // acknowledged, unless it was cancelled, a stream is open, or none is wanted.
        guard
            current
                || (!Task.isCancelled && notificationStream == nil && wantedNotifications != SubscriptionFilter())
        else {
            Task {
                await opened.cancel()
            }
            return
        }
        if current {
            // The previous stream may have ended meanwhile, which cleared the
            // filter and scheduled a reopen; this stream serves what is wanted.
            notificationStreamFilter = wanted
            notificationStreamRetry?.cancel()
            notificationStreamRetry = nil
        } else if notificationStreamFilter == nil {
            notificationStreamFilter = wanted
        }
        let previous = notificationStream
        if previous == nil { notificationStreamSince = .now }
        notificationStream = opened
        notificationStreamRequest = wanted
        // Now that a working stream is installed, cancel any older superseded openings.
        for (gen, openTask) in pendingNotificationStreamOpens where gen < generation {
            openTask.cancel()
            pendingNotificationStreamOpens.removeValue(forKey: gen)
        }
        if let previous { retire(previous, connectionGeneration: expectedConnectionGeneration) }
        resolveResourceWaiters(requested: wanted, honored: opened.notifications)
        Task {
            _ = try? await opened.waitUntilFinished()
            self.notificationStreamEnded(id: opened.id, connectionGeneration: expectedConnectionGeneration)
        }
    }

    /// Closes a replaced background stream. Until it ends, its
    /// notifications the client no longer wants are dropped.
    private func retire(_ stream: Subscription, connectionGeneration expectedGeneration: Int) {
        retiredNotificationStreams.insert(stream.id)
        Task {
            await stream.cancel()
            self.forgetRetired(stream.id, generation: expectedGeneration)
        }
    }

    private func forgetRetired(_ id: ID, generation: Int) {
        guard connectionGeneration == generation else { return }
        retiredNotificationStreams.remove(id)
    }

    /// Forgets a background stream that ended and reopens it after a delay,
    /// also when the server ended it with its result, as it does when it
    /// stops for a restart. The delay keeps growing while streams end sooner
    /// than ``notificationStreamMaxDelay`` after opening.
    private func notificationStreamEnded(id: ID, connectionGeneration expectedGeneration: Int) {
        guard connectionGeneration == expectedGeneration, notificationStream?.id == id else { return }
        notificationStream = nil
        notificationStreamRequest = nil
        notificationStreamFilter = nil
        if notificationStreamSince.map({ .now - $0 >= Self.notificationStreamMaxDelay }) == true {
            notificationStreamFailures = 0
        }
        notificationStreamSince = nil
        notificationStreamFailures += 1
        scheduleNotificationStreamRetry()
    }

    /// Retries ``refreshNotificationStream()`` after the backoff delay.
    private func scheduleNotificationStreamRetry() {
        reconcileServedResourceWaiters()
        let none = SubscriptionFilter()
        let wanted = wantedNotifications
        if connection != nil,
            notificationStream != nil || !pendingNotificationStreamOpens.isEmpty || notificationStreamRetry != nil,
            wanted == none
        {
            refreshNotificationStream()
            return
        }
        let hasUnservedWaiters = !resourceWaiters.isEmpty && pendingNotificationStreamOpens.isEmpty
        guard notificationStreamRetry == nil, connection != nil,
            hasUnservedWaiters
                || !Self.filtersAreEquivalent(wanted, notificationStreamFilter ?? none)
        else { return }
        let delay = Self.notificationStreamDelay(failures: notificationStreamFailures)
        let generation = connectionGeneration
        let sleeper = self.sleeper
        notificationStreamRetry = Task {
            do {
                try await sleeper.sleepFor(delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self.retryNotificationStream(generation: generation)
        }
    }

    /// Reopens the stream, unless the connection it was for has closed.
    private func retryNotificationStream(generation: Int) {
        guard !Task.isCancelled, connectionGeneration == generation else { return }
        notificationStreamRetry = nil
        refreshNotificationStream()
    }

    /// The delay before reopening after `failures` failures in a row.
    static func notificationStreamDelay(failures: Int) -> Duration {
        let exponent = min(max(failures - 1, 0), 16)
        return min(notificationStreamBaseDelay * (1 << exponent), notificationStreamMaxDelay)
    }

    /// Completes the `subscribeToResource` calls for the URIs `requested`
    /// named. URIs the server did not honor fail and are unsubscribed.
    private func resolveResourceWaiters(requested: SubscriptionFilter, honored: SubscriptionFilter) {
        let named = Set((requested.resourceSubscriptions ?? []).map(ExactString.init))
        let served = Set((honored.resourceSubscriptions ?? []).map(ExactString.init))
        let refused = named.subtracting(served)
        unservedResources.subtract(named)
        if !refused.isEmpty {
            subscribedResources.removeAll { refused.contains(ExactString($0)) }
            let none = SubscriptionFilter()
            if wantedNotifications == none {
                refreshNotificationStream()  // closes the stream
            } else {
                var accepted = requested
                if let uris = accepted.resourceSubscriptions {
                    let remaining = uris.filter { !refused.contains(ExactString($0)) }
                    accepted.resourceSubscriptions = remaining.isEmpty ? nil : remaining
                }
                if accepted == none {
                    // The server refused everything this stream asked for: retire it
                    // instead of keeping an empty idle stream open.
                    if let previous = notificationStream {
                        retire(previous, connectionGeneration: connectionGeneration)
                    }
                    notificationStream = nil
                    notificationStreamRequest = nil
                    notificationStreamSince = nil
                    if let currentFilter = notificationStreamFilter,
                        Self.filtersAreEquivalent(currentFilter, requested)
                    {
                        notificationStreamFilter = nil
                    }
                } else {
                    // The open stream serves what it requested minus the refused URIs.
                    notificationStreamRequest = accepted
                    if let currentFilter = notificationStreamFilter,
                        Self.filtersAreEquivalent(currentFilter, requested)
                    {
                        notificationStreamFilter = accepted
                    }
                }
            }
        }
        var waiting: [(id: UUID, uri: String, continuation: CheckedContinuation<Void, Swift.Error>)] = []
        for waiter in resourceWaiters {
            let key = ExactString(waiter.uri)
            if served.contains(key) {
                waiter.continuation.resume()
            } else if refused.contains(key) {
                waiter.continuation.resume(
                    throwing: MCPError.invalidRequest("The server does not send updates for \(waiter.uri)"))
            } else {
                waiting.append(waiter)
            }
        }
        resourceWaiters = waiting
    }

    /// Fails the `subscribeToResource` calls whose URI only `requested`, a
    /// stream that could not be opened, named. Established subscriptions
    /// stay, so a stream that failed keeps being reopened for them.
    private func failResourceWaiters(requested: SubscriptionFilter, error: Swift.Error) {
        let served = activeStreamResourceURIs
        let failed = Set((requested.resourceSubscriptions ?? []).map(ExactString.init))
            .intersection(resourceWaiters.map { ExactString($0.uri) })
            .subtracting(served)
        guard !failed.isEmpty else { return }
        subscribedResources.removeAll { failed.contains(ExactString($0)) }
        unservedResources.subtract(failed)
        var waiting: [(id: UUID, uri: String, continuation: CheckedContinuation<Void, Swift.Error>)] = []
        for waiter in resourceWaiters {
            if failed.contains(ExactString(waiter.uri)) {
                waiter.continuation.resume(throwing: error)
            } else {
                waiting.append(waiter)
            }
        }
        resourceWaiters = waiting
    }

    /// Resolves any `subscribeToResource` waiters whose URI is already honored
    /// by the currently open background stream.
    private func reconcileServedResourceWaiters() {
        let served = activeStreamResourceURIs
        guard !served.isEmpty, !resourceWaiters.isEmpty else { return }
        unservedResources.subtract(served)
        var waiting: [(id: UUID, uri: String, continuation: CheckedContinuation<Void, Swift.Error>)] = []
        for waiter in resourceWaiters {
            if served.contains(ExactString(waiter.uri)) {
                waiter.continuation.resume()
            } else {
                waiting.append(waiter)
            }
        }
        resourceWaiters = waiting
    }

    /// Reconciles any in-flight stream replacement or pending retry when a
    /// re-subscribed URI is already served by `notificationStream`.
    private func reconcileNotificationStreamWithActiveStream() {
        let wanted = wantedNotifications
        if let activeRequest = notificationStreamRequest, Self.filtersAreEquivalent(wanted, activeRequest) {
            notificationStreamRetry?.cancel()
            notificationStreamRetry = nil
            for openTask in pendingNotificationStreamOpens.values {
                openTask.cancel()
            }
            pendingNotificationStreamOpens = [:]
            notificationStreamGeneration += 1
            notificationStreamFilter = activeRequest
        } else {
            refreshNotificationStream()
        }
    }

    /// Opens a `subscriptions/listen` stream (2026-07-28, SEP-2575) and waits
    /// for the server to acknowledge it.
    ///
    /// At protocol 2026-07-28, list-changed and resource-updated notifications
    /// are sent only on these streams. Register handlers with
    /// ``addNotificationHandler(for:_:)`` before listening.
    ///
    /// - Parameter notifications: The notification types and resource URIs to
    ///   subscribe to.
    /// - Returns: An open ``Subscription`` whose ``Subscription/notifications``
    ///   reflects the filter the server honored.
    /// - Throws: ``MCPError/invalidRequest(_:)`` on handshake connections;
    ///   ``MCPError/notConnected`` when the client is not connected;
    ///   ``MCPError/internalError(_:)`` if the stream ends before the server
    ///   acknowledges it; `CancellationError` if the calling task is cancelled
    ///   while waiting; or any transport or server error.
    public func listen(for notifications: SubscriptionFilter) async throws -> Subscription {
        guard isStateless else {
            throw MCPError.invalidRequest(
                "\(OpenSubscriptionStream.name) requires protocol version 2026-07-28 or later")
        }
        try Task.checkCancellation()
        let generation = connectionGeneration
        let request = OpenSubscriptionStream.request(.init(notifications: notifications))
        // The acknowledgement, or the request ending before one arrives.
        let (outcomes, outcome) = AsyncStream<Result<SubscriptionFilter, Swift.Error>>.makeStream()
        listenAcknowledgements[request.id] = outcome
        defer {
            if connectionGeneration == generation {
                listenAcknowledgements[request.id] = nil
            }
            outcome.finish()
        }

        let handle = try send(request)
        var honored: SubscriptionFilter?
        for await result in outcomes {
            honored = try result.get()
            break
        }
        guard let honored else {
            // The caller was cancelled while waiting.
            if connectionGeneration == generation {
                Task {
                    await handle.cancel(reason: nil)
                }
            }
            throw CancellationError()
        }
        return Subscription(id: request.id, notifications: honored, client: self, request: handle)
    }

    private func acknowledge(_ id: ID, _ notifications: SubscriptionFilter) {
        listenAcknowledgements[id]?.yield(.success(notifications))
    }

    private func listenRequestSettled(_ id: ID, generation: Int, error: Swift.Error) {
        guard connectionGeneration == generation else { return }
        listenAcknowledgements[id]?.yield(.failure(error))
    }

    /// Cancels a request the client sent.
    ///
    /// At 2026-07-28 over Streamable HTTP, this closes the request's response
    /// stream, which is the cancellation signal there, and `reason` is not
    /// sent. Otherwise it sends `notifications/cancelled` carrying `reason`.
    /// A request not yet sent is never sent, and the server is told nothing.
    ///
    /// According to the MCP specification, cancellation is advisory:
    /// - The server SHOULD stop processing and free resources
    /// - The server MAY ignore the cancellation if the request is unknown, already completed,
    ///   or cannot be cancelled
    /// - The client SHOULD ignore any response that arrives after cancellation
    ///
    /// This method removes the pending request and resumes it with CancellationError,
    /// ensuring that any response arriving after cancellation is ignored.
    ///
    /// - Parameters:
    ///   - requestID: The ID of the request to cancel.
    ///   - reason: An optional human-readable reason for the cancellation.
    /// - Throws: ``MCPError/notConnected`` when the client is not connected, or
    ///   any error from encoding or sending the cancellation notification.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/cancellation
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/cancellation#transport-specific-cancellation
    public func cancelRequest(_ requestID: ID, reason: String? = nil) async throws {
        // A request in a multi round-trip exchange: stop its rounds, which
        // cancels running input handlers, and cancel its current round.
        var requestID = requestID
        var inRoundTrip = false
        if let rootID = roundTripOwner(of: requestID), let entry = roundTrips[rootID] {
            let cancel = roundTripCancellers[rootID]
            clearRoundTrip(rootID, token: entry.token)
            cancel?()
            requestID = entry.currentID
            inRoundTrip = true
        }

        if pendingToolCalls.remove(requestID) != nil {
            abandonedToolCalls.append(requestID)
            if abandonedToolCalls.count > 256 { abandonedToolCalls.removeFirst() }
        }

        // Remove the pending request and resume with cancellation error
        // This ensures any response that arrives after cancellation is ignored
        if let pendingRequest = removePendingRequest(id: requestID) {
            pendingRequest.resume(throwing: CancellationError())
        } else if inRoundTrip {
            // Between rounds: the server has nothing in flight to cancel.
            return
        }

        // Not sent yet: it never will be, and the server has nothing to cancel.
        if unsentRequests.removeValue(forKey: requestID) != nil {
            return
        }

        // At 2026-07-28, a transport that ends the request's exchange, as
        // Streamable HTTP closes its response stream, has told the server.
        let generation = connectionGeneration
        if isStateless, let connection, await connection.abandonRequest(requestID) {
            return
        }
        guard connectionGeneration == generation,
            pendingRequests[requestID] == nil,
            unsentRequests[requestID] == nil,
            roundTripOwner(of: requestID) == nil
        else { return }

        // Send cancellation notification to server
        let notification = CancelledNotification.message(
            .init(requestID: requestID, reason: reason)
        )
        try await notify(notification)
    }

    /// Cancels `requestID` only if the registration identified by
    /// `(expectedGeneration, expectedToken)` is still active.
    func cancelRequest(
        _ requestID: ID,
        reason: String? = nil,
        expectedGeneration: Int,
        expectedToken: UUID
    ) async {
        guard
            isRequestActive(
                id: requestID,
                expectedGeneration: expectedGeneration,
                expectedToken: expectedToken
            )
        else {
            ignoredStaleCancelRequestCount += 1
            return
        }
        do {
            try await cancelRequest(requestID, reason: reason)
        } catch MCPError.notConnected, MCPError.connectionClosed {
            // Connection closed while sending cancellation; nothing to do.
        } catch {
            logger?.debug(
                "Failed to send cancellation notification",
                metadata: ["requestId": "\(LogRedaction.peerID(requestID))", "error": "\(LogRedaction.error(error))"])
        }
    }

    /// Cancels the request of a cancelled task, unless it already ended.
    /// ``cancelRequest(_:reason:)`` of an exchange cancels the task of the
    /// round it cancels, and that round must not be cancelled twice.
    func cancelCancelledTask(_ id: ID, token: UUID, generation: Int) async {
        guard connectionGeneration == generation, pendingRequests[id]?.token == token else {
            ignoredStaleCancelTaskCount += 1
            return
        }
        try? await cancelRequest(id, reason: "Cancelled")
    }

    /// Stops tracking a request without telling the server.
    private func forgetRequest(_ id: ID, token: UUID, generation: Int) {
        guard connectionGeneration == generation, pendingRequests[id]?.token == token else { return }
        removePendingRequest(id: id)?.resume(throwing: CancellationError())
        if unsentRequests[id] == token {
            unsentRequests.removeValue(forKey: id)
        }
    }

    /// Abandons a pre-negotiation `server/discover` request on task cancellation
    /// without sending `notifications/cancelled` over the wire.
    private func abandonPreNegotiationRequest(_ id: ID, token: UUID, generation: Int) async {
        guard connectionGeneration == generation, pendingRequests[id]?.token == token else { return }
        guard let pending = removePendingRequest(id: id) else { return }
        pending.resume(throwing: CancellationError())
        let wasUnsent: Bool
        if unsentRequests[id] == token {
            unsentRequests.removeValue(forKey: id)
            wasUnsent = true
        } else {
            wasUnsent = false
        }
        guard !wasUnsent, connectionGeneration == generation else { return }
        await connection?.abandonRequest(id)
    }

    private func removePendingRequest(id: ID) -> AnyPendingRequest? {
        immediateResponses.remove(id)
        let removedEntry = pendingRequests.removeValue(forKey: id)
        if let token = progressTokens.removeValue(forKey: id),
            var parked = parkedResponses[token]
        {
            if let removedToken = removedEntry?.token {
                parked.removeAll { $0.id == id && $0.pendingToken == removedToken }
            } else {
                parked.removeAll { $0.id == id }
            }
            parkedResponses[token] = parked.isEmpty ? nil : parked
        }
        pendingToolCalls.remove(id)
        if roundTrips[id] == nil {
            finishProgressStream(for: id)
            clearProgressTracking(for: id)
        }
        return removedEntry?.request
    }

    // MARK: - Inbound ordering

    /// A JSON-RPC response decoded on the client receive loop (single or batched).
    ///
    /// Classifies the message with `JSONRPCMessageKind` before decoding
    /// `AnyResponse` (matching `Server`), so invalid responses such as null-ID
    /// results, null-ID messages carrying a `method`, or null-ID messages with
    /// both `result` and `error` are rejected instead of handled as responses.
    private struct ValidatedResponse: Decodable, Sendable {
        let response: AnyResponse

        init(from decoder: Decoder) throws {
            guard case .response = try JSONRPCMessageKind(from: decoder) else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Not a response"))
            }
            response = try AnyResponse(from: decoder)
        }
    }

    /// Decodes a non-empty JSON-RPC response batch with memory bounded by
    /// currently tracked requests.
    ///
    /// Isolates invalid elements so a malformed or null-ID result item does not
    /// drop valid sibling responses, retains at most the first valid response
    /// per tracked request ID (collapsing null-ID errors, unknown IDs, and
    /// duplicate valid responses into summary counts), discards unattributed
    /// invalid items rather than storing them in an array, and keeps only
    /// deduplicated invalid answer IDs that match an active sent request
    /// without a valid response in the same batch.
    private struct BatchResponse: Decodable, Sendable {
        static let pendingIDsKey = CodingUserInfoKey(rawValue: "mcp.client.pendingIDs")!
        static let trackedIDsKey = CodingUserInfoKey(rawValue: "mcp.client.trackedIDs")!

        let responses: [AnyResponse]
        let invalidAnswerIDs: [ID]
        let malformedCount: Int
        let invalidCount: Int
        let malformedIDSample: [String]
        let nullIDErrorCount: Int
        let ignoredResponseCount: Int

        private enum AnyKey: CodingKey {
            init?(stringValue: String) { nil }
            init?(intValue: Int) { nil }
            var stringValue: String { "" }
            var intValue: Int? { nil }
        }

        private enum Element: Decodable {
            case valid(AnyResponse)
            case malformedAnswer(ID)
            case invalid

            init(from decoder: Decoder) throws {
                // Skip non-object elements before probing JSON-RPC fields.
                guard (try? decoder.container(keyedBy: AnyKey.self)) != nil else {
                    self = .invalid
                    return
                }
                if let validated = try? ValidatedResponse(from: decoder) {
                    self = .valid(validated.response)
                    return
                }
                if let probe = try? ResponseIDProbe(from: decoder), probe.isAnswer, let id = probe.id {
                    self = .malformedAnswer(id)
                    return
                }
                self = .invalid
            }
        }

        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            guard !container.isAtEnd else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Empty batch"))
            }

            let pendingIDs = decoder.userInfo[BatchResponse.pendingIDsKey] as? Set<ID>
            let trackedIDs = decoder.userInfo[BatchResponse.trackedIDsKey] as? Set<ID>
            var responses: [AnyResponse] = []
            var seenValidIDs: Set<ID> = []
            var invalidAnswerIDs: [ID] = []
            var seenInvalidIDs: Set<ID> = []
            var malformedCount = 0
            var invalidCount = 0
            var malformedIDSample: [String] = []
            var nullIDErrorCount = 0
            var ignoredResponseCount = 0

            while !container.isAtEnd {
                switch try container.decode(Element.self) {
                case .valid(let response):
                    guard let id = response.id else {
                        nullIDErrorCount += 1
                        continue
                    }
                    if trackedIDs?.contains(id) ?? true {
                        if seenValidIDs.insert(id).inserted {
                            responses.append(response)
                        } else {
                            ignoredResponseCount += 1
                        }
                    } else {
                        ignoredResponseCount += 1
                    }
                case .malformedAnswer(let id):
                    malformedCount += 1
                    if malformedIDSample.count < 4 {
                        malformedIDSample.append(LogRedaction.peerID(id))
                    }
                    if pendingIDs?.contains(id) ?? true, seenInvalidIDs.insert(id).inserted {
                        invalidAnswerIDs.append(id)
                    }
                case .invalid:
                    invalidCount += 1
                }
            }

            self.responses = responses
            if invalidAnswerIDs.isEmpty {
                self.invalidAnswerIDs = []
            } else {
                self.invalidAnswerIDs = invalidAnswerIDs.filter { !seenValidIDs.contains($0) }
            }
            self.malformedCount = malformedCount
            self.invalidCount = invalidCount
            self.malformedIDSample = malformedIDSample
            self.nullIDErrorCount = nullIDErrorCount
            self.ignoredResponseCount = ignoredResponseCount
        }
    }

    private func decodeBatchResponse(from data: Data) -> BatchResponse? {
        let body = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data[...]
        guard MCPJSON.firstNonWhitespaceByte(in: body) == 0x5B else {
            return nil
        }
        let pendingKeys = Set(pendingRequests.keys)
        let sentPendingIDs =
            unsentRequests.isEmpty
            ? pendingKeys
            : pendingKeys.filter { unsentRequests[$0] == nil }
        decoder.userInfo[BatchResponse.pendingIDsKey] = sentPendingIDs
        decoder.userInfo[BatchResponse.trackedIDsKey] =
            abandonedToolCalls.isEmpty ? pendingKeys : pendingKeys.union(abandonedToolCalls)
        defer {
            decoder.userInfo.removeValue(forKey: BatchResponse.pendingIDsKey)
            decoder.userInfo.removeValue(forKey: BatchResponse.trackedIDsKey)
        }
        return try? decoder.decode(BatchResponse.self, from: data)
    }

    private func failInvalidResponse(for id: ID?) async {
        guard let id, pendingRequests[id] != nil, unsentRequests[id] == nil else { return }
        await deliver(
            .decoded(
                AnyMethod.response(
                    id: id, error: .internalError("The server sent an invalid response"))))
    }

    private func logUnexpectedMessage(_ data: Data) {
        logger?.warning(
            "Unexpected message received by client (not single/batch response or notification)",
            metadata: ["bytes": "\(data.count)"]
        )
    }

    /// Delivers a response at once, unless progress notifications of its
    /// request are still queued: then after them.
    private func deliver(_ incoming: IncomingResponse) async {
        let id: ID? = switch incoming {
        case .decoded(let response): response.id
        case .rawSuccess(let id, _): id
        }
        if let id,
            !immediateResponses.contains(id),
            unsentRequests[id] == nil,
            let pendingToken = pendingRequests[id]?.token,
            let token = progressTokens[id],
            queuedProgress[token, default: 0] > 0
        {
            parkedResponses[token, default: []].append(
                ParkedResponse(incoming: incoming, id: id, pendingToken: pendingToken)
            )
            return
        }
        await handleIncomingResponse(incoming)
    }

    private func handleQueuedNotification(
        _ item: QueuedNotification,
        kind: NotificationQueueKind,
        generation: Int
    ) async {
        guard connectionGeneration == generation else { return }
        switch kind {
        case .general:
            queuedGeneralNotificationBytes = max(0, queuedGeneralNotificationBytes - item.byteCount)
        case .progress:
            queuedProgressNotificationBytes = max(0, queuedProgressNotificationBytes - item.byteCount)
        }
        // Backed-up notifications are stored as compact wire bytes (`Data`) rather than
        // decoded `Value` trees so the 16 MiB per-queue cap reflects actual retained
        // memory; normal (empty-queue) arrivals store `.decoded` to avoid a second decode.
        let message: Message<AnyNotification>?
        switch item.payload {
        case .decoded(let decoded):
            message = decoded
        case .raw(let rawData):
            do {
                message = try decoder.decode(AnyMessage.self, from: rawData)
            } catch {
                logger?.debug(
                    "Failed to decode queued notification",
                    metadata: [
                        "queue": kind == .general ? "general" : "progress",
                        "error": "\(LogRedaction.error(error))",
                    ]
                )
                message = nil
            }
        }
        if let message {
            await handleMessage(message)
        }
        guard connectionGeneration == generation else { return }
        switch kind {
        case .general where queuedGeneralNotificationBytes == 0:
            flushDroppedNotificationSummary(for: .general, logger: logger)
        case .progress where queuedProgressNotificationBytes == 0:
            flushDroppedNotificationSummary(for: .progress, logger: logger)
        default:
            break
        }
    }

    private func enqueueGeneralNotification(_ message: Message<AnyNotification>, rawData: Data) {
        guard let queue = inboundQueue else { return }
        let byteCount = rawData.count
        let wasEmpty = queuedGeneralNotificationBytes == 0
        let withinByteCap =
            wasEmpty
            || byteCount <= liveNotificationQueueByteCapacity - queuedGeneralNotificationBytes
        guard withinByteCap else {
            recordDroppedNotification(message, kind: .general)
            return
        }
        let item = QueuedNotification(
            payload: wasEmpty ? .decoded(message) : .raw(rawData),
            byteCount: byteCount,
            progressToken: nil
        )
        switch queue.yield(item) {
        case .enqueued:
            queuedGeneralNotificationBytes += byteCount
        case .dropped:
            recordDroppedNotification(message, kind: .general)
        case .terminated:
            break
        @unknown default:
            break
        }
    }

    private func enqueueProgressNotification(_ message: Message<AnyNotification>, rawData: Data) {
        guard let queue = progressInboundQueue else { return }
        let byteCount = rawData.count
        let wasEmpty = queuedProgressNotificationBytes == 0
        let withinByteCap =
            wasEmpty
            || byteCount <= liveNotificationQueueByteCapacity - queuedProgressNotificationBytes
        guard withinByteCap else {
            recordDroppedNotification(message, kind: .progress)
            return
        }
        let token = Self.progressToken(of: message)
        let item = QueuedNotification(
            payload: wasEmpty ? .decoded(message) : .raw(rawData),
            byteCount: byteCount,
            progressToken: token
        )
        switch queue.yield(item) {
        case .enqueued:
            // CRITICAL INVARIANT: increment `queuedProgress` and queued bytes only on
            // `.enqueued` and synchronously on `Client` (no `await` between `yield` and
            // these increments), so every increment has a matching dequeue/progressHandled
            // decrement and `parkedResponses` never strands.
            queuedProgressNotificationBytes += byteCount
            if let token {
                queuedProgress[token, default: 0] += 1
            }
        case .dropped:
            recordDroppedNotification(message, kind: .progress)
        case .terminated:
            break
        @unknown default:
            break
        }
    }

    private func recordDroppedNotification(_ message: Message<AnyNotification>, kind: NotificationQueueKind) {
        switch kind {
        case .general:
            droppedGeneralNotificationsInBurst += 1
            droppedInboundNotificationCount += 1
            if droppedGeneralNotificationsInBurst == 1 {
                logger?.warning(
                    "Dropped incoming notification because client notification queue is full",
                    metadata: [
                        "queue": "general",
                        "method": "\(LogRedaction.peerText(message.method))",
                        "capacity": "\(Self.notificationQueueCapacity)",
                        "byteCapacity": "\(liveNotificationQueueByteCapacity)",
                    ]
                )
            }
        case .progress:
            droppedProgressNotificationsInBurst += 1
            droppedProgressNotificationCount += 1
            if droppedProgressNotificationsInBurst == 1 {
                logger?.warning(
                    "Dropped incoming progress notification because client progress queue is full",
                    metadata: [
                        "queue": "progress",
                        "method": "\(LogRedaction.peerText(message.method))",
                        "capacity": "\(Self.notificationQueueCapacity)",
                        "byteCapacity": "\(liveNotificationQueueByteCapacity)",
                    ]
                )
            }
        }
    }

    private func flushDroppedNotificationSummary(for kind: NotificationQueueKind, logger: Logger?) {
        let count: Int
        switch kind {
        case .general:
            count = droppedGeneralNotificationsInBurst
            droppedGeneralNotificationsInBurst = 0
        case .progress:
            count = droppedProgressNotificationsInBurst
            droppedProgressNotificationsInBurst = 0
        }
        guard count > 1 else { return }
        let queueName = kind == .general ? "general" : "progress"
        logger?.warning(
            "Dropped incoming notifications while client notification queue was full",
            metadata: [
                "queue": "\(queueName)",
                "droppedCount": "\(count)",
                "capacity": "\(Self.notificationQueueCapacity)",
                "byteCapacity": "\(liveNotificationQueueByteCapacity)",
            ]
        )
    }

    private func progressHandled(_ token: ProgressToken, generation: Int) async {
        guard connectionGeneration == generation else {
            staleProgressHandledCount += 1
            return
        }
        let remaining = (queuedProgress[token] ?? 1) - 1
        queuedProgress[token] = remaining > 0 ? remaining : nil
        guard remaining <= 0, let parked = parkedResponses.removeValue(forKey: token) else { return }
        for entry in parked {
            guard connectionGeneration == generation else { return }
            guard pendingRequests[entry.id]?.token == entry.pendingToken else { continue }
            await handleIncomingResponse(entry.incoming)
        }
    }

    private func handleIncomingResponse(_ incoming: IncomingResponse) async {
        switch incoming {
        case .decoded(let response):
            await handleResponse(response)
        case .rawSuccess(let id, let resultData):
            await handleRawSuccessResponse(id: id, resultData: resultData)
        }
    }

    /// The token of a `notifications/progress` message.
    private static func progressToken(of message: Message<AnyNotification>) -> ProgressToken? {
        guard message.method == ProgressNotification.name else { return nil }
        switch message.params.objectValue?["progressToken"] {
        case .string(let string): return .string(string)
        case .int(let int): return .number(int)
        default: return nil
        }
    }

    /// The `params._meta.progressToken` of an encoded request.
    private static func progressToken(ofRequest data: Data) -> ProgressToken? {
        struct Probe: Decodable {
            struct Params: Decodable {
                struct Meta: Decodable { let progressToken: ProgressToken? }
                let _meta: Meta?
            }
            let params: Params?
        }
        return (try? MCPJSON.makeDecoder().decode(Probe.self, from: data))?.params?._meta?.progressToken
    }

    /// Lightweight probe that extracts the non-null `id` of a JSON-RPC answer
    /// object (even when its `result`/`error`/`jsonrpc` fields fail full
    /// `AnyResponse` decoding).
    private struct ResponseIDProbe: Decodable, Sendable {
        let id: ID?
        let isAnswer: Bool
        private enum Keys: String, CodingKey { case id, method, result, error }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            // JSON `null` is not a valid request ID (`ID.init(from:)` rejects it too).
            let isNull = (try? container.decodeNil(forKey: .id)) == true
            id = isNull ? nil : try? container.decode(ID.self, forKey: .id)
            let hasStringMethod = (try? container.decode(String.self, forKey: .method)) != nil
            isAnswer =
                !container.contains(.method)
                || (!hasStringMethod && (container.contains(.result) || container.contains(.error)))
        }
    }

    private static func decode<T: Decodable>(_ value: Value, as type: T.Type) -> T? {
        guard let data = try? MCPJSON.makeEncoder().encode(value) else { return nil }
        return try? MCPJSON.makeDecoder().decode(T.self, from: data)
    }

    /// The client's own handling of `notifications/cancelled` and
    /// `notifications/subscriptions/acknowledged`.
    private func handleBuiltIn(_ message: Message<AnyNotification>) async {
        switch message.method {
        case SubscriptionsAcknowledgedNotification.name:
            guard let id = message.meta?.subscriptionID,
                let params = Self.decode(message.params, as: SubscriptionsAcknowledgedNotification.Parameters.self)
            else { return }
            acknowledge(id, params.notifications)
        case ProgressNotification.name:
            guard let params = Self.decode(message.params, as: ProgressNotification.Parameters.self)
            else { return }
            if let owner = progressTokenOwners[params.progressToken] {
                lastProgressInstant[owner] = sleeper.now()
            }
            if let entry = progressStreams[params.progressToken] {
                entry.continuation.yield(params)
            }
        case TaskStatusNotification.name, TaskUpdatedNotification.name:
            guard let taskID = message.params.objectValue?["taskId"]?.stringValue else { return }
            let id = ExactString(taskID)
            let waiting = taskWakeups.removeValue(forKey: id) ?? [:]
            if waiting.isEmpty {
                if !notifiedTasks.contains(id) { notifiedTasks.append(id) }
                if notifiedTasks.count > Self.maxNotifiedTasks { notifiedTasks.removeFirst() }
            } else {
                for slot in waiting.values { slot.resolve(.success(())) }
            }
        case CancelledNotification.name:
            guard let params = Self.decode(message.params, as: CancelledNotification.Parameters.self) else { return }
            logger?.debug(
                "Received cancellation notification",
                metadata: [
                    "requestId": params.requestID.map { "\(LogRedaction.peerID($0))" } ?? "none",
                    "reason": params.reason.map { "\(LogRedaction.peerText($0))" } ?? "none",
                ])
            guard let requestID = params.requestID else { return }
            // The server cancels a request it sent: stop its handler.
            if cancelIncomingRequest(requestID) { return }
            if let rootID = roundTripOwner(of: requestID), let entry = roundTrips[rootID] {
                let current = entry.currentID
                let cancel = roundTripCancellers[rootID]
                clearRoundTrip(rootID, token: entry.token)
                cancel?()
                unsentRequests.removeValue(forKey: current)
                if let pendingRequest = removePendingRequest(id: current) {
                    pendingRequest.resume(throwing: CancellationError())
                }
                if current != requestID {
                    unsentRequests.removeValue(forKey: requestID)
                    if let pendingRequest = removePendingRequest(id: requestID) {
                        pendingRequest.resume(throwing: CancellationError())
                    }
                }
                return
            }
            unsentRequests.removeValue(forKey: requestID)
            if let pendingRequest = removePendingRequest(id: requestID) {
                pendingRequest.resume(throwing: CancellationError())
            }
        default:
            break
        }
    }

    /// Returns the owning root request ID if `requestID` belongs to an active
    /// multi-round-trip exchange (as either its root ID or its current round's ID).
    private func roundTripOwner(of requestID: ID) -> ID? {
        if roundTrips[requestID] != nil {
            return requestID
        }
        return roundTrips.first(where: { $0.value.currentID == requestID })?.key
    }

    /// Forgets the notifications of a task no one drives any more.
    func endDriving(_ id: String) {
        notifiedTasks.removeAll { $0 == ExactString(id) }
    }

    /// Thread-safe box holding an optional cancellable task across
    /// `withTaskCancellationHandler` closures.
    private final class TaskBox: Sendable {
        private let state = Mutex<(task: Task<Void, Never>?, cancelled: Bool)>((nil, false))

        func store(_ task: Task<Void, Never>) {
            let shouldCancel = state.withLock { state -> Bool in
                if state.cancelled { return true }
                state.task = task
                return false
            }
            if shouldCancel {
                task.cancel()
            }
        }

        func cancel() {
            let task = state.withLock { state -> Task<Void, Never>? in
                state.cancelled = true
                let current = state.task
                state.task = nil
                return current
            }
            task?.cancel()
        }
    }

    /// Waits for `timeout`, or less when a notification for the task arrives
    /// or arrived since the last wait.
    ///
    /// - Throws: The connection's error when it closes during the wait, and
    ///   ``MCPError/connectionClosed`` when it closed before.
    func waitForTask(_ id: String, timeout: Duration) async throws {
        try Task.checkCancellation()
        let key = ExactString(id)
        if let index = notifiedTasks.firstIndex(of: key) {
            notifiedTasks.remove(at: index)
            return
        }
        guard connection != nil else { throw MCPError.connectionClosed }
        nextTaskWakeup += 1
        let token = nextTaskWakeup
        let slot = ResponseSlot<Void>()
        taskWakeups[key, default: [:]][token] = slot
        let timerBox = TaskBox()
        defer {
            timerBox.cancel()
            taskWakeups[key]?[token] = nil
            if taskWakeups[key]?.isEmpty == true { taskWakeups[key] = nil }
        }
        let clampedTimeout = AsyncSleeper.clamp(timeout)
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let timer = Task {
                do {
                    try await Task.sleep(for: clampedTimeout)
                    slot.resolve(.success(()))
                } catch {
                    // Cancelled; cancellation handler or wakeup resolves the slot.
                }
            }
            timerBox.store(timer)
            if Task.isCancelled {
                timerBox.cancel()
                slot.resolve(.failure(CancellationError()))
            }
            try await slot.value()
        } onCancel: {
            timerBox.cancel()
            slot.resolve(.failure(CancellationError()))
        }
    }

    /// The number of task pollers waiting for their next poll.
    func taskPollerCount() -> Int {
        taskWakeups.values.reduce(0) { $0 + $1.count }
    }

    // MARK: - Batching

    /// A batch of requests that ``Client/withBatch(isolation:body:)`` sends as
    /// one JSON-RPC array.
    ///
    /// It is valid only while the `body` closure of `withBatch` runs: once
    /// `withBatch` returns or throws, ``add(_:)`` throws. It can be used
    /// from child tasks of the closure.
    public struct Batch: Sendable {
        private let client: Client
        /// The key of the batch in the client's open batches.
        let id: Int

        init(client: Client, id: Int) {
            self.client = client
            self.id = id
        }

        /// Adds a request to the batch and returns a ``RequestHandle`` for its result.
        ///
        /// The request is sent when the `body` closure of
        /// ``Client/withBatch(isolation:body:)`` returns. It gets what
        /// ``Client/send(_:)`` adds: the 2026-07-28 `_meta` envelope and
        /// header parameters, and the multi round-trip loop for `tools/call`,
        /// `prompts/get` and `resources/read`.
        ///
        /// - Parameter request: The request to add.
        /// - Returns: A ``RequestHandle`` whose ``RequestHandle/value`` produces
        ///   the result or throws the peer's error.
        /// - Throws: ``MCPError/requestFinished`` when `withBatch` has already
        ///   returned or thrown; ``MCPError/connectionClosed`` when the
        ///   connection closed or was replaced while the closure ran;
        ///   ``MCPError/notConnected`` when the client is not connected;
        ///   ``MCPError/invalidRequest(_:)`` when another request with the
        ///   same `id` is already in flight (including one already added to
        ///   this batch).
        public func add<M: Method>(_ request: Request<M>) async throws -> RequestHandle<M.Result> {
            let (task, progress, identity) = try await client.addBatchRequest(request, toBatch: id)
            return RequestHandle(
                id: request.id,
                method: request.method,
                task: task,
                progress: progress,
                client: client,
                registrationIdentity: identity
            )
        }

        /// Replaced by ``add(_:)``.
        @available(*, unavailable, message: "Use add(_:), which returns a RequestHandle; await its value")
        public func addRequest<M: Method>(_ request: Request<M>) async throws -> Task<M.Result, Error> {
            fatalError()
        }
    }

    /// Registers a request of the open batch `id`. Registering and adding run
    /// in one actor call, so no request is registered without being added, and
    /// a closed batch can't gain one.
    private func addBatchRequest<M: Method>(_ request: Request<M>, toBatch id: Int) throws -> (
        Task<M.Result, Error>, RequestHandle<M.Result>.Progress, (generation: Int, token: UUID)
    ) {
        guard let batch = openBatches[id] else {
            throw MCPError.requestFinished
        }
        // The connection the batch is for closed or was replaced.
        guard batch.generation == connectionGeneration else {
            throw MCPError.connectionClosed
        }
        guard connection != nil else {
            throw MCPError.notConnected
        }
        let (outgoing, first, progress) = try register(request, trackProgressStream: true)
        openBatches[id]?.requests.append(outgoing)
        let (task, identity) = withRoundTrips(
            request, first: first, registration: (generation: connectionGeneration, token: outgoing.token))
        return (task, progress, identity)
    }

    /// Opens a batch on the current connection.
    private func openBatch() throws -> Batch {
        guard connection != nil else {
            throw MCPError.notConnected
        }
        nextBatchID += 1
        openBatches[nextBatchID] = (generation: connectionGeneration, requests: [])
        return Batch(client: self, id: nextBatchID)
    }

    /// Closes batch `id` without sending it: its registered requests fail with `error`.
    private func abandonBatch(_ id: Int, with error: Swift.Error) {
        guard let batch = openBatches.removeValue(forKey: id) else { return }
        guard connectionGeneration == batch.generation else { return }
        failUnsent(batch.requests, with: error)
    }

    /// Fails registered batch requests that will not be sent.
    private func failUnsent(_ requests: [OutgoingRequest], with error: Swift.Error) {
        for request in requests where takeUnsent(request) {
            if let entry = roundTrips[request.id], entry.currentID == request.id {
                clearRoundTrip(request.id, token: entry.token)
            }
            removePendingRequest(id: request.id)?.resume(throwing: error)
        }
    }

    /// Closes batch `id` and sends its requests that were not cancelled as
    /// one JSON array. On a stateless connection each request is sent alone:
    /// 2026-07-28 requests carry per-request HTTP headers.
    private func sendBatch(_ id: Int) async throws {
        guard let batch = openBatches.removeValue(forKey: id) else { return }
        let requests = batch.requests
        guard !requests.isEmpty else {
            logger?.debug("Batch requested but no requests were added.")
            return
        }

        logger?.debug(
            "Sending batch request", metadata: ["count": "\(requests.count)"])
        // Not on a connection that closed or was replaced while the batch was built.
        guard connectionGeneration == batch.generation else {
            throw MCPError.connectionClosed
        }
        guard let connection else {
            failUnsent(requests, with: MCPError.connectionClosed)
            throw MCPError.connectionClosed
        }
        if isStateless {
            for request in requests {
                Task { await self.transmit(request, on: connection, generation: batch.generation) }
            }
            return
        }
        let ready = requests.filter { takeUnsent($0) }
        guard !ready.isEmpty else { return }
        var data = Data("[".utf8)
        data.append(Data(ready.map(\.data).joined(separator: Data(",".utf8))))
        data.append(Data("]".utf8))
        do {
            try await connection.send(data)
        } catch {
            if connectionGeneration == batch.generation {
                for request in ready {
                    guard pendingRequests[request.id]?.token == request.token else {
                        ignoredStaleBatchFailureCount += 1
                        continue
                    }
                    if let entry = roundTrips[request.id], entry.currentID == request.id {
                        clearRoundTrip(request.id, token: entry.token)
                    }
                    removePendingRequest(id: request.id)?.resume(throwing: error)
                }
            } else {
                ignoredStaleBatchFailureCount += ready.count
            }
            throw error
        }
    }

    /// Sends several requests as one JSON-RPC batch and returns the value of `body`.
    ///
    /// Add requests with ``Batch/add(_:)`` inside `body`; each call
    /// returns a ``RequestHandle`` for that request's result. `body` runs on the
    /// caller's actor, so it can assign to local variables and change the
    /// caller's state. The requests are sent when `body` returns. Await the
    /// handles after `withBatch` returns: awaiting one inside `body` waits
    /// forever, because nothing has been sent yet.
    ///
    /// JSON-RPC batching is part of MCP 2025-03-26 only; 2025-06-18 removed
    /// it. Use it with peers that accept batches. An SDK `Server` on a stream
    /// transport (stdio, network, in-memory) accepts one at every handshake
    /// revision. The SDK's HTTP server transports answer a JSON array with
    /// HTTP 400, and other servers at 2025-06-18 or later may refuse it. At
    /// 2026-07-28 the requests are sent one by one, because each carries its
    /// own HTTP headers.
    ///
    /// Example 1, returning the handles:
    /// ```swift
    /// let handles = try await client.withBatch { batch in
    ///     var handles: [RequestHandle<CallTool.Result>] = []
    ///     for i in 0..<10 {
    ///         handles.append(try await batch.add(
    ///             CallTool.request(.init(name: "square", arguments: ["n": .int(i)]))))
    ///     }
    ///     return handles
    /// }
    /// for (index, handle) in handles.enumerated() {
    ///     do {
    ///         print("\(index): \(try await handle.value.content)")
    ///     } catch {
    ///         print("\(index) failed: \(error)")
    ///     }
    /// }
    /// ```
    ///
    /// Example 2, assigning to captured variables:
    /// ```swift
    /// var pingHandle: RequestHandle<Ping.Result>?
    /// var promptHandle: RequestHandle<GetPrompt.Result>?
    /// try await client.withBatch { batch in
    ///     pingHandle = try await batch.add(Ping.request())
    ///     promptHandle = try await batch.add(GetPrompt.request(.init(name: "greeting")))
    /// }
    /// _ = try await pingHandle?.value
    /// if let prompt = try await promptHandle?.value {
    ///     print(prompt.description ?? "No description")
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - isolation: The actor `body` runs on; leave the default, the caller's.
    ///   - body: A closure that adds requests to the batch it is passed.
    /// - Returns: The value `body` returns.
    /// - Throws: ``MCPError/notConnected`` if the client is not connected.
    ///   ``MCPError/connectionClosed`` if, while `body` ran, the connection
    ///   closed or was replaced by ``disconnect()`` or
    ///   ``connect(transport:)``; the batch is then not sent. The error
    ///   `body` throws, after the requests it added fail with it. The error
    ///   of sending the batch, which its requests fail with too.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-03-26/changelog
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-06-18/changelog
    @discardableResult
    public func withBatch<R: Sendable>(
        isolation: isolated (any Actor)? = #isolation,
        body: (Batch) async throws -> R
    ) async throws -> R {
        let batch = try await openBatch()
        let result: R
        do {
            result = try await body(batch)
        } catch {
            // The requests added so far are never sent.
            await abandonBatch(batch.id, with: error)
            throw error
        }
        // Responses are delivered by the message loop, like those of `send(_:)`.
        try await sendBatch(batch.id)
        return result
    }

    // MARK: - Lifecycle

    /// Sends `initialize` and `notifications/initialized`.
    private func _initialize(generation: Int) async throws {
        try Task.checkCancellation()
        guard connectionGeneration == generation else {
            throw MCPError.connectionClosed
        }
        let request = Initialize.request(
            .init(
                capabilities: capabilities,
                clientInfo: info,
                protocolVersion: Version.latestHandshake
            ))

        connectRequestDispatches.append((id: request.id, dispatchedAt: sleeper.now()))
        let result = try await send(request).value
        try Task.checkCancellation()
        guard connectionGeneration == generation else {
            throw MCPError.connectionClosed
        }

        // A client that does not support the server's version should
        // disconnect (2025-11-25 lifecycle, version negotiation).
        // `connect(transport:)` disconnects when this throws.
        guard Version.handshake.contains(result.protocolVersion) else {
            throw MCPError.internalError(
                "Server's protocol version is not supported: \(result.protocolVersion)")
        }

        await logDeprecationNotices(result.capabilities)
        try Task.checkCancellation()
        guard connectionGeneration == generation else {
            throw MCPError.connectionClosed
        }

        self.serverCapabilities = result.capabilities
        self.negotiatedProtocolVersion = result.protocolVersion
        self.serverInfo = result.serverInfo
        self.instructions = result.instructions

        // An HTTP transport sends the negotiated version in MCP-Protocol-Version.
        await connection?.didNegotiate(protocolVersion: result.protocolVersion)
        try Task.checkCancellation()
        guard connectionGeneration == generation else {
            throw MCPError.connectionClosed
        }

        try await notify(InitializedNotification.message())
    }

    /// Records the `x-mcp-header` arguments of each listed tool and drops
    /// tools with invalid annotations, at revisions that define
    /// `Mcp-Param-*` headers (SEP-2243). Returns `nil` at other revisions.
    /// A first page (no cursor) replaces what earlier listings recorded.
    /// When `generation` no longer matches `connectionGeneration`, cache
    /// updates are skipped while invalid `x-mcp-header` tools are still
    /// filtered out if `usesStandardHeaders` is enabled.
    func recordTools(
        _ result: ListTools.Result,
        firstPage: Bool,
        generation: Int,
        usesStandardHeaders: Bool? = nil
    ) -> ListTools.Result? {
        let matchesGeneration = connectionGeneration == generation
        let shouldFilterHeaders =
            usesStandardHeaders
            ?? negotiatedProtocolVersion.map { Version.profile(for: $0).usesStandardHeaders }
            ?? false
        if matchesGeneration {
            // Names are not refused: the specification says SHOULD (SEP-986).
            for (name, problem) in toolNameWarnings.warnings(for: result.tools.map(\.name), checkDuplicates: false) {
                logger?.warning(
                    "The server listed a tool whose name does not follow the specification (SEP-986): \(problem)",
                    metadata: ["tool": "\(LogRedaction.peerText(name))"])
            }
            if firstPage { toolTaskSupport = [:] }
            for tool in result.tools { toolTaskSupport[tool.name] = tool.taskSupport }
        }
        guard shouldFilterHeaders else { return nil }
        var recorded = matchesGeneration ? (firstPage ? [:] : toolHeaderParameters) : [:]
        var valid: [Tool] = []
        var rejected: [(tool: String, error: String)] = []
        for tool in result.tools {
            do {
                let parameters = try tool.headerParameters()
                if matchesGeneration {
                    recorded[tool.name] = parameters
                }
                valid.append(tool)
            } catch {
                if matchesGeneration {
                    recorded[tool.name] = nil
                }
                rejected.append((LogRedaction.peerText(tool.name), LogRedaction.error(error)))
            }
        }
        if matchesGeneration {
            toolHeaderParameters = recorded
        }
        for (tool, error) in rejected {
            logger?.warning(
                "Ignoring tool with an invalid x-mcp-header annotation",
                metadata: ["tool": "\(tool)", "error": "\(error)"])
        }
        guard valid.count != result.tools.count else { return result }
        return ListTools.Result(
            tools: valid, nextCursor: result.nextCursor, meta: result.meta,
            timeToLive: result.timeToLive, cacheScope: result.cacheScope)
    }

    /// The `_meta` envelope of a stateless request; keys already in `existing` win.
    private func requestMeta(version: String, merging existing: Metadata?) -> Metadata {
        let tasksExtension = configuration.tasks != nil && Version.profile(for: version).usesTasksExtension
        let baseMeta: Metadata
        if let cached = cachedBaseRequestMeta,
            cached.version == version,
            cached.capabilities == capabilities,
            cached.tasksExtension == tasksExtension,
            cached.logLevel == logLevel
        {
            baseMeta = cached.meta
        } else {
            var fields: [String: Value] = [:]
            fields.reserveCapacity(4)
            fields[MetaKey.protocolVersion] = .string(version)
            if let cached = cachedCapabilitiesValue,
                cached.capabilities == capabilities,
                cached.tasksExtension == tasksExtension
            {
                fields[MetaKey.clientCapabilities] = cached.value
            } else {
                var declared = capabilities
                if tasksExtension {
                    var extensions = declared.extensions ?? [:]
                    if extensions[ExtensionID.tasks] == nil { extensions[ExtensionID.tasks] = [:] }
                    declared.extensions = extensions
                }
                if let encoded = try? Value(encoding: declared) {
                    cachedCapabilitiesValue = (capabilities, tasksExtension, encoded)
                    fields[MetaKey.clientCapabilities] = encoded
                }
            }
            if let encodedInfoValue {
                fields[MetaKey.clientInfo] = encodedInfoValue
            }
            if let logLevel {
                fields[MetaKey.logLevel] = .string(logLevel.rawValue)
            }
            baseMeta = Metadata(fields: fields)
            cachedBaseRequestMeta = (version, capabilities, tasksExtension, logLevel, baseMeta)
        }
        guard let existing, !existing.fields.isEmpty else {
            return baseMeta
        }
        var merged = baseMeta.fields
        merged.merge(existing.fields) { _, own in own }
        return Metadata(fields: merged)
    }

    /// Opens a stateless connection with `server/discover` (SEP-2575).
    ///
    /// - Parameter fallback: `true` for `.automatic`: on -32022 retry once
    ///   with the newest stateless version the server lists; fall back to
    ///   `initialize` on a JSON-RPC error, a server without a stateless
    ///   revision in common, an HTTP 400/404/405 refusal or no answer within
    ///   ``Configuration/discoveryTimeout``. Other transport errors are
    ///   rethrown. `false` for `.stateless(version:)`: only `preferred` is accepted.
    /// - Parameter generation: The connection generation of the
    ///   `connect(transport:)` call. Once another connect or a disconnect
    ///   replaced it, this throws instead of acting on the new connection.
    private func discoverOrInitialize(_ preferred: String, fallback: Bool, generation: Int) async throws {
        func ensureCurrent() throws {
            try Task.checkCancellation()
            guard connectionGeneration == generation else {
                throw MCPError.connectionClosed
            }
        }
        func initialize() async throws {
            try ensureCurrent()
            try await _initialize(generation: generation)
        }
        var version = preferred
        var retried = false
        while true {
            try ensureCurrent()
            let request = DiscoverServer.request(
                .init(), meta: requestMeta(version: version, merging: nil))
            // Only discovery runs inside the do: an error from the
            // `initialize` fallback must not be handled as a discovery error.
            let result: DiscoverServer.Result
            do {
                let (discoverTask, _, registration) = try dispatch(request, markingSendFailures: true)
                let handle = RequestHandle(
                    id: request.id,
                    method: request.method,
                    task: discoverTask,
                    progress: .empty,
                    client: self,
                    registrationIdentity: registration
                )
                connectRequestDispatches.append((id: request.id, dispatchedAt: sleeper.now()))
                result = try await discoverResult(
                    handle, timeout: fallback ? configuration.discoveryTimeout : nil)
            } catch MCPError.unsupportedProtocolVersion(let supported, let requested) {
                if fallback, !retried, let mutual = supported.first(where: Version.stateless.contains) {
                    retried = true
                    version = mutual
                    continue
                }
                if fallback, supported.isEmpty || supported.contains(where: Version.handshake.contains) {
                    return try await initialize()
                }
                throw MCPError.unsupportedProtocolVersion(supported: supported, requested: requested)
            } catch let failure as SendFailure {
                guard fallback, HTTPStatusError.isSessionlessRefusal(failure.error) else {
                    throw failure.error
                }
                logger?.info(
                    "server/discover refused; falling back to initialize",
                    metadata: ["error": "\(LogRedaction.error(failure.error))"])
                return try await initialize()
            } catch is DiscoverTimeout {
                logger?.info("server/discover timed out; falling back to initialize")
                return try await initialize()
            } catch let error as MCPError where fallback && connection != nil {
                // The peer answered with a JSON-RPC error. On a closed
                // connection the error is rethrown: there is nothing to fall back on.
                try ensureCurrent()
                logger?.info(
                    "server/discover failed; falling back to initialize",
                    metadata: ["error": "\(LogRedaction.error(error))"])
                return try await initialize()
            }
            let served =
                result.supportedVersions.contains(version)
                ? version
                : fallback ? result.supportedVersions.first(where: Version.stateless.contains) : nil
            guard let served else {
                if fallback { return try await initialize() }
                throw MCPError.unsupportedProtocolVersion(
                    supported: result.supportedVersions, requested: version)
            }
            try ensureCurrent()
            return try await adopt(result, version: served, generation: generation)
        }
    }

    /// The probe of ``ProtocolMode/automatic`` went unanswered.
    private struct DiscoverTimeout: Swift.Error {}

    /// Awaits a `server/discover` result. After `timeout`, the request is
    /// abandoned, its HTTP POST closed, and ``DiscoverTimeout`` thrown. Time
    /// the transport spends authorizing the request does not count: the
    /// timeout starts again when authorization ends.
    private func discoverResult(
        _ handle: RequestHandle<DiscoverServer.Result>, timeout: Duration?
    ) async throws -> DiscoverServer.Result {
        guard let timeout else { return try await handle.value }
        do {
            return try await awaitDiscoveryResult(handle, timeout: timeout)
        } catch is RequestTimeoutError {
            throw DiscoverTimeout()
        }
    }

    /// Logs a notice the first time a server declares a capability the
    /// specification deprecates (SEP-2577).
    private func logDeprecationNotices(_ capabilities: Server.Capabilities) async {
        DeprecationNotices.current.log(forServer: capabilities, to: logger)
    }

    /// Records a `server/discover` result as the connection state.
    private func adopt(_ result: DiscoverServer.Result, version: String, generation: Int) async throws {
        try Task.checkCancellation()
        guard connectionGeneration == generation else {
            throw MCPError.connectionClosed
        }
        await logDeprecationNotices(result.capabilities)
        try Task.checkCancellation()
        guard connectionGeneration == generation else {
            throw MCPError.connectionClosed
        }
        serverCapabilities = result.capabilities
        negotiatedProtocolVersion = version
        serverInfo = result.serverInfo
        instructions = result.instructions
        // An HTTP transport drops its session and GET stream.
        await connection?.didNegotiate(protocolVersion: version)
        try Task.checkCancellation()
        guard connectionGeneration == generation else {
            throw MCPError.connectionClosed
        }
    }

    /// Queries the server's supported protocol versions, capabilities, and
    /// instructions (`server/discover`, 2026-07-28).
    ///
    /// ``connect(transport:)`` runs discovery automatically on stateless
    /// connections and stores the result in ``connectionInfo``. Call this method
    /// when you need a fresh ``DiscoverServer/Result`` without updating
    /// ``connectionInfo``, for example to compare live server metadata against a
    /// ``ServerCard`` with ``ServerCard/mismatches(with:)``.
    ///
    /// - Parameter meta: Optional request metadata.
    /// - Returns: The server's live discovery result.
    /// - Throws: ``MCPError/notConnected`` when the client is not connected,
    ///   ``MCPError/methodNotFound(_:)`` on handshake connections (`2025-11-25`
    ///   and earlier), or any transport, cancellation, or server error.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/lifecycle
    public func discoverServer(meta: Metadata? = nil) async throws -> DiscoverServer.Result {
        try await perform(DiscoverServer.request(.init(), meta: meta))
    }

    /// Checks that the server is reachable.
    ///
    /// On stateless connections, where `ping` does not exist, this sends
    /// `server/discover` instead.
    ///
    /// - Throws: ``MCPError/notConnected`` when the client is not connected, or
    ///   any transport, cancellation, or server error.
    public func ping() async throws {
        if isStateless {
            _ = try await discoverServer()
            return
        }
        _ = try await perform(Ping.request())
    }

    // MARK: - Prompts

    /// Gets a prompt from the server (`prompts/get`).
    ///
    /// When the server asks for input, the client answers with its handlers
    /// (``Configuration/multiRoundTrip``) and returns the final result.
    ///
    /// - Parameters:
    ///   - name: The name of the prompt to retrieve.
    ///   - arguments: Optional arguments used to render the prompt.
    /// - Returns: The rendered prompt messages and optional description.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare prompts; ``MCPError/notConnected`` when the client is
    ///   not connected; ``MCPError/invalidRequest(_:)`` when the server
    ///   requires input and ``Configuration/MultiRoundTripOptions/isEnabled``
    ///   is `false`; or any transport, cancellation, or server error.
    public func getPrompt(name: String, arguments: [String: String]? = nil) async throws
        -> GetPrompt.Result
    {
        try validateServerCapability(\.prompts, "Prompts")
        let request = GetPrompt.request(.init(name: name, arguments: arguments))
        return try Self.complete(try await perform(request), GetPrompt.name)
    }

    /// Lists one page of the server's prompts (`prompts/list`).
    ///
    /// Pass the result's `nextCursor` to get the next page.
    ///
    /// - Parameter cursor: The pagination cursor from a previous result's
    ///   `nextCursor`, or `nil` for the first page.
    /// - Returns: One page of prompts and an optional `nextCursor`.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare prompts; ``MCPError/notConnected`` when the client is
    ///   not connected; or any transport, cancellation, or server error.
    public func listPrompts(cursor: String? = nil) async throws -> ListPrompts.Result {
        try validateServerCapability(\.prompts, "Prompts")
        return try await perform(ListPrompts.request(.init(cursor: cursor)))
    }

    // MARK: - Resources

    /// Reads a resource (`resources/read`).
    ///
    /// When the server asks for input, the client answers with its handlers
    /// (``Configuration/multiRoundTrip``) and returns the final result.
    ///
    /// - Parameter uri: The URI of the resource to read.
    /// - Returns: The resource's contents and optional metadata.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare resources; ``MCPError/notConnected`` when the client
    ///   is not connected; ``MCPError/invalidRequest(_:)`` when the server
    ///   requires input and ``Configuration/MultiRoundTripOptions/isEnabled``
    ///   is `false`; or any transport, cancellation, or server error.
    public func readResource(uri: String) async throws -> ReadResource.Result {
        try validateServerCapability(\.resources, "Resources")
        let request = ReadResource.request(.init(uri: uri))
        return try Self.complete(try await perform(request), ReadResource.name)
    }

    /// Lists one page of the server's resources (`resources/list`).
    ///
    /// Pass the result's `nextCursor` to get the next page.
    ///
    /// - Parameter cursor: The pagination cursor from a previous result's
    ///   `nextCursor`, or `nil` for the first page.
    /// - Returns: One page of resources and an optional `nextCursor`.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare resources; ``MCPError/notConnected`` when the client
    ///   is not connected; or any transport, cancellation, or server error.
    public func listResources(cursor: String? = nil) async throws -> ListResources.Result {
        try validateServerCapability(\.resources, "Resources")
        return try await perform(ListResources.request(.init(cursor: cursor)))
    }

    /// Asks for `notifications/resources/updated` when the resource at `uri` changes.
    ///
    /// On handshake connections this sends `resources/subscribe` on every
    /// call, also for a URI that is already subscribed; the URI is listed in
    /// ``subscribedResourceURIs`` once the server accepts it. At 2026-07-28
    /// the URI joins the background `subscriptions/listen` stream, which is
    /// replaced by one that names it; this returns once the server
    /// acknowledges that stream, and subscribing again to a subscribed URI
    /// does nothing. Cancelling the calling task ends the wait with
    /// `CancellationError`; at 2026-07-28 the URI is dropped again when no
    /// stream has served it yet and no other call waits for it.
    ///
    /// - Parameter uri: The URI of the resource to subscribe to.
    /// - Throws:
    ///   - **At handshake revisions (`2025-11-25` and earlier):**
    ///     - When ``Configuration/isStrict`` is `true`: ``MCPError/methodNotFound(_:)``
    ///       before anything is sent if the server capabilities are not initialized or
    ///       `resources?.subscribe` is not `true`; otherwise ``MCPError/notConnected``
    ///       when not connected, or any transport, disconnection, cancellation, or
    ///       server response error from `resources/subscribe`.
    ///     - When ``Configuration/isStrict`` is `false`: ``MCPError/notConnected`` when
    ///       not connected, or any transport, disconnection, cancellation, or server
    ///       response error from `resources/subscribe`.
    ///   - **At `2026-07-28` (stateless):**
    ///     - When ``Configuration/isStrict`` is `true`: ``MCPError/methodNotFound(_:)``
    ///       before touching the stream if the server capabilities are not initialized or
    ///       `resources?.subscribe` is not `true`; otherwise the same errors as when
    ///       `isStrict` is `false`.
    ///     - When ``Configuration/isStrict`` is `false` (or `isStrict` is `true` and
    ///       `resources.subscribe` is `true`): ``MCPError/notConnected`` when the
    ///       client is not connected, ``MCPError/connectionClosed`` if ``disconnect()``
    ///       runs while waiting, `CancellationError` if the calling task is cancelled
    ///       or ``unsubscribeFromResource(uri:)`` runs while waiting,
    ///       ``MCPError/invalidRequest(_:)`` when the server's stream acknowledgement
    ///       omits `uri` (for example when the server does not declare
    ///       `resources.subscribe == true` or refuses `uri`), or the error that kept the
    ///       `subscriptions/listen` stream from opening or ended the connection while
    ///       waiting.
    public func subscribeToResource(uri: String) async throws {
        try requireServerFlag(\.resources?.subscribe, "Resource subscription")
        guard isStateless else {
            let generation = connectionGeneration
            let request = SubscribeToResource.request(.init(uri: uri))
            _ = try await perform(request)
            if connectionGeneration == generation { handshakeSubscriptions.insert(ExactString(uri)) }
            return
        }
        guard connection != nil else { throw MCPError.notConnected }
        let key = ExactString(uri)
        if servedResourceURIs.contains(key) { return }
        try Task.checkCancellation()
        if !subscribedResources.contains(where: { $0.isExactly(uri) }) {
            subscribedResources.append(uri)
            unservedResources.insert(key)
        }
        if activeStreamResourceURIs.contains(key) {
            unservedResources.remove(key)
            reconcileNotificationStreamWithActiveStream()
            return
        }
        let waiter = UUID()
        try await withTaskCancellationHandler { () async throws -> Void in
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Swift.Error>) in
                addResourceWaiter(waiter, uri: uri, continuation: continuation)
            }
        } onCancel: {
            Task { await self.abandonResourceWaiter(waiter, uri: uri) }
        }
    }

    /// Records a `subscribeToResource` call and reopens the stream for it.
    private func addResourceWaiter(
        _ id: UUID, uri: String, continuation: CheckedContinuation<Void, Swift.Error>
    ) {
        guard !Task.isCancelled else {
            // The cancellation handler drops the URI; opening a stream for
            // it now would only be replaced again.
            continuation.resume(throwing: CancellationError())
            return
        }
        resourceWaiters.append((id: id, uri: uri, continuation: continuation))
        refreshNotificationStream()
    }

    /// Ends a `subscribeToResource` call whose task was cancelled. Once no
    /// call waits for the URI, it is dropped if no stream has served it yet.
    private func abandonResourceWaiter(_ id: UUID, uri: String) {
        if let index = resourceWaiters.firstIndex(where: { $0.id == id }) {
            resourceWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
        }
        let key = ExactString(uri)
        guard unservedResources.contains(key), !resourceWaiters.contains(where: { $0.uri.isExactly(uri) })
        else { return }
        unservedResources.remove(key)
        subscribedResources.removeAll { $0.isExactly(uri) }
        refreshNotificationStream()
    }

    /// Stops `notifications/resources/updated` for the resource at `uri`.
    ///
    /// On handshake connections this sends `resources/unsubscribe` on every
    /// call, also for a URI that is not subscribed; the URI leaves
    /// ``subscribedResourceURIs`` once the server accepts it. At 2026-07-28
    /// the background stream is replaced by one without the URI; updates may
    /// arrive until the server acknowledges the replacement, and it does
    /// nothing when the URI is not subscribed.
    ///
    /// - Parameter uri: The URI of the resource to unsubscribe from.
    /// - Throws:
    ///   - **At handshake revisions (`2025-11-25` and earlier):**
    ///     - When ``Configuration/isStrict`` is `true`: ``MCPError/methodNotFound(_:)``
    ///       before anything is sent if the server capabilities are not initialized or
    ///       `resources?.subscribe` is not `true`; otherwise ``MCPError/notConnected``
    ///       when not connected, or any transport, disconnection, cancellation, or
    ///       server response error from `resources/unsubscribe` (the URI then stays in
    ///       ``subscribedResourceURIs``).
    ///     - When ``Configuration/isStrict`` is `false`: ``MCPError/notConnected`` when
    ///       not connected, or any transport, disconnection, cancellation, or server
    ///       response error from `resources/unsubscribe` (the URI then stays in
    ///       ``subscribedResourceURIs``).
    ///   - **At `2026-07-28` (stateless):** Does not throw, whether ``Configuration/isStrict``
    ///     is `true` or `false`.
    public func unsubscribeFromResource(uri: String) async throws {
        guard isStateless else {
            try requireServerFlag(\.resources?.subscribe, "Resource subscription")
            let generation = connectionGeneration
            let request = UnsubscribeFromResource.request(.init(uri: uri))
            _ = try await perform(request)
            if connectionGeneration == generation { handshakeSubscriptions.remove(ExactString(uri)) }
            return
        }
        guard subscribedResources.contains(where: { $0.isExactly(uri) }) else { return }
        subscribedResources.removeAll { $0.isExactly(uri) }
        unservedResources.remove(ExactString(uri))
        var waiting: [(id: UUID, uri: String, continuation: CheckedContinuation<Void, Swift.Error>)] = []
        for waiter in resourceWaiters {
            if waiter.uri.isExactly(uri) {
                waiter.continuation.resume(throwing: CancellationError())
            } else {
                waiting.append(waiter)
            }
        }
        resourceWaiters = waiting
        refreshNotificationStream()
    }

    /// All resource URIs currently honored by the open background stream, by
    /// exact code points.
    private var activeStreamResourceURIs: Set<ExactString> {
        Set((notificationStream?.notifications.resourceSubscriptions ?? []).map(ExactString.init))
    }

    /// The subscribed URIs the open background stream serves, by exact code points.
    private var servedResourceURIs: Set<ExactString> {
        activeStreamResourceURIs.intersection(subscribedResources.map(ExactString.init))
    }

    /// The resource URIs this connection receives
    /// `notifications/resources/updated` for: at handshake revisions the URIs
    /// whose `resources/subscribe` succeeded and that weren't unsubscribed; at
    /// 2026-07-28 the subscribed URIs the open background stream serves.
    ///
    /// Subscriptions are tracked internally by exact Unicode scalars, so
    /// canonically equivalent spellings (such as NFC and NFD) stay subscribed
    /// and unsubscribed independently. Because the returned `Set<String>` uses
    /// Swift `String` equality, two canonically equivalent subscribed URIs
    /// appear as one element here while both remain subscribed.
    ///
    /// - Complexity: O(*n*), where *n* is the number of active subscriptions.
    public var subscribedResourceURIs: Set<String> {
        guard isStateless else { return Set(handshakeSubscriptions.map(\.value)) }
        return Set(servedResourceURIs.map(\.value))
    }

    /// Lists one page of the server's resource templates
    /// (`resources/templates/list`).
    ///
    /// Pass the result's `nextCursor` to get the next page.
    ///
    /// - Parameter cursor: The pagination cursor from a previous result's
    ///   `nextCursor`, or `nil` for the first page.
    /// - Returns: One page of resource templates and an optional `nextCursor`.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare resources; ``MCPError/notConnected`` when the client
    ///   is not connected; or any transport, cancellation, or server error.
    public func listResourceTemplates(cursor: String? = nil) async throws -> ListResourceTemplates.Result {
        try validateServerCapability(\.resources, "Resources")
        return try await perform(ListResourceTemplates.request(.init(cursor: cursor)))
    }

    // MARK: - Tools

    /// Lists one page of the server's tools (`tools/list`).
    ///
    /// Pass the result's `nextCursor` to get the next page.
    ///
    /// - Parameter cursor: The pagination cursor from a previous result's
    ///   `nextCursor`, or `nil` for the first page.
    /// - Returns: One page of tools and an optional `nextCursor`.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare tools; ``MCPError/notConnected`` when the client is
    ///   not connected; or any transport, cancellation, or server error.
    public func listTools(cursor: String? = nil) async throws -> ListTools.Result {
        try validateServerCapability(\.tools, "Tools")
        return try await perform(ListTools.request(.init(cursor: cursor)))
    }

    /// Calls a tool on the server (`tools/call`).
    ///
    /// When the server asks for input, the client answers with its handlers
    /// (``Configuration/multiRoundTrip``) and returns the final result. When
    /// the server runs the call as a task, the client polls the task,
    /// answers its input requests with the same handlers, and returns the
    /// task's result; see ``TaskHandle/result()``. To receive a ``TaskHandle``
    /// instead of waiting for a created task to finish, use
    /// ``submitToolCall(name:arguments:meta:)``. To cancel the in-flight
    /// request or read its ``RequestHandle/progress``, use
    /// ``startToolCall(name:arguments:meta:)``.
    ///
    /// - Parameters:
    ///   - name: The name of the tool to call.
    ///   - arguments: Arguments to use for the tool call.
    ///   - meta: Optional request metadata including progress token. If `progressToken` is specified,
    ///           the caller is requesting out-of-band progress notifications for this request.
    ///           Use `addNotificationHandler(for: ProgressNotification.self)` to receive progress updates.
    /// - Returns: The result: `content`, `structuredContent`, `isError` and `meta`. `isError`
    ///   means the tool ran and failed; a protocol failure is thrown.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare tools; ``MCPError/notConnected`` when the client is
    ///   not connected; ``MCPError/invalidRequest(_:)`` when the server
    ///   requires input and ``Configuration/MultiRoundTripOptions/isEnabled``
    ///   is `false`; ``TaskCancelledError`` or ``ResultDecodingError`` if the
    ///   call runs as a task that is cancelled or whose result does not decode;
    ///   or any transport, cancellation, or server error.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/tools#calling-tools
    public func callTool(
        name: String,
        arguments: [String: Value]? = nil,
        meta: Metadata? = nil
    ) async throws -> CallTool.Result {
        try await submitToolCall(name: name, arguments: arguments, meta: meta).result()
    }

    /// Submits a tool call (`tools/call`) and returns either an inline result
    /// or a ``TaskHandle`` when the server starts a task.
    ///
    /// Unlike ``callTool(name:arguments:meta:)``, this method does not
    /// automatically poll a created task to completion, letting you inspect or
    /// persist ``TaskHandle/id``, read status snapshots, cancel the task, or
    /// await ``TaskHandle/result()`` yourself. When the server asks for input
    /// during submission, the client answers with its handlers
    /// (``Configuration/multiRoundTrip``).
    ///
    /// - Parameters:
    ///   - name: The name of the tool to call.
    ///   - arguments: Arguments to use for the tool call.
    ///   - meta: Optional request metadata, such as a progress token.
    /// - Returns: ``ToolCallSubmission/completed(_:)`` when the server ran the
    ///   tool inline, or ``ToolCallSubmission/task(_:)`` when the server
    ///   created a task.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare tools; ``MCPError/notConnected`` when the client is
    ///   not connected; ``MCPError/invalidRequest(_:)`` when the server
    ///   requires input and ``Configuration/MultiRoundTripOptions/isEnabled``
    ///   is `false`; or any transport, cancellation, or server error.
    public func submitToolCall(
        name: String,
        arguments: [String: Value]? = nil,
        meta: Metadata? = nil
    ) async throws -> ToolCallSubmission {
        try validateServerCapability(\.tools, "Tools")
        let request = CallTool.request(toolCall(name: name, arguments: arguments, meta: meta))
        let result = try Self.complete(try await perform(request), CallTool.name)
        if let snapshot = result.task {
            return .task(taskHandle(for: snapshot))
        }
        return .completed(result)
    }

    /// Starts a tool call and returns at once, with the call's ``RequestHandle``.
    ///
    /// Await `value` for the result, or pass `id` to
    /// ``cancelRequest(_:reason:)``; cancelling the task that awaits `value`
    /// cancels the call too. Unlike ``callTool(name:arguments:meta:)``, an
    /// input-required result is returned as is when multi round-trip is off,
    /// and a result that creates a task is returned as is: pass its
    /// `task` to ``taskHandle(for:)`` to follow it, or use
    /// ``submitToolCall(name:arguments:meta:)`` when you do not need the
    /// ``RequestHandle``.
    ///
    /// - Parameters:
    ///   - name: The name of the tool to call.
    ///   - arguments: Arguments to use for the tool call.
    ///   - meta: Optional request metadata, such as a progress token.
    /// - Returns: A ``RequestHandle`` for the in-flight tool call.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare tools; ``MCPError/notConnected`` when the client is
    ///   not connected; or an encoding error.
    public func startToolCall(
        name: String,
        arguments: [String: Value]? = nil,
        meta: Metadata? = nil
    ) throws -> RequestHandle<CallTool.Result> {
        try validateServerCapability(\.tools, "Tools")
        return try send(CallTool.request(toolCall(name: name, arguments: arguments, meta: meta)))
    }

    /// The parameters of a tool call, with `task` when the call should run as
    /// a task (2025-11-25, ``Configuration/TaskOptions/augmentation``).
    private func toolCall(name: String, arguments: [String: Value]?, meta: Metadata?) -> CallTool.Parameters {
        var params = CallTool.Parameters(name: name, arguments: arguments, meta: meta)
        if let options = configuration.tasks,
            let version = negotiatedProtocolVersion, Version.profile(for: version).usesTaskAugmentation,
            serverCapabilities?.tasks?.requests?.tools?.call != nil,
            let support = toolTaskSupport[name], options.augmentation.augments(support)
        {
            params.task = TaskMetadata(timeToLive: options.requestedTimeToLive)
        }
        return params
    }

    /// Rejects an input-required result, returned when multi round-trip is disabled.
    private static func complete<R: InputRequiringResult>(_ result: R, _ method: String) throws -> R {
        guard result.isInputRequired else { return result }
        throw MCPError.invalidRequest(
            "\(method) requires input; enable Configuration.multiRoundTrip or use send(_:)")
    }

    // MARK: - Sampling

    /// Registers a handler for sampling requests from servers.
    ///
    /// Sampling allows servers to request LLM completions through the client,
    /// enabling sophisticated agentic behaviors while maintaining human-in-the-loop control.
    ///
    /// The sampling flow follows these steps:
    /// 1. Server sends a `sampling/createMessage` request to the client
    /// 2. Client reviews the request and can modify it (via this handler)
    /// 3. Client samples from an LLM (via this handler)
    /// 4. Client reviews the completion (via this handler)
    /// 5. Client returns the result to the server
    ///
    /// To receive requests with tools, declare `sampling.tools` in
    /// ``capabilities``. Without it, the client answers a request with `tools`
    /// or `toolChoice` with -32602, and the handler does not run. The client
    /// also answers -32602 when the messages break the rules for tool uses and
    /// tool results.
    ///
    /// - Parameter handler: A closure that processes sampling requests and returns completions.
    /// - Returns: `self` for method chaining.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/sampling
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/deprecated
    @available(*, deprecated, message: "Sampling is deprecated by the specification (SEP-2577) and can be removed in the first revision released on or after 2027-07-28. To migrate, call the API of an LLM provider from the server.")
    @discardableResult
    public func withSamplingHandler(
        _ handler:
            @escaping @Sendable (CreateSamplingMessage.Parameters) async throws ->
            CreateSamplingMessage.Result
    ) -> Self {
        setHandler(for: CreateSamplingMessage.self) { params, _ in
            try await handler(params)
        }
        return self
    }

    // MARK: - Elicitation

    /// Sets the handler of `elicitation/create` requests, replacing any existing handler.
    ///
    /// The elicitation flow lets servers collect structured input from users during
    /// ongoing interactions. Clients remain in control by mediating the prompt,
    /// collecting the response, and returning the chosen action to the server.
    /// Requests and input requests for undeclared elicitation modes are refused with -32602
    /// before the handler runs. Declare the supported modes in ``capabilities``.
    ///
    /// - Parameter handler: A closure that processes elicitation requests and returns user actions.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/elicitation
    public func setElicitationHandler(
        _ handler:
            @escaping @Sendable (CreateElicitation.Parameters, HandlerContext) async throws ->
            CreateElicitation.Result
    ) {
        setHandler(for: CreateElicitation.self, handler)
    }

    /// Replaced by ``setElicitationHandler(_:)``.
    @available(*, unavailable, message: "Use setElicitationHandler(_:); the handler takes (parameters, context)")
    @discardableResult
    public func withElicitationHandler(
        _ handler:
            @escaping @Sendable (CreateElicitation.Parameters) async throws ->
            CreateElicitation.Result
    ) -> Self {
        fatalError()
    }

    // MARK: - Roots

    /// Registers a handler for `roots/list` requests from servers.
    ///
    /// Roots define filesystem boundaries that servers can operate within.
    /// Unlike other MCP features, roots use bidirectional communication where
    /// servers send requests TO clients to discover available roots.
    ///
    /// - Parameter handler: A closure that returns the list of available roots.
    /// - Returns: `self` for method chaining.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/roots
    @available(*, deprecated, message: "Roots is deprecated by the specification (SEP-2577) and can be removed in the first revision released on or after 2027-07-28. To migrate, pass directories or files in tool arguments, resource URIs or server configuration.")
    @discardableResult
    public func withRootsHandler(
        _ handler: @escaping @Sendable () async throws -> [Root]
    ) -> Self {
        setHandler(for: ListRoots.self) { _, _ in
            let roots = try await handler()
            return ListRoots.Result(roots: roots)
        }
        return self
    }

    /// Notifies the server that the client's roots changed.
    ///
    /// Send it when roots are added, removed or modified. Does nothing on
    /// stateless connections, where servers ask for roots per request.
    ///
    /// - Throws: ``MCPError/notConnected`` if the client is not connected, or
    ///   any error from encoding or sending the notification.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/client/roots
    @available(*, deprecated, message: "Roots is deprecated by the specification (SEP-2577) and can be removed in the first revision released on or after 2027-07-28. To migrate, pass directories or files in tool arguments, resource URIs or server configuration.")
    public func notifyRootsChanged() async throws {
        if isStateless { return }
        let notification = RootsListChangedNotification.message()
        try await notify(notification)
    }

    // MARK: - Logging

    /// Sets the lowest log level the server should send.
    ///
    /// On handshake connections this sends `logging/setLevel`. On stateless
    /// connections that method does not exist: the level is sent in the
    /// `_meta` of every following request instead. Either way it becomes
    /// ``logLevel``; ``configuration`` does not change.
    ///
    /// - Parameter level: The minimum log level to receive.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare logging; ``MCPError/notConnected`` on handshake
    ///   connections when the client is not connected; or any transport,
    ///   cancellation, or server error.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/utilities/logging
    @available(*, deprecated, message: "Logging is deprecated by the specification (SEP-2577) and can be removed in the first revision released on or after 2027-07-28. To migrate, log to stderr (stdio) or use OpenTelemetry.")
    public func setLoggingLevel(_ level: LogLevel) async throws {
        try validateServerCapability(\.logging, "Logging")
        if !isStateless {
            _ = try await perform(SetLoggingLevel.request(.init(level: level)))
        }
        logLevel = level
    }

    // MARK: - Completions

    /// Requests completion suggestions for a prompt argument.
    ///
    /// Servers that declare the `completions` capability can provide autocompletion
    /// suggestions for prompt arguments as users type.
    ///
    /// - Parameters:
    ///   - promptName: The name of the prompt.
    ///   - argumentName: The name of the argument being completed.
    ///   - argumentValue: The current (partial) value of the argument.
    ///   - resolvedArguments: Optional context with already-resolved arguments.
    /// - Returns: The completion response result containing suggested values and optional metadata.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare completions; ``MCPError/notConnected`` when the
    ///   client is not connected; or any transport, cancellation, or server
    ///   error.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/utilities/completion
    public func complete(
        promptName: String,
        argumentName: String,
        argumentValue: String,
        resolvedArguments: [String: String]? = nil
    ) async throws -> Complete.Result {
        try validateServerCapability(\.completions, "Completions")
        let request = Complete.request(
            .init(
                reference: .prompt(.init(name: promptName)),
                argument: .init(name: argumentName, value: argumentValue),
                context: resolvedArguments.map { .init(arguments: $0) }
            )
        )
        return try await perform(request)
    }

    /// Replaced by ``complete(promptName:argumentName:argumentValue:resolvedArguments:)``.
    @available(
        *, unavailable,
        message: "Use complete(promptName:argumentName:argumentValue:resolvedArguments:), which returns Complete.Result; read its completion"
    )
    public func complete(
        promptName: String,
        argumentName: String,
        argumentValue: String,
        context: [String: String]? = nil
    ) async throws -> Complete.Result.Completion {
        fatalError()
    }

    /// Requests completion suggestions for a resource template argument.
    ///
    /// Servers that declare the `completions` capability can provide autocompletion
    /// suggestions for resource template arguments as users type.
    ///
    /// - Parameters:
    ///   - resourceURI: The URI of the resource template.
    ///   - argumentName: The name of the argument being completed.
    ///   - argumentValue: The current (partial) value of the argument.
    ///   - resolvedArguments: Optional context with already-resolved arguments.
    /// - Returns: The completion response result containing suggested values and optional metadata.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare completions; ``MCPError/notConnected`` when the
    ///   client is not connected; or any transport, cancellation, or server
    ///   error.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/utilities/completion
    public func complete(
        resourceURI: String,
        argumentName: String,
        argumentValue: String,
        resolvedArguments: [String: String]? = nil
    ) async throws -> Complete.Result {
        try validateServerCapability(\.completions, "Completions")
        let request = Complete.request(
            .init(
                reference: .resource(.init(uri: resourceURI)),
                argument: .init(name: argumentName, value: argumentValue),
                context: resolvedArguments.map { .init(arguments: $0) }
            )
        )
        return try await perform(request)
    }

    /// Replaced by ``complete(resourceURI:argumentName:argumentValue:resolvedArguments:)``.
    @available(
        *, unavailable,
        message: "Use complete(resourceURI:argumentName:argumentValue:resolvedArguments:), which returns Complete.Result; read its completion"
    )
    public func complete(
        resourceURI: String,
        argumentName: String,
        argumentValue: String,
        context: [String: String]? = nil
    ) async throws -> Complete.Result.Completion {
        fatalError()
    }

    // MARK: -

    private func handleRawSuccessResponse(id: ID, resultData: Data) async {
        logger?.trace(
            "Processing response",
            metadata: ["id": "\(LogRedaction.peerID(id))"])

        guard unsentRequests[id] == nil else {
            ignoredUnsentResponseCount += 1
            logger?.warning(
                "Ignoring response for unsent request",
                metadata: ["id": .string(LogRedaction.peerID(id))]
            )
            return
        }

        let isToolCall = pendingToolCalls.remove(id) != nil
        var abandoned = false

        if let removedRequest = self.removePendingRequest(id: id) {
            if !removedRequest.resume(decodingResultData: resultData, using: decoder), isToolCall {
                abandoned = true
            }
        } else {
            if let index = abandonedToolCalls.firstIndex(of: id) {
                abandonedToolCalls.remove(at: index)
                abandoned = true
            }
            logger?.warning(
                "Attempted to handle response for already removed request",
                metadata: ["id": "\(LogRedaction.peerID(id))"]
            )
        }

        // The call was cancelled after the server created a task for it.
        if abandoned {
            let generation = connectionGeneration
            if resultData.count < AnyPendingRequest.offActorDecodeThreshold {
                let taskID = Self.extractAbandonedTaskID(from: resultData, using: decoder)
                abandonedToolTaskInspectionCount += 1
                if let taskID {
                    abandonedToolTaskCancelCount += 1
                    Task { [weak self] in
                        await self?.cancelAbandonedTask(id: taskID, generation: generation)
                    }
                }
            } else if abandonedTaskExtractions.count >= Self.maxConcurrentAbandonedTaskExtractions {
                // Pool is saturated: await off-actor extraction inline so the receive loop applies
                // backpressure instead of retaining unbounded large buffers, then dispatch
                // `cancelTask` off the receive loop so it cannot self-deadlock awaiting its reply.
                abandonedToolTaskSaturatedCount += 1
                let hook = afterAbandonedTaskExtraction
                let taskID = await Self.extractAbandonedTaskIDOffActor(from: resultData, afterExtract: hook)
                abandonedToolTaskFinishCount += 1
                guard connectionGeneration == generation else { return }
                abandonedToolTaskInspectionCount += 1
                if let taskID {
                    abandonedToolTaskCancelCount += 1
                    Task { [weak self] in
                        await self?.cancelAbandonedTask(id: taskID, generation: generation)
                    }
                }
            } else {
                // Keep scanning/decoding of large abandoned payloads off the Client actor in a
                // bounded, disconnect-cancellable pool.
                let token = nextAbandonedTaskExtractionToken
                nextAbandonedTaskExtractionToken &+= 1
                let hook = afterAbandonedTaskExtraction
                let task = Task { [weak self] in
                    let taskID = await Self.extractAbandonedTaskIDOffActor(from: resultData, afterExtract: hook)
                    guard let self else { return }
                    await self.finishAbandonedTaskExtraction(token: token, taskID: taskID, generation: generation)
                }
                abandonedTaskExtractions[token] = task
            }
        }
    }

    nonisolated static func extractAbandonedTaskID(
        from resultData: Data, using decoder: JSONDecoder = MCPJSON.makeDecoder()
    ) -> String? {
        if let scanned = MCPJSON.extractTaskID(from: resultData, enclosingDepth: 1) {
            return scanned
        }
        guard
            let value = MCPJSON.parseValue(resultData, enclosingDepth: 1)
                ?? (try? Value.withDecodingDepthOffset(1) {
                    try decoder.decode(Value.self, from: resultData)
                })
        else { return nil }
        return value.objectValue?["taskId"]?.stringValue
            ?? value.objectValue?["task"]?.objectValue?["taskId"]?.stringValue
    }

    @concurrent
    private nonisolated static func extractAbandonedTaskIDOffActor(
        from resultData: Data, afterExtract: (@Sendable () async -> Void)? = nil
    ) async -> String? {
        guard !Task.isCancelled else { return nil }
        let taskID = extractAbandonedTaskID(from: resultData)
        if let afterExtract {
            await afterExtract()
        }
        return taskID
    }

    private func finishAbandonedTaskExtraction(
        token: UInt64, taskID: String?, generation: Int
    ) {
        defer { abandonedToolTaskExitCount += 1 }
        abandonedToolTaskFinishCount += 1
        abandonedTaskExtractions.removeValue(forKey: token)
        guard connectionGeneration == generation else { return }
        abandonedToolTaskInspectionCount += 1
        if let taskID {
            abandonedToolTaskCancelCount += 1
            // Dispatch `cancelTask` in a separate task so the extraction task finishes immediately
            // and releases its captured `resultData` buffer before the network round-trip.
            Task { [weak self] in
                await self?.cancelAbandonedTask(id: taskID, generation: generation)
            }
        }
    }

    private func cancelAbandonedTask(id taskID: String, generation: Int) async {
        guard connectionGeneration == generation else { return }
        _ = try? await cancelTask(id: taskID)
    }

    private func handleResponse(_ response: Response<AnyMethod>) async {
        guard let id = response.id else {
            var metadata: Logger.Metadata = [:]
            switch response.result {
            case .success:
                metadata["kind"] = "success"
            case .failure(let error):
                metadata["kind"] = "error"
                metadata["code"] = "\(error.code)"
            }
            logger?.warning(
                "Received response with null ID",
                metadata: metadata
            )
            return
        }

        logger?.trace(
            "Processing response",
            metadata: ["id": "\(LogRedaction.peerID(id))"])

        guard unsentRequests[id] == nil else {
            ignoredUnsentResponseCount += 1
            logger?.warning(
                "Ignoring response for unsent request",
                metadata: ["id": .string(LogRedaction.peerID(id))]
            )
            return
        }

        let isToolCall = pendingToolCalls.remove(id) != nil
        var abandoned = false

        // Attempt to remove the pending request using the response ID.
        // Resume with the response only if it hadn't yet been removed.
        if let removedRequest = self.removePendingRequest(id: id) {
            // If we successfully removed it, resume its continuation.
            switch response.result {
            case .success(let value):
                // Refused when the caller was cancelled and its
                // `cancelRequest` has not run yet: the call is abandoned too.
                if !removedRequest.resume(returning: value), isToolCall { abandoned = true }
            case .failure(let error):
                removedRequest.resume(throwing: error)
            }
        } else {
            if let index = abandonedToolCalls.firstIndex(of: id) {
                abandonedToolCalls.remove(at: index)
                abandoned = true
            }
            // Request was already removed (e.g., by send error handler or disconnect).
            // Log this, but it's not an error in race condition scenarios.
            logger?.warning(
                "Attempted to handle response for already removed request",
                metadata: ["id": "\(LogRedaction.peerID(id))"]
            )
        }

        // The call was cancelled after the server created a task for it.
        if abandoned, case .success(let value) = response.result,
            let taskID = value.objectValue?["taskId"]?.stringValue
                ?? value.objectValue?["task"]?.objectValue?["taskId"]?.stringValue
        {
            abandonedToolTaskCancelCount += 1
            let generation = connectionGeneration
            Task { [weak self] in
                await self?.cancelAbandonedTask(id: taskID, generation: generation)
            }
        }
    }

    private func handleMessage(_ message: Message<AnyNotification>) async {
        logger?.trace(
            "Processing notification",
            metadata: ["method": "\(LogRedaction.peerText(message.method))"])

        // A replaced background stream may carry what its successor does not.
        if let stream = message.meta?.subscriptionID, retiredNotificationStreams.contains(stream),
            !wantsNotification(message)
        {
            return
        }

        // Find notification handlers for this method
        guard let handlers = notificationHandlers[ExactString(message.method)] else { return }

        // Convert notification parameters to concrete type and call handlers
        for entry in handlers {
            do {
                try await entry.box(message)
            } catch {
                logger?.error(
                    "Error handling notification",
                    metadata: [
                        "method": "\(LogRedaction.peerText(message.method))",
                        "error": "\(LogRedaction.error(error))",
                    ])
            }
        }
    }

    /// Whether the background stream still asks for `message`.
    private func wantsNotification(_ message: Message<AnyNotification>) -> Bool {
        let wanted = wantedNotifications
        switch message.method {
        case ToolListChangedNotification.name: return wanted.toolsListChanged
        case PromptListChangedNotification.name: return wanted.promptsListChanged
        case ResourceListChangedNotification.name: return wanted.resourcesListChanged
        case ResourceUpdatedNotification.name:
            guard case .string(let uri)? = message.params.objectValue?["uri"] else { return false }
            return subscribedResources.contains { $0.isExactly(uri) }
        default: return true
        }
    }

    /// Runs the handler of a server-to-client request in its own task, so
    /// that the receive loop keeps reading while it runs. At most
    /// ``Configuration/maximumConcurrentServerRequests`` run at once; up to
    /// ``incomingRequestBacklog`` more wait, and further ones are refused.
    /// Out-of-band `ping` replies and error refusals use separate bounded
    /// pools (``incomingPingLimit`` and ``incomingRefusalLimit``) so a refusal
    /// burst cannot starve `ping` liveness checks and a stalled peer cannot
    /// accumulate unbounded tasks.
    private func startIncomingRequest(_ request: Request<AnyMethod>, on transport: any Transport) {
        func refuse(_ error: MCPError) {
            let response = AnyMethod.response(id: request.id, error: error)
            startImmediateIncomingResponse(.refusal) {
                guard !Task.isCancelled else { return }
                try? await self.send(response, on: transport)
            }
        }
        // 2026-07-28 has no server-to-client requests.
        if isStateless {
            refuse(.methodNotFound("\(request.method) cannot be sent at protocol version \(negotiatedProtocolVersion ?? "")"))
            return
        }
        // Answered at once, outside the handler slots: it checks liveness.
        if request.method == Ping.name {
            if methodHandlers[ExactString(Ping.name)] != nil {
                let peer = PeerSnapshot(
                    protocolVersion: negotiatedProtocolVersion,
                    serverCapabilities: serverCapabilities,
                    serverInfo: serverInfo
                )
                startImmediateIncomingResponse(.ping) {
                    guard !Task.isCancelled else { return }
                    await self.handleIncomingRequest(request, peer: peer, on: transport)
                }
            } else {
                let response = Response<AnyMethod>(id: request.id, result: .object([:]))
                startImmediateIncomingResponse(.ping) {
                    guard !Task.isCancelled else { return }
                    try? await self.send(response, on: transport)
                }
            }
            return
        }
        if incomingRequests[request.id] != nil || queuedIncomingRequests.contains(where: { $0.id == request.id }) {
            refuse(.invalidRequest("A request with id \(request.id) is already in progress"))
            return
        }
        if hasFreeIncomingSlot {
            runIncomingRequest(request, on: transport)
            return
        }
        guard queuedIncomingRequests.count < Self.incomingRequestBacklog else {
            refuse(.internalError("Too many requests from the server"))
            return
        }
        queuedIncomingRequests.append(request)
    }

    private func startImmediateIncomingResponse(
        _ kind: ImmediateResponseKind,
        _ body: @escaping @Sendable () async -> Void
    ) {
        let count: Int
        let alreadyLogged: Bool
        switch kind {
        case .ping:
            count = pingResponses.count
            alreadyLogged = pingResponses.didLogDrop
        case .refusal:
            count = refusalResponses.count
            alreadyLogged = refusalResponses.didLogDrop
        }
        guard count < kind.limit else {
            if !alreadyLogged {
                switch kind {
                case .ping: pingResponses.didLogDrop = true
                case .refusal: refusalResponses.didLogDrop = true
                }
                logger?.warning(
                    "Dropping out-of-band server response because too many are already in flight",
                    metadata: ["kind": "\(kind.label)", "limit": "\(kind.limit)"])
            }
            return
        }
        let token = UUID()
        let task = Task {
            await Client.$incomingHandlerToken.withValue(token) {
                await body()
            }
            self.immediateIncomingResponseFinished(token, kind: kind)
        }
        switch kind {
        case .ping: pingResponses.active[token] = task
        case .refusal: refusalResponses.active[token] = task
        }
    }

    private func immediateIncomingResponseFinished(_ token: UUID, kind: ImmediateResponseKind) {
        switch kind {
        case .ping:
            pingResponses.active[token] = nil
            pingResponses.draining.remove(token)
            if pingResponses.count <= kind.limit / 2 {
                pingResponses.didLogDrop = false
            }
        case .refusal:
            refusalResponses.active[token] = nil
            refusalResponses.draining.remove(token)
            if refusalResponses.count <= kind.limit / 2 {
                refusalResponses.didLogDrop = false
            }
        }
    }

    struct PeerSnapshot: Sendable {
        let protocolVersion: String?
        let serverCapabilities: Server.Capabilities?
        let serverInfo: Implementation?
    }

    private func runIncomingRequest(_ request: Request<AnyMethod>, on transport: any Transport) {
        let token = UUID()
        let peer = PeerSnapshot(
            protocolVersion: negotiatedProtocolVersion,
            serverCapabilities: serverCapabilities,
            serverInfo: serverInfo
        )
        let task = Task {
            await Client.$incomingHandlerToken.withValue(token) {
                await self.handleIncomingRequest(request, peer: peer, on: transport)
            }
            self.incomingRequestFinished(request.id, token: token)
        }
        incomingRequests[request.id] = IncomingHandler(token: token, task: task)
    }

    /// Frees the slot of a finished handler and starts waiting requests.
    private func incomingRequestFinished(_ id: ID, token: UUID) {
        if incomingRequests[id]?.token == token {
            incomingRequests[id] = nil
        }
        drainingIncomingRequests.remove(token)
        startQueuedIncomingRequests()
    }

    /// Whether a handler may start: running and cancelled-but-running
    /// handlers count against ``Configuration/maximumConcurrentServerRequests``.
    private var hasFreeIncomingSlot: Bool {
        incomingRequests.count + drainingIncomingRequests.count
            < max(configuration.maximumConcurrentServerRequests, 1)
    }

    private func startQueuedIncomingRequests() {
        // The queue belongs to the current connection; closing it empties the queue.
        guard let connection else { return }
        while hasFreeIncomingSlot, !queuedIncomingRequests.isEmpty {
            runIncomingRequest(queuedIncomingRequests.removeFirst(), on: connection)
        }
    }

    /// Cancels the handler of a server-to-client request, or drops it while
    /// it waits. Returns `false` when there is no such request.
    private func cancelIncomingRequest(_ id: ID) -> Bool {
        if let index = queuedIncomingRequests.firstIndex(where: { $0.id == id }) {
            queuedIncomingRequests.remove(at: index)
            return true
        }
        guard let handler = incomingRequests.removeValue(forKey: id) else { return false }
        drainingIncomingRequests.insert(handler.token)
        handler.task.cancel()
        return true
    }

    func handleIncomingRequest(
        _ request: Request<AnyMethod>,
        peer: PeerSnapshot,
        on transport: any Transport
    ) async {
        guard !Task.isCancelled else { return }
        logger?.trace(
            "Processing incoming request from server",
            metadata: [
                "method": "\(LogRedaction.peerText(request.method))",
                "id": "\(LogRedaction.peerID(request.id))",
            ])

        guard let handler = methodHandlers[ExactString(request.method)] else {
            logger?.warning(
                "No handler registered for method",
                metadata: ["method": "\(LogRedaction.peerText(request.method))"])
            let error = MCPError.methodNotFound("Unknown method: \(request.method)")
            let response = AnyMethod.response(id: request.id, error: error)
            do {
                try await send(response, on: transport)
            } catch {
                logger?.error(
                    "Failed to send error response",
                    metadata: ["error": "\(LogRedaction.error(error))"])
            }
            return
        }

        do {
            let context = HandlerContext(
                origin: .request(request.id),
                method: request.method,
                protocolVersion: peer.protocolVersion,
                meta: request.meta,
                serverCapabilities: peer.serverCapabilities,
                serverInfo: peer.serverInfo
            )
            let response = try await handler(request, context: context)
            // A cancelled request is not answered.
            guard !Task.isCancelled else { return }
            try await send(response, on: transport)
        } catch {
            guard !Task.isCancelled else { return }
            let mcpError = error as? MCPError ?? MCPError.internalError(error.localizedDescription)
            let response = AnyMethod.response(id: request.id, error: mcpError)
            do {
                try await send(response, on: transport)
            } catch {
                logger?.error(
                    "Failed to send error response",
                    metadata: ["error": "\(LogRedaction.error(error))"])
            }
        }
    }

    // MARK: -

    /// Validate the server capabilities.
    /// Throws an error if the client is configured to be strict and the capability is not supported.
    private func validateServerCapability<T>(
        _ keyPath: KeyPath<Server.Capabilities, T?>,
        _ name: String
    )
        throws
    {
        try validateServerCapability(name) { $0[keyPath: keyPath] != nil }
    }

    /// Throws -32601 in strict mode when the server doesn't declare the flag `true`.
    /// An absent flag, or an absent capability, reads as `false`.
    private func requireServerFlag(_ keyPath: KeyPath<Server.Capabilities, Bool?>, _ name: String) throws {
        try validateServerCapability(name) { $0[keyPath: keyPath] == true }
    }

    /// Throws -32601 in strict mode unless `isDeclared` accepts the server's capabilities.
    private func validateServerCapability(_ name: String, _ isDeclared: (Server.Capabilities) -> Bool) throws {
        guard configuration.isStrict else { return }
        guard let capabilities = serverCapabilities else {
            throw MCPError.methodNotFound("Server capabilities not initialized")
        }
        guard isDeclared(capabilities) else {
            throw MCPError.methodNotFound("\(name) is not supported by the server")
        }
    }
}

// MARK: - Codable

extension Client.Capabilities.Sampling: Codable {
    private enum CodingKeys: String, CodingKey {
        case tools, context
    }

    public init(from decoder: Decoder) throws {
        // Any object, `{}` included, reads its sub-capabilities; a value that
        // isn't an object reads leniently as no sub-capabilities.
        if let container = try? decoder.container(keyedBy: CodingKeys.self) {
            self.tools = try container.decodeIfPresent(Tools.self, forKey: .tools)
            self.context = try container.decodeIfPresent(Context.self, forKey: .context)
        } else {
            // Not an object: no sub-capabilities.
            self.tools = nil
            self.context = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(tools, forKey: .tools)
        try container.encodeIfPresent(context, forKey: .context)
    }
}

extension Client.Capabilities.Elicitation: Codable {
    private enum CodingKeys: String, CodingKey {
        case form, url
    }

    public init(from decoder: Decoder) throws {
        // Any object, `{}` included, reads its sub-capabilities; a value that
        // isn't an object reads leniently as form-only.
        if let container = try? decoder.container(keyedBy: CodingKeys.self) {
            self.form = try container.decodeIfPresent(Form.self, forKey: .form)
            self.url = try container.decodeIfPresent(URLMode.self, forKey: .url)
            // If both are nil, default to form for backward compatibility
            if self.form == nil && self.url == nil {
                self.form = Form()
            }
        } else {
            // Not an object: form-only, as for `{}`.
            self.form = Form()
            self.url = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(form, forKey: .form)
        try container.encodeIfPresent(url, forKey: .url)
    }
}
