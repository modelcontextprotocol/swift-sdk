import Foundation

// Tasks: long-running requests the client polls instead of waiting on.
//
// Two generations share one model:
// - v1 (SEP-1686) is part of protocol 2025-11-25. The client augments a
//   `tools/call` with `task`, polls `tasks/get`, reads the outcome with
//   `tasks/result`, and the server sends its own requests for input.
// - v2 (SEP-2663) is the `io.modelcontextprotocol/tasks` extension at
//   2026-07-28. The server decides whether to create a task, `tasks/get`
//   inlines the outcome, and input travels as `inputRequests` answered with
//   `tasks/update`.
// A task created at one generation is only read through that generation.

/// Identifiers of protocol extensions (SEP-2133), the keys of
/// `capabilities.extensions`.
public enum ExtensionID {
    /// The tasks extension (SEP-2663).
    public static let tasks = "io.modelcontextprotocol/tasks"
}

/// The wire generation of a task.
enum TaskGeneration: Hashable, Sendable {
    /// SEP-1686, protocol 2025-11-25.
    case v1
    /// SEP-2663, protocol 2026-07-28 and later.
    case v2
}

/// Stores a value that takes no part in the equality and hash of the type
/// that holds it.
@propertyWrapper
struct EqualityIgnored<Value: Sendable>: Hashable, Sendable {
    var wrappedValue: Value

    init(wrappedValue: Value) { self.wrappedValue = wrappedValue }

    static func == (lhs: Self, rhs: Self) -> Bool { true }
    func hash(into hasher: inout Hasher) {}
}

/// The state of a task.
///
/// Open to values this SDK does not know, so a peer's new status does not
/// fail the task.
public struct TaskStatus: RawRepresentable, Hashable, Codable, Sendable,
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

    /// The request is being processed.
    public static let working: TaskStatus = "working"
    /// The server needs input from the client before it can go on.
    public static let inputRequired: TaskStatus = "input_required"
    /// The request finished; the task holds its result.
    public static let completed: TaskStatus = "completed"
    /// The request failed with a protocol error. At 2025-11-25 a tool that
    /// reports an error (`isError`) also fails its task.
    public static let failed: TaskStatus = "failed"
    /// The task was cancelled before it finished.
    public static let cancelled: TaskStatus = "cancelled"

    /// Whether the task can no longer change: completed, failed or cancelled.
    public var isTerminal: Bool {
        self == .completed || self == .failed || self == .cancelled
    }
}

/// Whether a tool runs as a task (`Tool.Execution.taskSupport`).
///
/// Open to values this SDK does not know; an unknown value is treated as
/// ``forbidden``.
public struct TaskSupport: RawRepresentable, Hashable, Codable, Sendable,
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

    /// The tool never runs as a task. The default.
    public static let forbidden: TaskSupport = "forbidden"
    /// The tool may run as a task.
    public static let optional: TaskSupport = "optional"
    /// The tool runs only as a task: a client that cannot use tasks is
    /// refused.
    public static let required: TaskSupport = "required"

    /// The support to act on: an unknown value is ``forbidden``.
    var known: TaskSupport {
        self == .optional || self == .required ? self : .forbidden
    }
}

/// The `task` member of a request the client augments to run as a task
/// (protocol 2025-11-25).
public struct TaskMetadata: Hashable, Codable, Sendable {
    /// How long the client wants the server to keep the task. The server may
    /// keep it for less.
    public var timeToLive: Duration?

    /// Creates the `task` member of a request.
    ///
    /// - Parameter timeToLive: See ``timeToLive``.
    public init(timeToLive: Duration? = nil) {
        self.timeToLive = timeToLive
    }

    private enum CodingKeys: String, CodingKey {
        case timeToLive = "ttl"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        timeToLive = container.decodeDuration(forKey: .timeToLive)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeMilliseconds(timeToLive, forKey: .timeToLive)
    }
}

