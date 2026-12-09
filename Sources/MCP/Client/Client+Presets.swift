// MARK: - Client.Configuration Presets & Options

extension Client.Configuration.TaskOptions {
    /// Task options with the default polling intervals and
    /// ``Augmentation/whenRequired`` augmentation.
    public static let enabled = Self()

    /// Creates task options with the default polling intervals and the
    /// given 2025-11-25 augmentation policy.
    ///
    /// - Parameter augmentation: When to request task execution for
    ///   tool calls at 2025-11-25.
    /// - Returns: Task options configured with `augmentation`.
    public static func enabled(augmentation: Augmentation) -> Self {
        Self(augmentation: augmentation)
    }
}

extension Client.Configuration.MultiRoundTripOptions {
    /// Automatic handling of input-required results enabled with the
    /// default limits (up to 10 rounds and 16 input requests per round).
    public static let enabled = Self()

    /// Automatic handling of input-required results disabled.
    public static let disabled = Self(isEnabled: false)
}

extension Client.Configuration: ExpressibleByArrayLiteral {
    /// Configuration that connects using the `initialize` handshake
    /// (2025-11-25 and earlier) without sending `server/discover`.
    public static let handshake = Client.Configuration(protocolMode: .handshake)

    /// A single configuration option used to construct ``Client/Configuration``
    /// from an array or array literal.
    ///
    /// Open type: new static members can appear in minor releases.
    public struct Option: Hashable, Sendable {
        fileprivate enum Storage: Hashable, Sendable {
            case isStrict(Bool)
            case protocolMode(Client.ProtocolMode)
            case logLevel(LogLevel?)
            case discoveryTimeout(Duration?)
            case multiRoundTrip(Client.Configuration.MultiRoundTripOptions)
            case maximumConcurrentServerRequests(Int)
            case tasks(Client.Configuration.TaskOptions?)
            case maximumContextInclusion(Sampling.ContextInclusion)
            case connectTimeout(Duration?)
            case requestTimeout(RequestTimeout?)
            case retryPolicy(RetryPolicy)
        }

        fileprivate let storage: Storage

        private init(_ storage: Storage) {
            self.storage = storage
        }

        /// Enables strict capability checking (`isStrict = true`).
        public static let strict = Option(.isStrict(true))

        /// Sets whether strict capability checking is enabled.
        ///
        /// - Parameter isStrict: See ``Client/Configuration/isStrict``.
        /// - Returns: A configuration option setting ``Client/Configuration/isStrict``.
        public static func strict(_ isStrict: Bool) -> Option {
            Option(.isStrict(isStrict))
        }

        /// Uses the `initialize` handshake (``Client/ProtocolMode/handshake``).
        public static let handshake = Option(.protocolMode(.handshake))

        /// Probes `server/discover` and falls back to `initialize`
        /// (``Client/ProtocolMode/automatic``).
        public static let automatic = Option(.protocolMode(.automatic))

        /// Uses a specific stateless protocol revision
        /// (``Client/ProtocolMode/stateless(version:)``).
        ///
        /// - Parameter version: The stateless protocol revision to send.
        /// - Returns: A configuration option pinning ``Client/Configuration/protocolMode``.
        public static func stateless(version: String) -> Option {
            Option(.protocolMode(.stateless(version: version)))
        }

        /// Enables task support with default options (``Client/Configuration/TaskOptions/enabled``).
        public static let tasks = Option(.tasks(.enabled))

        /// Enables task support with default polling intervals and the given
        /// 2025-11-25 augmentation policy.
        ///
        /// - Parameter augmentation: When to request task execution for tool calls at 2025-11-25.
        /// - Returns: A configuration option enabling tasks with `augmentation`.
        public static func tasks(_ augmentation: Client.Configuration.TaskOptions.Augmentation) -> Option {
            Option(.tasks(.enabled(augmentation: augmentation)))
        }

