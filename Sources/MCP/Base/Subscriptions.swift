import Foundation

/// The notification types a client opts in to on a `subscriptions/listen`
/// stream (2026-07-28, SEP-2575). Each type is opt-in.
public struct SubscriptionFilter: Hashable, Codable, Sendable, ExpressibleByArrayLiteral {
    /// A single notification subscription descriptor used to construct a
    /// ``SubscriptionFilter`` from an array or array literal.
    ///
    /// Open type: new static members can appear in minor releases.
    public struct Entry: Hashable, Sendable {
        fileprivate enum Storage: Hashable, Sendable {
            case toolsListChanged
            case promptsListChanged
            case resourcesListChanged
            case resources([String])
            case tasks([String])
        }

        fileprivate let storage: Storage

        private init(_ storage: Storage) {
            self.storage = storage
        }

        /// Subscribe to `notifications/tools/list_changed`.
        public static let toolsListChanged = Entry(.toolsListChanged)
        /// Subscribe to `notifications/prompts/list_changed`.
        public static let promptsListChanged = Entry(.promptsListChanged)
        /// Subscribe to `notifications/resources/list_changed`.
        public static let resourcesListChanged = Entry(.resourcesListChanged)

        /// Subscribe to `notifications/resources/updated` for the given resource URIs.
        ///
        /// - Parameter uris: The resource URIs to watch for updates.
        /// - Returns: A filter entry watching `uris`.
        public static func resources(_ uris: [String]) -> Entry {
            Entry(.resources(uris))
        }

        /// Subscribe to `notifications/tasks` for the given task identifiers
        /// (the tasks extension, SEP-2663).
        ///
        /// - Parameter ids: The task identifiers to watch for updates.
        /// - Returns: A filter entry watching `ids`.
        public static func tasks(_ ids: [String]) -> Entry {
            Entry(.tasks(ids))
        }
    }

    /// A filter subscribed to all three list-change notifications: tools,
    /// prompts, and resources.
    public static let allListChanges = SubscriptionFilter(
        toolsListChanged: true,
        promptsListChanged: true,
        resourcesListChanged: true
    )

    /// Receive `notifications/tools/list_changed`.
    public var toolsListChanged: Bool
    /// Receive `notifications/prompts/list_changed`.
    public var promptsListChanged: Bool
    /// Receive `notifications/resources/list_changed`.
    public var resourcesListChanged: Bool
    /// Receive `notifications/resources/updated` for these resource URIs.
    public var resourceSubscriptions: [String]?
    /// Receive `notifications/tasks` for these tasks (the tasks extension,
    /// SEP-2663).
    public var taskIDs: [String]?

    /// Creates an empty filter with no notifications requested.
    public init() {
        self.toolsListChanged = false
        self.promptsListChanged = false
        self.resourcesListChanged = false
        self.resourceSubscriptions = nil
        self.taskIDs = nil
    }

    /// Creates a filter. Flags default to `false`, and a `nil` list is not requested.
    ///
    /// - Parameters:
    ///   - toolsListChanged: See ``toolsListChanged``.
    ///   - promptsListChanged: See ``promptsListChanged``.
    ///   - resourcesListChanged: See ``resourcesListChanged``.
    ///   - resourceSubscriptions: See ``resourceSubscriptions``.
    ///   - taskIDs: See ``taskIDs``.
    public init(
        toolsListChanged: Bool = false,
        promptsListChanged: Bool = false,
        resourcesListChanged: Bool = false,
        resourceSubscriptions: [String]? = nil,
        taskIDs: [String]? = nil
    ) {
        self.toolsListChanged = toolsListChanged
        self.promptsListChanged = promptsListChanged
        self.resourcesListChanged = resourcesListChanged
        self.resourceSubscriptions = resourceSubscriptions
        self.taskIDs = taskIDs
    }

    /// Creates a filter from an array of subscription entries.
    ///
    /// Repeated list-change flags merge with logical OR; repeated resource or
    /// task entries append in order.
    ///
    /// - Parameter entries: The subscription entries to include.
    public init(_ entries: [Entry]) {
        self.init()
        for entry in entries {
            switch entry.storage {
            case .toolsListChanged:
                toolsListChanged = true
            case .promptsListChanged:
                promptsListChanged = true
            case .resourcesListChanged:
                resourcesListChanged = true
            case .resources(let uris):
                if resourceSubscriptions == nil {
                    resourceSubscriptions = uris
                } else {
                    resourceSubscriptions?.append(contentsOf: uris)
                }
            case .tasks(let ids):
                if taskIDs == nil {
                    taskIDs = ids
                } else {
                    taskIDs?.append(contentsOf: ids)
                }
            }
        }
    }

    /// Creates a filter from an array literal of subscription entries.
    ///
    /// - Parameter elements: The subscription entries to include.
    public init(arrayLiteral elements: Entry...) {
        self.init(elements)
    }

