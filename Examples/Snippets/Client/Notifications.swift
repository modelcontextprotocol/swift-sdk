import Foundation
import MCP

// Snippets for docs/client.md: notifications, subscriptions, logging,
// cancellation, progress, batching, capabilities and errors.

// MARK: - Notifications and subscriptions

/// The tools the client last listed.
actor ToolCache {
    private(set) var tools: [Tool] = []
    private(set) var refreshes = 0

    func refresh(from client: Client) async throws {
        tools = try await client.listTools().tools
        refreshes += 1
    }
}

/// Refetches the tool list when the server says it changed.
func watchToolList(_ client: Client, cache: ToolCache) async {
    // snippet: list-changed
    await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
        // The notification carries no list: fetch it again.
        do { try await cache.refresh(from: client) } catch { print("refresh failed: \(error)") }
    }
    // endsnippet
}

/// The prompts the client last listed.
actor PromptCache {
    private(set) var prompts: [Prompt] = []
    private(set) var refreshes = 0

    func refresh(from client: Client) async throws {
        prompts = try await client.listPrompts().prompts
        refreshes += 1
    }
}

/// The resources the client last listed.
actor ResourceCache {
    private(set) var resources: [Resource] = []
    private(set) var refreshes = 0

    func refresh(from client: Client) async throws {
        resources = try await client.listResources().resources
        refreshes += 1
    }
}

/// Refetches the prompt and resource lists when the server says they changed.
func watchPromptsAndResources(
    _ client: Client,
    prompts: PromptCache,
    resources: ResourceCache
) async {
    // snippet: prompt-and-resource-list-changed
    await client.addNotificationHandler(for: PromptListChangedNotification.self) { _ in
        do { try await prompts.refresh(from: client) } catch { print("refresh failed: \(error)") }
    }
    await client.addNotificationHandler(for: ResourceListChangedNotification.self) { _ in
        do { try await resources.refresh(from: client) } catch { print("refresh failed: \(error)") }
    }
    // endsnippet
}

/// Opens a `subscriptions/listen` stream by hand (2026-07-28).
func listenForChanges(_ client: Client) async throws -> SubscriptionFilter {
    // snippet: listen
    await client.addNotificationHandler(for: ResourceUpdatedNotification.self) { message in
        print("changed: \(message.params.uri)")
    }
    let subscription = try await client.listen(
        for: [.toolsListChanged, .resources(["file:///notes.txt"])])

    // What the server agreed to send; kinds it does not support are absent.
    let honored = subscription.notifications
    print(honored.toolsListChanged, honored.resourceSubscriptions ?? [])

    // Stop the stream when done.
    await subscription.cancel()
    // endsnippet
    return honored
}

/// Subscribes to one resource at either protocol era.
func watchNotes(_ client: Client) async throws -> Set<String> {
    // snippet: subscribe-resource
    await client.addNotificationHandler(for: ResourceUpdatedNotification.self) { message in
        guard let contents = try? await client.readResource(uri: message.params.uri).contents else { return }
        print("\(message.params.uri) now has \(contents.count) parts")
    }
    // resources/subscribe at 2025-11-25; a listen stream per URI at 2026-07-28.
    try await client.subscribeToResource(uri: "file:///notes.txt")
    let subscribed = await client.subscribedResourceURIs  // ["file:///notes.txt"]
    // ...
    try await client.unsubscribeFromResource(uri: "file:///notes.txt")
    // endsnippet
    return subscribed
}

/// Builds the subscription requests by hand, as a proxy that forwards them does.
func subscriptionRequests(uri: String) -> (Request<SubscribeToResource>, Request<UnsubscribeFromResource>) {
    (
        SubscribeToResource.request(SubscribeToResource.Parameters(uri: uri)),
        UnsubscribeFromResource.request(UnsubscribeFromResource.Parameters(uri: uri)),
    )
}

// MARK: - Logging

/// Receives server log messages at `info` and above.
@available(*, deprecated, message: "Uses the deprecated logging API (SEP-2577)")
func receiveLogs(_ client: Client, into log: LogInbox) async throws {
    // snippet: logging
    await client.addNotificationHandler(for: LogMessageNotification.self) { message in
        let params = message.params
        await log.add("[\(params.level.rawValue)] \(params.logger ?? "-"): \(params.data)")
    }
    // logging/setLevel at 2025-11-25; at 2026-07-28 the level is sent in the
    // _meta of every later request.
    try await client.setLoggingLevel(.info)
    // endsnippet
}

/// Collected log lines.
actor LogInbox {
    private(set) var lines: [String] = []
    func add(_ line: String) { lines.append(line) }
}

// MARK: - Cancellation and progress

/// Cancels a long tool call after `timeout`.
func cancelLongCall(_ client: Client, timeout: Duration = .seconds(5)) async throws -> Bool {
    // snippet: cancel
    var cancelled = false
    let handle = try await client.startToolCall(
        name: "slow", arguments: ["seconds": 30])

    // Give up after `timeout`, for example. A Stop button works the same way.
    let timer = Task {
        try await Task.sleep(for: timeout)
        try await client.cancelRequest(handle.id, reason: "Timed out")
    }
    defer { timer.cancel() }

    do {
        _ = try await handle.value
    } catch is CancellationError {
        cancelled = true  // a response that arrives later is ignored
    }
    // endsnippet
    return cancelled
}