/// A task as the server reports it: the result that creates it, the result
/// of `tasks/get`, and the parameters of task status notifications.
///
/// The SDK encodes it in the form of the task's protocol version: at
/// 2025-11-25 `ttl` and `pollInterval` and no outcome; at 2026-07-28
/// `ttlMs` and `pollIntervalMs`, and from `tasks/get` the outcome:
/// ``inputRequests`` while the task waits for input, ``result`` once it
/// completed and ``error`` once it failed. Decoding accepts both forms.
public struct TaskSnapshot: Hashable, Sendable {
    /// The task's identifier, chosen by the server.
    public var taskID: String
    /// The task's state.
    public var status: TaskStatus
    /// A human-readable description of the state.
    public var statusMessage: String?
    /// When the task was created.
    public var createdAt: Date
    /// When the task last changed.
    public var lastUpdatedAt: Date
    /// How long the server keeps the task after it was created; `nil` when it
    /// does not say.
    public var timeToLive: Duration?
    /// How long the client should wait between polls.
    public var pollInterval: Duration?
    /// The requests the client must fulfill, keyed by names the server
    /// chooses (2026-07-28, while the status is ``TaskStatus/inputRequired``).
    /// Encoding leaves out a URL-mode `elicitationId`, which 2026-07-28 removed.
    public var inputRequests: [String: InputRequest]?
    /// The result of the request (2026-07-28, once the task completed): for
    /// a tool call, a `CallTool.Result`, see ``callToolResult``.
    public var result: Value?
    /// The error the request failed with (2026-07-28, once the task failed).
    public var error: MCPError?
    /// Metadata.
    public var meta: Metadata?

    /// The form the task is encoded in. Not part of equality: it doesn't
    /// change what the task is.
    @EqualityIgnored var generation: TaskGeneration

    /// Creates a task in its 2026-07-28 form.
    ///
    /// - Parameters:
    ///   - taskID: See ``taskID``.
    ///   - status: See ``status``.
    ///   - createdAt: See ``createdAt``.
    ///   - statusMessage: See ``statusMessage``.
    ///   - lastUpdatedAt: See ``lastUpdatedAt``. Defaults to `createdAt`.
    ///   - timeToLive: See ``timeToLive``.
    ///   - pollInterval: See ``pollInterval``.
    ///   - inputRequests: See ``inputRequests``.
    ///   - result: See ``result``.
    ///   - error: See ``error``.
    ///   - meta: See ``meta``.
    public init(
        taskID: String,
        status: TaskStatus,
        createdAt: Date,
        statusMessage: String? = nil,
        lastUpdatedAt: Date? = nil,
        timeToLive: Duration? = nil,
        pollInterval: Duration? = nil,
        inputRequests: [String: InputRequest]? = nil,
        result: Value? = nil,
        error: MCPError? = nil,
        meta: Metadata? = nil
    ) {
        self.taskID = taskID
        self.status = status
        self.createdAt = createdAt
        self.statusMessage = statusMessage
        self.lastUpdatedAt = lastUpdatedAt ?? createdAt
        self.timeToLive = timeToLive
        self.pollInterval = pollInterval
        self.inputRequests = inputRequests
        self.result = result
        self.error = error
        self.meta = meta
        self.generation = .v2
    }

    /// ``result`` as a tool call result; `nil` when absent or of another shape.
    ///
    /// - Complexity: Decodes ``result`` through JSON into `CallTool.Result` on each read.
    public var callToolResult: CallTool.Result? {
        try? decodedCallToolResult()
    }

    /// Decodes a present tool result, preserving failures for task callers.
    func decodedCallToolResult() throws -> CallTool.Result? {
        guard let result else { return nil }
        return try decodeResponseResult(result, as: CallTool.Result.self)
    }

    /// The same task in the form of `generation`, without the members that
    /// form does not have.
    func shaped(as generation: TaskGeneration) -> TaskSnapshot {
        var copy = self
        copy.generation = generation
        if generation == .v1 {
            copy.inputRequests = nil
            copy.result = nil
            copy.error = nil
        }
        return copy
    }

    /// The task without its outcome, as the result that creates it.
    var withoutOutcome: TaskSnapshot {
        var copy = self
        copy.inputRequests = nil
        copy.result = nil
        copy.error = nil
        return copy
    }
}

