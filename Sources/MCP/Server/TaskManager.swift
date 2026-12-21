import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// MARK: - Storage

/// A task as the server keeps it, independent of the protocol version that
/// reads it.
///
/// A tool that reports an error (`isError`) completes its task here; the
/// SDK reports such a task as failed to 2025-11-25 clients.
public struct TaskRecord: Hashable, Codable, Sendable {
    /// The task's identifier.
    public let id: String
    /// The principal that created the task, from ``TaskManager``'s
    /// `principal`; only that principal can read it.
    public let owner: String?
    /// The protocol version of the request that created the task. The task
    /// is read only at a version of the same generation.
    public let protocolVersion: String
    /// The method of the request the task runs, for example `tools/call`.
    public let method: String
    /// The task's state.
    public var status: TaskStatus
    /// A human-readable description of the state.
    public var statusMessage: String?
    /// When the task was created.
    public let createdAt: Date
    /// When the task last changed.
    public var lastUpdatedAt: Date
    /// How long the task is kept after it was created; `nil` for no limit.
    public var timeToLive: Duration?
    /// How long clients should wait between polls.
    public var pollInterval: Duration?
    /// The input requests the task waits for, keyed by the names sent to the
    /// client.
    public var inputRequests: [String: InputRequest]
    /// The result of the request once the task completed.
    public var result: Value?
    /// The error the request failed with once the task failed.
    public var error: MCPError?

    // The keys of the stored form: a store may hold records written by an
    // earlier release, so these raw values do not change when a property is
    // renamed.
    private enum CodingKeys: String, CodingKey {
        case id, owner, protocolVersion, method, status, statusMessage, createdAt, lastUpdatedAt
        case timeToLive = "ttlMs"
        case pollInterval = "pollIntervalMs"
        case inputRequests, result, error
    }

    /// Creates a task record.
    ///
    /// - Parameters:
    ///   - id: See ``id``.
    ///   - protocolVersion: See ``protocolVersion``.
    ///   - method: See ``method``.
    ///   - createdAt: See ``createdAt``.
    ///   - owner: See ``owner``.
    ///   - timeToLive: See ``timeToLive``.
    ///   - pollInterval: See ``pollInterval``.
    ///   - status: See ``status``.
    ///   - statusMessage: See ``statusMessage``.
    ///   - lastUpdatedAt: See ``lastUpdatedAt``. Defaults to `createdAt`.
    ///   - inputRequests: See ``inputRequests``.
    ///   - result: See ``result``.
    ///   - error: See ``error``.
    public init(
        id: String,
        protocolVersion: String,
        method: String,
        createdAt: Date,
        owner: String? = nil,
        timeToLive: Duration? = nil,
        pollInterval: Duration? = nil,
        status: TaskStatus = .working,
        statusMessage: String? = nil,
        lastUpdatedAt: Date? = nil,
        inputRequests: [String: InputRequest] = [:],
        result: Value? = nil,
        error: MCPError? = nil
    ) {
        self.id = id
        self.owner = owner
        self.protocolVersion = protocolVersion
        self.method = method
        self.createdAt = createdAt
        self.timeToLive = timeToLive
        self.pollInterval = pollInterval
        self.status = status
        self.statusMessage = statusMessage
        self.lastUpdatedAt = lastUpdatedAt ?? createdAt
        self.inputRequests = inputRequests
        self.result = result
        self.error = error
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        owner = try container.decodeIfPresent(String.self, forKey: .owner)
        protocolVersion = try container.decode(String.self, forKey: .protocolVersion)
        method = try container.decode(String.self, forKey: .method)
        status = try container.decode(TaskStatus.self, forKey: .status)
        statusMessage = try container.decodeIfPresent(String.self, forKey: .statusMessage)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        lastUpdatedAt = try container.decode(Date.self, forKey: .lastUpdatedAt)
        timeToLive = container.decodeDuration(forKey: .timeToLive)
        pollInterval = container.decodeDuration(forKey: .pollInterval)
        inputRequests = try container.decode([String: InputRequest].self, forKey: .inputRequests)
        result = try container.decodeIfPresent(Value.self, forKey: .result)
        error = try container.decodeIfPresent(MCPError.self, forKey: .error)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(owner, forKey: .owner)
        try container.encode(protocolVersion, forKey: .protocolVersion)
        try container.encode(method, forKey: .method)
        try container.encode(status, forKey: .status)
        try container.encodeIfPresent(statusMessage, forKey: .statusMessage)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(lastUpdatedAt, forKey: .lastUpdatedAt)
        try container.encodeMilliseconds(timeToLive, forKey: .timeToLive)
        try container.encodeMilliseconds(pollInterval, forKey: .pollInterval)
        try container.encode(inputRequests, forKey: .inputRequests)
        try container.encodeIfPresent(result, forKey: .result)
        try container.encodeIfPresent(error, forKey: .error)
    }

    /// When the task may be deleted; `nil` for no limit.
    public var expiresAt: Date? {
        timeToLive.map { createdAt.addingTimeInterval(Double($0.wholeMilliseconds) / 1000) }
    }

    /// Returns whether the task's lifetime has ended at `date`.
    ///
    /// - Parameter date: The point in time to check against ``expiresAt``.
    /// - Returns: `true` if ``expiresAt`` is at or before `date`; otherwise `false`.
    public func isExpired(at date: Date) -> Bool {
        expiresAt.map { $0 <= date } ?? false
    }

    /// The generation the task was created with.
    var generation: TaskGeneration {
        Version.profile(for: protocolVersion).taskGeneration ?? .v2
    }

    /// Whether the outcome is a tool result that reports an error.
    var isToolError: Bool {
        result?.objectValue?["isError"] == .bool(true)
    }

    /// Whether this record has the same fields as `other`, treating two `NaN`
    /// dates as equal so `waitForChange` does not see an unchanged corrupt
    /// record as having changed on every poll.
    func isUnchanged(from other: TaskRecord) -> Bool {
        func sameDate(_ lhs: Date, _ rhs: Date) -> Bool {
            lhs == rhs || (lhs.timeIntervalSinceReferenceDate.isNaN && rhs.timeIntervalSinceReferenceDate.isNaN)
        }
        return id.isExactly(other.id)
            && owner.map(ExactString.init) == other.owner.map(ExactString.init)
            && protocolVersion == other.protocolVersion
            && method == other.method
            && status == other.status
            && statusMessage == other.statusMessage
            && sameDate(createdAt, other.createdAt)
            && sameDate(lastUpdatedAt, other.lastUpdatedAt)
            && timeToLive == other.timeToLive
            && pollInterval == other.pollInterval
            && inputRequests == other.inputRequests
            && result == other.result
            && error == other.error
    }

    /// The task as its generation reports it. `detailed` adds the outcome
    /// or the outstanding input (2026-07-28, `tasks/get`).
    func snapshot(detailed: Bool) -> TaskSnapshot {
        var snapshot = TaskSnapshot(
            taskID: id,
            status: status,
            createdAt: createdAt,
            statusMessage: statusMessage,
            lastUpdatedAt: lastUpdatedAt,
            timeToLive: timeToLive,
            pollInterval: pollInterval)
        switch generation {
        case .v1:
            if status == .completed, isToolError { snapshot.status = .failed }
            return snapshot.shaped(as: .v1)
        case .v2:
            guard detailed else { return snapshot }
            switch status {
            case .inputRequired where !inputRequests.isEmpty:
                snapshot.inputRequests = inputRequests
            case .completed:
                snapshot.result = result.map(Self.completeResult)
            case .failed:
                snapshot.error = error ?? .internalError("The task failed")
            default:
                break
            }
            return snapshot
        }
    }

    /// An inlined result, with the `resultType` every 2026-07-28 result carries.
    private static func completeResult(_ result: Value) -> Value {
        guard case .object(var object) = result else { return result }
        if object[ResultKeys.resultType] == nil {
            object[ResultKeys.resultType] = .string(ResultType.complete.rawValue)
        }
        return .object(object)
    }
}

/// Where a ``TaskManager`` keeps its tasks.
///
/// The SDK keeps the work and the waiting for input in memory; a store
/// makes the tasks themselves outlive the process or be shared. After a
/// restart, a task the store reports as working has no work behind it: mark
/// such tasks failed when the store loads.
public protocol TaskStore: Sendable {
    /// Adds a new task before it is reported to the client.
    ///
    /// - Parameter record: The task record to insert.
    /// - Throws: An error if the record cannot be stored.
    func insert(_ record: TaskRecord) async throws
    /// Returns the task with `id`, or `nil` when no matching task exists.
    ///
    /// - Parameter id: The identifier of the task to fetch.
    /// - Returns: The stored ``TaskRecord``, or `nil` if not found.
    /// - Throws: An error if reading from the store fails.
    func record(id: String) async throws -> TaskRecord?
    /// Replaces the stored task with the same identifier.
    ///
    /// A task that is not stored, such as one removed or expired, must not be
    /// added back: the manager may write a task's last change after it expired.
    ///
    /// - Parameter record: The updated task record to store.
    /// - Throws: An error if writing to the store fails.
    func update(_ record: TaskRecord) async throws
    /// Removes the task with `id`.
    ///
    /// - Parameter id: The identifier of the task to remove.
    /// - Throws: An error if removing the task fails.
    func remove(id: String) async throws
    /// Returns the tasks of `owner`, oldest first, for `tasks/list`.
    ///
    /// - Parameter owner: The principal that owns the tasks, or `nil` for unowned tasks.
    /// - Returns: All matching task records ordered oldest first.
    /// - Throws: An error if reading from the store fails.
    func records(owner: String?) async throws -> [TaskRecord]
    /// Returns up to `limit` tasks of `owner`, oldest first, starting at `cursor`.
    ///
    /// When `cursor` is non-`nil`, the task with that identifier is the first
    /// element of the returned slice; when `cursor` is `nil`, listing starts
    /// from the oldest task.
    ///
    /// - Parameters:
    ///   - owner: The principal that owns the tasks, or `nil` for unowned tasks.
    ///   - cursor: The identifier of the first task to include, or `nil` to start from the oldest.
    ///   - limit: The maximum number of records to return.
    /// - Returns: Up to `limit` matching task records, ordered oldest first.
    /// - Throws: ``MCPError/invalidParams(_:)`` when `cursor` names no task of `owner`,
    ///   or any error thrown while reading from the store.
    func records(owner: String?, startingAt cursor: String?, limit: Int) async throws -> [TaskRecord]
    /// Replaces the stored task with `record` only when the stored task is
    /// unchanged from `expected`, and returns whether the update succeeded.
    ///
    /// Override this method to make the check atomic in a shared store. The default
    /// implementation reads, compares with `expected`, and writes, which is not atomic
    /// across concurrent writers.
    ///
    /// - Parameters:
    ///   - record: The replacement task record.
    ///   - expected: The previously read record that must still match the stored value.
    /// - Returns: `true` if the stored record matched `expected` and was replaced; otherwise `false`.
    /// - Throws: An error if reading from or writing to the store fails.
    func update(_ record: TaskRecord, ifUnchangedFrom expected: TaskRecord) async throws -> Bool
    /// Removes the tasks whose lifetime ended at `date` and returns their identifiers.
    ///
    /// - Parameter date: The cutoff date used to determine expiration.
    /// - Returns: The identifiers of all removed tasks.
    /// - Throws: An error if removing expired tasks fails.
    func removeExpired(asOf date: Date) async throws -> [String]
}