/// Receives progress notifications for one call.
func callWithProgress(_ client: Client, into updates: ProgressInbox) async throws -> [ContentBlock] {
    // snippet: progress
    let token = ProgressToken.random
    await client.addNotificationHandler(for: ProgressNotification.self) { message in
        let params = message.params
        guard params.progressToken == token else { return }
        await updates.add(params.progress, of: params.total)
    }
    let content = try await client.callTool(
        name: "index", arguments: ["path": "/src"],
        meta: Metadata(progressToken: token)).content
    // endsnippet
    return content
}

/// Collected progress values.
actor ProgressInbox {
    private(set) var values: [Double] = []
    func add(_ progress: Double, of total: Double?) { values.append(progress) }
}

// MARK: - Timeouts and retries

/// Configures connection/request timeouts and automatic retries, plus per-call
/// timeout and explicit retry helpers.
func makeResilientClient() -> Client {
    // snippet: timeouts-and-retries
    let client = Client(
        name: "my-client",
        version: "1.0.0",
        configuration: [
            .connectTimeout(.seconds(10)),
            .requestTimeout(.seconds(30), resetsOnProgress: true, maximumTotalDuration: .seconds(120)),
            .retryPolicy(.exponentialBackoff(maximumAttempts: 3)),
        ]
    )
    // endsnippet
    return client
}

/// Awaits a handle with a per-call timeout and retries a non-idempotent call explicitly.
func callWithTimeoutAndRetry(_ client: Client, timeout: Duration = .seconds(5)) async throws -> CallTool.Result {
    // snippet: per-call-timeout-retry
    let handle = try await client.startToolCall(
        name: "echo", arguments: ["text": "hello"], meta: Metadata(progressToken: .random))
    let first = try await handle.value(timeout: RequestTimeout.resettingOnProgress(timeout))

    // Non-idempotent methods like tools/call are not auto-retried by default;
    // wrap explicitly when your tool is safe to retry.
    let second = try await Client.withRetry(policy: .exponentialBackoff(maximumAttempts: 3)) {
        try await client.callTool(name: "echo", arguments: ["text": "again"])
    }
    // endsnippet
    _ = first
    return second
}

// MARK: - Batching

/// Sends three tool calls in one JSON-RPC batch (peers at 2025-03-26).
func callInBatch(_ client: Client) async throws -> [CallTool.Result] {
    // snippet: batch
    let handles = try await client.withBatch { batch in
        var handles: [RequestHandle<CallTool.Result>] = []
        for word in ["one", "two", "three"] {
            handles.append(try await batch.add(
                CallTool.request(CallTool.Parameters(name: "echo", arguments: ["text": .string(word)]))))
        }
        return handles
    }
    // The batch is sent when the closure returns; await each result.
    var results: [CallTool.Result] = []
    for handle in handles {
        results.append(try await handle.value)
    }
    // endsnippet
    return results
}

// MARK: - Capabilities and extensions

/// Declares capabilities and an extension, then reads the server's.
func connectWithCapabilities(transport: any Transport) async throws -> (Client, [String: Value]?) {
    // snippet: capabilities
    let client = Client(
        name: "my-client",
        version: "1.0.0",
        capabilities: [
            .sampling(tools: true),
            .elicitation(form: true, url: true),
            .roots(listChanged: true),
            .extension("com.example/audit", settings: ["level": "full"]),
        ])
    try await client.connect(transport: transport)

    let server = await client.connectionInfo?.capabilities
    if let audit = server?.extensions?["com.example/audit"] {
        print("the server supports com.example/audit: \(audit)")
    }
    // endsnippet
    return (client, server?.extensions)
}

// MARK: - Errors

// snippet: errors
/// Describes the errors a client sees.
func describe(_ error: Error) -> String {
    guard let error = error as? MCPError else {
        return "not an MCP error: \(error)"  // for example CancellationError
    }
    if error.code == .urlElicitationRequired {
        let urls = error.data?.objectValue?["elicitations"]?.arrayValue?.compactMap { item in
            guard let fields = item.objectValue,
                fields["mode"]?.stringValue == "url",
                fields["elicitationId"]?.stringValue != nil,
                fields["message"]?.stringValue != nil
            else { return nil }
            return fields["url"]?.stringValue
        } ?? []
        return "open \(urls) first"
    }
    switch error {
    case .resourceNotFound(let uri, _):
        return "no resource at \(uri)"
    case .unsupportedProtocolVersion(let supported, let requested):
        return "\(requested ?? "-") not served; the server serves \(supported)"
    case .missingRequiredClientCapabilities(let required, _):
        return "declare these capabilities: \(required)"
    case .headerMismatch(let detail):
        return "HTTP headers do not match the body: \(detail ?? "")"
    case .connectionClosed, .transportError:
        return "transport failure: \(error)"
    default:
        // code is the JSON-RPC code; data is the error's data member.
        return "[\(error.code)] \(error.localizedDescription) \(error.data.map { "\($0)" } ?? "")"
    }
}
// endsnippet