    private enum CodingKeys: String, CodingKey {
        case toolsListChanged, promptsListChanged, resourcesListChanged, resourceSubscriptions
        case taskIDs = "taskIds"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        toolsListChanged = try container.decodeFlag(forKey: .toolsListChanged)
        promptsListChanged = try container.decodeFlag(forKey: .promptsListChanged)
        resourcesListChanged = try container.decodeFlag(forKey: .resourcesListChanged)
        resourceSubscriptions = try container.decodeIfPresent([String].self, forKey: .resourceSubscriptions)
        taskIDs = try container.decodeIfPresent([String].self, forKey: .taskIDs)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeFlag(toolsListChanged, forKey: .toolsListChanged)
        try container.encodeFlag(promptsListChanged, forKey: .promptsListChanged)
        try container.encodeFlag(resourcesListChanged, forKey: .resourcesListChanged)
        try container.encodeIfPresent(resourceSubscriptions, forKey: .resourceSubscriptions)
        try container.encodeIfPresent(taskIDs, forKey: .taskIDs)
    }

    /// Whether the two filters ask for the same flags and the exact same URI
    /// and task ID spellings (by Unicode scalars).
    func isExactly(_ other: SubscriptionFilter) -> Bool {
        toolsListChanged == other.toolsListChanged
            && promptsListChanged == other.promptsListChanged
            && resourcesListChanged == other.resourcesListChanged
            && resourceSubscriptions?.map(ExactString.init) == other.resourceSubscriptions?.map(ExactString.init)
            && taskIDs?.map(ExactString.init) == other.taskIDs?.map(ExactString.init)
    }
}

/// Opens a stream for notifications that do not belong to a request
/// (2026-07-28, SEP-2575). It replaces the standalone GET stream and
/// `resources/subscribe`.
///
/// The first message on the stream is
/// ``SubscriptionsAcknowledgedNotification``. Every message on the stream
/// carries `_meta["io.modelcontextprotocol/subscriptionId"]`, the JSON-RPC id
/// of the listen request. The result is sent only when the server ends the
/// stream gracefully.
public enum OpenSubscriptionStream: Method {
    public static let name = "subscriptions/listen"

    /// The parameters of `subscriptions/listen`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The notification types to receive.
        public var notifications: SubscriptionFilter

        /// Creates listen parameters for the given filter.
        ///
        /// - Parameter notifications: See ``notifications``.
        public init(notifications: SubscriptionFilter) {
            self.notifications = notifications
        }
    }

    /// The result of `subscriptions/listen`.
    public struct Result: Hashable, Codable, Sendable {
        /// Carries `io.modelcontextprotocol/subscriptionId`.
        public var meta: Metadata?

        /// Creates a listen result.
        ///
        /// - Parameter meta: See ``meta``.
        public init(meta: Metadata? = nil) {
            self.meta = meta
        }

        private enum CodingKeys: String, CodingKey {
            case meta = "_meta"
        }
    }
}

/// The first message on a `subscriptions/listen` stream: the notification
/// types the server will send. Types the server does not support are omitted.
public enum SubscriptionsAcknowledgedNotification: Notification {
    public static let name = "notifications/subscriptions/acknowledged"

    /// The parameters of `notifications/subscriptions/acknowledged`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The honored subset of the requested filter.
        public var notifications: SubscriptionFilter

        /// Creates acknowledgement parameters for the honored filter.
        ///
        /// - Parameter notifications: See ``notifications``.
        public init(notifications: SubscriptionFilter) {
            self.notifications = notifications
        }
    }
}

extension Metadata {
    /// `io.modelcontextprotocol/subscriptionId`: the `subscriptions/listen`
    /// request a message belongs to.
    public var subscriptionID: ID? {
        get {
            switch fields[MetaKey.subscriptionID] {
            case .string(let string): return .string(string)
            case .int(let int): return .number(int)
            default: return nil
            }
        }
        set {
            switch newValue {
            case .string(let string): fields[MetaKey.subscriptionID] = .string(string)
            case .number(let int): fields[MetaKey.subscriptionID] = .int(int)
            case nil: fields[MetaKey.subscriptionID] = nil
            }
        }
    }
}

/// A change delivered on `subscriptions/listen` streams.
enum SubscriptionEvent: Hashable, Sendable {
    case toolsListChanged(meta: Metadata? = nil)
    case promptsListChanged(meta: Metadata? = nil)
    case resourcesListChanged(meta: Metadata? = nil)
    case resourceUpdated(uri: String, meta: Metadata? = nil)
    /// A task changed; `snapshot` is the task as `tasks/get` returns it.
    case task(id: String, snapshot: Value)