extension TaskStore {
    /// Returns up to `limit` tasks of `owner`, oldest first, by slicing ``records(owner:)``.
    ///
    /// - Parameters:
    ///   - owner: The principal that owns the tasks, or `nil` for unowned tasks.
    ///   - cursor: The identifier of the first task to include, or `nil` to start from the oldest.
    ///   - limit: The maximum number of records to return.
    /// - Returns: Up to `limit` matching task records, ordered oldest first.
    /// - Throws: ``MCPError/invalidParams(_:)`` when `cursor` names no task of `owner`,
    ///   or any error thrown by ``records(owner:)``.
    public func records(owner: String?, startingAt cursor: String?, limit: Int) async throws -> [TaskRecord] {
        let all = try await records(owner: owner)
        let start: Int
        if let cursor {
            guard let index = all.firstIndex(where: { $0.id.isExactly(cursor) }) else {
                throw MCPError.invalidParams("Invalid cursor")
            }
            start = index
        } else {
            start = 0
        }
        guard limit > 0 else { return [] }
        return Array(all[start...].prefix(limit))
    }

    /// Replaces the stored task with `record` when it matches `expected`, using a
    /// non-atomic read-compare-write.
    ///
    /// Override this method in shared stores to make the check-and-replace atomic.
    ///
    /// - Parameters:
    ///   - record: The replacement task record.
    ///   - expected: The previously read record that must still match the stored value.
    /// - Returns: `true` if the stored record matched `expected` and was replaced; otherwise `false`.
    /// - Throws: Any error thrown by ``record(id:)`` or ``update(_:)``.
    public func update(_ record: TaskRecord, ifUnchangedFrom expected: TaskRecord) async throws -> Bool {
        guard let stored = try await self.record(id: record.id),
            stored.id.isExactly(record.id),
            stored.isUnchanged(from: expected)
        else {
            return false
        }
        try await update(record)
        return true
    }
}

/// A ``TaskStore`` that keeps tasks in memory for the life of the process.
///
/// It keeps finished tasks, with their results, until their lifetime ends.
/// A server open to untrusted clients bounds its memory with a shorter
/// ``TaskManager/Configuration/maximumTimeToLive``, or with a store that limits what
/// it keeps.
public actor InMemoryTaskStore: TaskStore {
    private var tasks: [ExactString: TaskRecord] = [:]

    /// Creates an empty store.
    public init() {}

    /// Adds a new task.
    ///
    /// - Parameter record: The task record to insert.
    public func insert(_ record: TaskRecord) {
        tasks[ExactString(record.id)] = record
    }

    /// Returns the task with `id`, or `nil`.
    ///
    /// - Parameter id: The identifier of the task to fetch.
    /// - Returns: The stored ``TaskRecord``, or `nil` if not found.
    public func record(id: String) -> TaskRecord? {
        tasks[ExactString(id)]
    }

    /// Replaces the stored task with the same identifier; does nothing for an unknown task.
    ///
    /// - Parameter record: The updated task record to store.
    public func update(_ record: TaskRecord) {
        let key = ExactString(record.id)
        guard tasks[key] != nil else { return }
        tasks[key] = record
    }

    /// Atomically replaces the stored task with `record` only when unchanged from `expected`.
    ///
    /// - Parameters:
    ///   - record: The replacement task record.
    ///   - expected: The previously read record that must still match the stored value.
    /// - Returns: `true` if the stored record matched `expected` and was replaced; otherwise `false`.
    public func update(_ record: TaskRecord, ifUnchangedFrom expected: TaskRecord) -> Bool {
        let key = ExactString(record.id)
        guard let stored = tasks[key], stored.isUnchanged(from: expected) else {
            return false
        }
        tasks[key] = record
        return true
    }

    /// Removes the task with `id`.
    ///
    /// - Parameter id: The identifier of the task to remove.
    public func remove(id: String) {
        tasks[ExactString(id)] = nil
    }

    /// Returns the tasks of `owner`, oldest first.
    ///
    /// - Parameter owner: The principal that owns the tasks, or `nil` for unowned tasks.
    /// - Returns: All matching task records ordered oldest first.
    public func records(owner: String?) -> [TaskRecord] {
        let exactOwner = owner.map(ExactString.init)
        return tasks.values.filter { $0.owner.map(ExactString.init) == exactOwner }.sorted {
            ($0.createdAt, $0.id) < ($1.createdAt, $1.id)
        }
    }

    /// Returns up to `limit` tasks of `owner`, oldest first, starting at `cursor` (included).
    ///
    /// - Parameters:
    ///   - owner: The principal that owns the tasks, or `nil` for unowned tasks.
    ///   - cursor: The identifier of the first task to include, or `nil` to start from the oldest.
    ///   - limit: The maximum number of records to return.
    /// - Returns: Up to `limit` matching task records, ordered oldest first.
    /// - Throws: ``MCPError/invalidParams(_:)`` when `cursor` names no task of `owner`.
    public func records(owner: String?, startingAt cursor: String?, limit: Int) throws -> [TaskRecord] {
        let all = records(owner: owner)
        let start: Int
        if let cursor {
            guard let index = all.firstIndex(where: { $0.id.isExactly(cursor) }) else {
                throw MCPError.invalidParams("Invalid cursor")
            }
            start = index
        } else {
            start = 0
        }
        guard limit > 0 else { return [] }
        return Array(all[start...].prefix(limit))
    }

    /// Removes the tasks whose lifetime ended at `date` and returns their identifiers.
    ///
    /// - Parameter date: The cutoff date used to determine expiration.
    /// - Returns: The identifiers of all removed tasks.
    public func removeExpired(asOf date: Date) -> [String] {
        let expired = tasks.values.filter { $0.isExpired(at: date) }.map(\.id)
        for id in expired { tasks[ExactString(id)] = nil }
        return expired
    }
}

// MARK: - Manager