        /// Enables task support with custom polling intervals, augmentation policy,
        /// and requested lifetime.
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
        ///   - augmentation: When to request task execution for tool calls at
        ///     2025-11-25; defaults to ``Client/Configuration/TaskOptions/Augmentation/whenRequired``.
        ///   - requestedTimeToLive: The task lifetime to request at 2025-11-25,
        ///     or `nil` to leave it to the server.
        /// - Returns: A configuration option enabling tasks with the specified settings.
        public static func tasks(
            minimumPollInterval: Duration = .milliseconds(100),
            maximumPollInterval: Duration = .seconds(30),
            defaultPollInterval: Duration = .seconds(1),
            augmentation: Client.Configuration.TaskOptions.Augmentation = .whenRequired,
            requestedTimeToLive: Duration? = nil
        ) -> Option {
            Option(
                .tasks(
                    Client.Configuration.TaskOptions(
                        minimumPollInterval: minimumPollInterval,
                        maximumPollInterval: maximumPollInterval,
                        defaultPollInterval: defaultPollInterval,
                        augmentation: augmentation,
                        requestedTimeToLive: requestedTimeToLive
                    )))
        }

        /// Sets ``Client/Configuration/tasks`` explicitly (`nil` disables task support).
        ///
        /// - Parameter options: Task options, or `nil` to disable task support.
        /// - Returns: A configuration option setting ``Client/Configuration/tasks``.
        public static func tasks(_ options: Client.Configuration.TaskOptions?) -> Option {
            Option(.tasks(options))
        }

        /// Sets how the client answers input-required results (SEP-2322).
        ///
        /// - Parameter options: See ``Client/Configuration/multiRoundTrip``.
        /// - Returns: A configuration option setting ``Client/Configuration/multiRoundTrip``.
        public static func multiRoundTrip(_ options: Client.Configuration.MultiRoundTripOptions) -> Option {
            Option(.multiRoundTrip(options))
        }

        /// Sets the initial lowest log level requested on stateless (2026-07-28) connections.
        ///
        /// > Important: Logging is deprecated by the specification (SEP-2577) and can be removed in
        ///   the first revision released on or after 2027-07-28. It works on every revision that
        ///   has it. To migrate, log to stderr (stdio) or use OpenTelemetry.
        ///
        /// - Parameter level: The initial log level, or `nil` for none.
        /// - Returns: A configuration option setting ``Client/Configuration/logLevel``.
        public static func logLevel(_ level: LogLevel?) -> Option {
            Option(.logLevel(level))
        }

        /// Sets how long ``Client/ProtocolMode/automatic`` waits for `server/discover`
        /// before falling back to `initialize`.
        ///
        /// - Parameter timeout: The discovery timeout, or `nil` to wait indefinitely.
        /// - Returns: A configuration option setting ``Client/Configuration/discoveryTimeout``.
        public static func discoveryTimeout(_ timeout: Duration?) -> Option {
            Option(.discoveryTimeout(timeout))
        }

        /// Sets the maximum number of server-to-client request handlers run concurrently.
        ///
        /// - Parameter limit: See ``Client/Configuration/maximumConcurrentServerRequests``.
        /// - Returns: A configuration option setting
        ///   ``Client/Configuration/maximumConcurrentServerRequests``.
        public static func maximumConcurrentServerRequests(_ limit: Int) -> Option {
            Option(.maximumConcurrentServerRequests(limit))
        }

        /// Sets the highest `includeContext` level passed to a sampling handler.
        ///
        /// > Important: `thisServer` and `allServers` are deprecated by the
        ///   specification (SEP-2596).
        ///
        /// - Parameter inclusion: See ``Client/Configuration/maximumContextInclusion``.
        /// - Returns: A configuration option setting
        ///   ``Client/Configuration/maximumContextInclusion``.
        public static func maximumContextInclusion(_ inclusion: Sampling.ContextInclusion) -> Option {
            Option(.maximumContextInclusion(inclusion))
        }

        /// Sets the maximum time ``Client/connect(transport:)`` waits to establish
        /// a connection and negotiate the protocol.
        ///
        /// - Parameter duration: See ``Client/Configuration/connectTimeout``.
        /// - Returns: A configuration option setting ``Client/Configuration/connectTimeout``.
        public static func connectTimeout(_ duration: Duration?) -> Option {
            Option(.connectTimeout(duration))
        }

        /// Sets the per-request timeout for ``Client/perform(_:)`` and typed
        /// convenience methods.
        ///
        /// - Parameter timeout: See ``Client/Configuration/requestTimeout``.
        /// - Returns: A configuration option setting ``Client/Configuration/requestTimeout``.
        public static func requestTimeout(_ timeout: RequestTimeout?) -> Option {
            Option(.requestTimeout(timeout))
        }