extension TaskSnapshot: Codable {
    private enum CodingKeys: String, CodingKey {
        case taskID = "taskId"
        case status, statusMessage, createdAt, lastUpdatedAt
        case ttl, ttlMs, pollInterval, pollIntervalMs
        case inputRequests, result, error
        case meta = "_meta"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        taskID = try container.decode(String.self, forKey: .taskID)
        status = try container.decode(TaskStatus.self, forKey: .status)
        statusMessage = try? container.decodeIfPresent(String.self, forKey: .statusMessage)
        guard let createdAtString = try container.decodeIfPresent(String.self, forKey: .createdAt),
            let created = TaskTimestamp.date(from: createdAtString)
        else {
            throw DecodingError.dataCorruptedError(
                forKey: .createdAt, in: container,
                debugDescription: "createdAt must be an ISO 8601 timestamp")
        }
        createdAt = created
        if let lastUpdatedAtString = try container.decodeIfPresent(String.self, forKey: .lastUpdatedAt) {
            guard let updated = TaskTimestamp.date(from: lastUpdatedAtString) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .lastUpdatedAt, in: container,
                    debugDescription: "lastUpdatedAt must be an ISO 8601 timestamp")
            }
            lastUpdatedAt = updated
        } else {
            lastUpdatedAt = created
        }
        let isV1 =
            !container.contains(.ttlMs) && !container.contains(.pollIntervalMs)
            && (container.contains(.ttl) || container.contains(.pollInterval))
        generation = isV1 ? .v1 : .v2
        timeToLive = container.decodeDuration(forKey: isV1 ? .ttl : .ttlMs)
        pollInterval = container.decodeDuration(forKey: isV1 ? .pollInterval : .pollIntervalMs)
        inputRequests = try container.decodeIfPresent([String: InputRequest].self, forKey: .inputRequests)
        result = try container.decodeIfPresent(Value.self, forKey: .result)
        error = try container.decodeIfPresent(MCPError.self, forKey: .error)
        meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(taskID, forKey: .taskID)
        try container.encode(status, forKey: .status)
        try container.encodeIfPresent(statusMessage, forKey: .statusMessage)
        try container.encode(TaskTimestamp.string(from: createdAt), forKey: .createdAt)
        try container.encode(TaskTimestamp.string(from: lastUpdatedAt), forKey: .lastUpdatedAt)
        switch generation {
        case .v1:
            // `ttl` is required, `null` for an unlimited lifetime.
            try container.encodeMillisecondsOrNull(timeToLive, forKey: .ttl)
            try container.encodeMilliseconds(pollInterval, forKey: .pollInterval)
        case .v2:
            try container.encodeMillisecondsOrNull(timeToLive, forKey: .ttlMs)
            try container.encodeMilliseconds(pollInterval, forKey: .pollIntervalMs)
            // v2 is 2026-07-28, which removed `elicitationId` from URL-mode elicitations.
            try container.encodeIfPresent(
                inputRequests?.mapValues(\.shapedForStateless), forKey: .inputRequests)
            try container.encodeIfPresent(result, forKey: .result)
            try container.encodeIfPresent(error, forKey: .error)
        }
        try container.encodeIfPresent(meta, forKey: .meta)
    }
}

// MARK: - Methods

/// Reads the state of a task: `tasks/get`.
///
/// At 2026-07-28 the result also carries the task's outcome or the input it
/// waits for.
public enum GetTask: Method {
    public static let name = "tasks/get"

    /// The parameters of `tasks/get`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The task to read.
        public var taskID: String

        /// Creates the parameters of a `tasks/get` request.
        ///
        /// - Parameter taskID: See ``taskID``.
        public init(taskID: String) {
            self.taskID = taskID
        }

        private enum CodingKeys: String, CodingKey {
            case taskID = "taskId"
        }
    }

    public typealias Result = TaskSnapshot
}

extension GetTask.Parameters: PlainObjectMetaParameters {}

/// Answers the input requests of a task: `tasks/update` (2026-07-28).
///
/// The result is an acknowledgement carrying only optional `_meta`; the task's
/// new state is read with ``GetTask``. Responses under keys the task does not
/// wait for are ignored.
public enum UpdateTask: Method {
    public static let name = "tasks/update"

    /// The parameters of `tasks/update`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The task to answer.
        public var taskID: String
        /// The responses, keyed as the task's `inputRequests` were. Any
        /// subset of the outstanding requests may be answered.
        public var inputResponses: [String: InputResponse]

        /// Creates the parameters of a `tasks/update` request.
        ///
        /// - Parameters:
        ///   - taskID: See ``taskID``.
        ///   - inputResponses: See ``inputResponses``.
        public init(taskID: String, inputResponses: [String: InputResponse]) {
            self.taskID = taskID
            self.inputResponses = inputResponses
        }

        private enum CodingKeys: String, CodingKey {
            case taskID = "taskId"
            case inputResponses
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            taskID = try container.decode(String.self, forKey: .taskID)
            inputResponses = try MRTR.decodeInputResponses(container, forKey: .inputResponses) ?? [:]
        }
    }

    /// The result of `tasks/update`.
    public struct Result: Hashable, Codable, Sendable {
        /// Optional metadata about this result.
        public var meta: Metadata?

        /// Creates a `tasks/update` result.
        ///
        /// - Parameter meta: See ``meta``.
        public init(meta: Metadata? = nil) {
            self.meta = meta
        }

        private enum CodingKeys: String, CodingKey {
            case meta = "_meta"
        }
    }

    /// Creates a `tasks/update` acknowledgement response.
    ///
    /// - Parameters:
    ///   - id: The ID of the request being answered.
    ///   - meta: Optional result metadata.
    /// - Returns: A success response carrying ``Result``.
    public static func response(id: ID, meta: Metadata? = nil) -> Response<Self> {
        Response(id: id, result: Result(meta: meta))
    }
}

