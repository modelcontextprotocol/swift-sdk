import Foundation

// Tasks on the client (SEP-1686, SEP-2663): reading, answering and
// cancelling tasks, and driving one to its result.

/// The error thrown for a task that was cancelled before it finished.
public struct TaskCancelledError: Swift.Error, LocalizedError, Hashable, Sendable, CustomStringConvertible {
    /// The cancelled task.
    public let taskID: String
    /// The task's status message, if it had one.
    public let statusMessage: String?

    /// Creates an error for a cancelled task.
    ///
    /// - Parameters:
    ///   - taskID: The identifier of the cancelled task.
    ///   - statusMessage: The task's status message, if any.
    public init(taskID: String, statusMessage: String? = nil) {
        self.taskID = taskID
        self.statusMessage = statusMessage
    }

    public var description: String {
        "Task \(taskID) was cancelled" + (statusMessage.map { ": \($0)" } ?? "")
    }

    /// The description, for `localizedDescription`.
    public var errorDescription: String? { description }
}

/// A task the server runs for this client, to follow it to its result.
///
/// Get one from ``Client/taskHandle(for:)`` for the task a result created, or
/// ``Client/taskHandle(id:)`` for a task known by its identifier.
public struct TaskHandle: Sendable {
    /// The task's identifier.
    public let id: String
    /// The snapshot the handle was created from, or `nil` when created by
    /// ``Client/taskHandle(id:)``.
    public let initialSnapshot: TaskSnapshot?

    private let client: Client

    init(id: String, initialSnapshot: TaskSnapshot?, client: Client) {
        self.id = id
        self.initialSnapshot = initialSnapshot
        self.client = client
    }

    /// Reads the task's state (`tasks/get`).
    ///
    /// - Returns: The task's current ``TaskSnapshot``.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare tasks; ``MCPError/notConnected`` when the client is
    ///   not connected; or any transport, cancellation, or server error.
    public func snapshot() async throws -> TaskSnapshot {
        try await client.getTask(id: id)
    }

    /// Answers some or all of the task's input requests (`tasks/update`,
    /// 2026-07-28).
    ///
    /// - Parameter inputResponses: Responses keyed by the task's
    ///   `inputRequests` keys.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare tasks; ``MCPError/notConnected`` when the client is
    ///   not connected; or any transport, cancellation, or server error.
    public func update(inputResponses: [String: InputResponse]) async throws {
        try await client.updateTask(id: id, inputResponses: inputResponses)
    }

    /// Asks the server to cancel the task (`tasks/cancel`).
    ///
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare tasks; ``MCPError/notConnected`` when the client is
    ///   not connected; or any transport, cancellation, or server error.
    public func cancel() async throws {
        _ = try await client.cancelTask(id: id)
    }

    /// Waits for the task to finish and returns the result of its tool call.
    ///
    /// Polls the task at the interval the server suggests, within the
    /// bounds of ``Client/Configuration/TaskOptions``, and answers its input
    /// requests with the client's registered handlers. When a handler
    /// throws, the task is cancelled and the error rethrown; cancelling the
    /// calling Swift task also cancels the task on the server. A
    /// ``MCPError/connectionClosed``, ``MCPError/transportError(_:)``, or
    /// ``RequestTimeoutError`` is rethrown without cancelling the task, so
    /// ``Client/taskHandle(id:)`` can drive it again.
    ///
    /// - Returns: The result of the tool call, which may report a tool error
    ///   (`isError`).
    /// - Throws: The ``MCPError`` the task failed with,
    ///   ``RequestTimeoutError`` when a task request times out,
    ///   ``TaskCancelledError`` when it was cancelled, or
    ///   ``ResultDecodingError`` when the result does not decode.
    public func result() async throws -> CallTool.Result {
        try await client.drive(self)
    }
}

extension Client {
    /// The server's initial response to ``Client/submitToolCall(name:arguments:meta:)``.
    ///
    /// Frozen: no case is added in 1.x (a submitted tool call either completes
    /// inline or creates a server task).
    public enum ToolCallSubmission: Sendable {
        /// The server ran the tool inline and returned its final result.
        case completed(CallTool.Result)
        /// The server started a task for the tool call; inspect, cancel, or
        /// await its result through the handle.
        case task(TaskHandle)

        /// Returns the inline result, or follows the task to completion and
        /// returns its result.
        ///
        /// - Returns: The final tool call result.
        /// - Throws: ``TaskCancelledError``, ``ResultDecodingError``,
        ///   ``MCPError``, or a transport error if the task fails or is
        ///   cancelled.
        public func result() async throws -> CallTool.Result {
            switch self {
            case .completed(let result): return result
            case .task(let task): return try await task.result()
            }
        }
    }

