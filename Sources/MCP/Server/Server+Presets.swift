// MARK: - Server.Configuration Presets & Options

extension Server.Configuration: ExpressibleByArrayLiteral {
    /// Configuration that serves only the `initialize` handshake revisions
    /// (2025-11-25 and earlier).
    public static let handshake = Server.Configuration(protocolVersions: Version.handshake)

    /// A single configuration option used to construct ``Server/Configuration``
    /// from an array or array literal.
    ///
    /// Open type: new static members can appear in minor releases.
    public struct Option: Hashable, Sendable {
        fileprivate enum Storage: Hashable, Sendable {
            case isStrict(Bool)
            case protocolVersions([String])
            case cacheHints([String: CacheHint])
            case defaultCacheHint(CacheHint)
            case maximumSubscriptionStreams(Int)
            case maximumSubscriptionStreamsPerPrincipal(Int)
            case maximumSubscriptionsPerStream(Int)
            case maximumConcurrentRequests(Int?)
            case maximumQueuedRequests(Int)
        }

        fileprivate let storage: Storage

        private init(_ storage: Storage) {
            self.storage = storage
        }

        /// Enables strict initialization checking (`isStrict = true`).
        public static let strict = Option(.isStrict(true))

        /// Sets whether strict initialization checking is enabled.
        ///
        /// - Parameter isStrict: See ``Server/Configuration/isStrict``.
        /// - Returns: A configuration option setting ``Server/Configuration/isStrict``.
        public static func strict(_ isStrict: Bool) -> Option {
            Option(.isStrict(isStrict))
        }

        /// Serves only the `initialize` handshake revisions (`Version.handshake`).
        public static let handshake = Option(.protocolVersions(Version.handshake))

        /// Sets the protocol revisions the server serves, newest first.
        ///
        /// - Parameter versions: See ``Server/Configuration/protocolVersions``.
        /// - Returns: A configuration option setting ``Server/Configuration/protocolVersions``.
        public static func protocolVersions(_ versions: [String]) -> Option {
            Option(.protocolVersions(versions))
        }

        /// Merges cache hints by method name into ``Server/Configuration/cacheHints``
        /// (later entries overwrite earlier entries for the same method).
        ///
        /// - Parameter hints: Method-name-keyed cache hints to merge.
        /// - Returns: A configuration option adding `hints`.
        public static func cacheHints(_ hints: [String: CacheHint]) -> Option {
            Option(.cacheHints(hints))
        }

        /// Sets the default cache hint for cacheable methods missing from
        /// ``Server/Configuration/cacheHints``.
        ///
        /// - Parameter hint: See ``Server/Configuration/defaultCacheHint``.
        /// - Returns: A configuration option setting ``Server/Configuration/defaultCacheHint``.
        public static func defaultCacheHint(_ hint: CacheHint) -> Option {
            Option(.defaultCacheHint(hint))
        }

        /// Sets the maximum number of concurrent application requests, or `nil` for unlimited.
        ///
        /// - Parameter limit: See ``Server/Configuration/maximumConcurrentRequests``.
        /// - Returns: A configuration option setting ``Server/Configuration/maximumConcurrentRequests``.
        public static func maximumConcurrentRequests(_ limit: Int?) -> Option {
            Option(.maximumConcurrentRequests(limit))
        }

        /// Sets the maximum number of application requests waiting in FIFO order.
        /// Applies only when ``Server/Configuration/maximumConcurrentRequests`` is non-`nil`.
        ///
        /// - Parameter limit: See ``Server/Configuration/maximumQueuedRequests``.
        /// - Returns: A configuration option setting ``Server/Configuration/maximumQueuedRequests``.
        public static func maximumQueuedRequests(_ limit: Int) -> Option {
            Option(.maximumQueuedRequests(limit))
        }

        /// Sets the maximum number of open `subscriptions/listen` streams.
        ///
        /// - Parameter limit: See ``Server/Configuration/maximumSubscriptionStreams``.
        /// - Returns: A configuration option setting
        ///   ``Server/Configuration/maximumSubscriptionStreams``.
        public static func maximumSubscriptionStreams(_ limit: Int) -> Option {
            Option(.maximumSubscriptionStreams(limit))
        }

        /// Sets the maximum number of open `subscriptions/listen` streams per
        /// principal.
        ///
        /// - Parameter limit: See ``Server/Configuration/maximumSubscriptionStreamsPerPrincipal``.
        /// - Returns: A configuration option setting
        ///   ``Server/Configuration/maximumSubscriptionStreamsPerPrincipal``.
        public static func maximumSubscriptionStreamsPerPrincipal(_ limit: Int) -> Option {
            Option(.maximumSubscriptionStreamsPerPrincipal(limit))
        }