extension UpdateTask.Parameters: PlainObjectMetaParameters {}

extension UpdateTask.Result: SimpleStatelessResult {}

/// Asks the server to cancel a task: `tasks/cancel`.
///
/// At 2025-11-25 the result is the cancelled task, and a task that already
/// finished cannot be cancelled (-32602). At 2026-07-28 the result is an
/// acknowledgement carrying only optional `_meta`, for a finished task too;
/// the new state is read with ``GetTask``.
public enum CancelTask: Method {
    public static let name = "tasks/cancel"

    /// The parameters of `tasks/cancel`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The task to cancel.
        public var taskID: String

        /// Creates the parameters of a `tasks/cancel` request.
        ///
        /// - Parameter taskID: See ``taskID``.
        public init(taskID: String) {
            self.taskID = taskID
        }

        private enum CodingKeys: String, CodingKey {
            case taskID = "taskId"
        }
    }

    /// The result of `tasks/cancel`.
    public struct Result: Hashable, Codable, Sendable {
        /// Single source of truth so a task-backed result can never hold stale
        /// acknowledgement metadata.
        private enum Storage: Hashable, Sendable {
            case task(TaskSnapshot)
            case acknowledgement(Metadata?)
        }

        private var storage: Storage

        /// The cancelled task (2025-11-25); `nil` for the acknowledgement of
        /// 2026-07-28.
        ///
        /// Assigning a new value replaces the stored variant and its metadata
        /// rather than carrying prior ``meta`` across transitions.
        public var task: TaskSnapshot? {
            get {
                if case .task(let snapshot) = storage { return snapshot }
                return nil
            }
            set {
                if let snapshot = newValue {
                    storage = .task(snapshot)
                } else if case .task = storage {
                    storage = .acknowledgement(nil)
                }
            }
        }

        /// Optional metadata (`_meta`).
        ///
        /// When ``task`` is non-`nil`, reads and writes ``TaskSnapshot/meta``.
        public var meta: Metadata? {
            get {
                switch storage {
                case .task(let snapshot): return snapshot.meta
                case .acknowledgement(let meta): return meta
                }
            }
            set {
                switch storage {
                case .task(var snapshot):
                    snapshot.meta = newValue
                    storage = .task(snapshot)
                case .acknowledgement:
                    storage = .acknowledgement(newValue)
                }
            }
        }

        /// Creates the result of a `tasks/cancel` request.
        ///
        /// - Parameters:
        ///   - task: See ``task``.
        ///   - meta: See ``meta``. When `task` is non-`nil` and `meta` is non-`nil`,
        ///     `meta` sets ``TaskSnapshot/meta`` on the stored task.
        public init(task: TaskSnapshot? = nil, meta: Metadata? = nil) {
            if var task {
                if let meta {
                    task.meta = meta
                }
                self.storage = .task(task)
            } else {
                self.storage = .acknowledgement(meta)
            }
        }

        private enum CodingKeys: String, CodingKey {
            case taskID = "taskId"
            case meta = "_meta"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if container.contains(.taskID) {
                storage = .task(try TaskSnapshot(from: decoder))
            } else {
                storage = .acknowledgement(try container.decodeIfPresent(Metadata.self, forKey: .meta))
            }
        }

        public func encode(to encoder: Encoder) throws {
            switch storage {
            case .task(let snapshot):
                try snapshot.encode(to: encoder)
            case .acknowledgement(let meta):
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encodeIfPresent(meta, forKey: .meta)
            }
        }
    }
}

extension CancelTask.Parameters: PlainObjectMetaParameters {}

/// Waits for a task to finish and returns the result of its request:
/// `tasks/result` (2025-11-25).
///
/// The server sends the task's input requests on the stream of this request.
/// The result is that of the original request, for a tool call a
/// `CallTool.Result`, with `_meta["io.modelcontextprotocol/related-task"]`.
public enum GetTaskPayload: Method {
    public static let name = "tasks/result"

    /// The parameters of `tasks/result`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The task whose result to return.
        public var taskID: String

        /// Creates the parameters of a `tasks/result` request.
        ///
        /// - Parameter taskID: See ``taskID``.
        public init(taskID: String) {
            self.taskID = taskID
        }