    /// Creates a handle for the task described by `snapshot`, such as the
    /// `task` of a `tools/call` result.
    ///
    /// - Parameter snapshot: The initial snapshot of the task.
    /// - Returns: A ``TaskHandle`` bound to this client and initialized with
    ///   `snapshot`.
    public nonisolated func taskHandle(for snapshot: TaskSnapshot) -> TaskHandle {
        TaskHandle(id: snapshot.taskID, initialSnapshot: snapshot, client: self)
    }

    /// Creates a handle for the task with identifier `id`, such as one created
    /// before the client restarted.
    ///
    /// - Parameter id: The task's identifier.
    /// - Returns: A ``TaskHandle`` bound to this client with no initial
    ///   snapshot.
    public nonisolated func taskHandle(id: String) -> TaskHandle {
        TaskHandle(id: id, initialSnapshot: nil, client: self)
    }

    /// Reads a task's state (`tasks/get`).
    ///
    /// At 2026-07-28 the snapshot carries the outcome, or the input the task
    /// waits for.
    ///
    /// - Parameter id: The task's identifier.
    /// - Returns: The task's current ``TaskSnapshot``.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare tasks; ``MCPError/notConnected`` when the client is
    ///   not connected; or any transport, cancellation, or server error.
    public func getTask(id: String) async throws -> TaskSnapshot {
        try validateTasks(GetTask.name)
        return try await perform(GetTask.request(.init(taskID: id)))
    }

    /// Answers some or all of a task's input requests (`tasks/update`,
    /// 2026-07-28).
    ///
    /// - Parameters:
    ///   - id: The task's identifier.
    ///   - inputResponses: Responses keyed by the task's `inputRequests` keys.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare tasks; ``MCPError/notConnected`` when the client is
    ///   not connected; or any transport, cancellation, or server error.
    public func updateTask(id: String, inputResponses: [String: InputResponse]) async throws {
        try validateTasks(UpdateTask.name)
        _ = try await perform(UpdateTask.request(.init(taskID: id, inputResponses: inputResponses)))
    }

    /// Waits for a task to finish and returns the result of its tool call
    /// (`tasks/result`, 2025-11-25).
    ///
    /// The server sends the task's input requests while it waits; the client's
    /// handlers answer them. Because `tasks/result` blocks until the remote
    /// task completes, ``Configuration/requestTimeout`` is not applied to this
    /// call.
    ///
    /// - Parameter id: The task's identifier.
    /// - Returns: The result of the task's tool call.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare tasks; ``MCPError/notConnected`` when the client is
    ///   not connected; ``ResultDecodingError`` when the payload does not
    ///   decode as ``CallTool/Result``; or any transport, cancellation, or
    ///   server error.
    public func waitForTaskResult(id: String) async throws -> CallTool.Result {
        try validateTasks(GetTaskPayload.name)
        let payload = try await send(GetTaskPayload.request(.init(taskID: id))).value
        return try decodeResponseResult(payload, as: CallTool.Result.self)
    }

    /// Lists the client's tasks, one page at a time (`tasks/list`,
    /// 2025-11-25).
    ///
    /// Pass the result's `nextCursor` for the next page.
    ///
    /// - Parameter cursor: The pagination cursor from a previous result's
    ///   `nextCursor`, or `nil` for the first page.
    /// - Returns: One page of tasks and an optional `nextCursor`.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare tasks; ``MCPError/notConnected`` when the client is
    ///   not connected; or any transport, cancellation, or server error.
    public func listTasks(cursor: String? = nil) async throws -> ListTasks.Result {
        try validateTasks(ListTasks.name)
        return try await perform(ListTasks.request(.init(cursor: cursor)))
    }

    /// Asks the server to cancel a task (`tasks/cancel`).
    ///
    /// - Parameter id: The task's identifier.
    /// - Returns: The ``CancelTask/Result``, carrying the cancelled task in
    ///   ``CancelTask/Result/task`` at 2025-11-25 (`nil` at 2026-07-28, where
    ///   the server only acknowledges and ``getTask(id:)`` reads the new
    ///   state) along with any optional metadata.
    /// - Throws: ``MCPError/methodNotFound(_:)`` in strict mode when the server
    ///   does not declare tasks; ``MCPError/notConnected`` when the client is
    ///   not connected; or any transport, cancellation, or server error.
    @discardableResult
    public func cancelTask(id: String) async throws -> CancelTask.Result {
        try validateTasks(CancelTask.name)
        return try await perform(CancelTask.request(.init(taskID: id)))
    }