/// Runs tasks and keeps their state (SEP-1686, SEP-2663).
///
/// Pass one manager to ``Server/serveTasks(with:)`` of every ``Server`` that
/// serves the same clients: a stateful HTTP server creates one `Server` per
/// session, and a 2025-11-25 client may read its task from a new session.
///
/// A task is a durable handle, not durable execution: the work runs in this
/// process and ends with it.
///
/// Without a `principal`, any client that knows a task's identifier can
/// read, answer and cancel it; identifiers carry 128 random bits. With one,
/// a task is visible only to the principal that created it, and
/// 2025-11-25 clients may list their tasks. A caller the `principal`
/// returns `nil` for gets no tasks.
public actor TaskManager {
    /// Limits and defaults of a ``TaskManager``.
    public struct Configuration: Hashable, Codable, Sendable {
        /// The lifetime of a task when the client asks for none; `nil` for
        /// no limit. Negative values clamp to `.zero`.
        public var defaultTimeToLive: Duration? {
            didSet { defaultTimeToLive = defaultTimeToLive.map { max(.zero, $0) } }
        }
        /// The longest lifetime a task may have; a longer one the client asks
        /// for is shortened. `nil` for no limit. Negative values clamp to `.zero`.
        public var maximumTimeToLive: Duration? {
            didSet { maximumTimeToLive = maximumTimeToLive.map { max(.zero, $0) } }
        }
        /// How long clients should wait between polls. Negative values clamp to `.zero`.
        public var pollInterval: Duration {
            didSet { pollInterval = max(.zero, pollInterval) }
        }
        /// The most tasks running at once. When it is reached, a request that
        /// must run as a task fails with -32603 and any other runs inline.
        /// Zero permits no active tasks; negative values clamp to zero.
        ///
        /// Finished tasks do not count: they stay in the store, with their
        /// results, until their lifetime ends, so ``maximumTimeToLive`` bounds how
        /// long ``InMemoryTaskStore`` keeps them.
        public var maximumActiveTasks: Int {
            didSet { maximumActiveTasks = max(0, maximumActiveTasks) }
        }
        /// The most tasks one principal may run at once; applies only when
        /// tasks are bound to principals. Zero permits no active tasks;
        /// negative values clamp to zero.
        public var maximumActiveTasksPerPrincipal: Int {
            didSet { maximumActiveTasksPerPrincipal = max(0, maximumActiveTasksPerPrincipal) }
        }
        /// Whether the server that created a 2025-11-25 task sends
        /// `notifications/tasks/status` when its status changes.
        public var sendsStatusNotifications: Bool

        /// Creates a configuration with default limits and intervals.
        public init() {
            self.defaultTimeToLive = .seconds(3600)
            self.maximumTimeToLive = .seconds(86_400)
            self.pollInterval = .seconds(1)
            self.maximumActiveTasks = 1000
            self.maximumActiveTasksPerPrincipal = 100
            self.sendsStatusNotifications = true
        }

        /// Creates a configuration.
        ///
        /// - Parameters:
        ///   - defaultTimeToLive: See ``defaultTimeToLive``.
        ///   - maximumTimeToLive: See ``maximumTimeToLive``.
        ///   - pollInterval: See ``pollInterval``.
        ///   - maximumActiveTasks: See ``maximumActiveTasks``.
        ///   - maximumActiveTasksPerPrincipal: See ``maximumActiveTasksPerPrincipal``.
        ///   - sendsStatusNotifications: See ``sendsStatusNotifications``.
        public init(
            defaultTimeToLive: Duration? = .seconds(3600),
            maximumTimeToLive: Duration? = .seconds(86_400),
            pollInterval: Duration = .seconds(1),
            maximumActiveTasks: Int = 1000,
            maximumActiveTasksPerPrincipal: Int = 100,
            sendsStatusNotifications: Bool = true
        ) {
            self.defaultTimeToLive = defaultTimeToLive.map { max(.zero, $0) }
            self.maximumTimeToLive = maximumTimeToLive.map { max(.zero, $0) }
            self.pollInterval = max(.zero, pollInterval)
            self.maximumActiveTasks = max(0, maximumActiveTasks)
            self.maximumActiveTasksPerPrincipal = max(0, maximumActiveTasksPerPrincipal)
            self.sendsStatusNotifications = sendsStatusNotifications
        }

        private enum CodingKeys: String, CodingKey {
            case defaultTimeToLiveMs
            case maximumTimeToLiveMs
            case pollIntervalMs
            case maximumActiveTasks
            case maximumActiveTasksPerPrincipal
            case sendsStatusNotifications
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeMillisecondsOrNull(defaultTimeToLive, forKey: .defaultTimeToLiveMs)
            try container.encodeMillisecondsOrNull(maximumTimeToLive, forKey: .maximumTimeToLiveMs)
            try container.encodeMilliseconds(pollInterval, forKey: .pollIntervalMs)
            try container.encode(maximumActiveTasks, forKey: .maximumActiveTasks)
            try container.encode(maximumActiveTasksPerPrincipal, forKey: .maximumActiveTasksPerPrincipal)
            try container.encode(sendsStatusNotifications, forKey: .sendsStatusNotifications)
        }

        /// Decodes a saved task manager configuration. Missing keys take their
        /// Swift defaults, explicit `null` for `defaultTimeToLiveMs` or
        /// `maximumTimeToLiveMs` disables the limit, and negative counts or
        /// invalid durations throw `DecodingError.dataCorrupted`.
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let defaults = Configuration()
            defaultTimeToLive = try container.decodeConfigurationDuration(
                forKey: .defaultTimeToLiveMs, defaultWhenAbsent: defaults.defaultTimeToLive)
            maximumTimeToLive = try container.decodeConfigurationDuration(
                forKey: .maximumTimeToLiveMs, defaultWhenAbsent: defaults.maximumTimeToLive)
            pollInterval =
                try container.decodeConfigurationDuration(forKey: .pollIntervalMs) ?? defaults.pollInterval
            maximumActiveTasks = try container.decodeConfigurationCount(
                forKey: .maximumActiveTasks,
                defaultValue: defaults.maximumActiveTasks, minimumValue: 0)
            maximumActiveTasksPerPrincipal = try container.decodeConfigurationCount(
                forKey: .maximumActiveTasksPerPrincipal,
                defaultValue: defaults.maximumActiveTasksPerPrincipal, minimumValue: 0)
            sendsStatusNotifications =
                try container.decodeIfPresent(Bool.self, forKey: .sendsStatusNotifications)
                ?? defaults.sendsStatusNotifications
        }
    }

    /// Where tasks are kept.
    public nonisolated let store: any TaskStore
    /// Limits and defaults.
    public nonisolated let configuration: Configuration
    private nonisolated let principal: PrincipalResolver?

    /// Creates a task manager.
    ///
    /// - Parameters:
    ///   - store: Where tasks are kept.
    ///   - configuration: Limits and defaults.
    ///   - principal: Binds each task to the caller that created it.
    public init(
        store: any TaskStore = InMemoryTaskStore(),
        configuration: Configuration = .default,
        principal: PrincipalResolver? = nil
    ) {
        self.store = store
        self.configuration = configuration
        self.principal = principal
    }

    /// Whether tasks are bound to principals.
    nonisolated var bindsPrincipals: Bool { principal != nil }

    /// The principal of a request.
    func owner(of context: Server.HandlerContext) async -> String? {
        await principal?.principal(for: context)
    }

    /// The tasks that are not finished, which this process runs or waits on.
    /// The cache is authoritative while a task runs.
    private var active: [ExactString: TaskRecord] = [:]
    /// The work of each running task, tagged by token so a cancelled work task
    /// superseded by `complete`, `fail`, or `cancel` does not overwrite the store.
    private var work: [ExactString: (token: Int, task: Task<Void, Never>)] = [:]
    /// Lifetime state for each active task, finished once the task reaches a terminal status.
    private var lifetimes: [ExactString: RequestLifetime] = [:]
    /// Outstanding `requestInput` calls by task, then by token.
    private var exchanges: [ExactString: [Int: Exchange]] = [:]
    /// The input keys each task has sent, so a key is never reused.
    private var usedInputKeys: [ExactString: Set<String>] = [:]
    /// Input requests being sent to the client by a `tasks/result` (2025-11-25).
    private var delivering: [ExactString: Set<String>] = [:]
    private var nextToken = 0
    /// Waiters for the next change of a task, by token.
    private var changeWaiters: [ExactString: [Int: ResponseSlot<Void>]] = [:]
    /// Receives every change, in order, by token.
    private var observers: [Int: AsyncStream<TaskRecord>.Continuation] = [:]
    /// Store writes per task ID, serialized in FIFO order so unrelated tasks do
    /// not block each other while preserving per-task write ordering.
    private var persistingByTask: [ExactString: (token: UInt64, task: Task<Void, Never>)] = [:]
    private var nextPersistToken: UInt64 = 0
    /// Monotonic local mutation counter per active task so an older resumed `persist`
    /// never overwrites a newer mutation or resurrects a retired task.
    private var mutations: [ExactString: UInt64] = [:]
    /// Active tasks whose persisted `.updated` notification was suppressed because
    /// a newer local mutation was in flight, so a subsequent `.failed` rollback still
    /// notifies observers.
    private var pendingObserverNotification: Set<ExactString> = []
    /// Last persisted `statusMessage` per active task so back-to-back failed
    /// `setStatusMessage` calls revert to persisted state rather than an earlier failed value.
    private var lastPersistedStatusMessage: [ExactString: String?] = [:]
    /// Wire keys of exchanges already withdrawn or failed locally, so retries of later
    /// non-terminal writes prune them from the store if an earlier removal failed to persist.
    private var removedInputKeys: [ExactString: Set<String>] = [:]
    /// Tasks with an in-flight terminal persistence (`cancel`, `complete`, `fail`, or
    /// work completion), ref-counted so `start` defers new work until all settle.
    private var terminating: [ExactString: Int] = [:]
    /// Work submitted via `start(_:_:context:)` while a terminal persist was in flight;
    /// spawned if all in-flight terminal persists fail without terminating the task.
    private var deferredWork:
        [ExactString: (body: @Sendable (TaskContext) async throws -> CallTool.Result, context: TaskContext)] = [:]
    private var creations = 0

    /// The number of terminal persistences currently in flight for `id`.
    func inFlightTerminalCount(_ id: String) -> Int {
        terminating[ExactString(id)] ?? 0
    }

    /// Whether background work is currently running for `id`.
    func hasActiveWork(_ id: String) -> Bool {
        work[ExactString(id)] != nil
    }

    /// Whether work submitted via `start` is currently deferred for `id`.
    func hasDeferredWork(_ id: String) -> Bool {
        deferredWork[ExactString(id)] != nil
    }

    /// The number of dead wire keys queued for store pruning for `id`.
    func removedInputKeyCount(_ id: String) -> Int {
        removedInputKeys[ExactString(id)]?.count ?? 0
    }

    private func clearPersistedRemovedInputKeys(_ pruned: Set<String>, for key: ExactString) {
        guard !pruned.isEmpty, var remaining = removedInputKeys[key] else { return }
        remaining.subtract(pruned)
        removedInputKeys[key] = remaining.isEmpty ? nil : remaining
    }

    private func beginTermination(key: ExactString) {
        terminating[key, default: 0] += 1
    }

    private func endTermination(key: ExactString, id: String) {
        if let remaining = terminating[key], remaining > 1 {
            terminating[key] = remaining - 1
        } else {
            terminating[key] = nil
            if let pending = deferredWork.removeValue(forKey: key) {
                start(id, pending.body, context: pending.context)
            }
        }
    }

    private static func pruneInputKeys(_ dead: Set<String>, from record: inout TaskRecord) {
        guard !dead.isEmpty else { return }
        for deadKey in dead { record.inputRequests[deadKey] = nil }
        if record.inputRequests.isEmpty { record.status = .working }
    }

    private func recordMutation(for key: ExactString) -> UInt64 {
        let next = (mutations[key] ?? 0) &+ 1
        mutations[key] = next
        return next
    }

    private func pendingExchangeKeys(for key: ExactString) -> Set<String> {
        var pending: Set<String> = []
        for exchange in (exchanges[key] ?? [:]).values {
            pending.formUnion(exchange.pending)
        }
        return pending
    }

    private func reconciledWithExchanges(_ record: TaskRecord, key: ExactString) -> TaskRecord {
        guard !record.status.isTerminal else { return record }
        let pending = pendingExchangeKeys(for: key)
        var adjusted = record
        adjusted.inputRequests = record.inputRequests.filter { pending.contains($0.key) }
        adjusted.status = adjusted.inputRequests.isEmpty ? .working : .inputRequired
        return adjusted
    }

    private func settleFailedMutation(key: ExactString, id: String, mutation: UInt64) {
        if mutations[key] == mutation,
            var current = active[key], !current.status.isTerminal
        {
            current.statusMessage = lastPersistedStatusMessage[key] ?? nil
            active[key] = current
            if pendingObserverNotification.remove(key) != nil {
                changed(current)
                return
            }
        }
        wakeWaiters(id)
    }

    private func settleNonTerminalUpdate(
        _ outcome: PersistOutcome,
        key: ExactString,
        id: String,
        mutation: UInt64,
        prunedInputKeys: Set<String> = []
    ) {
        switch outcome {
        case .updated(let finalRecord):
            clearPersistedRemovedInputKeys(prunedInputKeys, for: key)
            applyPersistedUpdate(finalRecord, key: key, mutation: mutation)
        case .terminal(let terminalRecord):
            adoptTerminal(terminalRecord)
        case .missing:
            adoptMissing(id)
        case .conflict(let latest):
            applyPersistedUpdate(latest, key: key, mutation: mutation)
        case .failed:
            settleFailedMutation(key: key, id: id, mutation: mutation)
        }
    }

    private func applyPersistedUpdate(_ finalRecord: TaskRecord, key: ExactString, mutation: UInt64) {
        guard let current = active[key], !current.status.isTerminal else { return }
        let reconciled = reconciledWithExchanges(finalRecord, key: key)
        lastPersistedStatusMessage[key] = reconciled.statusMessage
        if mutations[key] == mutation {
            active[key] = reconciled
            changed(reconciled)
        } else {
            pendingObserverNotification.insert(key)
            wakeWaiters(reconciled.id)
        }
    }

    private struct Exchange {
        /// The key sent to the client, for each key the caller used.
        let wireKeys: [String: String]
        /// Keys still unanswered, as sent.
        var pending: Set<String>
        /// The answers, by the caller's keys.
        var responses: [String: InputResponse] = [:]
        let slot: ResponseSlot<[String: InputResponse]>
    }

    // MARK: Public API

    /// Returns the task with `id`, or `nil` when it does not exist or has expired.
    ///
    /// - Parameter id: The identifier of the task to look up.
    /// - Returns: The current ``TaskRecord``, or `nil` if unknown or expired.
    /// - Throws: Any error thrown while reading from ``store``.
    public func record(id: String) async throws -> TaskRecord? {
        try await current(id)
    }

    /// Completes a task with the result of its request and cancels the task's work.
    ///
    /// Use this method for work the application runs outside the task. A task
    /// that already finished is unchanged.
    ///
    /// - Parameters:
    ///   - id: The identifier of the task to complete.
    ///   - result: The tool result to record as the task's outcome.
    /// - Throws: An error if `result` cannot be encoded as a ``Value``, or if
    ///   persisting the completion to ``store`` fails.
    public func complete(id: String, with result: CallTool.Result) async throws {
        let value = try Value(encoding: result)
        try await finish(id, .result(value), fromWorkToken: nil, maxRetries: Self.maximumTerminalCASRetries)
    }

    /// Fails a task with a protocol error and cancels its work.
    ///
    /// A task that already finished is unchanged.
    ///
    /// - Parameters:
    ///   - id: The identifier of the task to fail.
    ///   - error: The protocol error to record as the task's failure.
    /// - Throws: Any error thrown while persisting the failure to ``store``.
    public func fail(id: String, with error: MCPError) async throws {
        try await finish(id, .error(error), fromWorkToken: nil, maxRetries: Self.maximumTerminalCASRetries)
    }

    /// Cancels a task and its work.
    ///
    /// A task that already finished is returned unchanged.
    ///
    /// - Parameter id: The identifier of the task to cancel.
    /// - Returns: The updated ``TaskRecord``, or `nil` when the task does not exist or has expired.
    /// - Throws: Any error thrown while reading from or updating ``store``.
    @discardableResult
    public func cancel(id: String) async throws -> TaskRecord? {
        guard let expected = try await current(id) else { return nil }
        guard !expected.status.isTerminal else { return expected }
        let key = ExactString(expected.id)
        var record = expected
        Self.applyCancel(to: &record)
        record.lastUpdatedAt = Date()
        beginTermination(key: key)
        defer { endTermination(key: key, id: expected.id) }
        return try await persist(
            record,
            ifUnchangedFrom: expected,
            maxRetries: Self.maximumTerminalCASRetries,
            reapply: { Self.applyCancel(to: &$0) }
        ) { manager, outcome in
            switch outcome {
            case .updated(let finalRecord):
                manager.tearDownTerminal(key: key)
                manager.active[key] = finalRecord
                manager.retire(finalRecord.id)
                manager.changed(finalRecord)
                return finalRecord
            case .terminal(let terminalRecord):
                let wasActive = manager.active[key] != nil
                manager.tearDownTerminal(key: key)
                manager.active[key] = terminalRecord
                manager.retire(terminalRecord.id)
                if wasActive {
                    manager.changed(terminalRecord)
                }
                return terminalRecord
            case .missing:
                manager.tearDownTerminal(key: key)
                manager.active[key] = nil
                manager.retire(expected.id)
                return nil
            case .conflict:
                throw MCPError.internalError("The task changed concurrently and could not be updated")
            case .failed(let error):
                throw error
            }
        }
    }

    private static func applyCancel(to record: inout TaskRecord) {
        record.status = .cancelled
        record.statusMessage = record.statusMessage ?? "The task was cancelled"
        record.inputRequests = [:]
    }

    /// Calls `observer` after every change of a task, one change at a time
    /// and in order, until the returned token is passed to
    /// ``removeObserver(_:)``.
    func addObserver(_ observer: @escaping @Sendable (TaskRecord) async -> Void) -> Int {
        nextToken += 1
        let (changes, continuation) = AsyncStream<TaskRecord>.makeStream(bufferingPolicy: .bufferingNewest(1024))
        observers[nextToken] = continuation
        Task {
            for await record in changes { await observer(record) }
        }
        return nextToken
    }

    func removeObserver(_ token: Int) {
        observers.removeValue(forKey: token)?.finish()
    }

    // MARK: Lifecycle

    /// Creates a task for a request; `nil` when the limits are reached.
    func create(
        context: Server.HandlerContext, method: String, protocolVersion: String,
        requestedTTL: Duration?, ttl: Duration?, pollInterval: Duration?
    ) async throws -> TaskRecord? {
        let owner = await owner(of: context)
        // A caller without a principal shares tasks with no one.
        if bindsPrincipals, owner == nil { return nil }
        if !hasCapacity(for: owner) {
            // Expired tasks leave `active` only when read: reclaim them first.
            await expireActive()
            guard hasCapacity(for: owner) else { return nil }
        }

        var ttlMs = (requestedTTL ?? ttl ?? configuration.defaultTimeToLive)?.wholeMilliseconds
        if let maximum = configuration.maximumTimeToLive?.wholeMilliseconds {
            ttlMs = min(ttlMs ?? maximum, maximum)
        }
        let pollMs = max(1, (pollInterval ?? configuration.pollInterval).wholeMilliseconds)
        let record = TaskRecord(
            id: TaskIdentifier.make(), protocolVersion: protocolVersion, method: method,
            createdAt: Date(), owner: owner,
            timeToLive: ttlMs.map { Duration(wireMilliseconds: max(1, $0)) },
            pollInterval: Duration(wireMilliseconds: pollMs))
        // Reserved before the first suspension, so the limits hold.
        let key = ExactString(record.id)
        active[key] = record
        lifetimes[key] = RequestLifetime()
        do {
            try await store.insert(record)
        } catch {
            active[key] = nil
            lifetimes[key] = nil
            throw error
        }
        creations += 1
        if creations % 64 == 0 { await sweep() }
        return record
    }

    /// Returns the lifetime of an active task, or an already-finished one if it already terminated.
    func lifetime(for id: String) -> RequestLifetime {
        if let lifetime = lifetimes[ExactString(id)] {
            return lifetime
        }
        let finished = RequestLifetime()
        finished.finish()
        return finished
    }

    private func hasCapacity(for owner: String?) -> Bool {
        guard active.count < configuration.maximumActiveTasks else { return false }
        // Without a principal hook every task has the same owner: only the overall limit applies.
        let exactOwner = owner.map(ExactString.init)
        return !bindsPrincipals
            || active.values.filter({ $0.owner.map(ExactString.init) == exactOwner }).count
                < configuration.maximumActiveTasksPerPrincipal
    }

    /// Runs the work of a created task.
    func start(
        _ id: String,
        _ body: @escaping @Sendable (TaskContext) async throws -> CallTool.Result,
        context: TaskContext
    ) {
        let key = ExactString(id)
        guard let record = active[key], !record.status.isTerminal, work[key] == nil, deferredWork[key] == nil else {
            return
        }
        if terminating[key] != nil {
            deferredWork[key] = (body: body, context: context)
            return
        }
        nextToken += 1
        let workToken = nextToken
        let task = Task {
            let outcome: Outcome
            do {
                let result = try await body(context)
                if result.isInputRequired || result.task != nil {
                    outcome = .error(.internalError("Server bug: a task's work returned input requests or a task"))
                } else {
                    outcome = .result(try Value(encoding: result))
                }
            } catch is CancellationError {
                outcome = .cancelled
            } catch let error as MCPError {
                outcome = .error(error)
            } catch let urlError as URLError {
                outcome = .error(.internalError("URLError(code: \(urlError.code.rawValue))"))
            } catch {
                if type(of: error) is NSError.Type,
                    let nsError = (error as Any) as? NSError,
                    nsError.domain == NSURLErrorDomain
                {
                    outcome = .error(.internalError("URLError(code: \(nsError.code))"))
                } else {
                    outcome = .error(.internalError(error.localizedDescription))
                }
            }
            try? await self.finish(
                id, outcome, fromWorkToken: workToken, maxRetries: Self.maximumTerminalCASRetries)
        }
        work[key] = (token: workToken, task: task)
    }

    enum Outcome: Sendable {
        case result(Value)
        case error(MCPError)
        case cancelled
    }

    private static func applyOutcome(_ outcome: Outcome, to record: inout TaskRecord) {
        switch outcome {
        case .result(let value):
            record.status = .completed
            record.result = value
        case .error(let error):
            record.status = .failed
            record.error = error
            if case .transportError = error {
                record.statusMessage = error.wireMessage
            } else {
                record.statusMessage = error.errorDescription ?? "The task failed"
            }
        case .cancelled:
            record.status = .cancelled
        }
        record.inputRequests = [:]
    }

    private func finish(
        _ id: String,
        _ outcome: Outcome,
        fromWorkToken: Int?,
        maxRetries: Int
    ) async throws {
        let key = ExactString(id)
        if let fromWorkToken {
            // If `complete`, `fail`, `cancel`, or `retire` already removed or replaced
            // this work task, do not overwrite the task with `.cancelled`.
            guard work[key]?.token == fromWorkToken else { return }
            work[key] = nil
        }
        guard let expected = try await current(id), !expected.status.isTerminal else { return }
        var record = expected
        Self.applyOutcome(outcome, to: &record)
        record.lastUpdatedAt = Date()
        beginTermination(key: key)
        defer { endTermination(key: key, id: expected.id) }
        try await persist(
            record,
            ifUnchangedFrom: expected,
            maxRetries: maxRetries,
            reapply: { Self.applyOutcome(outcome, to: &$0) }
        ) { manager, outcome in
            switch outcome {
            case .updated(let finalRecord):
                manager.tearDownTerminal(key: key)
                manager.active[key] = finalRecord
                manager.retire(id)
                manager.changed(finalRecord)
            case .terminal(let terminalRecord):
                let wasActive = manager.active[key] != nil
                manager.tearDownTerminal(key: key)
                manager.active[key] = terminalRecord
                manager.retire(id)
                if wasActive {
                    manager.changed(terminalRecord)
                }
            case .missing:
                manager.tearDownTerminal(key: key)
                manager.active[key] = nil
                manager.retire(id)
            case .conflict:
                if fromWorkToken != nil {
                    // Background work already ended; release local resources so no active slot leaks.
                    manager.tearDownTerminal(key: key)
                    manager.active[key] = nil
                    manager.retire(id)
                }
                throw MCPError.internalError("The task changed concurrently and could not be updated")
            case .failed(let error):
                if fromWorkToken != nil {
                    manager.tearDownTerminal(key: key)
                    manager.active[key] = nil
                    manager.retire(id)
                }
                throw error
            }
        }
    }

    private func tearDownTerminal(key: ExactString) {
        lifetimes.removeValue(forKey: key)?.finish()
        deferredWork[key] = nil
        work.removeValue(forKey: key)?.task.cancel()
        let pending = exchanges.removeValue(forKey: key) ?? [:]
        for exchange in pending.values { exchange.slot.resolve(.failure(CancellationError())) }
        _ = recordMutation(for: key)
    }

    /// Forgets the in-memory state of a finished task.
    private func retire(_ id: String) {
        let key = ExactString(id)
        if active[key]?.status.isTerminal == true { active[key] = nil }
        deferredWork[key] = nil
        mutations[key] = nil
        pendingObserverNotification.remove(key)
        lastPersistedStatusMessage[key] = nil
        exchanges[key] = nil
        usedInputKeys[key] = nil
        removedInputKeys[key] = nil
        delivering[key] = nil
        wakeWaiters(id)
    }

    // MARK: Reading

    /// The task with `id`; `nil` when unknown or expired.
    private func current(_ id: String) async throws -> TaskRecord? {
        let key = ExactString(id)
        let record: TaskRecord?
        if let cached = active[key] {
            record = cached
        } else {
            record = try await store.record(id: id)
        }
        guard let record, record.id.isExactly(id) else { return nil }
        if record.isExpired(at: Date()) {
            await expire([record.id])
            try? await store.remove(id: record.id)
            return nil
        }
        return record
    }

    /// The task with `id` as `context`'s caller may see it: `nil` when it is
    /// unknown, expired, owned by someone else or of another generation.
    /// The id and owner match only the same code points, not a canonically
    /// equivalent spelling that `String` keys would also find.
    func lookup(_ id: String, context: Server.HandlerContext, generation: TaskGeneration) async throws
        -> TaskRecord?
    {
        let owner = await owner(of: context)
        if bindsPrincipals, owner == nil { return nil }
        guard let record = try await current(id),
            record.owner.map(ExactString.init) == owner.map(ExactString.init),
            record.generation == generation
        else { return nil }
        return record
    }

    /// One page of `context`'s caller's tasks of `generation`, starting at `cursor` (included).
    func listPage(
        context: Server.HandlerContext,
        generation: TaskGeneration,
        cursor: String?,
        limit: Int
    ) async throws -> (tasks: [TaskRecord], nextCursor: String?) {
        try Task.checkCancellation()
        let owner = await owner(of: context)
        try Task.checkCancellation()
        if bindsPrincipals, owner == nil {
            if cursor != nil { throw MCPError.invalidParams("Invalid cursor") }
            return ([], nil)
        }
        let exactOwner = owner.map(ExactString.init)
        let now = Date()
        var visible: [TaskRecord] = []
        var nextStoreCursor = cursor
        var skipFirst = false
        var checkedCursor = cursor == nil

        while visible.count < limit + 1 {
            try Task.checkCancellation()
            let needed = (limit + 1) - visible.count
            let requested = needed + (skipFirst ? 1 : 0)
            let batch = try await store.records(owner: owner, startingAt: nextStoreCursor, limit: requested)
            try Task.checkCancellation()
            let slice = skipFirst ? batch.dropFirst() : batch[...]

            if !checkedCursor {
                checkedCursor = true
                guard let first = slice.first,
                    let candidate = visibleRecord(first, exactOwner: exactOwner, generation: generation, now: now),
                    candidate.id.isExactly(cursor ?? "")
                else {
                    throw MCPError.invalidParams("Invalid cursor")
                }
            }

            for stored in slice {
                if let record = visibleRecord(stored, exactOwner: exactOwner, generation: generation, now: now) {
                    visible.append(record)
                    if visible.count == limit + 1 { break }
                }
            }

            if batch.count < requested || slice.isEmpty { break }
            nextStoreCursor = batch.last?.id
            skipFirst = true
        }

        let page = Array(visible.prefix(limit))
        let next = visible.count > limit ? visible[limit].id : nil
        return (page, next)
    }

    private func visibleRecord(
        _ stored: TaskRecord, exactOwner: ExactString?, generation: TaskGeneration, now: Date
    ) -> TaskRecord? {
        let record = active[ExactString(stored.id)] ?? stored
        guard record.owner.map(ExactString.init) == exactOwner,
            record.generation == generation,
            !record.isExpired(at: now)
        else { return nil }
        return record
    }

    /// Waits until the task is no longer `seen`, `timeout` passes, or the
    /// task expires. Returns at once when it already changed. A task that
    /// does not run here, such as one another process stored, is read from
    /// the store again after its poll interval.
    func waitForChange(_ id: String, from seen: TaskRecord, timeout: Duration) async throws {
        var timeout = timeout
        if let expiresAt = seen.expiresAt {
            // A store may return any `Date`, and `.seconds(_:)` traps on one that is not
            // finite or too far away, so only a time shorter than the timeout is converted.
            // A NaN keeps the timeout.
            let remaining = expiresAt.timeIntervalSinceNow
            let (seconds, attoseconds) = timeout.components
            if remaining <= 0 {
                timeout = .zero
            } else if remaining < Double(seconds) + Double(attoseconds) / 1e18 {
                timeout = min(timeout, .seconds(remaining))
            }
        }
        guard timeout > .zero else {
            try Task.checkCancellation()
            return
        }
        let key = ExactString(id)
        guard let current = active[key] else {
            // It may also have just finished here.
            guard let stored = try await store.record(id: id), stored.id.isExactly(id), stored.isUnchanged(from: seen) else {
                return
            }
            let intervalMs =
                seen.pollInterval.flatMap { $0 > .zero ? $0.wholeMilliseconds : nil }
                ?? max(1, configuration.pollInterval.wholeMilliseconds)
            let interval = Duration(wireMilliseconds: intervalMs)
            try await Task.sleep(for: min(timeout, interval))
            return
        }
        guard current.isUnchanged(from: seen) else { return }
        nextToken += 1
        let token = nextToken
        let slot = ResponseSlot<Void>()
        changeWaiters[key, default: [:]][token] = slot
        let timer = Task {
            try? await Task.sleep(for: timeout)
            slot.resolve(.success(()))
        }
        defer {
            timer.cancel()
            changeWaiters[key]?[token] = nil
            if changeWaiters[key]?.isEmpty == true { changeWaiters[key] = nil }
        }
        try await withTaskCancellationHandler {
            try await slot.value()
        } onCancel: {
            slot.resolve(.failure(CancellationError()))
        }
    }

    /// Waits until the task finished, expired or no longer runs here.
    func waitUntilFinished(_ id: String) async throws {
        try await waitUntilFinishedOrInputWithdrawn(id, keys: [])
    }

    /// Waits until the task finished, expired, no longer runs here, or any of
    /// `keys` is no longer an outstanding input request on it.
    func waitUntilFinishedOrInputWithdrawn(_ id: String, keys: Set<ExactString>) async throws {
        let key = ExactString(id)
        while let record = active[key], !record.status.isTerminal {
            if !keys.allSatisfy({ record.inputRequests.exactValue(forKey: $0.value) != nil }) {
                return
            }
            if record.isExpired(at: Date()) {
                await expire([record.id])
                try? await store.remove(id: record.id)
                return
            }
            try await waitForChange(id, from: record, timeout: .seconds(30))
        }
    }

    /// The number of `waitForChange` calls waiting on the task.
    func changeWaiterCount(_ id: String) -> Int {
        changeWaiters[ExactString(id)]?.count ?? 0
    }

    // MARK: Input

    /// Asks the client for input and waits for every response.
    func requestInput(_ id: String, _ requests: [String: InputRequest]) async throws -> [String: InputResponse] {
        guard !requests.isEmpty else { return [:] }
        try Task.checkCancellation()
        let key = ExactString(id)
        guard let expected = active[key], !expected.status.isTerminal else { throw CancellationError() }
        var record = expected
        var used = usedInputKeys[key] ?? []
        var wireKeys: [String: String] = [:]
        var addedRequests: [String: InputRequest] = [:]
        for requestKey in requests.keys.sorted() {
            var wire = requestKey
            var suffix = 2
            while used.contains(wire) {
                wire = "\(requestKey)#\(suffix)"
                suffix += 1
            }
            used.insert(wire)
            wireKeys[requestKey] = wire
            record.inputRequests[wire] = requests[requestKey]
            addedRequests[wire] = requests[requestKey]
        }
        usedInputKeys[key] = used
        nextToken += 1
        let token = nextToken
        let slot = ResponseSlot<[String: InputResponse]>()
        exchanges[key, default: [:]][token] = Exchange(
            wireKeys: wireKeys, pending: Set(wireKeys.values), slot: slot)
        record.status = .inputRequired
        record.lastUpdatedAt = Date()
        active[key] = record
        let mutation = recordMutation(for: key)
        let requestsToAdd = addedRequests
        let dead = removedInputKeys[key] ?? []
        try await persist(record, ifUnchangedFrom: expected, cancellable: true, reapply: {
            Self.pruneInputKeys(dead, from: &$0)
            for (wire, req) in requestsToAdd { $0.inputRequests[wire] = req }
            $0.status = .inputRequired
        }) { manager, outcome in
            switch outcome {
            case .updated(let finalRecord):
                guard let current = manager.active[key], !current.status.isTerminal else {
                    throw CancellationError()
                }
                manager.clearPersistedRemovedInputKeys(dead, for: key)
                manager.applyPersistedUpdate(finalRecord, key: key, mutation: mutation)
            case .terminal(let terminalRecord):
                manager.adoptTerminal(terminalRecord)
                throw CancellationError()
            case .missing:
                manager.adoptMissing(id)
                throw CancellationError()
            case .conflict(let latest):
                manager.exchanges[key]?[token] = nil
                manager.delivering[key]?.subtract(requestsToAdd.keys)
                slot.resolve(.failure(CancellationError()))
                if let current = manager.active[key], !current.status.isTerminal {
                    manager.removedInputKeys[key, default: []].formUnion(requestsToAdd.keys)
                    manager.lastPersistedStatusMessage[key] = latest.statusMessage
                    if manager.mutations[key] == mutation {
                        let reconciled = manager.reconciledWithExchanges(latest, key: key)
                        manager.active[key] = reconciled
                        manager.changed(reconciled)
                    } else {
                        var cleaned = current
                        for wire in requestsToAdd.keys { cleaned.inputRequests[wire] = nil }
                        manager.active[key] = manager.reconciledWithExchanges(cleaned, key: key)
                        manager.pendingObserverNotification.insert(key)
                        manager.wakeWaiters(latest.id)
                    }
                }
                throw MCPError.internalError("The task changed concurrently and could not be updated")
            case .failed(let error):
                manager.exchanges[key]?[token] = nil
                manager.delivering[key]?.subtract(requestsToAdd.keys)
                slot.resolve(.failure(CancellationError()))
                if let current = manager.active[key], !current.status.isTerminal {
                    manager.removedInputKeys[key, default: []].formUnion(requestsToAdd.keys)
                    var cleaned = current
                    for wire in requestsToAdd.keys { cleaned.inputRequests[wire] = nil }
                    manager.active[key] = manager.reconciledWithExchanges(cleaned, key: key)
                    manager.settleFailedMutation(key: key, id: id, mutation: mutation)
                }
                throw error
            }
        }

        return try await withTaskCancellationHandler {
            try await slot.value()
        } onCancel: {
            slot.resolve(.failure(CancellationError()))
            Task { await self.withdrawInput(id, token) }
        }
    }

    /// Withdraws the input requests of a `requestInput` call its caller
    /// cancelled while the task goes on.
    private func withdrawInput(_ id: String, _ token: Int) async {
        let key = ExactString(id)
        guard let exchange = exchanges[key]?.removeValue(forKey: token),
            let expected = active[key], !expected.status.isTerminal
        else { return }
        var record = expected
        let withdrawn = exchange.pending
        for requestKey in withdrawn { record.inputRequests[requestKey] = nil }
        delivering[key]?.subtract(withdrawn)
        removedInputKeys[key, default: []].formUnion(withdrawn)
        let dead = removedInputKeys[key] ?? []
        if record.inputRequests.isEmpty { record.status = .working }
        record.lastUpdatedAt = Date()
        active[key] = record
        let mutation = recordMutation(for: key)
        wakeWaiters(id)
        await persistNonTerminal(
            record, ifUnchangedFrom: expected, key: key, id: id, mutation: mutation, prunedInputKeys: dead
        ) {
            Self.pruneInputKeys(dead, from: &$0)
        }
    }

    /// Takes the outstanding input requests no `tasks/result` is sending
    /// yet, by the keys sent; they stay outstanding until answered.
    func claimInput(_ id: String) -> [String: InputRequest] {
        let key = ExactString(id)
        guard let record = active[key], !record.status.isTerminal else { return [:] }
        let taken = delivering[key] ?? []
        let claimed = record.inputRequests.filter { !taken.contains($0.key) }
        delivering[key, default: []].formUnion(claimed.keys)
        return claimed
    }

    /// Gives back claimed input requests that were not delivered, for the
    /// next `tasks/result`.
    func releaseInput(_ id: String, _ keys: some Sequence<String>) {
        delivering[ExactString(id)]?.subtract(keys)
    }

    /// Fails the calls waiting for the input requests `keys`: the client
    /// could not answer them.
    func failInput(_ id: String, _ keys: Set<String>, _ error: MCPError) async {
        let key = ExactString(id)
        delivering[key]?.subtract(keys)
        guard let expected = active[key], !expected.status.isTerminal else { return }
        var record = expected
        var removedKeys = keys
        for requestKey in keys { record.inputRequests[requestKey] = nil }
        for (token, exchange) in exchanges[key] ?? [:] where !exchange.pending.isDisjoint(with: keys) {
            exchanges[key]?[token] = nil
            for requestKey in exchange.pending {
                record.inputRequests[requestKey] = nil
                removedKeys.insert(requestKey)
            }
            exchange.slot.resolve(.failure(error))
        }
        delivering[key]?.subtract(removedKeys)
        removedInputKeys[key, default: []].formUnion(removedKeys)
        let dead = removedInputKeys[key] ?? []
        if record.inputRequests.isEmpty { record.status = .working }
        record.lastUpdatedAt = Date()
        active[key] = record
        let mutation = recordMutation(for: key)
        wakeWaiters(id)
        await persistNonTerminal(
            record, ifUnchangedFrom: expected, key: key, id: id, mutation: mutation, prunedInputKeys: dead
        ) {
            Self.pruneInputKeys(dead, from: &$0)
        }
    }

    /// Records the client's responses: keys the task does not wait for are
    /// ignored. A call that has all its responses resumes.
    ///
    /// - Throws: -32602 when a response does not fit its request; -32603 for
    ///   an unfinished task that runs in another process.
    func submit(_ id: String, _ responses: [String: InputResponse]) async throws {
        let key = ExactString(id)
        guard let expected = active[key] else {
            // Stored by another process: its work, and the calls that wait
            // for input, are not here.
            if let stored = try await store.record(id: id), stored.id.isExactly(id), !stored.status.isTerminal {
                throw MCPError.internalError("The task does not run in this process; its input cannot be delivered")
            }
            return
        }
        guard !expected.status.isTerminal else { return }
        var record = expected
        var accepted: [String: InputResponse] = [:]
        for (responseKey, response) in responses {
            // Only a key with the same code points answers a request.
            guard let request = record.inputRequests.exactValue(forKey: responseKey) else { continue }
            accepted[responseKey] = try Self.response(response, fitting: request, key: responseKey)
        }
        guard !accepted.isEmpty else { return }
        let acceptedKeys = Set(accepted.keys)
        for responseKey in acceptedKeys { record.inputRequests[responseKey] = nil }
        if record.inputRequests.isEmpty { record.status = .working }
        record.lastUpdatedAt = Date()
        active[key] = record
        let mutation = recordMutation(for: key)
        let acceptedResponses = accepted
        let dead = removedInputKeys[key] ?? []
        try await persist(record, ifUnchangedFrom: expected, reapply: {
            Self.pruneInputKeys(dead, from: &$0)
            for responseKey in acceptedKeys { $0.inputRequests[responseKey] = nil }
            if $0.inputRequests.isEmpty { $0.status = .working }
        }) { manager, outcome in
            switch outcome {
            case .updated(let finalRecord):
                guard let current = manager.active[key], !current.status.isTerminal else {
                    return
                }
                manager.delivering[key]?.subtract(acceptedKeys)
                var resumed: [(ResponseSlot<[String: InputResponse]>, [String: InputResponse])] = []
                for (token, var exchange) in manager.exchanges[key] ?? [:] {
                    for (callerKey, wire) in exchange.wireKeys {
                        guard let response = acceptedResponses[wire], exchange.pending.contains(wire) else { continue }
                        exchange.pending.remove(wire)
                        exchange.responses[callerKey] = response
                    }
                    if exchange.pending.isEmpty {
                        manager.exchanges[key]?[token] = nil
                        resumed.append((exchange.slot, exchange.responses))
                    } else {
                        manager.exchanges[key]?[token] = exchange
                    }
                }
                manager.clearPersistedRemovedInputKeys(dead, for: key)
                manager.applyPersistedUpdate(finalRecord, key: key, mutation: mutation)
                for (slot, responses) in resumed { slot.resolve(.success(responses)) }
            case .terminal(let terminalRecord):
                manager.adoptTerminal(terminalRecord)
            case .missing:
                manager.adoptMissing(id)
            case .conflict(let latest):
                if let current = manager.active[key], !current.status.isTerminal {
                    manager.lastPersistedStatusMessage[key] = latest.statusMessage
                    if manager.mutations[key] == mutation {
                        let reconciled = manager.reconciledWithExchanges(latest, key: key)
                        manager.active[key] = reconciled
                        manager.changed(reconciled)
                    } else {
                        var restored = current
                        let pending = manager.pendingExchangeKeys(for: key)
                        for responseKey in acceptedKeys where pending.contains(responseKey) {
                            if let request = latest.inputRequests[responseKey] {
                                restored.inputRequests[responseKey] = request
                            }
                        }
                        manager.active[key] = manager.reconciledWithExchanges(restored, key: key)
                        manager.pendingObserverNotification.insert(key)
                        manager.wakeWaiters(latest.id)
                    }
                }
                throw MCPError.internalError("The task changed concurrently and could not be updated")
            case .failed(let error):
                if let current = manager.active[key], !current.status.isTerminal {
                    var restored = current
                    let pending = manager.pendingExchangeKeys(for: key)
                    for responseKey in acceptedKeys where pending.contains(responseKey) {
                        if let request = expected.inputRequests[responseKey] {
                            restored.inputRequests[responseKey] = request
                        }
                    }
                    manager.active[key] = manager.reconciledWithExchanges(restored, key: key)
                    manager.settleFailedMutation(key: key, id: id, mutation: mutation)
                }
                throw error
            }
        }
    }

    /// A response read as the result of its request's method.
    private static func response(_ response: InputResponse, fitting request: InputRequest, key: String) throws
        -> InputResponse
    {
        let fits: Bool
        switch (request, response) {
        case (.elicitation, .elicitation), (.sampling, .sampling), (.listRoots, .roots), (.unknown, _):
            fits = true
        default:
            fits = false
        }
        if fits { return response }
        // Decoding by shape may have picked another kind: read it as a result of the request's method.
        if let value = try? Value(encoding: response),
            let typed = try? InputResponse(method: request.method, result: value)
        {
            return typed
        }
        throw MCPError.invalidParams("The response \"\(key)\" is not a result of \(request.method)")
    }

    /// Sets the task's status message.
    func setStatusMessage(_ id: String, _ message: String?) async {
        let key = ExactString(id)
        guard let expected = active[key], !expected.status.isTerminal else { return }
        var record = expected
        record.statusMessage = message
        record.lastUpdatedAt = Date()
        active[key] = record
        let mutation = recordMutation(for: key)
        let dead = removedInputKeys[key] ?? []
        await persistNonTerminal(
            record, ifUnchangedFrom: expected, key: key, id: id, mutation: mutation, prunedInputKeys: dead
        ) {
            $0.statusMessage = message
            Self.pruneInputKeys(dead, from: &$0)
        }
    }

    // MARK: Housekeeping

    private enum PersistOutcome: Sendable {
        case updated(TaskRecord)
        case terminal(TaskRecord)
        case missing
        case conflict(TaskRecord)
        case failed(any Error)
    }

    private static let maximumCASRetries = 8
    private static let maximumTerminalCASRetries = 32

    /// Persists `updated` conditionally against `expected`, retrying from a fresh
    /// store read on conflict, then runs `settle` on the actor in per-task FIFO
    /// order before unblocking the next queued store write for the same task.
    private func persist<T: Sendable>(
        _ updated: TaskRecord,
        ifUnchangedFrom expected: TaskRecord,
        maxRetries: Int = maximumCASRetries,
        cancellable: Bool = false,
        reapply: @escaping @Sendable (inout TaskRecord) -> Void,
        settle: @escaping @Sendable (isolated TaskManager, PersistOutcome) throws -> T
    ) async throws -> T {
        let key = ExactString(updated.id)
        let previous = persistingByTask[key]?.task
        nextPersistToken &+= 1
        let token = nextPersistToken
        let store = store
        let write = Task<Result<T, any Error>, Never> {
            await previous?.value
            let outcome = await Self.performPersist(
                store: store,
                updated: updated,
                ifUnchangedFrom: expected,
                maxRetries: maxRetries,
                cancellable: cancellable,
                reapply: reapply
            )
            let result = Result { try settle(self, outcome) }
            self.clearPersistSentinel(key: key, token: token)
            return result
        }
        persistingByTask[key] = (token: token, task: Task { _ = await write.value })
        if cancellable {
            return try await withTaskCancellationHandler {
                try await write.value.get()
            } onCancel: {
                write.cancel()
            }
        }
        return try await write.value.get()
    }

    private func clearPersistSentinel(key: ExactString, token: UInt64) {
        if persistingByTask[key]?.token == token {
            persistingByTask[key] = nil
        }
    }

    private func persistNonTerminal(
        _ updated: TaskRecord,
        ifUnchangedFrom expected: TaskRecord,
        key: ExactString,
        id: String,
        mutation: UInt64,
        prunedInputKeys: Set<String> = [],
        reapply: @escaping @Sendable (inout TaskRecord) -> Void
    ) async {
        try? await persist(updated, ifUnchangedFrom: expected, reapply: reapply) { manager, outcome in
            manager.settleNonTerminalUpdate(
                outcome, key: key, id: id, mutation: mutation, prunedInputKeys: prunedInputKeys)
        }
    }

    private static func performPersist(
        store: any TaskStore,
        updated: TaskRecord,
        ifUnchangedFrom expected: TaskRecord,
        maxRetries: Int,
        cancellable: Bool,
        reapply: @Sendable (inout TaskRecord) -> Void
    ) async -> PersistOutcome {
        do {
            if cancellable { try Task.checkCancellation() }
            if try await store.update(updated, ifUnchangedFrom: expected) {
                return .updated(updated)
            }
            for attempt in 0..<maxRetries {
                if attempt > 0 { await Task.yield() }
                if cancellable { try Task.checkCancellation() }
                guard var fresh = try await store.record(id: updated.id), fresh.id.isExactly(updated.id) else {
                    return .missing
                }
                if fresh.status.isTerminal {
                    return .terminal(fresh)
                }
                let expectedFresh = fresh
                reapply(&fresh)
                fresh.lastUpdatedAt = Date()
                if cancellable { try Task.checkCancellation() }
                if try await store.update(fresh, ifUnchangedFrom: expectedFresh) {
                    return .updated(fresh)
                }
            }
            if cancellable { try Task.checkCancellation() }
            if let latest = try await store.record(id: updated.id), latest.id.isExactly(updated.id) {
                return latest.status.isTerminal ? .terminal(latest) : .conflict(latest)
            }
            return .missing
        } catch {
            return .failed(error)
        }
    }

    /// Adopts a terminal record written by another manager on a shared store.
    private func adoptTerminal(_ record: TaskRecord) {
        let key = ExactString(record.id)
        let wasActive = active[key] != nil
        lifetimes.removeValue(forKey: key)?.finish()
        deferredWork[key] = nil
        work.removeValue(forKey: key)?.task.cancel()
        let pending = exchanges.removeValue(forKey: key) ?? [:]
        for exchange in pending.values { exchange.slot.resolve(.failure(CancellationError())) }
        active[key] = record
        retire(record.id)
        if wasActive {
            changed(record)
        }
    }

    /// Cleans up local state for a task that disappeared from the store.
    private func adoptMissing(_ id: String) {
        let key = ExactString(id)
        lifetimes.removeValue(forKey: key)?.finish()
        deferredWork[key] = nil
        work.removeValue(forKey: key)?.task.cancel()
        let pending = exchanges.removeValue(forKey: key) ?? [:]
        for exchange in pending.values { exchange.slot.resolve(.failure(CancellationError())) }
        active[key] = nil
        retire(id)
    }

    /// Removes expired tasks from the store and ends their work.
    private func sweep() async {
        guard let expired = try? await store.removeExpired(asOf: Date()) else { return }
        await expire(expired)
    }

    /// Expires the tasks of `active` whose lifetime ended.
    private func expireActive() async {
        let now = Date()
        let expired = active.values.filter { $0.isExpired(at: now) }.map(\.id)
        guard !expired.isEmpty else { return }
        await expire(expired)
        for id in expired { try? await store.remove(id: id) }
    }

    /// Ends the lifetime of the task with `id` now, as its TTL passing
    /// would. Tests use it to expire a task at a chosen point.
    func expireNow(_ id: String) async {
        await expire([id])
        try? await store.remove(id: id)
    }

    /// Ends the work of tasks whose lifetime ended.
    private func expire(_ ids: [String]) async {
        for id in ids {
            adoptMissing(id)
        }
    }

    /// Resolves and forgets the waiters for the next change of a task.
    private func wakeWaiters(_ id: String) {
        for slot in (changeWaiters.removeValue(forKey: ExactString(id)) ?? [:]).values {
            slot.resolve(.success(()))
        }
    }

    private func changed(_ record: TaskRecord) {
        pendingObserverNotification.remove(ExactString(record.id))
        wakeWaiters(record.id)
        for observer in observers.values {
            observer.yield(record)
        }
    }
}