        /// Sets the per-request timeout for ``Client/perform(_:)`` and typed
        /// convenience methods from a duration and optional progress-reset settings.
        ///
        /// - Parameters:
        ///   - duration: The timeout duration for each request attempt.
        ///   - resetsOnProgress: Whether incoming progress notifications reset the
        ///     deadline; defaults to `false`.
        ///   - maximumTotalDuration: Optional hard cap on total elapsed time when
        ///     `resetsOnProgress` is `true`; defaults to `nil`.
        /// - Returns: A configuration option setting ``Client/Configuration/requestTimeout``.
        public static func requestTimeout(
            _ duration: Duration,
            resetsOnProgress: Bool = false,
            maximumTotalDuration: Duration? = nil
        ) -> Option {
            Option(
                .requestTimeout(
                    RequestTimeout(
                        duration,
                        resetsOnProgress: resetsOnProgress,
                        maximumTotalDuration: maximumTotalDuration
                    )))
        }

        /// Sets the automatic retry policy for ``Client/perform(_:)`` and typed
        /// convenience methods.
        ///
        /// - Parameter policy: See ``Client/Configuration/retryPolicy``.
        /// - Returns: A configuration option setting ``Client/Configuration/retryPolicy``.
        public static func retryPolicy(_ policy: RetryPolicy) -> Option {
            Option(.retryPolicy(policy))
        }
    }

    /// Creates a client configuration starting from ``default`` and applying
    /// `options` in order (later options overwrite earlier ones for the same setting).
    ///
    /// - Parameter options: The configuration options to apply.
    public init(_ options: [Option]) {
        self.init()
        for option in options {
            switch option.storage {
            case .isStrict(let value):
                isStrict = value
            case .protocolMode(let mode):
                protocolMode = mode
            case .logLevel(let level):
                logLevel = level
            case .discoveryTimeout(let timeout):
                discoveryTimeout = timeout
            case .multiRoundTrip(let multiRoundTripOptions):
                multiRoundTrip = multiRoundTripOptions
            case .maximumConcurrentServerRequests(let limit):
                maximumConcurrentServerRequests = limit
            case .tasks(let taskOptions):
                tasks = taskOptions
            case .maximumContextInclusion(let inclusion):
                maximumContextInclusion = inclusion
            case .connectTimeout(let duration):
                connectTimeout = duration
            case .requestTimeout(let timeout):
                requestTimeout = timeout
            case .retryPolicy(let policy):
                retryPolicy = policy
            }
        }
    }

    /// Creates a client configuration from an array literal of options.
    ///
    /// - Parameter elements: The configuration options to apply.
    public init(arrayLiteral elements: Option...) {
        self.init(elements)
    }
}

// MARK: - Client.Capabilities Presets & Descriptors

extension Client.Capabilities.Roots {
    /// The `roots` capability with list-change notifications disabled.
    ///
    /// > Important: Roots is deprecated by the specification (SEP-2577) and can be removed in
    ///   the first revision released on or after 2027-07-28. It works on every revision that
    ///   has it. To migrate, pass directories or files in tool arguments, resource URIs or
    ///   server configuration.
    public static let enabled = Self()

    /// Creates the `roots` capability with the given list-change flag.
    ///
    /// > Important: Roots is deprecated by the specification (SEP-2577) and can be removed in
    ///   the first revision released on or after 2027-07-28. It works on every revision that
    ///   has it. To migrate, pass directories or files in tool arguments, resource URIs or
    ///   server configuration.
    ///
    /// - Parameter listChanged: Whether the client declares support for
    ///   `notifications/roots/list_changed`.
    /// - Returns: A ``Client/Capabilities/Roots`` capability with the specified flag.
    public static func enabled(listChanged: Bool) -> Self {
        Self(listChanged: listChanged)
    }
}

extension Client.Capabilities.Sampling.Tools {
    /// Enables tools in sampling.
    public static let enabled = Self()
}

extension Client.Capabilities.Sampling.Context {
    /// Enables context inclusion in sampling.
    public static let enabled = Self()
}

extension Client.Capabilities.Sampling {
    /// The `sampling` capability without tools or context sub-capabilities.
    ///
    /// > Important: Sampling is deprecated by the specification (SEP-2577) and can be removed
    ///   in the first revision released on or after 2027-07-28. It works on every revision
    ///   that has it. To migrate, call the API of an LLM provider from the server.
    public static let enabled = Self()