    /// In strict mode, throws -32601 when the server did not declare tasks.
    private func validateTasks(_ method: String) throws {
        guard configuration.isStrict else { return }
        let declared =
            serverCapabilities?.extensions?[ExtensionID.tasks] != nil || serverCapabilities?.tasks != nil
        guard declared else { throw MCPError.methodNotFound("\(method): the server does not declare tasks") }
    }

    /// Polls a task to its end, answering its input with the registered handlers.
    func drive(_ handle: TaskHandle) async throws -> CallTool.Result {
        defer { endDriving(handle.id) }
        let options = configuration.tasks ?? .init()
        let maxInputRequests = configuration.multiRoundTrip.maximumInputRequests
        let isV1 = negotiatedProtocolVersion.map { Version.profile(for: $0).usesTaskAugmentation } ?? false
        var snapshot: TaskSnapshot
        // At 2026-07-28 the create result carries no outcome or input
        // requests: only a working task can be driven from it.
        if let initial = handle.initialSnapshot, isV1 || initial.status == .working {
            snapshot = initial
        } else {
            snapshot = try await getTask(id: handle.id)
        }
        var answered: [ExactString: InputRequest] = [:]
        while true {
            if isV1 {
                // 2025-11-25: tasks/result returns the outcome, and the server
                // sends the task's input requests while it waits.
                switch snapshot.status {
                case .cancelled:
                    throw TaskCancelledError(taskID: handle.id, statusMessage: snapshot.statusMessage)
                case let status where status.isTerminal || status == .inputRequired:
                    do {
                        return try await waitForTaskResult(id: handle.id)
                    } catch let error as MCPError where snapshot.status.isTerminal {
                        throw error
                    } catch let error as MCPError {
                        // The task may have ended meanwhile: cancelled has no result.
                        if let now = try? await getTask(id: handle.id), now.status.isTerminal {
                            if now.status == .cancelled {
                                throw TaskCancelledError(taskID: handle.id, statusMessage: now.statusMessage)
                            }
                            throw error
                        }
                        abandon(handle.id, after: error)
                        throw error
                    } catch {
                        abandon(handle.id, after: error)
                        throw error
                    }
                default:
                    break
                }
                do {
                    try await waitForTask(handle.id, timeout: options.pollInterval(suggested: snapshot.pollInterval))
                    snapshot = try await getTask(id: handle.id)
                } catch {
                    abandon(handle.id, after: error)
                    throw error
                }
                continue
            }
            switch snapshot.status {
            case .completed:
                guard let result = try snapshot.decodedCallToolResult() else {
                    throw MCPError.internalError("Task \(handle.id) completed without a tool result")
                }
                return result
            case .failed:
                throw snapshot.error ?? MCPError.internalError("Task \(handle.id) failed")
            case .cancelled:
                throw TaskCancelledError(taskID: handle.id, statusMessage: snapshot.statusMessage)
            default:
                break
            }
            do {
                try Task.checkCancellation()
                let currentRequests = snapshot.status == .inputRequired ? (snapshot.inputRequests ?? [:]) : [:]
                var currentByExactKey: [ExactString: InputRequest] = [:]
                currentByExactKey.reserveCapacity(currentRequests.count)
                for (key, request) in currentRequests {
                    currentByExactKey[ExactString(key)] = request
                }
                answered = answered.filter { currentByExactKey[$0.key] == $0.value }
                let pending = currentRequests.filter { answered[ExactString($0.key)] != $0.value }
                if !pending.isEmpty {
                    guard pending.count <= maxInputRequests else {
                        throw MCPError.internalError(
                            "Task \(handle.id) asked for \(pending.count) inputs at once, more than \(maxInputRequests)")
                    }
                    let taskID = handle.id
                    let responses = try await fulfillInputRequests(pending) { key in
                        .taskInput(key: key, taskID: taskID)
                    }
                    try await updateTask(id: handle.id, inputResponses: responses)
                    for key in responses.keys {
                        if let request = pending[key] {
                            answered[ExactString(key)] = request
                        }
                    }
                } else {
                    try await waitForTask(handle.id, timeout: options.pollInterval(suggested: snapshot.pollInterval))
                }
                snapshot = try await getTask(id: handle.id)
            } catch {
                abandon(handle.id, after: error)
                throw error
            }
        }
    }

    /// Tells the server, best effort, that the client gives up on a task. A
    /// failed connection or timed-out request leaves the task running, for
    /// ``taskHandle(id:)`` to drive again.
    private func abandon(_ id: String, after error: any Error) {
        if error is RequestTimeoutError { return }
        switch error as? MCPError {
        case .connectionClosed?, .transportError?: return
        default: Task { try? await self.cancelTask(id: id) }
        }
    }
}