// MARK: - Handler API

/// The handle a task's work uses to talk to its client.
///
/// When the request does not run as a task, the work runs inline with the
/// request; ``taskID`` is then `nil`.
public struct TaskContext: Sendable {
    /// The task's identifier; `nil` when the work runs inline.
    public let taskID: String?
    /// The context of the request that started the work.
    public let handlerContext: Server.HandlerContext

    let manager: TaskManager?
    /// Sends input requests to the client directly (handshake connections).
    let bridge: InputBridge?
    /// Sends progress for the request's progress token.
    var progress: ProgressReporter?

    init(
        taskID: String?, handlerContext: Server.HandlerContext, manager: TaskManager?, bridge: InputBridge?,
        progress: ProgressReporter? = nil
    ) {
        self.taskID = taskID
        self.handlerContext = handlerContext
        self.manager = manager
        self.bridge = bridge
        self.progress = progress
    }

    /// Whether the work runs as a task.
    public var isTask: Bool { taskID != nil }

    /// Reports progress for the request's progress token, if the client
    /// sent one.
    ///
    /// At 2025-11-25 the token stays valid until the task reaches a
    /// terminal status, after which this throws ``MCPError/requestFinished``;
    /// tasks at 2026-07-28 report no progress, so this does nothing in them.
    ///
    /// - Parameters:
    ///   - progress: The progress so far.
    ///   - total: The total amount of work, if known.
    ///   - message: An optional human-readable status message.
    /// - Throws: ``MCPError/requestFinished`` after the task or request finishes;
    ///   `CancellationError` if cancelled; ``MCPError/notConnected`` when the
    ///   server is disconnected; or a transport error.
    public func reportProgress(_ progress: Double, total: Double? = nil, message: String? = nil) async throws {
        try await self.progress?(progress, total, message)
    }