    /// Creates the `sampling` capability with the selected sub-capabilities.
    ///
    /// > Important: Sampling is deprecated by the specification (SEP-2577) and can be removed
    ///   in the first revision released on or after 2027-07-28. It works on every revision
    ///   that has it. To migrate, call the API of an LLM provider from the server.
    ///
    /// - Parameters:
    ///   - tools: Whether the client supports tools in sampling.
    ///   - context: Whether the client supports context inclusion in sampling.
    /// - Returns: A ``Client/Capabilities/Sampling`` capability with the selected sub-capabilities.
    public static func enabled(tools: Bool = false, context: Bool = false) -> Self {
        Self(tools: tools ? .enabled : nil, context: context ? .enabled : nil)
    }
}

extension Client.Capabilities.Elicitation.Form {
    /// Enables form-based elicitation.
    public static let enabled = Self()
}

extension Client.Capabilities.Elicitation.URLMode {
    /// Enables URL-based elicitation.
    public static let enabled = Self()
}

extension Client.Capabilities.Elicitation {
    /// The `elicitation` capability with form-based elicitation enabled
    /// (matching ``init(form:url:)`` defaults).
    public static let enabled = Self()

    /// The `elicitation` capability with both form-based and URL-based
    /// elicitation enabled.
    public static let all = Self(form: .enabled, url: .enabled)

    /// Creates an `elicitation` capability declaring the selected modes.
    ///
    /// - Parameters:
    ///   - form: Whether the client supports form-based elicitation.
    ///   - url: Whether the client supports URL-based elicitation.
    /// - Returns: An ``Client/Capabilities/Elicitation`` capability with the selected modes.
    public static func enabled(form: Bool = false, url: Bool = false) -> Self {
        Self(form: form ? .enabled : nil, url: url ? .enabled : nil)
    }
}

extension Client.Capabilities: ExpressibleByArrayLiteral {
    /// A single capability descriptor used to construct ``Client/Capabilities``
    /// from an array or array literal.
    ///
    /// Open type: new static members can appear in minor releases.
    public struct Capability: Hashable, Sendable {
        fileprivate enum Storage: Hashable, Sendable {
            case roots(listChanged: Bool)
            case sampling(tools: Bool, context: Bool)
            case elicitation(form: Bool, url: Bool)
            case ui(mimeTypes: [String])
            case `extension`(id: String, settings: Value)
            case experimental(name: String, value: Value)
        }

        fileprivate let storage: Storage

        private init(_ storage: Storage) {
            self.storage = storage
        }

        /// Declares the `roots` capability with list-change notifications disabled.
        ///
        /// > Important: Roots is deprecated by the specification (SEP-2577) and can be removed in
        ///   the first revision released on or after 2027-07-28. It works on every revision that
        ///   has it. To migrate, pass directories or files in tool arguments, resource URIs or
        ///   server configuration.
        public static let roots = Capability(.roots(listChanged: false))

        /// Declares the `roots` capability with the given list-change flag.
        ///
        /// > Important: Roots is deprecated by the specification (SEP-2577) and can be removed in
        ///   the first revision released on or after 2027-07-28. It works on every revision that
        ///   has it. To migrate, pass directories or files in tool arguments, resource URIs or
        ///   server configuration.
        ///
        /// - Parameter listChanged: Whether the client declares support for
        ///   `notifications/roots/list_changed`.
        /// - Returns: A capability descriptor enabling roots.
        public static func roots(listChanged: Bool) -> Capability {
            Capability(.roots(listChanged: listChanged))
        }

        /// Declares the `sampling` capability without tools or context sub-capabilities.
        ///
        /// > Important: Sampling is deprecated by the specification (SEP-2577) and can be removed
        ///   in the first revision released on or after 2027-07-28. It works on every revision
        ///   that has it. To migrate, call the API of an LLM provider from the server.
        public static let sampling = Capability(.sampling(tools: false, context: false))