    /// Client-request-only `_meta` keys that must not be broadcast onto
    /// `subscriptions/listen` streams.
    private static let strippedBroadcastMetaKeys: [String] = [
        "progressToken",
        MetaKey.protocolVersion,
        MetaKey.clientCapabilities,
        MetaKey.clientInfo,
        MetaKey.logLevel,
    ]

    /// Extracts notification metadata, merging any `_meta` encoded by custom
    /// `Parameters` over `notification.meta` (matching `mergingMeta` precedence).
    private static func combinedMeta<N: Notification>(
        from notification: Message<N>,
        encodedParams: Value? = nil
    ) -> Metadata? {
        guard N.Parameters.self != Empty.self,
            !(notification.params is ResourceUpdatedNotification.Parameters)
        else {
            return notification.meta
        }
        let rawParams = encodedParams ?? (try? Value(encoding: notification.params))
        guard let own = rawParams?.objectValue?["_meta"]?.objectValue else {
            return notification.meta
        }
        var merged = notification.meta?.fields ?? [:]
        merged.merge(own) { _, own in own }
        return Metadata(fields: merged)
    }

    /// The event a notification announces, if it belongs on listen streams.
    /// Only a resource-updated notification's parameters are read.
    init?<N: Notification>(_ notification: Message<N>) {
        switch notification.method {
        case ToolListChangedNotification.name:
            self = .toolsListChanged(meta: Self.combinedMeta(from: notification))
        case PromptListChangedNotification.name:
            self = .promptsListChanged(meta: Self.combinedMeta(from: notification))
        case ResourceListChangedNotification.name:
            self = .resourcesListChanged(meta: Self.combinedMeta(from: notification))
        case ResourceUpdatedNotification.name:
            let encoded: Value?
            let uri: String?
            if let typed = notification.params as? ResourceUpdatedNotification.Parameters {
                encoded = nil
                uri = typed.uri
            } else {
                encoded = try? Value(encoding: notification.params)
                uri = encoded?.objectValue?["uri"]?.stringValue
            }
            guard let uri else { return nil }
            self = .resourceUpdated(
                uri: uri,
                meta: Self.combinedMeta(from: notification, encodedParams: encoded)
            )
        default: return nil
        }
    }

    /// Whether a stream with `filter` receives this event. Resource URIs and
    /// task ids match by the same code points.
    func matches(_ filter: SubscriptionFilter) -> Bool {
        switch self {
        case .toolsListChanged: return filter.toolsListChanged
        case .promptsListChanged: return filter.promptsListChanged
        case .resourcesListChanged: return filter.resourcesListChanged
        case .resourceUpdated(let uri, _): return filter.resourceSubscriptions?.contains { $0.isExactly(uri) } == true
        case .task(let id, _): return filter.taskIDs?.contains { $0.isExactly(id) } == true
        }
    }

    /// Whether a stream with `filter`, whose resource URIs are `resources`
    /// and task ids `tasks`, receives this event.
    func matches(
        _ filter: SubscriptionFilter, resources: Set<ExactString>, tasks: Set<ExactString> = []
    ) -> Bool {
        switch self {
        case .resourceUpdated(let uri, _): return resources.contains(ExactString(uri))
        case .task(let id, _): return tasks.contains(ExactString(id))
        default: return matches(filter)
        }
    }

    /// The notification for this event on the stream `subscriptionID`.
    func message(subscriptionID: ID) -> Message<AnyNotification> {
        func mergedMeta(_ carried: Metadata?) -> Metadata {
            var result = carried ?? Metadata()
            for key in Self.strippedBroadcastMetaKeys {
                result.fields.removeValue(forKey: key)
            }
            // Always stamp the stream's own subscription ID last so callers cannot override it.
            result.subscriptionID = subscriptionID
            return result
        }
        switch self {
        case .toolsListChanged(let carried):
            return Message(method: ToolListChangedNotification.name, params: [:], meta: mergedMeta(carried))
        case .promptsListChanged(let carried):
            return Message(method: PromptListChangedNotification.name, params: [:], meta: mergedMeta(carried))
        case .resourcesListChanged(let carried):
            return Message(method: ResourceListChangedNotification.name, params: [:], meta: mergedMeta(carried))
        case .resourceUpdated(let uri, let carried):
            return Message(
                method: ResourceUpdatedNotification.name,
                params: ["uri": .string(uri)],
                meta: mergedMeta(carried))
        case .task(_, let snapshot):
            if case .object(var fields) = snapshot {
                let carried = fields.removeValue(forKey: "_meta")?.objectValue.map { Metadata(fields: $0) }
                return Message(
                    method: TaskUpdatedNotification.name,
                    params: .object(fields),
                    meta: mergedMeta(carried))
            }
            return Message(method: TaskUpdatedNotification.name, params: snapshot, meta: mergedMeta(nil))
        }
    }
}