    /// Asks the client for input and waits for the responses, keyed as
    /// `requests` were.
    ///
    /// In a task the requests are reported to the client with the task; the
    /// SDK renames a key the task used before, so each key stays unique. Run
    /// inline at 2026-07-28 the work cannot ask for input: it throws -32021
    /// naming the tasks extension.
    ///
    /// - Parameter requests: The input requests to send, keyed by caller-chosen identifiers.
    /// - Returns: The client's responses, under the same keys.
    /// - Throws: ``MCPError/missingRequiredClientCapabilities(_:message:)`` (-32021)
    ///   when the client did not declare a capability the requests need;
    ///   ``MCPError/internalError(_:)`` (-32603) when a sampling request breaks
    ///   the message rules for tools; `CancellationError` when the task is cancelled.
    public func requestInput(_ requests: [String: InputRequest]) async throws -> [String: InputResponse] {
        try Server.checkInputRequests(
            requests,
            method: handlerContext.method.isEmpty ? CallTool.name : handlerContext.method,
            declared: handlerContext.clientCapabilities)
        if let taskID, let manager {
            return try await manager.requestInput(taskID, requests)
        }
        if let bridge {
            return try await bridge(requests)
        }
        throw MCPError.missingRequiredClientCapabilities(
            .init(extensions: [ExtensionID.tasks: [:]]),
            message: "Asking for input during this request needs the \(ExtensionID.tasks) extension")
    }