        /// Sets the maximum number of resource URIs (and separately task IDs)
        /// one `subscriptions/listen` stream may name.
        ///
        /// - Parameter limit: See ``Server/Configuration/maximumSubscriptionsPerStream``.
        /// - Returns: A configuration option setting
        ///   ``Server/Configuration/maximumSubscriptionsPerStream``.
        public static func maximumSubscriptionsPerStream(_ limit: Int) -> Option {
            Option(.maximumSubscriptionsPerStream(limit))
        }
    }

    /// Creates a server configuration starting from ``default`` and applying
    /// `options` in order (later options overwrite earlier ones for the same
    /// setting; ``Option/cacheHints(_:)`` merges by method key).
    ///
    /// - Parameter options: The configuration options to apply.
    public init(_ options: [Option]) {
        self.init()
        for option in options {
            switch option.storage {
            case .isStrict(let value):
                isStrict = value
            case .protocolVersions(let versions):
                protocolVersions = versions
            case .cacheHints(let hints):
                for (method, hint) in hints {
                    cacheHints[method] = hint
                }
            case .defaultCacheHint(let hint):
                defaultCacheHint = hint
            case .maximumSubscriptionStreams(let limit):
                maximumSubscriptionStreams = limit
            case .maximumSubscriptionStreamsPerPrincipal(let limit):
                maximumSubscriptionStreamsPerPrincipal = limit
            case .maximumSubscriptionsPerStream(let limit):
                maximumSubscriptionsPerStream = limit
            case .maximumConcurrentRequests(let limit):
                maximumConcurrentRequests = limit
            case .maximumQueuedRequests(let limit):
                maximumQueuedRequests = limit
            }
        }
    }

    /// Creates a server configuration from an array literal of options.
    ///
    /// - Parameter elements: The configuration options to apply.
    public init(arrayLiteral elements: Option...) {
        self.init(elements)
    }
}

// MARK: - Server.Capabilities Presets & Descriptors

extension Server.Capabilities.Resources {
    /// The `resources` capability with subscriptions and list-change
    /// notifications disabled.
    public static let enabled = Self()

    /// Creates the `resources` capability with the given notification flags.
    ///
    /// - Parameters:
    ///   - subscribe: Whether the server declares support for
    ///     `notifications/resources/updated` for subscribed resources.
    ///   - listChanged: Whether the server declares support for
    ///     `notifications/resources/list_changed`.
    /// - Returns: A ``Server/Capabilities/Resources`` capability with the specified flags.
    public static func enabled(
        subscribe: Bool = false,
        listChanged: Bool = false
    ) -> Self {
        Self(subscribe: subscribe, listChanged: listChanged)
    }
}

extension Server.Capabilities.Tools {
    /// The `tools` capability with list-change notifications disabled.
    public static let enabled = Self()

    /// Creates the `tools` capability with the given list-change flag.
    ///
    /// - Parameter listChanged: Whether the server declares support for
    ///   `notifications/tools/list_changed`.
    /// - Returns: A ``Server/Capabilities/Tools`` capability with the specified flag.
    public static func enabled(listChanged: Bool) -> Self {
        Self(listChanged: listChanged)
    }
}

extension Server.Capabilities.Prompts {
    /// The `prompts` capability with list-change notifications disabled.
    public static let enabled = Self()

    /// Creates the `prompts` capability with the given list-change flag.
    ///
    /// - Parameter listChanged: Whether the server declares support for
    ///   `notifications/prompts/list_changed`.
    /// - Returns: A ``Server/Capabilities/Prompts`` capability with the specified flag.
    public static func enabled(listChanged: Bool) -> Self {
        Self(listChanged: listChanged)
    }
}

extension Server.Capabilities.Logging {
    /// The `logging` capability.
    ///
    /// > Important: Logging is deprecated by the specification (SEP-2577) and can be removed
    ///   in the first revision released on or after 2027-07-28. It works on every revision
    ///   that has it. To migrate, log to stderr (stdio) or use OpenTelemetry.
    public static let enabled = Self()
}

extension Server.Capabilities.Completions {
    /// The `completions` capability.
    public static let enabled = Self()
}

extension Server.Capabilities.Tasks.List {
    /// Enables the `tasks/list` capability marker.
    public static let enabled = Self()
}

extension Server.Capabilities.Tasks.Cancel {
    /// Enables the `tasks/cancel` capability marker.
    public static let enabled = Self()
}