        private enum CodingKeys: String, CodingKey {
            case taskID = "taskId"
        }
    }

    public typealias Result = Value
}

/// Lists the caller's tasks: `tasks/list` (2025-11-25).
public enum ListTasks: Method {
    public static let name = "tasks/list"

    /// The parameters of `tasks/list`.
    public struct Parameters: NotRequired, Hashable, Codable, Sendable {
        /// The cursor from the `nextCursor` of a previous result, or `nil` for the first page.
        public var cursor: String?

        /// Creates the parameters of a request for the first page.
        public init() {
            self.cursor = nil
        }

        /// Creates the parameters of a request for the page at `cursor`.
        ///
        /// - Parameter cursor: See ``cursor``.
        public init(cursor: String?) {
            self.cursor = cursor
        }
    }

    /// The result of `tasks/list`.
    public struct Result: Hashable, Codable, Sendable {
        /// The tasks on this page.
        public var tasks: [TaskSnapshot]
        /// The cursor of the next page, or `nil` on the last page.
        public var nextCursor: String?
        /// Result metadata.
        public var meta: Metadata?

        /// Creates the result of a `tasks/list` request.
        ///
        /// - Parameters:
        ///   - tasks: See ``tasks``.
        ///   - nextCursor: See ``nextCursor``.
        ///   - meta: See ``meta``.
        public init(tasks: [TaskSnapshot], nextCursor: String? = nil, meta: Metadata? = nil) {
            self.tasks = tasks
            self.nextCursor = nextCursor
            self.meta = meta
        }

        private enum CodingKeys: String, CodingKey {
            case tasks, nextCursor
            case meta = "_meta"
        }
    }
}

/// Sent by the server when a task changes: `notifications/tasks/status`
/// (2025-11-25). The client may use it instead of polling.
public enum TaskStatusNotification: Notification {
    public static let name = "notifications/tasks/status"
    public typealias Parameters = TaskSnapshot
}

/// Sent on a `subscriptions/listen` stream that names the task when it
/// changes: `notifications/tasks` (2026-07-28). Carries the task as
/// `tasks/get` returns it.
public enum TaskUpdatedNotification: Notification {
    public static let name = "notifications/tasks"
    public typealias Parameters = TaskSnapshot
}

/// The methods of the task surface.
enum TaskMethods {
    /// The methods of tasks at 2026-07-28, served only to clients that
    /// declare the extension.
    static let v2: Set<String> = [GetTask.name, UpdateTask.name, CancelTask.name]
    /// The methods of tasks at 2025-11-25.
    static let v1: Set<String> = [GetTask.name, GetTaskPayload.name, CancelTask.name, ListTasks.name]
}

extension Client.Capabilities {
    /// Whether the capabilities declare the tasks extension (SEP-2663).
    var declaresTasksExtension: Bool {
        extensions?[ExtensionID.tasks] != nil
    }
}

// MARK: - Helpers

/// ISO 8601 timestamps of tasks: UTC with milliseconds.
enum TaskTimestamp {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    /// 1970-01-01T00:00:00Z and 9999-12-31T23:59:59Z, the dates written (the last whole
    /// second: a `Date` this late can't hold `.999` exactly, and is written as `.998`).
    private static let earliest = Date(timeIntervalSince1970: 0)
    private static let latest = Date(timeIntervalSince1970: 253_402_300_799)

    /// `date` as `YYYY-MM-DDTHH:MM:SS.sssZ`.
    ///
    /// A task's dates are moments the server recorded, so one before `earliest` or after
    /// `latest`, or NaN, is bad store data. It is written as the nearer bound, and NaN as
    /// `earliest`: a valid timestamp beats a trap or an invalid string.
    static func string(from date: Date) -> String {
        let date = date.timeIntervalSince1970.isNaN ? earliest : min(max(date, earliest), latest)
        let components = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second, .nanosecond], from: date)
        func pad(_ value: Int?, _ width: Int) -> String {
            let digits = String(value ?? 0)
            return String(repeating: "0", count: max(0, width - digits.count)) + digits
        }
        let milliseconds = min(max((components.nanosecond ?? 0) / 1_000_000, 0), 999)
        return "\(pad(components.year, 4))-\(pad(components.month, 2))-\(pad(components.day, 2))"
            + "T\(pad(components.hour, 2)):\(pad(components.minute, 2)):\(pad(components.second, 2))"
            + ".\(pad(milliseconds, 3))Z"
    }

    /// Parses an ISO 8601 timestamp with or without fractional seconds.
    static func date(from string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }
}

/// Task identifiers: 128 random bits, base64url without padding.
enum TaskIdentifier {
    static func make() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