    /// Asks the user for input with a form elicitation.
    ///
    /// - Parameters:
    ///   - message: The message to display to the user.
    ///   - requestedSchema: The JSON schema describing the expected response.
    ///   - meta: Optional request metadata.
    /// - Returns: The elicitation result containing the user's action and optional content.
    /// - Throws: ``MCPError/missingRequiredClientCapabilities(_:message:)`` when
    ///   the client did not declare form elicitation or tasks support;
    ///   ``MCPError/internalError(_:)`` if the client returns no elicitation result;
    ///   `CancellationError` when the task is cancelled; or any error from ``requestInput(_:)``.
    public func requestElicitation(
        message: String,
        requestedSchema: Elicitation.RequestedSchema = .init(),
        meta: Metadata? = nil
    ) async throws -> CreateElicitation.Result {
        let key = "elicitation"
        let responses = try await requestInput([
            key: .elicitation(.form(.init(message: message, requestedSchema: requestedSchema, meta: meta)))
        ])
        guard let result = responses[key]?.elicitation else {
            throw MCPError.internalError("The client returned no elicitation result")
        }
        return result
    }

    /// Directs the user to `url` with a URL-mode elicitation.
    ///
    /// - Parameters:
    ///   - message: The message to display to the user.
    ///   - url: The URL to direct the user to.
    ///   - elicitationID: Unique identifier for this elicitation.
    ///   - meta: Optional request metadata.
    /// - Returns: The elicitation result containing the user's action.
    /// - Throws: ``MCPError/missingRequiredClientCapabilities(_:message:)`` when
    ///   the client did not declare URL elicitation or tasks support;
    ///   ``MCPError/internalError(_:)`` if the client returns no elicitation result;
    ///   `CancellationError` when the task is cancelled; or any error from ``requestInput(_:)``.
    public func requestElicitation(
        message: String,
        url: URL,
        elicitationID: String,
        meta: Metadata? = nil
    ) async throws -> CreateElicitation.Result {
        let key = "elicitation"
        let responses = try await requestInput([
            key: .elicitation(
                .url(
                    .init(
                        message: message,
                        url: url.absoluteString,
                        elicitationID: elicitationID,
                        meta: meta
                    )
                )
            )
        ])
        guard let result = responses[key]?.elicitation else {
            throw MCPError.internalError("The client returned no elicitation result")
        }
        return result
    }