extension Server.Capabilities.Tasks.Requests.Tools.Call {
    /// Enables the `tools/call` task capability marker.
    public static let enabled = Self()
}

extension Server.Capabilities.Tasks.Requests.Tools {
    /// Declares that `tools/call` requests may run as tasks.
    public static let enabled = Self(call: .init())
}

extension Server.Capabilities.Tasks.Requests {
    /// Declares that `tools/call` requests may run as tasks.
    public static let toolCalls = Self(tools: .enabled)
}

extension Server.Capabilities.Tasks {
    /// Declares full 2025-11-25 task support: `tasks/list`,
    /// `tasks/cancel`, and `tools/call` as a task.
    public static let all = Self(list: .enabled, cancel: .enabled, requests: .toolCalls)

    /// Creates a `tasks` capability declaring the selected task operations.
    ///
    /// - Parameters:
    ///   - list: Whether the server serves `tasks/list`.
    ///   - cancel: Whether the server serves `tasks/cancel`.
    ///   - toolCalls: Whether `tools/call` requests may run as tasks.
    /// - Returns: A ``Server/Capabilities/Tasks`` capability enabling the selected operations.
    public static func enabled(
        list: Bool = false,
        cancel: Bool = false,
        toolCalls: Bool = false
    ) -> Self {
        Self(
            list: list ? .enabled : nil,
            cancel: cancel ? .enabled : nil,
            requests: toolCalls ? .toolCalls : nil
        )
    }
}

extension Server.Capabilities: ExpressibleByArrayLiteral {
    /// A single capability descriptor used to construct ``Server/Capabilities``
    /// from an array or array literal.
    ///
    /// Open type: new static members can appear in minor releases.
    public struct Capability: Hashable, Sendable {
        fileprivate enum Storage: Hashable, Sendable {
            case completions
            case logging
            case prompts(listChanged: Bool)
            case resources(subscribe: Bool, listChanged: Bool)
            case tools(listChanged: Bool)
            case tasks(Server.Capabilities.Tasks)
            case skills(directoryRead: Bool?)
            case `extension`(id: String, settings: Value)
            case experimental(name: String, value: Value)
        }

        fileprivate let storage: Storage

        private init(_ storage: Storage) {
            self.storage = storage
        }

        /// Declares the `completions` capability.
        public static let completions = Capability(.completions)

        /// Declares the `logging` capability.
        ///
        /// > Important: Logging is deprecated by the specification (SEP-2577) and can be removed
        ///   in the first revision released on or after 2027-07-28. It works on every revision
        ///   that has it. To migrate, log to stderr (stdio) or use OpenTelemetry.
        public static let logging = Capability(.logging)

        /// Declares the `prompts` capability with list-change notifications disabled.
        public static let prompts = Capability(.prompts(listChanged: false))

        /// Declares the `prompts` capability with the given list-change flag.
        ///
        /// - Parameter listChanged: Whether the server declares support for
        ///   `notifications/prompts/list_changed`.
        /// - Returns: A capability descriptor enabling prompts.
        public static func prompts(listChanged: Bool) -> Capability {
            Capability(.prompts(listChanged: listChanged))
        }

        /// Declares the `resources` capability with subscriptions and
        /// list-change notifications disabled.
        public static let resources = Capability(.resources(subscribe: false, listChanged: false))

        /// Declares the `resources` capability with the given notification flags.
        ///
        /// - Parameters:
        ///   - subscribe: Whether the server declares support for
        ///     `notifications/resources/updated` for subscribed resources.
        ///   - listChanged: Whether the server declares support for
        ///     `notifications/resources/list_changed`.
        /// - Returns: A capability descriptor enabling resources.
        public static func resources(
            subscribe: Bool = false,
            listChanged: Bool = false
        ) -> Capability {
            Capability(.resources(subscribe: subscribe, listChanged: listChanged))
        }

        /// Declares the `tools` capability with list-change notifications disabled.
        public static let tools = Capability(.tools(listChanged: false))

        /// Declares the `tools` capability with the given list-change flag.
        ///
        /// - Parameter listChanged: Whether the server declares support for
        ///   `notifications/tools/list_changed`.
        /// - Returns: A capability descriptor enabling tools.
        public static func tools(listChanged: Bool) -> Capability {
            Capability(.tools(listChanged: listChanged))
        }

        /// Declares full 2025-11-25 `tasks` support (`tasks/list`, `tasks/cancel`,
        /// and `tools/call` as a task).
        public static let tasks = Capability(.tasks(.all))