        /// Declares the `sampling` capability with the selected sub-capabilities.
        ///
        /// > Important: Sampling is deprecated by the specification (SEP-2577) and can be removed
        ///   in the first revision released on or after 2027-07-28. It works on every revision
        ///   that has it. To migrate, call the API of an LLM provider from the server.
        ///
        /// - Parameters:
        ///   - tools: Whether the client supports tools in sampling.
        ///   - context: Whether the client supports context inclusion in sampling.
        /// - Returns: A capability descriptor enabling sampling.
        public static func sampling(tools: Bool = false, context: Bool = false) -> Capability {
            Capability(.sampling(tools: tools, context: context))
        }

        /// Declares the `elicitation` capability with form-based elicitation enabled
        /// (matching ``Client/Capabilities/Elicitation/init(form:url:)`` defaults).
        public static let elicitation = Capability(.elicitation(form: true, url: false))

        /// Declares the `elicitation` capability with the selected modes.
        ///
        /// - Parameters:
        ///   - form: Whether the client supports form-based elicitation.
        ///   - url: Whether the client supports URL-based elicitation.
        /// - Returns: A capability descriptor enabling elicitation.
        public static func elicitation(form: Bool = false, url: Bool = false) -> Capability {
            Capability(.elicitation(form: form, url: url))
        }

        /// Declares the MCP Apps extension (`io.modelcontextprotocol/ui`) for
        /// standard HTML views (``UIResource/mimeType``).
        public static let ui = Capability(.ui(mimeTypes: [UIResource.mimeType]))

        /// Declares the MCP Apps extension (`io.modelcontextprotocol/ui`) with
        /// the given view MIME types.
        ///
        /// - Parameter mimeTypes: The content types of views the host renders.
        /// - Returns: A capability descriptor enabling the MCP Apps extension.
        public static func ui(mimeTypes: [String]) -> Capability {
            Capability(.ui(mimeTypes: mimeTypes))
        }

        /// Declares a protocol extension entry in ``Client/Capabilities/extensions`` (SEP-2133).
        ///
        /// - Parameters:
        ///   - id: The extension identifier (for example `"vendor.example/custom"`).
        ///   - settings: Extension-defined settings; defaults to an empty object.
        /// - Returns: A capability descriptor adding the extension entry.
        public static func `extension`(_ id: String, settings: Value = [:]) -> Capability {
            Capability(.extension(id: id, settings: settings))
        }

        /// Declares an experimental feature entry in ``Client/Capabilities/experimental``.
        ///
        /// - Parameters:
        ///   - name: The experimental capability key.
        ///   - value: The capability value; defaults to an empty object.
        /// - Returns: A capability descriptor adding the experimental entry.
        public static func experimental(_ name: String, value: Value = [:]) -> Capability {
            Capability(.experimental(name: name, value: value))
        }
    }

    /// Creates client capabilities from an array of capability descriptors.
    ///
    /// Repeated descriptors for the same capability merge their flags and
    /// sub-capabilities with logical OR; UI MIME types deduplicate in order;
    /// extension and experimental entries merge by key (later entries overwrite
    /// earlier entries with the same key).
    ///
    /// - Parameter capabilities: The capability descriptors to enable.
    public init(_ capabilities: [Capability]) {
        self.init()
        for capability in capabilities {
            switch capability.storage {
            case .roots(let listChanged):
                roots = Roots(listChanged: (roots?.listChanged ?? false) || listChanged)
            case .sampling(let tools, let context):
                sampling = Sampling(
                    tools: (sampling?.tools != nil || tools) ? .enabled : nil,
                    context: (sampling?.context != nil || context) ? .enabled : nil
                )
            case .elicitation(let form, let url):
                elicitation = Elicitation(
                    form: (elicitation?.form != nil || form) ? .enabled : nil,
                    url: (elicitation?.url != nil || url) ? .enabled : nil
                )
            case .ui(let mimeTypes):
                var merged = ui?.mimeTypes ?? []
                for mimeType in mimeTypes where !merged.contains(mimeType) {
                    merged.append(mimeType)
                }
                ui = UIExtensionSettings(mimeTypes: merged)
            case .extension(let id, let settings):
                var updated = extensions ?? [:]
                updated[id] = settings
                extensions = updated
            case .experimental(let name, let value):
                var updated = experimental ?? [:]
                updated[name] = value
                experimental = updated
            }
        }
    }

    /// Creates client capabilities from an array literal of capability
    /// descriptors.
    ///
    /// - Parameter elements: The capability descriptors to enable.
    public init(arrayLiteral elements: Capability...) {
        self.init(elements)
    }
}