    /// Suspends until the task finishes, for work that hands the task to
    /// another system.
    ///
    /// The external system finishes the task with ``TaskManager/complete(id:with:)``
    /// or ``TaskManager/fail(id:with:)``. When the task finishes, this method
    /// throws `CancellationError` while the task keeps the outcome it was given.
    ///
    /// - Returns: This method never returns normally.
    /// - Throws: ``MCPError/internalError(_:)`` (-32603) when the work runs inline,
    ///   where nothing can finish it, or `CancellationError` when the task finishes
    ///   or is cancelled.
    public func waitUntilFinished() async throws -> Never {
        guard isTask else { throw MCPError.internalError("The work does not run as a task") }
        while true { try await Task.sleep(for: .seconds(3600)) }
    }

    /// Sets the task's status message; does nothing when running inline.
    ///
    /// - Parameter message: The human-readable status message, or `nil` to clear it.
    public func setStatusMessage(_ message: String?) async {
        guard let taskID, let manager else { return }
        await manager.setStatusMessage(taskID, message)
    }
}

typealias InputBridge = @Sendable ([String: InputRequest]) async throws -> [String: InputResponse]
typealias ProgressReporter = @Sendable (Double, Double?, String?) async throws -> Void

/// What the server knows about a `tools/call` that may run as a task.
struct TaskRuntime: Sendable {
    let manager: TaskManager
    /// The generation of the request.
    let generation: TaskGeneration
    /// Whether the client can receive a task for this request: it declared
    /// the extension (2026-07-28) or augmented the request (2025-11-25).
    let accepted: Bool
    /// The lifetime the client asked for (2025-11-25).
    let requestedTTL: Duration?
    /// The tool's declared support.
    let support: TaskSupport
    /// Called with each task created for the request.
    var created: (@Sendable (TaskRecord) async -> Void)?
}