        /// Declares the 2025-11-25 `tasks` capability with the selected operations.
        ///
        /// - Parameters:
        ///   - list: Whether the server serves `tasks/list`.
        ///   - cancel: Whether the server serves `tasks/cancel`.
        ///   - toolCalls: Whether `tools/call` requests may run as tasks.
        /// - Returns: A capability descriptor enabling the selected task operations.
        public static func tasks(
            list: Bool = false,
            cancel: Bool = false,
            toolCalls: Bool = false
        ) -> Capability {
            Capability(.tasks(.enabled(list: list, cancel: cancel, toolCalls: toolCalls)))
        }

        /// Declares the 2025-11-25 `tasks` capability using a ``Server/Capabilities/Tasks`` value.
        ///
        /// - Parameter tasks: The task capability settings to declare.
        /// - Returns: A capability descriptor with the given task settings.
        public static func tasks(_ tasks: Server.Capabilities.Tasks) -> Capability {
            Capability(.tasks(tasks))
        }

        /// Declares the skills extension (`io.modelcontextprotocol/skills`).
        public static let skills = Capability(.skills(directoryRead: nil))

        /// Declares the skills extension (`io.modelcontextprotocol/skills`) with
        /// the given `directoryRead` setting.
        ///
        /// - Parameter directoryRead: Whether the server implements
        ///   `resources/directory/read`.
        /// - Returns: A capability descriptor enabling the skills extension.
        public static func skills(directoryRead: Bool) -> Capability {
            Capability(.skills(directoryRead: directoryRead))
        }

        /// Declares a protocol extension entry in ``Server/Capabilities/extensions`` (SEP-2133).
        ///
        /// - Parameters:
        ///   - id: The extension identifier (for example `"vendor.example/custom"`).
        ///   - settings: Extension-defined settings; defaults to an empty object.
        /// - Returns: A capability descriptor adding the extension entry.
        public static func `extension`(_ id: String, settings: Value = [:]) -> Capability {
            Capability(.extension(id: id, settings: settings))
        }

        /// Declares an experimental feature entry in ``Server/Capabilities/experimental``.
        ///
        /// - Parameters:
        ///   - name: The experimental capability key.
        ///   - value: The capability value; defaults to an empty object.
        /// - Returns: A capability descriptor adding the experimental entry.
        public static func experimental(_ name: String, value: Value = [:]) -> Capability {
            Capability(.experimental(name: name, value: value))
        }
    }

    /// Creates server capabilities from an array of capability descriptors.
    ///
    /// Repeated descriptors for the same capability merge their flags with
    /// logical OR; extension and experimental entries merge by key (later
    /// entries overwrite earlier entries with the same key).
    ///
    /// - Parameter capabilities: The capability descriptors to enable.
    public init(_ capabilities: [Capability]) {
        self.init()
        for capability in capabilities {
            switch capability.storage {
            case .completions:
                completions = .enabled
            case .logging:
                logging = .enabled
            case .prompts(let listChanged):
                prompts = Prompts(listChanged: (prompts?.listChanged ?? false) || listChanged)
            case .resources(let subscribe, let listChanged):
                resources = Resources(
                    subscribe: (resources?.subscribe ?? false) || subscribe,
                    listChanged: (resources?.listChanged ?? false) || listChanged
                )
            case .tools(let listChanged):
                tools = Tools(listChanged: (tools?.listChanged ?? false) || listChanged)
            case .tasks(let incoming):
                if var existing = tasks {
                    existing.list = existing.list ?? incoming.list
                    existing.cancel = existing.cancel ?? incoming.cancel
                    if let incomingRequests = incoming.requests {
                        if var existingRequests = existing.requests {
                            if let incomingTools = incomingRequests.tools {
                                if var existingTools = existingRequests.tools {
                                    existingTools.call = existingTools.call ?? incomingTools.call
                                    existingRequests.tools = existingTools
                                } else {
                                    existingRequests.tools = incomingTools
                                }
                            }
                            existing.requests = existingRequests
                        } else {
                            existing.requests = incomingRequests
                        }
                    }
                    tasks = existing
                } else {
                    tasks = incoming
                }
            case .skills(let directoryRead):
                let mergedDirectoryRead: Bool? =
                    (skills?.directoryRead == true || directoryRead == true)
                    ? true
                    : (directoryRead ?? skills?.directoryRead)
                skills = SkillsExtensionSettings(directoryRead: mergedDirectoryRead)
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

    /// Creates server capabilities from an array literal of capability
    /// descriptors.
    ///
    /// - Parameter elements: The capability descriptors to enable.
    public init(arrayLiteral elements: Capability...) {
        self.init(elements)
    }
}