extension Server.HandlerContext {
    /// Runs `body` as a task when the client can use one, and inline otherwise.
    ///
    /// Call it from a `tools/call` handler of a server set up with
    /// ``Server/serveTasks(with:)``, and return its result. A task is created
    /// when the client declared the `io.modelcontextprotocol/tasks` extension
    /// (2026-07-28) or asked for one with `task` (2025-11-25); the result
    /// then describes the task, and `body` runs on after the handler
    /// returned. Otherwise, and when the manager's limits are reached for a
    /// tool that does not require tasks, `body` runs inline and its result is
    /// returned.
    ///
    /// The tool's `execution.taskSupport` in `tools/list` decides which
    /// clients may call it: with ``TaskSupport/required``, a client that
    /// cannot use tasks is refused before the handler runs.
    ///
    /// - Parameters:
    ///   - timeToLive: The task's lifetime when the client asks for none;
    ///     defaults to the manager's.
    ///   - pollInterval: How long clients should wait between polls;
    ///     defaults to the manager's.
    ///   - body: The work. Its errors fail the task: an ``MCPError`` as is,
    ///     any other as -32603. Cancelling the task cancels it.
    /// - Returns: A ``CallTool/Result`` describing the created task when running
    ///   as a task, or the result returned by `body` when running inline.
    /// - Throws: ``MCPError/internalError(_:)`` when task limits are reached for
    ///   a required or 2025-11-25 task or when the ``TaskStore`` fails to persist
    ///   the new task (``MCPError`` and `CancellationError` from the store are
    ///   rethrown unchanged), or any error thrown by `body` when running inline.
    public func runAsTask(
        timeToLive: Duration? = nil,
        pollInterval: Duration? = nil,
        _ body: @escaping @Sendable (TaskContext) async throws -> CallTool.Result
    ) async throws -> CallTool.Result {
        var plain = self
        plain.taskRuntime = nil
        plain.inputBridge = nil
        let inlineContext = plain
        let inlineProgress: ProgressReporter? =
            server != nil
            ? { @Sendable progress, total, message in
                try await inlineContext.reportProgress(progress, total: total, message: message)
            }
            : nil
        guard let runtime = taskRuntime, runtime.accepted, let protocolVersion else {
            return try await body(
                TaskContext(
                    taskID: nil, handlerContext: inlineContext, manager: nil, bridge: inputBridge,
                    progress: inlineProgress))
        }
        let createdRecord: TaskRecord?
        do {
            createdRecord = try await runtime.manager.create(
                context: self,
                method: method.isEmpty ? CallTool.name : method,
                protocolVersion: protocolVersion,
                requestedTTL: runtime.requestedTTL,
                ttl: timeToLive,
                pollInterval: pollInterval)
        } catch let error as MCPError {
            throw error
        } catch let error as CancellationError {
            throw error
        } catch where Task.isCancelled {
            throw CancellationError()
        } catch {
            if let server {
                await server.logger?.error("Task store failed to create task", metadata: ["error": "\(LogRedaction.error(error))"])
            }
            throw MCPError.internalError("Failed to create task")
        }
        guard let record = createdRecord else {
            if runtime.support == .required || runtime.generation == .v1 {
                throw MCPError.internalError("Too many tasks are running; try again later")
            }
            return try await body(
                TaskContext(
                    taskID: nil, handlerContext: inlineContext, manager: nil, bridge: inputBridge,
                    progress: inlineProgress))
        }
        let taskLifetime = await runtime.manager.lifetime(for: record.id)
        await runtime.created?(record)
        let taskProgress: ProgressReporter?
        if runtime.generation == .v1 {
            let token = meta?.progressToken
            let serverRef = self.server
            taskProgress = { [weak serverRef] progress, total, message in
                try taskLifetime.check()
                try Task.checkCancellation()
                guard let token else { return }
                guard let serverRef else { throw MCPError.notConnected }
                try await serverRef.sendTaskProgress(
                    token: token,
                    progress: progress,
                    total: total,
                    message: message,
                    lifetime: taskLifetime
                )
            }
        } else {
            taskProgress = nil
        }
        let context = TaskContext(
            taskID: record.id, handlerContext: inlineContext, manager: runtime.manager, bridge: nil,
            progress: taskProgress)
        await runtime.manager.start(record.id, body, context: context)
        return CallTool.Result.creating(record.snapshot(detailed: false))
    }
}

// MARK: - Presets

extension TaskManager.Configuration: ExpressibleByArrayLiteral {
    /// The default task manager configuration.
    public static let `default` = TaskManager.Configuration()

    /// A single configuration option used to construct ``TaskManager/Configuration``
    /// from an array or array literal.
    ///
    /// Open type: new static members can appear in minor releases.
    public struct Option: Hashable, Sendable {
        fileprivate enum Storage: Hashable, Sendable {
            case defaultTimeToLive(Duration?)
            case maximumTimeToLive(Duration?)
            case pollInterval(Duration)
            case maximumActiveTasks(Int)
            case maximumActiveTasksPerPrincipal(Int)
            case sendsStatusNotifications(Bool)
        }

        fileprivate let storage: Storage

        private init(_ storage: Storage) {
            self.storage = storage
        }

        /// Sets the default lifetime of a task when the client asks for none (`nil` for no limit).
        ///
        /// - Parameter duration: See ``TaskManager/Configuration/defaultTimeToLive``.
        /// - Returns: A configuration option setting ``TaskManager/Configuration/defaultTimeToLive``.
        public static func defaultTimeToLive(_ duration: Duration?) -> Option {
            Option(.defaultTimeToLive(duration))
        }

        /// Sets the longest lifetime a task may have (`nil` for no limit).
        ///
        /// - Parameter duration: See ``TaskManager/Configuration/maximumTimeToLive``.
        /// - Returns: A configuration option setting ``TaskManager/Configuration/maximumTimeToLive``.
        public static func maximumTimeToLive(_ duration: Duration?) -> Option {
            Option(.maximumTimeToLive(duration))
        }

        /// Sets how long clients should wait between polls.
        ///
        /// - Parameter interval: See ``TaskManager/Configuration/pollInterval``.
        /// - Returns: A configuration option setting ``TaskManager/Configuration/pollInterval``.
        public static func pollInterval(_ interval: Duration) -> Option {
            Option(.pollInterval(interval))
        }

        /// Sets the maximum number of tasks running at once.
        ///
        /// - Parameter limit: See ``TaskManager/Configuration/maximumActiveTasks``.
        /// - Returns: A configuration option setting ``TaskManager/Configuration/maximumActiveTasks``.
        public static func maximumActiveTasks(_ limit: Int) -> Option {
            Option(.maximumActiveTasks(limit))
        }

        /// Sets the maximum number of tasks one principal may run at once.
        ///
        /// - Parameter limit: See ``TaskManager/Configuration/maximumActiveTasksPerPrincipal``.
        /// - Returns: A configuration option setting
        ///   ``TaskManager/Configuration/maximumActiveTasksPerPrincipal``.
        public static func maximumActiveTasksPerPrincipal(_ limit: Int) -> Option {
            Option(.maximumActiveTasksPerPrincipal(limit))
        }

        /// Sets whether the server sends `notifications/tasks/status` for 2025-11-25 tasks.
        ///
        /// - Parameter sends: See ``TaskManager/Configuration/sendsStatusNotifications``.
        /// - Returns: A configuration option setting
        ///   ``TaskManager/Configuration/sendsStatusNotifications``.
        public static func sendsStatusNotifications(_ sends: Bool) -> Option {
            Option(.sendsStatusNotifications(sends))
        }
    }

    /// Creates a task manager configuration starting from ``default`` and applying
    /// `options` in order (later options overwrite earlier ones for the same setting).
    ///
    /// - Parameter options: The configuration options to apply.
    public init(_ options: [Option]) {
        var config = Self()
        for option in options {
            switch option.storage {
            case .defaultTimeToLive(let duration):
                config.defaultTimeToLive = duration
            case .maximumTimeToLive(let duration):
                config.maximumTimeToLive = duration
            case .pollInterval(let interval):
                config.pollInterval = interval
            case .maximumActiveTasks(let limit):
                config.maximumActiveTasks = limit
            case .maximumActiveTasksPerPrincipal(let limit):
                config.maximumActiveTasksPerPrincipal = limit
            case .sendsStatusNotifications(let sends):
                config.sendsStatusNotifications = sends
            }
        }
        self = config
    }

    /// Creates a task manager configuration from an array literal of options.
    ///
    /// - Parameter elements: The configuration options to apply.
    public init(arrayLiteral elements: Option...) {
        self.init(elements)
    }
}
