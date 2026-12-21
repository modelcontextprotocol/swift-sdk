import Foundation
import Logging
import Synchronization
import Testing

@testable import MCP

/// Thread-safe value box for Swift 6.1 strict concurrency compatibility in tests.
private actor RecordedBox<T: Sendable> {
    var value: T
    init(_ value: T) { self.value = value }
    func set(_ newValue: T) { value = newValue }
    func modify<R: Sendable>(_ body: (inout T) -> R) -> R { body(&value) }
}

/// Captures log entries emitted through `Logger` in a Swift 6.1 `Sendable`-safe way.
private final class BatchLogRecorder: Sendable {
    struct Entry: Sendable {
        let level: Logger.Level
        let message: String
        let metadata: [String: String]
    }

    private let storage = Mutex<[Entry]>([])

    var entries: [Entry] { storage.withLock { $0 } }

    func makeLogger(label: String = "batch-log-recorder") -> Logger {
        let recorder = self
        return Logger(label: label) { _ in Handler(recorder: recorder) }
    }

    private func record(_ entry: Entry) {
        storage.withLock { $0.append(entry) }
    }

    private struct Handler: LogHandler {
        let recorder: BatchLogRecorder
        var metadata: Logger.Metadata = [:]
        var logLevel: Logger.Level = .debug

        subscript(metadataKey key: String) -> Logger.Metadata.Value? {
            get { metadata[key] }
            set { metadata[key] = newValue }
        }

        func log(
            level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
            source: String, file: String, function: String, line: UInt
        ) {
            var merged = self.metadata
            if let metadata {
                for (key, value) in metadata {
                    merged[key] = value
                }
            }
            recorder.record(
                Entry(
                    level: level,
                    message: message.description,
                    metadata: merged.mapValues(\.description)
                )
            )
        }
    }
}

/// A scripted transport for deterministic client hang, race, and error-path tests.
private actor ScriptedClientTransport: Transport {
    nonisolated let logger: Logger

    private let stream: AsyncThrowingStream<Data, Swift.Error>
    private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation

    private(set) var sent: [[String: Value]] = []
    private(set) var sentOptions: [TransportSendOptions] = []
    private(set) var rawSent: [Data] = []
    private(set) var abandonedRequestIDs: [ID] = []
    private(set) var disconnectCount = 0
    private(set) var disconnectEntryCount = 0
    private(set) var disconnectSawCancelled: Bool?

    private var wedgeCancellations = false
    private var wedgeBatchSends = false
    private var wedgeSendsForMethod: Set<String> = []
    private var wedgeDisconnect = false
    private var wedgeAbandonRequest = false
    private var abandonRequestResult = false
    private var throwOnCancelledSend = false
    private var failNextSendForMethod: [String: any Swift.Error] = [:]
    private var failNextBatchSendError: (any Swift.Error)?
    private var heldSends: [CheckedContinuation<Void, any Swift.Error>] = []
    private var heldDisconnects: [CheckedContinuation<Void, Never>] = []
    private var heldAbandons: [CheckedContinuation<Bool, Never>] = []
    private var releaseHeldSendsOnDisconnect = true

    init(
        releaseHeldSendsOnDisconnect: Bool = true,
        logger: Logger = Logger(label: "scripted-client-transport", factory: { _ in SwiftLogNoOpLogHandler() })
    ) {
        (stream, continuation) = AsyncThrowingStream.makeStream()
        self.releaseHeldSendsOnDisconnect = releaseHeldSendsOnDisconnect
        self.logger = logger
    }

    func connect() async throws {}

    func disconnect() async {
        disconnectEntryCount += 1
        disconnectSawCancelled = Task.isCancelled
        if wedgeDisconnect {
            await withCheckedContinuation { heldDisconnects.append($0) }
        }
        disconnectCount += 1
        if releaseHeldSendsOnDisconnect {
            releaseAllHeldSends()
            releaseAllHeldAbandons()
        }
        continuation.finish()
    }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> { stream }

    @discardableResult
    func abandonRequest(_ id: ID) async -> Bool {
        abandonedRequestIDs.append(id)
        if wedgeAbandonRequest {
            return await withCheckedContinuation { heldAbandons.append($0) }
        }
        return abandonRequestResult
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        if throwOnCancelledSend && Task.isCancelled {
            throw CancellationError()
        }
        rawSent.append(data)
        sentOptions.append(options)
        let isBatch = MCPJSON.firstNonWhitespaceByte(in: data) == 0x5B
        let decoded = (try? JSONDecoder().decode(Value.self, from: data))?.objectValue ?? [:]
        sent.append(decoded)
        let method = decoded["method"]?.stringValue ?? ""
        if isBatch, let error = failNextBatchSendError {
            failNextBatchSendError = nil
            throw error
        }
        if let error = failNextSendForMethod.removeValue(forKey: method) {
            throw error
        }
        if (wedgeCancellations && method == CancelledNotification.name)
            || (wedgeBatchSends && isBatch)
            || wedgeSendsForMethod.contains(method)
        {
            try await withCheckedThrowingContinuation { heldSends.append($0) }
        }
    }

    func setWedgeCancellations(_ enabled: Bool) {
        wedgeCancellations = enabled
    }

    func setWedgeBatchSends(_ enabled: Bool) {
        wedgeBatchSends = enabled
    }

    func setWedgeSend(forMethod method: String, enabled: Bool) {
        if enabled {
            wedgeSendsForMethod.insert(method)
        } else {
            wedgeSendsForMethod.remove(method)
        }
    }

    func setWedgeDisconnect(_ enabled: Bool) {
        wedgeDisconnect = enabled
    }

    func setAbandonRequestResult(_ result: Bool) {
        abandonRequestResult = result
    }

    func setWedgeAbandonRequest(_ enabled: Bool) {
        wedgeAbandonRequest = enabled
    }

    func heldAbandonCount() -> Int { heldAbandons.count }

    func releaseAllHeldAbandons(returning overrideResult: Bool? = nil) {
        wedgeAbandonRequest = false
        let result = overrideResult ?? abandonRequestResult
        let pending = heldAbandons
        heldAbandons = []
        for waiter in pending {
            waiter.resume(returning: result)
        }
    }

    func setThrowOnCancelledSend(_ enabled: Bool) {
        throwOnCancelledSend = enabled
    }

    func releaseHeldDisconnects() {
        wedgeDisconnect = false
        let pending = heldDisconnects
        heldDisconnects = []
        for waiter in pending {
            waiter.resume()
        }
    }

    func failNextSend(forMethod method: String, with error: any Swift.Error) {
        failNextSendForMethod[method] = error
    }

    func failNextBatchSend(with error: any Swift.Error) {
        failNextBatchSendError = error
    }

    func releaseAllHeldSends() {
        wedgeCancellations = false
        wedgeBatchSends = false
        wedgeSendsForMethod.removeAll()
        let pending = heldSends
        heldSends = []
        for waiter in pending {
            waiter.resume()
        }
    }

    func failAllHeldSends(with error: any Swift.Error) {
        wedgeCancellations = false
        wedgeBatchSends = false
        wedgeSendsForMethod.removeAll()
        let pending = heldSends
        heldSends = []
        for waiter in pending {
            waiter.resume(throwing: error)
        }
    }

    func heldSendCount() -> Int { heldSends.count }

    func deliver(_ json: String) {
        continuation.yield(Data(json.utf8))
    }

    func deliver(_ value: Value) throws {
        continuation.yield(try MCPJSON.makeEncoder().encode(value))
    }

    func message(_ count: Int, timeout: Duration = .seconds(30)) async throws -> [String: Value] {
        let deadline = ContinuousClock.now + timeout
        while sent.count < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        return try #require(sent.dropFirst(count - 1).first)
    }

    func reply(to message: [String: Value], body: String) throws {
        let id = String(decoding: try JSONEncoder().encode(try #require(message["id"])), as: UTF8.self)
        deliver(#"{"jsonrpc":"2.0","id":\#(id),\#(body)}"#)
    }

    func acknowledge(_ listen: [String: Value], notifications: String) throws {
        let id = String(decoding: try JSONEncoder().encode(try #require(listen["id"])), as: UTF8.self)
        deliver(
            #"{"jsonrpc":"2.0","method":"notifications/subscriptions/acknowledged","params":{"notifications":\#(notifications),"_meta":{"io.modelcontextprotocol/subscriptionId":\#(id)}}}"#
        )
    }
}

private func connectStateless(
    _ transport: ScriptedClientTransport,
    capabilities: String = #"{"tools":{"listChanged":true},"resources":{"subscribe":true}}"#,
    clientCapabilities: Client.Capabilities = .init(),
    configuration: Client.Configuration = .init(protocolMode: .automatic, discoveryTimeout: .seconds(30))
) async throws -> Client {
    var configuration = configuration
    if configuration.discoveryTimeout == Client.Configuration.default.discoveryTimeout {
        configuration.discoveryTimeout = .seconds(30)
    }
    let client = Client(
        info: .init(name: "hang-fix-test", version: "1.0"),
        capabilities: clientCapabilities, configuration: configuration)
    let connecting = Task { try await client.connect(transport: transport) }
    let discover = try await transport.message(1)
    try await transport.reply(
        to: discover,
        body: #""result":{"supportedVersions":["2026-07-28"],"capabilities":\#(capabilities),"resultType":"complete"}"#
    )
    _ = try await connecting.value
    return client
}

private func connectHandshake(
    _ transport: ScriptedClientTransport,
    capabilities: String = #"{"tools":{},"resources":{"subscribe":true}}"#,
    clientCapabilities: Client.Capabilities = .init(),
    configuration: Client.Configuration = .handshake
) async throws -> Client {
    let client = Client(
        info: .init(name: "hang-fix-test", version: "1.0"),
        capabilities: clientCapabilities, configuration: configuration)
    let connecting = Task { try await client.connect(transport: transport) }
    let initReq = try await transport.message(1)
    try await transport.reply(
        to: initReq,
        body:
            #""result":{"protocolVersion":"2025-11-25","capabilities":\#(capabilities),"serverInfo":{"name":"s","version":"1"}}"#
    )
    _ = try await connecting.value
    _ = try await transport.message(2)  // notifications/initialized
    return client
}

@Suite("Client Hang Fixes", .serialized, .timeLimit(.minutes(2)))
struct ClientHangFixesTests {

    // MARK: - C1: Reject duplicate in-flight Request.id

    @Test("C1: send() rejects duplicate in-flight Request.id without clobbering the first request")
    func duplicateInFlightRequestIDRejected() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectHandshake(transport)
        defer { Task { await client.disconnect() } }

        let first = try await client.send(Request<Ping>(id: "dup-1", method: Ping.name, params: .init()))
        let sentFirst = try await transport.message(3)
        #expect(sentFirst["id"] == "dup-1")

        // Second request with same in-flight ID must fail with invalidRequest.
        await #expect {
            _ = try await client.send(Request<Ping>(id: "dup-1", method: Ping.name, params: .init()))
        } throws: { error in
            if case MCPError.invalidRequest(let message) = error {
                return message?.contains("already in progress") == true
            }
            return false
        }

        // First request must still complete normally when its response arrives.
        try await transport.reply(to: sentFirst, body: #""result":{}"#)
        let result = await outcome(within: .seconds(30)) { try await first.value }
        #expect(!result.didTimeOut)
        #expect(result.error == nil)

        // After completion, the ID may be reused cleanly.
        let reused = try await client.send(Request<Ping>(id: "dup-1", method: Ping.name, params: .init()))
        let sentReused = try await transport.message(4)
        #expect(sentReused["id"] == "dup-1")
        try await transport.reply(to: sentReused, body: #""result":{}"#)
        let reusedResult = await outcome(within: .seconds(30)) { try await reused.value }
        #expect(!reusedResult.didTimeOut)
        #expect(reusedResult.error == nil)
    }

    @Test("C1: withBatch rejects duplicate Request.id inside the same batch without clobbering the first")
    func duplicateIDInBatchRejected() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectHandshake(transport)
        defer { Task { await client.disconnect() } }

        var firstHandle: RequestHandle<Ping.Result>?
        var duplicateRejected = false
        try await client.withBatch { batch in
            firstHandle = try await batch.add(Request<Ping>(id: "batch-dup", method: Ping.name, params: .init()))
            do {
                _ = try await batch.add(Request<Ping>(id: "batch-dup", method: Ping.name, params: .init()))
            } catch MCPError.invalidRequest {
                duplicateRejected = true
            }
        }
        #expect(duplicateRejected)

        // Wait for the batch frame to be sent and verify only one request was emitted.
        #expect(await eventually { await transport.rawSent.count >= 3 })
        let batchData = try #require(await transport.rawSent.last)
        let batchArray = try JSONDecoder().decode([Value].self, from: batchData)
        #expect(batchArray.count == 1)
        #expect(batchArray[0].objectValue?["id"] == "batch-dup")

        await transport.deliver(#"[{"jsonrpc":"2.0","id":"batch-dup","result":{}}]"#)
        let handle = try #require(firstHandle)
        let res = await outcome(within: .seconds(30)) { try await handle.value }
        #expect(!res.didTimeOut)
        #expect(res.error == nil)
    }

    @Test("C1: Reusing an ID after cancellation succeeds")
    func reuseIDAfterCancellation() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectHandshake(transport)
        defer { Task { await client.disconnect() } }

        let first = try await client.send(Request<Ping>(id: "reuse-cancel", method: Ping.name, params: .init()))
        _ = try await transport.message(3)
        try await client.cancelRequest("reuse-cancel")
        await #expect(throws: CancellationError.self) { _ = try await first.value }

        let second = try await client.send(Request<Ping>(id: "reuse-cancel", method: Ping.name, params: .init()))
        // Message 4 is notifications/cancelled, message 5 is the new ping.
        #expect(await eventually {
            await transport.sent.count(where: { $0["method"] == "ping" && $0["id"] == "reuse-cancel" }) == 2
        })
        await transport.deliver(#"{"jsonrpc":"2.0","id":"reuse-cancel","result":{}}"#)
        let res = await outcome(within: .seconds(30)) { try await second.value }
        #expect(!res.didTimeOut)
        #expect(res.error == nil)
    }

    // MARK: - C2: 2026-07-28 subscribeToResource unsubscribe-fail + re-subscribe hang

    @Test("C2 Variant A: re-subscribing after a failed unsubscribe refresh resolves instead of hanging")
    func resubscribeAfterFailedUnsubscribeDoesNotHang() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(transport)
        defer { Task { await client.disconnect() } }

        // Open Stream 1 serving (toolsListChanged: true, resourceSubscriptions: ["test://a"]).
        await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
        let stream0 = try await transport.message(2)
        try await transport.acknowledge(stream0, notifications: #"{"toolsListChanged":true}"#)
        #expect(await eventually { await client.notificationStream != nil })

        let sub1 = Task { try await client.subscribeToResource(uri: "test://a") }
        let stream1 = try await transport.message(3)
        try await transport.acknowledge(
            stream1, notifications: #"{"toolsListChanged":true,"resourceSubscriptions":["test://a"]}"#)
        let sub1Out = await outcome(within: .seconds(30)) { try await sub1.value }
        #expect(!sub1Out.didTimeOut)
        #expect(sub1Out.error == nil)

        // Pause retry backoff sleeps until cancelled so the 1-second backoff window
        // can never fire early on loaded CI runners.
        await client.setSleeper(
            AsyncSleeper(
                now: { ContinuousClock.now },
                sleepUntil: { deadline in try await Task.sleep(until: deadline, clock: .continuous) },
                sleepFor: { _ in try await Task.sleep(for: .seconds(600)) },
                wallClock: { Date() },
                randomUnit: { 0.5 }
            )
        )

        // Unsubscribe A -> triggers replacement stream 2 (tools only), which fails!
        try await client.unsubscribeFromResource(uri: "test://a")
        // Wait for stream 2 listen request (ignoring notifications/cancelled for stream 0).
        #expect(await eventually {
            await transport.sent.filter { $0["method"]?.stringValue == OpenSubscriptionStream.name }.count == 3
        })
        let stream2 = try #require(
            await transport.sent.filter { $0["method"]?.stringValue == OpenSubscriptionStream.name }.last)
        try await transport.reply(to: stream2, body: #""error":{"code":-32603,"message":"transient failure"}"#)
        // Wait until openNotificationStream processes the failure and schedules retry.
        #expect(await eventually {
            let failures = await client.notificationStreamFailures
            let hasRetry = await client.hasScheduledNotificationStreamRetry
            return failures >= 1 && hasRetry
        })

        // Re-subscribe A while Stream 1 STILL serves A! Must resolve promptly instead of hanging.
        let sub2 = await outcome(within: .seconds(30)) {
            try await client.subscribeToResource(uri: "test://a")
        }
        #expect(!sub2.didTimeOut, "subscribeToResource hung after failed unsubscribe refresh (Variant A)")
        #expect(sub2.error == nil)
        #expect(await client.hasScheduledNotificationStreamRetry == false)
        #expect(await client.subscribedResourceURIs == ["test://a"])
        #expect(await client.resourceWaiters.isEmpty)
    }

    @Test("C2 Variant B: re-subscribing during in-flight unsubscribe resolves without stranding waiters")
    func resubscribeDuringInFlightUnsubscribeDoesNotHang() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(transport)
        defer { Task { await client.disconnect() } }

        await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
        let stream0 = try await transport.message(2)
        try await transport.acknowledge(stream0, notifications: #"{"toolsListChanged":true}"#)
        #expect(await eventually { await client.notificationStream != nil })

        let sub1 = Task { try await client.subscribeToResource(uri: "test://a") }
        let stream1 = try await transport.message(3)
        try await transport.acknowledge(
            stream1, notifications: #"{"toolsListChanged":true,"resourceSubscriptions":["test://a"]}"#)
        try await sub1.value

        // Unsubscribe A -> Task 2 is now in flight (NOT yet replied to).
        try await client.unsubscribeFromResource(uri: "test://a")
        #expect(await eventually {
            await transport.sent.filter { $0["method"]?.stringValue == OpenSubscriptionStream.name }.count == 3
        })
        let stream2 = try #require(
            await transport.sent.filter { $0["method"]?.stringValue == OpenSubscriptionStream.name }.last)

        // While Task 2 is still in flight, re-subscribe A -> must resolve immediately
        // because Stream 1 already serves A, and supersede Task 2.
        let sub2 = await outcome(within: .seconds(30)) {
            try await client.subscribeToResource(uri: "test://a")
        }
        #expect(!sub2.didTimeOut, "subscribeToResource hung during in-flight unsubscribe (Variant B)")
        #expect(sub2.error == nil)
        #expect(await client.subscribedResourceURIs == ["test://a"])
        #expect(await client.resourceWaiters.isEmpty)

        // Record updates arriving on Stream 1 to verify it stays intact after the superseded stream2 ack.
        let receivedURI = RecordedBox<String?>(nil)
        await client.addNotificationHandler(for: ResourceUpdatedNotification.self) { message in
            await receivedURI.set(message.params.uri)
        }
        // Even if the superseded Task 2 later receives an ack, Stream 1 must remain intact.
        try await transport.acknowledge(stream2, notifications: #"{"toolsListChanged":true}"#)
        let stream1ID = String(decoding: try JSONEncoder().encode(try #require(stream1["id"])), as: UTF8.self)
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"uri":"test://a","_meta":{"io.modelcontextprotocol/subscriptionId":\#(stream1ID)}}}"#
        )
        #expect(await eventually {
            await receivedURI.value == "test://a"
        })
        #expect(await eventually {
            await transport.sent.contains(where: {
                $0["method"]?.stringValue == CancelledNotification.name
                    && $0["params"]?.objectValue?["requestId"] == stream2["id"]
            })
        })
        #expect(await client.subscribedResourceURIs == ["test://a"])
        #expect(await client.notificationStream?.notifications.resourceSubscriptions == ["test://a"])
    }

    @Test("C2 fallback: fallback stream with refused URI does not suppress retry of newer list-changed filter")
    func fallbackStreamRefusedURIDoesNotSuppressNewerFilterRetry() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(
            transport,
            capabilities: #"{"tools":{"listChanged":true},"prompts":{"listChanged":true},"resources":{"subscribe":true}}"#
        )
        defer { Task { await client.disconnect() } }

        // Open listen #1 for test://good (unacknowledged so no active stream exists yet).
        let subGood = Task { try await client.subscribeToResource(uri: "test://good") }
        let listen1 = try await transport.message(2)
        #expect(listen1["method"]?.stringValue == OpenSubscriptionStream.name)

        // Open listen #2 for [test://good, test://bad] (unacknowledged; listen #1 and #2 stay alive as fallbacks).
        let subBad = Task { try await client.subscribeToResource(uri: "test://bad") }
        let listen2 = try await transport.message(3)
        #expect(listen2["method"]?.stringValue == OpenSubscriptionStream.name)

        // Add PromptListChangedNotification handler while no stream is open yet -> opens listen #3 (newer filter).
        let promptChanged = Flag()
        await client.addNotificationHandler(for: PromptListChangedNotification.self) { _ in
            await promptChanged.set()
        }
        let listen3 = try await transport.message(4)
        #expect(listen3["method"]?.stringValue == OpenSubscriptionStream.name)

        // Fallback stream #2 acknowledges only test://good (refusing test://bad) while listen #3 is still in flight.
        try await transport.acknowledge(listen2, notifications: #"{"resourceSubscriptions":["test://good"]}"#)

        let goodOut = await outcome(within: .seconds(30)) { try await subGood.value }
        #expect(!goodOut.didTimeOut && goodOut.error == nil)

        let badOut = await outcome(within: .seconds(30)) { try await subBad.value }
        #expect(!badOut.didTimeOut)
        if case .invalidRequest? = badOut.mcpError {
            // expected
        } else {
            Issue.record("Expected invalidRequest for refused URI test://bad, got: \(badOut)")
        }

        // Now newer stream #3 fails. Because stream #2 does NOT serve promptsListChanged,
        // the client must schedule a retry rather than falsely marking promptsListChanged as served.
        try await transport.reply(to: listen3, body: #""error":{"code":-32603,"message":"transient failure"}"#)

        // Wait for the 4th subscriptions/listen request (the retry).
        #expect(await eventually {
            await transport.sent.filter { $0["method"]?.stringValue == OpenSubscriptionStream.name }.count == 4
        })
        let retryListen = try #require(
            await transport.sent.filter { $0["method"]?.stringValue == OpenSubscriptionStream.name }.last)
        let retryNotifications = retryListen["params"]?.objectValue?["notifications"]?.objectValue
        #expect(retryNotifications?["promptsListChanged"] == .bool(true))
        #expect(retryNotifications?["resourceSubscriptions"] == .array([.string("test://good")]))

        try await transport.acknowledge(
            retryListen,
            notifications: #"{"promptsListChanged":true,"resourceSubscriptions":["test://good"]}"#
        )
        let retryID = String(decoding: try JSONEncoder().encode(try #require(retryListen["id"])), as: UTF8.self)
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/prompts/list_changed","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":\#(retryID)}}}"#
        )
        #expect(await eventually { await promptChanged.isSet })
    }

    // MARK: - C3: disconnect() wedged-transport hang & concurrent connect(t2) reentrancy + generation guards

    @Test("C3a: disconnect() completes promptly when transport send() is wedged during stream cancellation")
    func disconnectDoesNotHangOnWedgedTransport() async throws {
        let transport = ScriptedClientTransport(releaseHeldSendsOnDisconnect: true)
        let client = try await connectStateless(transport)
        defer {
            Task {
                await transport.releaseAllHeldSends()
                await client.disconnect()
            }
        }

        await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
        let listen = try await transport.message(2)
        try await transport.acknowledge(listen, notifications: #"{"toolsListChanged":true}"#)
        #expect(await eventually { await client.notificationStream != nil })

        // Wedge notifications/cancelled so transport.send() never returns until disconnect().
        await transport.setWedgeCancellations(true)

        let disconnected = await outcome(within: .seconds(30)) {
            await client.disconnect()
        }
        #expect(!disconnected.didTimeOut, "disconnect() hung on a wedged transport send()")
        #expect(await transport.disconnectCount == 1)
        #expect(await client.isConnected == false)
    }

    @Test("C3b: concurrent connect(t2) during disconnect(t1) is never clobbered by t1's teardown")
    func disconnectDoesNotClobberConcurrentConnect() async throws {
        let t1 = ScriptedClientTransport(releaseHeldSendsOnDisconnect: true)
        let client = try await connectStateless(t1)
        defer {
            Task {
                await t1.releaseAllHeldSends()
                await client.disconnect()
            }
        }
        await client.setDisconnectStreamCancelTimeout(.seconds(30))

        await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
        let listen1 = try await t1.message(2)
        try await t1.acknowledge(listen1, notifications: #"{"toolsListChanged":true}"#)
        #expect(await eventually { await client.notificationStream != nil })

        // Pause disconnect() during background listen-stream cancellation — BEFORE
        // t1.disconnect() runs — so a pre-fix disconnect() (which awaited stream.cancel()
        // before detaching) would clobber t2 when cancellation resumed.
        await t1.setWedgeCancellations(true)
        let disconnecting = Task { await client.disconnect() }
        #expect(await eventually { await t1.heldSendCount() == 1 })
        #expect(await t1.disconnectEntryCount == 0)

        // While disconnect() is paused in stream cancellation on t1, connect to t2!
        let t2 = ScriptedClientTransport()
        let connecting2 = Task { try await client.connect(transport: t2) }
        let discover2 = try await t2.message(1)
        try await t2.reply(
            to: discover2,
            body:
                #""result":{"supportedVersions":["2026-07-28"],"capabilities":{"tools":{"listChanged":true}},"resultType":"complete"}"#
        )
        _ = try await connecting2.value

        // Release t1's held stream cancellation so disconnect() finishes tearing down t1.
        await t1.releaseAllHeldSends()
        await disconnecting.value

        // Connection t2 must still be connected and healthy, and t2 must NOT have been disconnected!
        #expect(await client.isConnected == true)
        #expect(await t2.disconnectCount == 0)
        #expect(await t1.disconnectCount == 1)

        // A request on t2 must succeed cleanly.
        let listTask = Task { try await client.listTools() }
        #expect(await eventually {
            await t2.sent.contains(where: { $0["method"]?.stringValue == ListTools.name })
        })
        let listReq = try #require(await t2.sent.first(where: { $0["method"]?.stringValue == ListTools.name }))
        try await t2.reply(to: listReq, body: #""result":{"tools":[]}"#)
        let listed = await outcome(within: .seconds(30)) { try await listTask.value }
        #expect(!listed.didTimeOut)
        #expect(listed.error == nil)

        await client.disconnect()
    }

    @Test("C3b: stale transmit failure from Connection 1 does not fail a reused Request.id on Connection 2")
    func staleTransmitFailureDoesNotFailNewConnectionRequest() async throws {
        struct FakeSendError: Error {}

        let t1 = ScriptedClientTransport(releaseHeldSendsOnDisconnect: false)
        let client = try await connectHandshake(t1)
        defer {
            Task {
                await t1.releaseAllHeldSends()
                await client.disconnect()
            }
        }

        // Wedge ping send on t1 so transmit() is suspended across reconnect.
        await t1.setWedgeSend(forMethod: Ping.name, enabled: true)
        let req1 = try await client.send(Request<Ping>(id: "shared-id", method: Ping.name, params: .init()))
        #expect(await eventually { await t1.heldSendCount() == 1 })

        // Reconnect to t2 and send a request with the same ID while t1's send is still wedged.
        let t2 = ScriptedClientTransport()
        let connecting2 = Task { try await client.connect(transport: t2) }
        let init2 = try await t2.message(1)
        try await t2.reply(
            to: init2,
            body: #""result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"s2","version":"1"}}"#
        )
        _ = try await connecting2.value
        _ = try await t2.message(2)  // notifications/initialized

        // Old request fails with connectionClosed.
        let res1 = await outcome(within: .seconds(30)) { try await req1.value }
        #expect(res1.mcpError == .connectionClosed)

        let req2 = try await client.send(Request<Ping>(id: "shared-id", method: Ping.name, params: .init()))
        let sent2 = try await t2.message(3)
        #expect(sent2["id"] == "shared-id")

        // Fail t1's held send AFTER req2 is registered under the same ID on t2, and wait
        // deterministically for transmit()'s stale-failure handler to run on Client.
        await t1.failAllHeldSends(with: FakeSendError())
        #expect(await eventually { await client.ignoredStaleTransmitFailureCount == 1 })

        // Now reply on t2: req2 must still be pending and succeed cleanly.
        try await t2.reply(to: sent2, body: #""result":{}"#)
        let res2 = await outcome(within: .seconds(30)) { try await req2.value }
        #expect(!res2.didTimeOut)
        #expect(res2.error == nil)

        await client.disconnect()
    }

    // MARK: - C4: Per-element JSON-RPC batch response decoding

    @Test("C4: batch with valid and malformed elements delivers valid responses and fails malformed ones")
    func perElementBatchResponseDecoding() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectHandshake(transport)
        defer { Task { await client.disconnect() } }

        let (h1, h2, h3, h4) = try await client.withBatch { batch in
            let r1 = try await batch.add(Request<Ping>(id: 101, method: Ping.name, params: .init()))
            let r2 = try await batch.add(Request<Ping>(id: 102, method: Ping.name, params: .init()))
            let r3 = try await batch.add(Request<Ping>(id: 103, method: Ping.name, params: .init()))
            let r4 = try await batch.add(Request<Ping>(id: 104, method: Ping.name, params: .init()))
            return (r1, r2, r3, r4)
        }
        #expect(await eventually { await transport.rawSent.count >= 3 })

        // Deliver a mixed batch:
        // - 101: valid response
        // - 102: malformed error object (code is string instead of int)
        // - 42: stray primitive (non-object)
        // - 103: valid response
        // - 104: missing jsonrpc field
        await transport.deliver(
            #"[{"jsonrpc":"2.0","id":101,"result":{}},{"jsonrpc":"2.0","id":102,"error":{"code":"bad","message":"oops"}},42,{"jsonrpc":"2.0","id":103,"result":{}},{"id":104,"result":{}}]"#
        )

        let r1 = await outcome(within: .seconds(30)) { try await h1.value }
        let r2 = await outcome(within: .seconds(30)) { try await h2.value }
        let r3 = await outcome(within: .seconds(30)) { try await h3.value }
        let r4 = await outcome(within: .seconds(30)) { try await h4.value }

        #expect(!r1.didTimeOut && r1.error == nil)
        #expect(!r3.didTimeOut && r3.error == nil)

        #expect(!r2.didTimeOut)
        if case .internalError? = r2.mcpError {
            // expected
        } else {
            Issue.record("Expected internalError for malformed batch element 102, got: \(r2)")
        }

        #expect(!r4.didTimeOut)
        if case .internalError? = r4.mcpError {
            // expected
        } else {
            Issue.record("Expected internalError for malformed batch element 104, got: \(r4)")
        }
    }

    // MARK: - C5a: TaskOptions poll interval floor & waitForTask cancellation

    @Test("C5a: TaskOptions.pollInterval floors non-positive and inverted bounds to prevent CPU spin")
    func taskOptionsPollIntervalClamped() {
        let floor = Client.Configuration.TaskOptions.pollIntervalFloor
        #expect(floor == .milliseconds(10))

        let zeroOpts = Client.Configuration.TaskOptions(
            minimumPollInterval: .zero,
            maximumPollInterval: .zero,
            defaultPollInterval: .zero
        )
        #expect(zeroOpts.pollInterval(suggested: .zero) == floor)
        #expect(zeroOpts.pollInterval(suggested: .seconds(-5)) == floor)
        #expect(zeroOpts.pollInterval(suggested: nil) == floor)

        let negativeOpts = Client.Configuration.TaskOptions(
            minimumPollInterval: .seconds(-1),
            maximumPollInterval: .seconds(-2),
            defaultPollInterval: .seconds(-3)
        )
        #expect(negativeOpts.pollInterval(suggested: .zero) == floor)
        #expect(negativeOpts.pollInterval(suggested: nil) == floor)

        // Inverted bounds (max < min) must not drop below effective minimum.
        let invertedOpts = Client.Configuration.TaskOptions(
            minimumPollInterval: .milliseconds(200),
            maximumPollInterval: .zero,
            defaultPollInterval: .milliseconds(50)
        )
        #expect(invertedOpts.pollInterval(suggested: .zero) == .milliseconds(200))
    }

    @Test("C5a: waitForTask checks cancellation before consuming notifiedTasks and throws deterministically")
    func waitForTaskChecksCancellationFirst() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(
            transport,
            capabilities: #"{"extensions":{"io.modelcontextprotocol/tasks":{}}}"#,
            configuration: .init(protocolMode: .automatic, tasks: .init())
        )
        defer { Task { await client.disconnect() } }

        // Deliver a task notification while nobody is polling so it lands in notifiedTasks.
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/tasks","params":{"taskId":"t-cancel","status":"working","createdAt":"2026-09-21T14:13:20Z","lastUpdatedAt":"2026-09-21T14:13:20Z","ttlMs":null}}"#
        )
        // Give the receive loop a moment to process the notification by round-tripping a ping/discover.
        let probe = Task { try await client.discoverServer() }
        let probeReq = try await transport.message(2)
        try await transport.reply(
            to: probeReq,
            body: #""result":{"supportedVersions":["2026-07-28"],"capabilities":{},"resultType":"complete"}"#
        )
        _ = try await probe.value

        // Calling waitForTask from an already-cancelled task must throw CancellationError
        // and must NOT consume the buffered notification.
        let cancelledCall = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await client.waitForTask("t-cancel", timeout: .seconds(60))
        }
        await #expect(throws: CancellationError.self) {
            try await cancelledCall.value
        }

        // The buffered notification must still wake an uncancelled caller immediately.
        let wake = await outcome(within: .seconds(30)) {
            try await client.waitForTask("t-cancel", timeout: .seconds(60))
        }
        #expect(!wake.didTimeOut && wake.error == nil)
    }

    // MARK: - C5b: ClientTasks.drive answered-key pruning & ExactString

    @Test("C5b: driving a task that reuses an inputRequest key across rounds answers both rounds instead of livelocking")
    func taskDrivePrunesAnsweredKeysAcrossRounds() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(
            transport,
            capabilities: #"{"tools":{},"extensions":{"io.modelcontextprotocol/tasks":{}}}"#,
            clientCapabilities: [.elicitation],
            configuration: .init(
                protocolMode: .automatic,
                tasks: .init(minimumPollInterval: .milliseconds(10), defaultPollInterval: .milliseconds(10))
            )
        )
        defer { Task { await client.disconnect() } }

        let elicitationCalls = Counter()
        await client.setElicitationHandler { _, _ in
            await elicitationCalls.increment()
            let count = await elicitationCalls.value
            return .init(action: .accept, content: ["round": .int(count)])
        }

        // Drive a task that asks for key "confirm" in Round 1, transitions to working,
        // then asks for the SAME key "confirm" again in Round 2, then completes.
        let driveTask = Task {
            try await client.taskHandle(id: "task-reuse-key").result()
        }

        // 1. Initial getTask -> input_required with key "confirm" (Round 1)
        let get1 = try await transport.message(2)
        #expect(get1["method"]?.stringValue == GetTask.name)
        try await transport.reply(
            to: get1,
            body:
                #""result":{"taskId":"task-reuse-key","status":"input_required","createdAt":"2026-09-21T14:13:20Z","lastUpdatedAt":"2026-09-21T14:13:20Z","ttlMs":null,"pollIntervalMs":10,"inputRequests":{"confirm":{"method":"elicitation/create","params":{"message":"Round 1","requestedSchema":{"type":"object","properties":{}}}}}}"#
        )

        // 2. Client answers Round 1 with tasks/update
        let update1 = try await transport.message(3)
        #expect(update1["method"]?.stringValue == UpdateTask.name)
        try await transport.reply(to: update1, body: #""result":{}"#)

        // 3. Next getTask -> working (clears "confirm" from current inputRequests)
        let get2 = try await transport.message(4)
        #expect(get2["method"]?.stringValue == GetTask.name)
        try await transport.reply(
            to: get2,
            body:
                #""result":{"taskId":"task-reuse-key","status":"working","createdAt":"2026-09-21T14:13:20Z","lastUpdatedAt":"2026-09-21T14:13:21Z","ttlMs":null,"pollIntervalMs":10}"#
        )

        // 4. Next getTask -> input_required REUSING the same key "confirm" (Round 2)!
        let get3 = try await transport.message(5)
        #expect(get3["method"]?.stringValue == GetTask.name)
        try await transport.reply(
            to: get3,
            body:
                #""result":{"taskId":"task-reuse-key","status":"input_required","createdAt":"2026-09-21T14:13:20Z","lastUpdatedAt":"2026-09-21T14:13:22Z","ttlMs":null,"pollIntervalMs":10,"inputRequests":{"confirm":{"method":"elicitation/create","params":{"message":"Round 2","requestedSchema":{"type":"object","properties":{}}}}}}"#
        )

        // 5. Client MUST answer Round 2 with tasks/update (previously livelocked!).
        let update2 = try await transport.message(6)
        #expect(update2["method"]?.stringValue == UpdateTask.name)
        try await transport.reply(to: update2, body: #""result":{}"#)

        // 6. Final getTask -> completed
        let get4 = try await transport.message(7)
        #expect(get4["method"]?.stringValue == GetTask.name)
        try await transport.reply(
            to: get4,
            body:
                #""result":{"taskId":"task-reuse-key","status":"completed","createdAt":"2026-09-21T14:13:20Z","lastUpdatedAt":"2026-09-21T14:13:23Z","ttlMs":null,"result":{"content":[{"type":"text","text":"all done"}]}}"#
        )

        let finalResult = await outcome(within: .seconds(30)) { try await driveTask.value }
        #expect(!finalResult.didTimeOut, "Task drive livelocked on reused inputRequest key")
        if case .returned(let toolResult) = finalResult {
            #expect(toolResult.content == [.text("all done")])
        } else {
            Issue.record("Unexpected task drive outcome: \(finalResult)")
        }
        #expect(await elicitationCalls.value == 2)
    }

    @Test("C5b back-to-back: reused key with changed payload answers immediately without intermediate working snapshot, while identical stale payload is skipped")
    func taskDriveReusedKeyWithoutIntermediateWorkingSnapshot() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(
            transport,
            capabilities: #"{"tools":{},"extensions":{"io.modelcontextprotocol/tasks":{}}}"#,
            clientCapabilities: [.elicitation],
            configuration: .init(
                protocolMode: .automatic,
                tasks: .init(minimumPollInterval: .milliseconds(10), defaultPollInterval: .milliseconds(10))
            )
        )
        defer { Task { await client.disconnect() } }

        let elicitationCalls = Counter()
        await client.setElicitationHandler { _, _ in
            await elicitationCalls.increment()
            let count = await elicitationCalls.value
            return .init(action: .accept, content: ["round": .int(count)])
        }

        let driveTask = Task {
            try await client.taskHandle(id: "task-reuse-direct").result()
        }

        // 1. Initial getTask -> input_required with key "confirm" (Round 1)
        let get1 = try await transport.message(2)
        #expect(get1["method"]?.stringValue == GetTask.name)
        try await transport.reply(
            to: get1,
            body:
                #""result":{"taskId":"task-reuse-direct","status":"input_required","createdAt":"2026-09-21T14:13:20Z","lastUpdatedAt":"2026-09-21T14:13:20Z","ttlMs":null,"pollIntervalMs":10,"inputRequests":{"confirm":{"method":"elicitation/create","params":{"message":"Round 1","requestedSchema":{"type":"object","properties":{}}}}}}"#
        )

        // 2. Client answers Round 1 with tasks/update
        let update1 = try await transport.message(3)
        #expect(update1["method"]?.stringValue == UpdateTask.name)
        try await transport.reply(to: update1, body: #""result":{}"#)

        // 3. Stale getTask still echoing identical Round 1 request -> must NOT re-prompt!
        let get2 = try await transport.message(4)
        #expect(get2["method"]?.stringValue == GetTask.name)
        try await transport.reply(
            to: get2,
            body:
                #""result":{"taskId":"task-reuse-direct","status":"input_required","createdAt":"2026-09-21T14:13:20Z","lastUpdatedAt":"2026-09-21T14:13:20Z","ttlMs":null,"pollIntervalMs":10,"inputRequests":{"confirm":{"method":"elicitation/create","params":{"message":"Round 1","requestedSchema":{"type":"object","properties":{}}}}}}"#
        )

        // 4. Next getTask goes straight to Round 2 reusing key "confirm" with a new prompt
        //    (no intermediate working snapshot ever observed).
        let get3 = try await transport.message(5)
        #expect(get3["method"]?.stringValue == GetTask.name)
        try await transport.reply(
            to: get3,
            body:
                #""result":{"taskId":"task-reuse-direct","status":"input_required","createdAt":"2026-09-21T14:13:20Z","lastUpdatedAt":"2026-09-21T14:13:21Z","ttlMs":null,"pollIntervalMs":10,"inputRequests":{"confirm":{"method":"elicitation/create","params":{"message":"Round 2","requestedSchema":{"type":"object","properties":{}}}}}}"#
        )

        // 5. Client MUST answer Round 2 immediately with tasks/update.
        let update2 = try await transport.message(6)
        #expect(update2["method"]?.stringValue == UpdateTask.name)
        try await transport.reply(to: update2, body: #""result":{}"#)

        // 6. Final getTask -> completed
        let get4 = try await transport.message(7)
        #expect(get4["method"]?.stringValue == GetTask.name)
        try await transport.reply(
            to: get4,
            body:
                #""result":{"taskId":"task-reuse-direct","status":"completed","createdAt":"2026-09-21T14:13:20Z","lastUpdatedAt":"2026-09-21T14:13:22Z","ttlMs":null,"result":{"content":[{"type":"text","text":"direct done"}]}}"#
        )

        let finalResult = await outcome(within: .seconds(30)) { try await driveTask.value }
        #expect(!finalResult.didTimeOut, "Task drive livelocked on back-to-back reused inputRequest key")
        if case .returned(let toolResult) = finalResult {
            #expect(toolResult.content == [.text("direct done")])
        } else {
            Issue.record("Unexpected task drive outcome: \(finalResult)")
        }
        #expect(await elicitationCalls.value == 2)
    }

    // MARK: - B1: Dedicated progressInboundTask prevents HOL-blocking by slow unrelated notifications

    @Test("B1: slow unrelated notification handler does not head-of-line block progress notifications or RPC responses")
    func slowUnrelatedNotificationDoesNotBlockProgressOrResponse() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectHandshake(transport)
        defer { Task { await client.disconnect() } }

        let unrelatedEntered = Flag()
        let unrelatedGate = AsyncStream<Void>.makeStream()
        defer { unrelatedGate.continuation.finish() }

        await client.addNotificationHandler(for: ResourceUpdatedNotification.self) { _ in
            await unrelatedEntered.set()
            for await _ in unrelatedGate.stream { break }
        }

        let progressHandledFlag = Flag()
        await client.addNotificationHandler(for: ProgressNotification.self) { _ in
            await progressHandledFlag.set()
        }

        // 1. Trigger the slow unrelated notification handler on `inboundTask`.
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"uri":"test://slow"}}"#
        )
        #expect(await eventually { await unrelatedEntered.isSet })

        // 2. Send a tool call with a progress token while `inboundTask` is blocked.
        let handle = try await client.startToolCall(
            name: "work",
            meta: Metadata(progressToken: .string("tok-b1"))
        )
        let callReq = try await transport.message(3)
        #expect(callReq["method"]?.stringValue == CallTool.name)

        // 3. Deliver a progress notification followed immediately by the tool response.
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-b1","progress":1,"total":1}}"#
        )
        try await transport.reply(
            to: callReq,
            body: #""result":{"content":[{"type":"text","text":"completed"}]}"#
        )

        // 4. Both the progress handler and the RPC response MUST finish promptly
        // even though `ResourceUpdatedNotification` is STILL blocked!
        let callOutcome = await outcome(within: .seconds(30)) { try await handle.value }
        #expect(!callOutcome.didTimeOut, "RPC response was head-of-line blocked by slow unrelated notification handler")
        if case .returned(let result) = callOutcome {
            #expect(result.content == [.text("completed")])
        } else {
            Issue.record("Unexpected tool call outcome: \(callOutcome)")
        }
        #expect(await progressHandledFlag.isSet, "Progress handler must run before the response is delivered")

        unrelatedGate.continuation.finish()
    }

    @Test("B1: reconnecting inside a ProgressNotification handler succeeds cleanly without clobbering new connection")
    func reconnectInsideProgressHandler() async throws {
        let t1 = ScriptedClientTransport()
        let t2 = ScriptedClientTransport()
        let client = try await connectHandshake(t1)
        defer { Task { await client.disconnect() } }

        let reconnected = Flag()
        let handlerNotCancelledAfterReconnect = RecordedBox<Bool>(false)
        let t1HandlerGate = AsyncStream<Void>.makeStream()
        let t2ProgressEntered = Flag()
        let t2ProgressGate = AsyncStream<Void>.makeStream()
        let t2ProgressReceived = Flag()
        let didReconnect = RecordedBox<Bool>(false)
        defer {
            t1HandlerGate.continuation.finish()
            t2ProgressGate.continuation.finish()
        }

        await client.addNotificationHandler(for: ProgressNotification.self) { message in
            if !(await didReconnect.value) {
                await didReconnect.set(true)
                let connecting2 = Task { try await client.connect(transport: t2) }
                let init2 = try await t2.message(1)
                try await t2.reply(
                    to: init2,
                    body:
                        #""result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"s2","version":"1"}}"#
                )
                _ = try await connecting2.value
                _ = try await t2.message(2)  // notifications/initialized
                await handlerNotCancelledAfterReconnect.set(!Task.isCancelled)
                await reconnected.set()
                // Hold t1's progress handler open until t2 has parked handle2's response,
                // so releasing this gate deterministically executes t1's stale
                // progressHandled("tok-reconn", generation: gen1) against t2's parked state.
                for await _ in t1HandlerGate.stream { break }
            } else if message.params.progressToken == .string("tok-reconn") {
                await t2ProgressEntered.set()
                for await _ in t2ProgressGate.stream { break }
                await t2ProgressReceived.set()
            }
        }

        let handle1 = try await client.startToolCall(
            name: "work",
            meta: Metadata(progressToken: .string("tok-reconn"))
        )
        _ = try await t1.message(3)
        await t1.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-reconn","progress":1,"total":2}}"#
        )

        #expect(await eventually { await reconnected.isSet })
        #expect(await handlerNotCancelledAfterReconnect.value == true)
        let out1 = await outcome(within: .seconds(30)) { try await handle1.value }
        #expect(out1.mcpError == .connectionClosed)
        #expect(await client.isConnected == true)

        // Reuse the SAME progress token on t2 and park handle2's reply behind t2's progress.
        let handle2 = try await client.startToolCall(
            name: "work2",
            meta: Metadata(progressToken: .string("tok-reconn"))
        )
        let call2 = try await t2.message(3)
        await t2.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-reconn","progress":1,"total":1}}"#
        )
        #expect(await eventually { await t2ProgressEntered.isSet })
        try await t2.reply(to: call2, body: #""result":{"content":[{"type":"text","text":"t2 ok"}]}"#)

        // Round-trip a probe Ping on t2 to guarantee t2's receive loop has read and parked call2's reply.
        let probe = try await client.send(Request<Ping>(id: "t2-park-probe", method: Ping.name, params: .init()))
        let sentProbe = try await t2.message(4)
        #expect(sentProbe["id"] == "t2-park-probe")
        try await t2.reply(to: sentProbe, body: #""result":{}"#)
        _ = try await probe.value

        let handle2Completed = Flag()
        let handle2Task = Task {
            let result = try await handle2.value
            await handle2Completed.set()
            return result
        }

        // Release t1's progress handler so its stale progressHandled("tok-reconn", generation: gen1)
        // executes while handle2's reply is parked on t2.
        t1HandlerGate.continuation.finish()
        #expect(await eventually { await client.staleProgressHandledCount == 1 })

        // t1's stale progressHandled must NOT unpark handle2 prematurely!
        #expect(await handle2Completed.isSet == false)
        #expect(await t2ProgressReceived.isSet == false)

        // Now release t2's progress handler; handle2 must complete cleanly after progress finishes.
        t2ProgressGate.continuation.finish()
        let out2 = await outcome(within: .seconds(30)) { try await handle2Task.value }
        #expect(!out2.didTimeOut && out2.error == nil)
        if case .returned(let res) = out2 {
            #expect(res.content == [.text("t2 ok")])
        }
        #expect(await t2ProgressReceived.isSet)

        await client.disconnect()
    }

    // MARK: - Follow-up Review Regression Tests (F1, F2, F6, F7, F8, F9, F10)

    @Test("F2: cancelling an unsent request in Batch A and reusing the ID in concurrent Batch B does not hijack or fail Batch B")
    func cancelledBatchRequestDoesNotHijackOrFailConcurrentBatch() async throws {
        struct BatchAbortError: Error {}

        let transport = ScriptedClientTransport()
        let client = try await connectHandshake(transport)
        defer { Task { await client.disconnect() } }

        // Part 1: sendBatch path — Batch A finishes after Batch B reuses the cancelled ID.
        let batchAAdded = Flag()
        let batchAGate = AsyncStream<Void>.makeStream()
        defer { batchAGate.continuation.finish() }

        let batchATask = Task {
            try await client.withBatch { batch in
                let staleHandle = try await batch.add(
                    Request<Ping>(id: "cross-batch-send", method: Ping.name, params: .init()))
                try await client.cancelRequest("cross-batch-send")
                await batchAAdded.set()
                for await _ in batchAGate.stream { break }
                return staleHandle
            }
        }
        #expect(await eventually { await batchAAdded.isSet })

        // Batch B reuses "cross-batch-send" with a distinct method (tools/list).
        let batchBAdded = Flag()
        let batchBGate = AsyncStream<Void>.makeStream()
        defer { batchBGate.continuation.finish() }

        let batchBTask = Task {
            try await client.withBatch { batch in
                let handle = try await batch.add(
                    Request<ListTools>(id: "cross-batch-send", method: ListTools.name, params: .init()))
                await batchBAdded.set()
                for await _ in batchBGate.stream { break }
                return handle
            }
        }
        #expect(await eventually { await batchBAdded.isSet })

        // Let Batch A finish first: it must NOT transmit the cancelled Ping or steal Batch B's slot.
        let rawCountBeforeBatchA = await transport.rawSent.count
        batchAGate.continuation.finish()
        let staleHandle = try await batchATask.value
        await #expect(throws: CancellationError.self) { _ = try await staleHandle.value }
        #expect(await transport.rawSent.count == rawCountBeforeBatchA)

        // Now let Batch B finish: it must emit tools/list and receive its response cleanly.
        batchBGate.continuation.finish()
        let liveHandle = try await batchBTask.value
        #expect(await eventually { await transport.rawSent.count == rawCountBeforeBatchA + 1 })
        let sentBatchData = try #require(await transport.rawSent.last)
        let sentBatch = try JSONDecoder().decode([Value].self, from: sentBatchData)
        #expect(sentBatch.count == 1)
        #expect(sentBatch[0].objectValue?["method"] == .string(ListTools.name))
        #expect(sentBatch[0].objectValue?["id"] == .string("cross-batch-send"))

        await transport.deliver(#"[{"jsonrpc":"2.0","id":"cross-batch-send","result":{"tools":[]}}]"#)
        let liveOutcome = await outcome(within: .seconds(30)) { try await liveHandle.value }
        #expect(!liveOutcome.didTimeOut && liveOutcome.error == nil)

        // Part 2: abandonBatch path — Batch A throws after Batch B reuses the cancelled ID.
        let abandonAAdded = Flag()
        let abandonAGate = AsyncStream<Void>.makeStream()
        defer { abandonAGate.continuation.finish() }

        let abandonATask = Task {
            try await client.withBatch { batch in
                _ = try await batch.add(
                    Request<Ping>(id: "cross-batch-abandon", method: Ping.name, params: .init()))
                try await client.cancelRequest("cross-batch-abandon")
                await abandonAAdded.set()
                for await _ in abandonAGate.stream { break }
                throw BatchAbortError()
            }
        }
        #expect(await eventually { await abandonAAdded.isSet })

        let abandonBAdded = Flag()
        let abandonBGate = AsyncStream<Void>.makeStream()
        defer { abandonBGate.continuation.finish() }

        let abandonBTask = Task {
            try await client.withBatch { batch in
                let handle = try await batch.add(
                    Request<ListTools>(id: "cross-batch-abandon", method: ListTools.name, params: .init()))
                await abandonBAdded.set()
                for await _ in abandonBGate.stream { break }
                return handle
            }
        }
        #expect(await eventually { await abandonBAdded.isSet })

        // Abandon Batch A: must NOT fail Batch B's unsent request.
        abandonAGate.continuation.finish()
        await #expect(throws: BatchAbortError.self) { try await abandonATask.value }

        let rawCountBeforeAbandonB = await transport.rawSent.count
        abandonBGate.continuation.finish()
        let abandonBHandle = try await abandonBTask.value
        #expect(await eventually { await transport.rawSent.count == rawCountBeforeAbandonB + 1 })
        await transport.deliver(#"[{"jsonrpc":"2.0","id":"cross-batch-abandon","result":{"tools":[]}}]"#)
        let abandonBOut = await outcome(within: .seconds(30)) { try await abandonBHandle.value }
        #expect(!abandonBOut.didTimeOut && abandonBOut.error == nil)
    }

    @Test("F1: stale batch cleanup after reconnect does not fail a reused ID on Connection 2")
    func staleBatchCleanupAfterReconnectDoesNotFailNewConnectionRequest() async throws {
        struct OldBatchError: Error {}

        let t1 = ScriptedClientTransport()
        let client = try await connectHandshake(t1)
        defer { Task { await client.disconnect() } }

        let oldAbandonAdded = Flag()
        let oldAbandonGate = AsyncStream<Void>.makeStream()
        defer { oldAbandonGate.continuation.finish() }
        let oldAbandonTask = Task {
            try await client.withBatch { batch in
                _ = try await batch.add(Request<Ping>(id: "gen-id-1", method: Ping.name, params: .init()))
                await oldAbandonAdded.set()
                for await _ in oldAbandonGate.stream { break }
                throw OldBatchError()
            }
        }

        let oldSendAdded = Flag()
        let oldSendGate = AsyncStream<Void>.makeStream()
        defer { oldSendGate.continuation.finish() }
        let oldSendTask = Task {
            try await client.withBatch { batch in
                _ = try await batch.add(Request<Ping>(id: "gen-id-2", method: Ping.name, params: .init()))
                await oldSendAdded.set()
                for await _ in oldSendGate.stream { break }
            }
        }

        #expect(await eventually {
            let abandonReady = await oldAbandonAdded.isSet
            let sendReady = await oldSendAdded.isSet
            return abandonReady && sendReady
        })

        // Reconnect to t2 and open a new batch reusing both IDs.
        let t2 = ScriptedClientTransport()
        let connecting2 = Task { try await client.connect(transport: t2) }
        let init2 = try await t2.message(1)
        try await t2.reply(
            to: init2,
            body: #""result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"s2","version":"1"}}"#
        )
        _ = try await connecting2.value
        _ = try await t2.message(2)  // notifications/initialized

        let newBatchAdded = Flag()
        let newBatchGate = AsyncStream<Void>.makeStream()
        defer { newBatchGate.continuation.finish() }
        let newBatchTask = Task {
            try await client.withBatch { batch in
                let h1 = try await batch.add(Request<Ping>(id: "gen-id-1", method: Ping.name, params: .init()))
                let h2 = try await batch.add(Request<Ping>(id: "gen-id-2", method: Ping.name, params: .init()))
                await newBatchAdded.set()
                for await _ in newBatchGate.stream { break }
                return (h1, h2)
            }
        }
        #expect(await eventually { await newBatchAdded.isSet })

        // Let both stale Connection 1 batches exit (one via abandonBatch, one via sendBatch).
        oldAbandonGate.continuation.finish()
        oldSendGate.continuation.finish()
        await #expect(throws: OldBatchError.self) { try await oldAbandonTask.value }
        await #expect(throws: MCPError.connectionClosed) { try await oldSendTask.value }

        // Connection 2's batch must still send and resolve both requests cleanly.
        newBatchGate.continuation.finish()
        let (h1, h2) = try await newBatchTask.value
        #expect(await eventually { await t2.rawSent.count >= 3 })
        await t2.deliver(
            #"[{"jsonrpc":"2.0","id":"gen-id-1","result":{}},{"jsonrpc":"2.0","id":"gen-id-2","result":{}}]"#
        )
        let o1 = await outcome(within: .seconds(30)) { try await h1.value }
        let o2 = await outcome(within: .seconds(30)) { try await h2.value }
        #expect(!o1.didTimeOut && o1.error == nil)
        #expect(!o2.didTimeOut && o2.error == nil)
    }

    @Test("F8/F10: duplicate ID is rejected during active multi-round-trip exchange and immediately reusable after cancel")
    func duplicateIDRejectedDuringActiveRoundTripsAndReusableImmediatelyAfterCancel() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(transport, clientCapabilities: [.elicitation])
        defer { Task { await client.disconnect() } }

        let elicitationEntered = Flag()
        let elicitationGate = AsyncStream<Void>.makeStream()
        defer { elicitationGate.continuation.finish() }

        await client.setElicitationHandler { _, _ in
            await elicitationEntered.set()
            for await _ in elicitationGate.stream { break }
            return .init(action: .accept, content: ["ok": .bool(true)])
        }

        // 1. Start MRTR CallTool with explicit ID "mrtr-dup".
        let handle1 = try await client.send(
            Request<CallTool>(id: "mrtr-dup", method: CallTool.name, params: .init(name: "ask")))
        let round1 = try await transport.message(2)
        #expect(round1["id"] == "mrtr-dup")

        // Reply with input_required so Round 1 leaves pendingRequests while roundTrips["mrtr-dup"] stays active.
        try await transport.reply(
            to: round1,
            body:
                #""result":{"content":[],"resultType":"input_required","inputRequests":{"q":{"method":"elicitation/create","params":{"message":"confirm","requestedSchema":{"type":"object","properties":{}}}}}}"#
        )
        #expect(await eventually { await elicitationEntered.isSet })

        // Sending another request with the same root ID while between rounds must fail with invalidRequest.
        await #expect {
            _ = try await client.send(Request<Ping>(id: "mrtr-dup", method: Ping.name, params: .init()))
        } throws: { error in
            if case MCPError.invalidRequest(let message) = error {
                return message?.contains("already in progress") == true
            }
            return false
        }

        // Release elicitation and complete Round 2 cleanly.
        elicitationGate.continuation.finish()
        let round2 = try await transport.message(3)
        #expect(round2["method"] == .string(CallTool.name))
        try await transport.reply(to: round2, body: #""result":{"content":[{"type":"text","text":"round2-ok"}]}"#)
        let mrtrOut = await outcome(within: .seconds(30)) { try await handle1.value }
        #expect(!mrtrOut.didTimeOut && mrtrOut.error == nil)
        if case .returned(let res) = mrtrOut {
            #expect(res.content == [.text("round2-ok")])
        }

        // 2. Immediately reuse an MRTR ID after cancelRequest without spurious invalidRequest,
        //    and verify cancelledHandle's defer { endRoundTrips(...) } does not clobber reusedHandle's
        //    ActiveRoundTrip entry (F8/F23).
        let cancelledHandle = try await client.send(
            Request<CallTool>(id: "mrtr-reuse", method: CallTool.name, params: .init(name: "slow")))
        _ = try await transport.message(4)
        try await client.cancelRequest("mrtr-reuse")

        // Immediately reuse "mrtr-reuse" BEFORE awaiting cancelledHandle.value.
        let reusedHandle = try await client.send(
            Request<CallTool>(id: "mrtr-reuse", method: CallTool.name, params: .init(name: "fast")))
        await #expect(throws: CancellationError.self) { _ = try await cancelledHandle.value }

        // After cancelledHandle's defer has run, a duplicate ID must still be rejected
        // because reusedHandle's ActiveRoundTrip entry must remain intact.
        await #expect {
            _ = try await client.send(Request<Ping>(id: "mrtr-reuse", method: Ping.name, params: .init()))
        } throws: { error in
            if case MCPError.invalidRequest(let message) = error {
                return message?.contains("already in progress") == true
            }
            return false
        }

        #expect(await eventually {
            await transport.sent.count(where: { $0["method"] == .string(CallTool.name) && $0["id"] == "mrtr-reuse" }) == 2
        })
        let callToolCountBeforeReusedRound2 = await transport.sent.count(where: { $0["method"] == .string(CallTool.name) })
        // Drive reusedHandle through TWO rounds (input_required -> Round 2) to exercise
        // roundTrips["mrtr-reuse"]?.token == token inside resolveInputRequests.
        await transport.deliver(
            #"{"jsonrpc":"2.0","id":"mrtr-reuse","result":{"content":[],"resultType":"input_required","inputRequests":{"q2":{"method":"elicitation/create","params":{"message":"round2","requestedSchema":{"type":"object","properties":{}}}}}}}"#
        )
        #expect(await eventually {
            await transport.sent.count(where: { $0["method"] == .string(CallTool.name) })
                == callToolCountBeforeReusedRound2 + 1
        })
        let reusedRound2 = try #require(
            await transport.sent.last(where: { $0["method"] == .string(CallTool.name) }))
        #expect(reusedRound2["id"] != "mrtr-reuse")
        try await transport.reply(
            to: reusedRound2,
            body: #""result":{"content":[{"type":"text","text":"reused-two-round-ok"}]}"#
        )
        let reusedOut = await outcome(within: .seconds(30)) { try await reusedHandle.value }
        #expect(!reusedOut.didTimeOut && reusedOut.error == nil)
        if case .returned(let res) = reusedOut {
            #expect(res.content == [.text("reused-two-round-ok")])
        }
    }

    @Test("F10: mid-wait cancellation of waitForTask wakes cleanly and removes task poller")
    func waitForTaskMidWaitCancellation() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(
            transport,
            capabilities: #"{"extensions":{"io.modelcontextprotocol/tasks":{}}}"#,
            configuration: .init(protocolMode: .automatic, tasks: .init())
        )
        defer { Task { await client.disconnect() } }

        let waiting = Task {
            try await client.waitForTask("t-mid-cancel", timeout: .seconds(60))
        }
        #expect(await eventually { await client.taskPollerCount() == 1 })

        waiting.cancel()
        let result = await outcome(within: .seconds(30)) { try await waiting.value }
        #expect(!result.didTimeOut)
        if case .threw(let error) = result {
            #expect(error is CancellationError)
        } else {
            Issue.record("Expected CancellationError from cancelled waitForTask, got: \(result)")
        }
        #expect(await eventually { await client.taskPollerCount() == 0 })
    }

    @Test("F7/F10: listen(for:) settlement paths handle premature result, disconnect, and mid-wait cancellation")
    func listenSettlementPathsAndMidWaitCancellation() async throws {
        // 1. Premature JSON-RPC result before acknowledgement.
        do {
            let transport = ScriptedClientTransport()
            let client = try await connectStateless(transport)
            defer { Task { await client.disconnect() } }

            let listening = Task { try await client.listen(for: [.toolsListChanged]) }
            let listenReq = try await transport.message(2)
            #expect(listenReq["method"] == .string(OpenSubscriptionStream.name))
            try await transport.reply(to: listenReq, body: #""result":{}"#)

            let out = await outcome(within: .seconds(30)) { try await listening.value }
            #expect(!out.didTimeOut)
            if case .internalError(let message)? = out.mcpError {
                #expect(message?.contains("ended before it was acknowledged") == true)
            } else {
                Issue.record("Expected internalError for premature listen result, got: \(out)")
            }
        }

        // 2. disconnect() wakes listenAcknowledgements with connectionClosed.
        do {
            let transport = ScriptedClientTransport()
            let client = try await connectStateless(transport)
            defer { Task { await client.disconnect() } }

            let listening = Task { try await client.listen(for: [.toolsListChanged]) }
            _ = try await transport.message(2)
            await client.disconnect()

            let out = await outcome(within: .seconds(30)) { try await listening.value }
            #expect(!out.didTimeOut)
            #expect(out.mcpError == .connectionClosed)
        }

        // 3. Mid-wait cancellation throws CancellationError AND delivers notifications/cancelled
        //    in an uncancelled Task even when the transport rejects cancelled sends (F7).
        do {
            let transport = ScriptedClientTransport()
            await transport.setThrowOnCancelledSend(true)
            let client = try await connectStateless(transport)
            defer { Task { await client.disconnect() } }

            let listening = Task { try await client.listen(for: [.toolsListChanged]) }
            let listenReq = try await transport.message(2)
            #expect(listenReq["method"] == .string(OpenSubscriptionStream.name))

            listening.cancel()
            let out = await outcome(within: .seconds(30)) { try await listening.value }
            #expect(!out.didTimeOut)
            if case .threw(let error) = out {
                #expect(error is CancellationError)
            } else {
                Issue.record("Expected CancellationError from cancelled listen, got: \(out)")
            }

            #expect(await eventually {
                await transport.sent.contains(where: {
                    $0["method"]?.stringValue == CancelledNotification.name
                        && $0["params"]?.objectValue?["requestId"] == listenReq["id"]
                })
            })
        }
    }

    @Test("F6: calling disconnect() from inside a 2026-07-28 notification handler still cancels the active stream")
    func disconnectInsideNotificationHandlerCancelsActiveStream() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(transport)
        defer { Task { await client.disconnect() } }
        await client.setDisconnectStreamCancelTimeout(.seconds(30))

        let disconnected = Flag()
        await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
            await client.disconnect()
            await disconnected.set()
        }

        let listenReq = try await transport.message(2)
        try await transport.acknowledge(listenReq, notifications: #"{"toolsListChanged":true}"#)
        #expect(await eventually { await client.notificationStream != nil })

        let streamID = String(decoding: try JSONEncoder().encode(try #require(listenReq["id"])), as: UTF8.self)
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":\#(streamID)}}}"#
        )
        #expect(await eventually { await disconnected.isSet })
        #expect(await transport.disconnectCount == 1)
        #expect(await transport.sent.contains(where: {
            $0["method"]?.stringValue == CancelledNotification.name
                && $0["params"]?.objectValue?["requestId"] == listenReq["id"]
        }))
    }

    @Test("F10: batch fallback ignores server requests with colliding IDs, null IDs alongside empty-string ID, and truncated frames")
    func batchFallbackEdgeCases() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectHandshake(transport)
        defer { Task { await client.disconnect() } }

        let hNum = try await client.send(Request<Ping>(id: 201, method: Ping.name, params: .init()))
        let hEmpty = try await client.send(Request<Ping>(id: "", method: Ping.name, params: .init()))
        let hOther = try await client.send(Request<Ping>(id: 203, method: Ping.name, params: .init()))
        _ = try await transport.message(5)

        // 1. Server request containing "method" colliding with pending ID 201 inside a malformed batch.
        await transport.deliver(#"[{"jsonrpc":"2.0","id":201,"method":"ping"},42]"#)

        // 2. Malformed element with "id": null alongside pending empty-string ID "".
        await transport.deliver(#"[{"jsonrpc":"2.0","id":null,"error":{"code":"bad","message":"oops"}},42]"#)

        // 3. Truncated frame starting with '['.
        await transport.deliver(#"[{"jsonrpc":"2.0","id":203"#)

        // None of the three pending requests should have failed; valid responses must still complete all of them.
        await transport.deliver(
            #"[{"jsonrpc":"2.0","id":201,"result":{}},{"jsonrpc":"2.0","id":"","result":{}},{"jsonrpc":"2.0","id":203,"result":{}}]"#
        )

        let oNum = await outcome(within: .seconds(30)) { try await hNum.value }
        let oEmpty = await outcome(within: .seconds(30)) { try await hEmpty.value }
        let oOther = await outcome(within: .seconds(30)) { try await hOther.value }
        #expect(!oNum.didTimeOut && oNum.error == nil)
        #expect(!oEmpty.didTimeOut && oEmpty.error == nil)
        #expect(!oOther.didTimeOut && oOther.error == nil)
    }

    @Test("F10: ClientTasks.drive distinguishes canonically equivalent NFC and NFD inputRequest keys")
    func taskDriveDistinguishesCanonicallyEquivalentInputRequestKeys() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(
            transport,
            capabilities: #"{"tools":{},"extensions":{"io.modelcontextprotocol/tasks":{}}}"#,
            clientCapabilities: [.elicitation],
            configuration: .init(
                protocolMode: .automatic,
                tasks: .init(minimumPollInterval: .milliseconds(10), defaultPollInterval: .milliseconds(10))
            )
        )
        defer { Task { await client.disconnect() } }

        let seenKeys = RecordedBox<[String]>([])
        await client.setElicitationHandler { _, context in
            if case .taskInput(let key, _) = context.origin {
                var current = await seenKeys.value
                current.append(key)
                await seenKeys.set(current)
            }
            return .init(action: .accept, content: ["ok": .bool(true)])
        }

        let driveTask = Task {
            try await client.taskHandle(id: "task-unicode-keys").result()
        }

        // Round 1: NFD key "e\u{0301}".
        let get1 = try await transport.message(2)
        try await transport.reply(
            to: get1,
            body:
                #""result":{"taskId":"task-unicode-keys","status":"input_required","createdAt":"2026-09-21T14:13:20Z","lastUpdatedAt":"2026-09-21T14:13:20Z","ttlMs":null,"pollIntervalMs":10,"inputRequests":{"e\u0301":{"method":"elicitation/create","params":{"message":"Confirm","requestedSchema":{"type":"object","properties":{}}}}}}"#
        )
        let update1 = try await transport.message(3)
        #expect(update1["method"] == .string(UpdateTask.name))
        try await transport.reply(to: update1, body: #""result":{}"#)

        // Round 2: Canonically equivalent NFC key "\u{00E9}" with the EXACT SAME payload
        // (must be treated as a distinct ExactString key and answered rather than skipped).
        let get2 = try await transport.message(4)
        try await transport.reply(
            to: get2,
            body:
                #""result":{"taskId":"task-unicode-keys","status":"input_required","createdAt":"2026-09-21T14:13:20Z","lastUpdatedAt":"2026-09-21T14:13:21Z","ttlMs":null,"pollIntervalMs":10,"inputRequests":{"\u00e9":{"method":"elicitation/create","params":{"message":"Confirm","requestedSchema":{"type":"object","properties":{}}}}}}"#
        )
        let update2 = try await transport.message(5)
        #expect(update2["method"] == .string(UpdateTask.name))
        try await transport.reply(to: update2, body: #""result":{}"#)

        // Round 3: Complete.
        let get3 = try await transport.message(6)
        try await transport.reply(
            to: get3,
            body:
                #""result":{"taskId":"task-unicode-keys","status":"completed","createdAt":"2026-09-21T14:13:20Z","lastUpdatedAt":"2026-09-21T14:13:22Z","ttlMs":null,"result":{"content":[{"type":"text","text":"unicode-ok"}]}}"#
        )

        let finalOut = await outcome(within: .seconds(30)) { try await driveTask.value }
        #expect(!finalOut.didTimeOut && finalOut.error == nil)
        let keys = await seenKeys.value
        #expect(keys.count == 2)
        if keys.count == 2 {
            #expect(keys[0].isExactly("e\u{0301}"))
            #expect(keys[1].isExactly("\u{00E9}"))
        }
    }

    @Test("F9/F10/F22: multi-URI order-independent reconciliation avoids spurious replacement streams or retry loops")
    func multiURIOrderIndependentReconciliation() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(transport)
        defer { Task { await client.disconnect() } }

        // Pause retry backoff sleeps until cancelled so the 1-second backoff window
        // can never fire early on loaded CI runners.
        await client.setSleeper(
            AsyncSleeper(
                now: { ContinuousClock.now },
                sleepUntil: { deadline in try await Task.sleep(until: deadline, clock: .continuous) },
                sleepFor: { _ in try await Task.sleep(for: .seconds(600)) },
                wallClock: { Date() },
                randomUnit: { 0.5 }
            )
        )

        // Subscribe to file:///a, then file:///b so active stream serves ["file:///a", "file:///b"].
        let subA = Task { try await client.subscribeToResource(uri: "file:///a") }
        let listen1 = try await transport.message(2)
        try await transport.acknowledge(listen1, notifications: #"{"resourceSubscriptions":["file:///a"]}"#)
        try await subA.value

        let subB = Task { try await client.subscribeToResource(uri: "file:///b") }
        #expect(await eventually {
            await transport.sent.filter { $0["method"]?.stringValue == OpenSubscriptionStream.name }.count == 2
        })
        let listen2 = try #require(
            await transport.sent.filter { $0["method"]?.stringValue == OpenSubscriptionStream.name }.last)
        try await transport.acknowledge(
            listen2, notifications: #"{"resourceSubscriptions":["file:///a","file:///b"]}"#)
        try await subB.value
        #expect(await client.subscribedResourceURIs == ["file:///a", "file:///b"])

        // Unsubscribe file:///a -> opens replacement listen #3 for ["file:///b"], which fails transiently.
        try await client.unsubscribeFromResource(uri: "file:///a")
        #expect(await eventually {
            await transport.sent.filter { $0["method"]?.stringValue == OpenSubscriptionStream.name }.count == 3
        })
        let listen3 = try #require(
            await transport.sent.filter { $0["method"]?.stringValue == OpenSubscriptionStream.name }.last)
        try await transport.reply(to: listen3, body: #""error":{"code":-32603,"message":"transient failure"}"#)
        #expect(await eventually {
            let failures = await client.notificationStreamFailures
            let hasRetry = await client.hasScheduledNotificationStreamRetry
            return failures >= 1 && hasRetry
        })

        let listenCountBeforeResub = await transport.sent.filter {
            $0["method"]?.stringValue == OpenSubscriptionStream.name
        }.count
        #expect(listenCountBeforeResub == 3)

        // Re-subscribe file:///a: subscribedResources is now ["file:///b", "file:///a"] (reversed order).
        // Must reconcile with active stream #2 without opening a 4th listen stream or leaving retry scheduled!
        let resubA = await outcome(within: .seconds(30)) {
            try await client.subscribeToResource(uri: "file:///a")
        }
        #expect(!resubA.didTimeOut && resubA.error == nil)
        #expect(await client.hasPendingNotificationStreamOpens == false)
        #expect(await client.hasScheduledNotificationStreamRetry == false)
        #expect(await client.subscribedResourceURIs == ["file:///a", "file:///b"])
        #expect(await client.notificationStream?.id == (listen2["id"].flatMap { idVal -> ID? in
            if let s = idVal.stringValue { return .string(s) }
            if let n = idVal.intValue { return .number(n) }
            return nil
        }))
        #expect(
            await transport.sent.filter { $0["method"]?.stringValue == OpenSubscriptionStream.name }.count
                == listenCountBeforeResub
        )
    }

    // MARK: - Follow-up Review Regression Tests (F16, F17, F18, F19, F20, F21, F23)

    @Test("F16: stale expirePendingRequest and isRequestActive cannot fail or cancel a reused explicit Request.id")
    func staleExpirePendingRequestDoesNotClobberReusedID() async throws {
        // Part 1: Same-connection reuse (regular request and MRTR CallTool) + Task.isCancelled guard.
        let t1 = ScriptedClientTransport()
        let client = try await connectHandshake(t1)
        defer { Task { await client.disconnect() } }

        let req1 = try await client.send(Request<Ping>(id: "timeout-reuse", method: Ping.name, params: .init()))
        _ = try await t1.message(3)
        let (gen1, tok1) = try #require(await client.activeRequestIdentity(for: "timeout-reuse"))
        #expect(await client.isRequestActive(id: "timeout-reuse", expectedGeneration: gen1, expectedToken: tok1))

        try await client.cancelRequest("timeout-reuse")
        await #expect(throws: CancellationError.self) { _ = try await req1.value }

        // Reuse the same explicit ID for a new request on the same connection.
        let req2 = try await client.send(Request<Ping>(id: "timeout-reuse", method: Ping.name, params: .init()))
        #expect(await eventually {
            await t1.sent.count(where: { $0["method"] == .string(Ping.name) && $0["id"] == "timeout-reuse" }) == 2
        })
        let (gen2, tok2) = try #require(await client.activeRequestIdentity(for: "timeout-reuse"))
        #expect(gen2 == gen1)
        #expect(tok2 != tok1)
        #expect(
            await client.isRequestActive(id: "timeout-reuse", expectedGeneration: gen1, expectedToken: tok1) == false
        )

        let cancelCountBefore = await t1.sent.count(where: { $0["method"] == .string(CancelledNotification.name) })
        let staleTimeoutState = TimeoutState()
        await client.expirePendingRequest(
            id: "timeout-reuse",
            method: Ping.name,
            timeout: .seconds(1),
            cancelsOnTimeout: true,
            didTimeout: staleTimeoutState,
            expectedGeneration: gen1,
            expectedToken: tok1
        )
        #expect(staleTimeoutState.timedOutDuration == nil)

        // Calling expirePendingRequest from a cancelled task with the LIVE token must also be a no-op.
        let cancelledTimeoutState = TimeoutState()
        let cancelledExpire = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await client.expirePendingRequest(
                id: "timeout-reuse",
                method: Ping.name,
                timeout: .seconds(1),
                cancelsOnTimeout: true,
                didTimeout: cancelledTimeoutState,
                expectedGeneration: gen2,
                expectedToken: tok2
            )
        }
        await cancelledExpire.value
        #expect(cancelledTimeoutState.timedOutDuration == nil)

        // Reply to req2: it must still be active and succeed, with no spurious cancellation sent.
        await t1.deliver(#"{"jsonrpc":"2.0","id":"timeout-reuse","result":{}}"#)
        let res2 = await outcome(within: .seconds(30)) { try await req2.value }
        #expect(!res2.didTimeOut && res2.error == nil)
        #expect(await t1.sent.count(where: { $0["method"] == .string(CancelledNotification.name) }) == cancelCountBefore)

        // Part 2: MRTR CallTool same-connection reuse.
        let mrtr1 = try await client.send(
            Request<CallTool>(id: "timeout-mrtr", method: CallTool.name, params: .init(name: "slow")))
        #expect(await eventually {
            await t1.sent.contains(where: { $0["method"] == .string(CallTool.name) && $0["id"] == "timeout-mrtr" })
        })
        let (mrtrGen1, mrtrTok1) = try #require(await client.activeRequestIdentity(for: "timeout-mrtr"))
        try await client.cancelRequest("timeout-mrtr")
        await #expect(throws: CancellationError.self) { _ = try await mrtr1.value }

        let mrtr2 = try await client.send(
            Request<CallTool>(id: "timeout-mrtr", method: CallTool.name, params: .init(name: "fast")))
        #expect(await eventually {
            await t1.sent.count(where: { $0["method"] == .string(CallTool.name) && $0["id"] == "timeout-mrtr" }) == 2
        })
        #expect(
            await client.isRequestActive(id: "timeout-mrtr", expectedGeneration: mrtrGen1, expectedToken: mrtrTok1)
                == false
        )
        let staleMrtrTimeout = TimeoutState()
        await client.expirePendingRequest(
            id: "timeout-mrtr",
            method: CallTool.name,
            timeout: .seconds(1),
            cancelsOnTimeout: true,
            didTimeout: staleMrtrTimeout,
            expectedGeneration: mrtrGen1,
            expectedToken: mrtrTok1
        )
        #expect(staleMrtrTimeout.timedOutDuration == nil)
        await t1.deliver(#"{"jsonrpc":"2.0","id":"timeout-mrtr","result":{"content":[{"type":"text","text":"ok"}]}}"#)
        let mrtrOut2 = await outcome(within: .seconds(30)) { try await mrtr2.value }
        #expect(!mrtrOut2.didTimeOut && mrtrOut2.error == nil)

        // Part 3: Across reconnect to t2 reusing the same explicit ID.
        let beforeReconn = try await client.send(
            Request<Ping>(id: "timeout-reconn", method: Ping.name, params: .init()))
        #expect(await eventually {
            await t1.sent.contains(where: { $0["method"] == .string(Ping.name) && $0["id"] == "timeout-reconn" })
        })
        let (oldGen, oldTok) = try #require(await client.activeRequestIdentity(for: "timeout-reconn"))

        let t2 = ScriptedClientTransport()
        let connecting2 = Task { try await client.connect(transport: t2) }
        let init2 = try await t2.message(1)
        try await t2.reply(
            to: init2,
            body: #""result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"s2","version":"1"}}"#
        )
        _ = try await connecting2.value
        _ = try await t2.message(2)  // notifications/initialized
        let oldOut = await outcome(within: .seconds(30)) { try await beforeReconn.value }
        #expect(oldOut.mcpError == .connectionClosed)

        let afterReconn = try await client.send(
            Request<Ping>(id: "timeout-reconn", method: Ping.name, params: .init()))
        let sentOnT2 = try await t2.message(3)
        #expect(sentOnT2["id"] == "timeout-reconn")

        #expect(
            await client.isRequestActive(id: "timeout-reconn", expectedGeneration: oldGen, expectedToken: oldTok)
                == false
        )
        let crossConnTimeout = TimeoutState()
        await client.expirePendingRequest(
            id: "timeout-reconn",
            method: Ping.name,
            timeout: .seconds(1),
            cancelsOnTimeout: true,
            didTimeout: crossConnTimeout,
            expectedGeneration: oldGen,
            expectedToken: oldTok
        )
        #expect(crossConnTimeout.timedOutDuration == nil)

        try await t2.reply(to: sentOnT2, body: #""result":{}"#)
        let afterOut = await outcome(within: .seconds(30)) { try await afterReconn.value }
        #expect(!afterOut.didTimeOut && afterOut.error == nil)
        #expect(await t2.sent.contains(where: { $0["method"] == .string(CancelledNotification.name) }) == false)
    }

    @Test("F17: CallTool explicit ID is immediately reusable after batch abandonment and batch send failure")
    func immediateCallToolIDReuseAfterBatchAbandonAndSendFailure() async throws {
        struct BatchBodyError: Error {}
        struct BatchSendError: Error {}

        let transport = ScriptedClientTransport()
        let client = try await connectHandshake(transport)
        defer { Task { await client.disconnect() } }

        // Part 1: withBatch body throws (abandonBatch -> failUnsent).
        var abandonedHandle: RequestHandle<CallTool.Result>?
        await #expect(throws: BatchBodyError.self) {
            try await client.withBatch { batch in
                abandonedHandle = try await batch.add(
                    Request<CallTool>(id: "batch-mrtr-abandon", method: CallTool.name, params: .init(name: "first")))
                throw BatchBodyError()
            }
        }
        // Immediately reuse the same explicit ID BEFORE awaiting abandonedHandle.value!
        let reusedAfterAbandon = try await client.send(
            Request<CallTool>(id: "batch-mrtr-abandon", method: CallTool.name, params: .init(name: "second")))
        let oldAbandonHandle = try #require(abandonedHandle)
        await #expect(throws: BatchBodyError.self) { _ = try await oldAbandonHandle.value }

        let sentAbandonReuse = try await transport.message(3)
        #expect(sentAbandonReuse["id"] == "batch-mrtr-abandon")
        #expect(sentAbandonReuse["method"] == .string(CallTool.name))
        try await transport.reply(
            to: sentAbandonReuse,
            body: #""result":{"content":[{"type":"text","text":"abandon-reused-ok"}]}"#
        )
        let abandonReuseOut = await outcome(within: .seconds(30)) { try await reusedAfterAbandon.value }
        #expect(!abandonReuseOut.didTimeOut && abandonReuseOut.error == nil)
        if case .returned(let res) = abandonReuseOut {
            #expect(res.content == [.text("abandon-reused-ok")])
        }

        // Part 2: connection.send fails inside sendBatch.
        await transport.failNextBatchSend(with: BatchSendError())
        var failedSendHandle: RequestHandle<CallTool.Result>?
        await #expect(throws: BatchSendError.self) {
            try await client.withBatch { batch in
                failedSendHandle = try await batch.add(
                    Request<CallTool>(id: "batch-mrtr-send", method: CallTool.name, params: .init(name: "first")))
            }
        }
        // Immediately reuse the same explicit ID BEFORE awaiting failedSendHandle.value!
        let reusedAfterSendFail = try await client.send(
            Request<CallTool>(id: "batch-mrtr-send", method: CallTool.name, params: .init(name: "second")))
        let oldSendHandle = try #require(failedSendHandle)
        await #expect(throws: BatchSendError.self) { _ = try await oldSendHandle.value }

        #expect(await eventually {
            await transport.sent.contains(where: { $0["method"] == .string(CallTool.name) && $0["id"] == "batch-mrtr-send" })
        })
        let sentAfterFail = try #require(
            await transport.sent.last(where: { $0["method"] == .string(CallTool.name) && $0["id"] == "batch-mrtr-send" }))
        try await transport.reply(
            to: sentAfterFail,
            body: #""result":{"content":[{"type":"text","text":"sendfail-reused-ok"}]}"#
        )
        let sendReuseOut = await outcome(within: .seconds(30)) { try await reusedAfterSendFail.value }
        #expect(!sendReuseOut.didTimeOut && sendReuseOut.error == nil)
        if case .returned(let res) = sendReuseOut {
            #expect(res.content == [.text("sendfail-reused-ok")])
        }
    }

    @Test("F18: server notifications/cancelled removes unsent queued requests so they are not sent and IDs can be reused")
    func serverCancelledNotificationRemovesUnsentRequest() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectHandshake(transport)
        defer { Task { await client.disconnect() } }

        let batchAdded = Flag()
        let batchGate = AsyncStream<Void>.makeStream()
        defer { batchGate.continuation.finish() }

        let batchTask = Task {
            try await client.withBatch { batch in
                let pingHandle = try await batch.add(
                    Request<Ping>(id: "srv-cancel-ping", method: Ping.name, params: .init()))
                let toolHandle = try await batch.add(
                    Request<CallTool>(id: "srv-cancel-tool", method: CallTool.name, params: .init(name: "work")))
                await batchAdded.set()
                for await _ in batchGate.stream { break }
                return (pingHandle, toolHandle)
            }
        }
        #expect(await eventually { await batchAdded.isSet })

        // Server cancels both unsent requests while they are still queued in the open batch.
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"srv-cancel-ping","reason":"server"}}"#
        )
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"srv-cancel-tool","reason":"server"}}"#
        )

        // Wait until the receive loop has processed both cancellations by verifying they are no longer active.
        #expect(await eventually {
            let pingActive = await client.isRequestActive(id: "srv-cancel-ping")
            let toolActive = await client.isRequestActive(id: "srv-cancel-tool")
            return !pingActive && !toolActive
        })

        // Immediate ID reuse must succeed (proving unsentRequests was cleared for both).
        let reusedPing = try await client.send(
            Request<Ping>(id: "srv-cancel-ping", method: Ping.name, params: .init()))
        let reusedTool = try await client.send(
            Request<CallTool>(id: "srv-cancel-tool", method: CallTool.name, params: .init(name: "reused")))

        // Release the original batch: neither cancelled request may be transmitted as a batch array.
        batchGate.continuation.finish()
        let (oldPing, oldTool) = try await batchTask.value
        await #expect(throws: CancellationError.self) { _ = try await oldPing.value }
        await #expect(throws: CancellationError.self) { _ = try await oldTool.value }

        // Ensure both reused individual requests were sent and NO batch array was sent.
        #expect(await eventually {
            let hasPing = await transport.sent.contains(where: {
                $0["method"] == .string(Ping.name) && $0["id"] == "srv-cancel-ping"
            })
            let hasTool = await transport.sent.contains(where: {
                $0["method"] == .string(CallTool.name) && $0["id"] == "srv-cancel-tool"
            })
            return hasPing && hasTool
        })
        let sentArrays = await transport.rawSent.filter { MCPJSON.firstNonWhitespaceByte(in: $0) == 0x5B }
        #expect(sentArrays.isEmpty)

        await transport.deliver(#"{"jsonrpc":"2.0","id":"srv-cancel-ping","result":{}}"#)
        await transport.deliver(
            #"{"jsonrpc":"2.0","id":"srv-cancel-tool","result":{"content":[{"type":"text","text":"reused-ok"}]}}"#
        )
        let pingOut = await outcome(within: .seconds(30)) { try await reusedPing.value }
        let toolOut = await outcome(within: .seconds(30)) { try await reusedTool.value }
        #expect(!pingOut.didTimeOut && pingOut.error == nil)
        #expect(!toolOut.didTimeOut && toolOut.error == nil)
    }

    @Test("F19: reconnecting from a progress handler does not leak @TaskLocal notification state onto the new connection")
    func reconnectFromProgressHandlerDoesNotLeakTaskLocalsToNewConnection() async throws {
        let t1 = ScriptedClientTransport()
        let t2 = ScriptedClientTransport()
        let t3 = ScriptedClientTransport()
        let client = try await connectHandshake(
            t1,
            capabilities: #"{"tools":{}}"#,
            configuration: .handshake
        )
        defer { Task { await client.disconnect() } }

        let reconnectedToT2 = Flag()
        let t2Progress1Entered = Flag()
        let t2Progress1Gate = AsyncStream<Void>.makeStream()
        let t2Progress1Done = Flag()
        let t2Progress2Entered = Flag()
        let t2Progress2Cancelled = Flag()
        let t2Progress2Gate = AsyncStream<Void>.makeStream()
        let s2cInnerCallDone = Flag()
        let s2cProgressSeenBeforeResponse = RecordedBox<Bool>(false)
        let s2cReconnectedToT3 = Flag()
        let s2cHandlerNotCancelledAfterT3 = RecordedBox<Bool>(false)
        let phase = RecordedBox<Int>(0)
        defer {
            t2Progress1Gate.continuation.finish()
            t2Progress2Gate.continuation.finish()
        }

        await client.addNotificationHandler(for: ProgressNotification.self) { message in
            let current = await phase.value
            if current == 0 {
                await phase.set(1)
                let connecting2 = Task { try await client.connect(transport: t2) }
                let init2 = try await t2.message(1)
                try await t2.reply(
                    to: init2,
                    body:
                        #""result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"s2","version":"1"}}"#
                )
                _ = try await connecting2.value
                _ = try await t2.message(2)  // notifications/initialized
                await reconnectedToT2.set()
            } else if message.params.progressToken == .string("tok-s2c") {
                await t2Progress1Entered.set()
                for await _ in t2Progress1Gate.stream { break }
                await t2Progress1Done.set()
            } else if message.params.progressToken == .string("tok-t2-cancel-check") {
                await t2Progress2Entered.set()
                await withTaskCancellationHandler {
                    for await _ in t2Progress2Gate.stream { break }
                } onCancel: {
                    Task { await t2Progress2Cancelled.set() }
                }
            }
        }

        let s2cStartT3Gate = AsyncStream<Bool>.makeStream()
        defer { s2cStartT3Gate.continuation.finish() }

        await client.setHandler(for: ListRoots.self) { _, _ in
            // 1. Send a client request with a progress token from this server-to-client handler on t2.
            //    Because t2's receive loop cleared handlingNotificationQueue, this request MUST NOT
            //    inherit .progress / immediateResponses, so its reply MUST wait for tok-s2c progress!
            let innerHandle = try await client.startToolCall(
                name: "inner",
                meta: Metadata(progressToken: .string("tok-s2c"))
            )
            _ = try await innerHandle.value
            await s2cProgressSeenBeforeResponse.set(await t2Progress1Done.isSet)
            await s2cInnerCallDone.set()

            // 2. Wait until t2's second progress handler is active, then reconnect to t3 from this
            //    server-to-client handler. Because handlingNotificationQueue is nil (not .progress),
            //    detachConnection(sparingCaller: true) must cancel t2's progressInboundTask while
            //    sparing this roots/list handler via incomingHandlerToken.
            var shouldReconnectToT3 = false
            for await proceed in s2cStartT3Gate.stream {
                shouldReconnectToT3 = proceed
                break
            }
            guard shouldReconnectToT3 else {
                return ListRoots.Result(roots: [])
            }
            let connecting3 = Task { try await client.connect(transport: t3) }
            let init3 = try await t3.message(1)
            try await t3.reply(
                to: init3,
                body:
                    #""result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"s3","version":"1"}}"#
            )
            _ = try await connecting3.value
            _ = try await t3.message(2)  // notifications/initialized
            await s2cHandlerNotCancelledAfterT3.set(!Task.isCancelled)
            await s2cReconnectedToT3.set()
            return ListRoots.Result(roots: [])
        }

        // Trigger reconnect from t1's progress handler to t2.
        await t1.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-init","progress":1}}"#
        )
        #expect(await eventually { await reconnectedToT2.isSet })

        // Deliver a server-to-client roots/list request on t2.
        await t2.deliver(#"{"jsonrpc":"2.0","id":"s2c-1","method":"roots/list","params":{}}"#)
        let innerReq = try await t2.message(3)
        #expect(innerReq["method"] == .string(CallTool.name))

        // Deliver tok-s2c progress (blocks on t2Progress1Gate) and immediately deliver innerReq reply.
        await t2.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-s2c","progress":1,"total":1}}"#
        )
        #expect(await eventually { await t2Progress1Entered.isSet })
        try await t2.reply(to: innerReq, body: #""result":{"content":[{"type":"text","text":"inner-ok"}]}"#)

        // Probe Ping on t2 to ensure innerReq's reply was processed by t2's receive loop.
        let probe = try await client.send(Request<Ping>(id: "t2-order-probe", method: Ping.name, params: .init()))
        let sentProbe = try await t2.message(4)
        #expect(sentProbe["id"] == "t2-order-probe")
        try await t2.reply(to: sentProbe, body: #""result":{}"#)
        _ = try await probe.value

        // innerHandle must STILL be parked because roots/list handler did NOT inherit .progress!
        #expect(await s2cInnerCallDone.isSet == false)

        // Release tok-s2c progress gate -> progress runs first, then innerHandle completes.
        t2Progress1Gate.continuation.finish()
        #expect(await eventually { await s2cInnerCallDone.isSet })
        #expect(await s2cProgressSeenBeforeResponse.value == true)

        // Park t2's progressInboundTask on tok-t2-cancel-check, then let roots/list reconnect to t3.
        await t2.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-t2-cancel-check","progress":1}}"#
        )
        #expect(await eventually { await t2Progress2Entered.isSet })

        s2cStartT3Gate.continuation.yield(true)
        s2cStartT3Gate.continuation.finish()
        #expect(await eventually { await s2cReconnectedToT3.isSet })
        #expect(await s2cHandlerNotCancelledAfterT3.value == true)
        #expect(await eventually { await t2Progress2Cancelled.isSet })
    }

    @Test("F20: reusing a cancelled CallTool ID does not send tasks/cancel for the new call's task")
    func reusingCancelledCallToolIDDoesNotCancelNewTask() async throws {
        // Part 1: Raw success response path (handleRawSuccessResponse) on stateless 2026-07-28.
        do {
            let transport = ScriptedClientTransport()
            let client = try await connectStateless(
                transport,
                capabilities: #"{"tools":{},"extensions":{"io.modelcontextprotocol/tasks":{}}}"#,
                configuration: .init(protocolMode: .automatic, tasks: .init())
            )
            defer { Task { await client.disconnect() } }

            let cancelled = try await client.send(
                Request<CallTool>(id: "reuse-task-raw", method: CallTool.name, params: .init(name: "slow")))
            _ = try await transport.message(2)
            try await client.cancelRequest("reuse-task-raw")
            await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
            #expect(await client.abandonedToolCallIDs.contains("reuse-task-raw"))

            let reused = try await client.send(
                Request<CallTool>(id: "reuse-task-raw", method: CallTool.name, params: .init(name: "fast")))
            #expect(await client.abandonedToolCallIDs.contains("reuse-task-raw") == false)
            #expect(await eventually {
                await transport.sent.count(where: { $0["method"] == .string(CallTool.name) && $0["id"] == "reuse-task-raw" })
                    == 2
            })

            await transport.deliver(
                #"{"jsonrpc":"2.0","id":"reuse-task-raw","result":{"taskId":"live-task-raw","status":"working","createdAt":"2026-09-21T14:13:20Z","lastUpdatedAt":"2026-09-21T14:13:20Z","ttlMs":null,"resultType":"task"}}"#
            )
            let out = await outcome(within: .seconds(30)) { try await reused.value }
            #expect(!out.didTimeOut && out.error == nil)
            if case .returned(let res) = out {
                #expect(res.task?.taskID == "live-task-raw")
            }

            // Reading actor state after reused.value ensures handleRawSuccessResponse has finished
            // its abandoned-tool-call check deterministically.
            #expect(await client.abandonedToolTaskCancelCount == 0)
            #expect(await client.abandonedToolCallIDs.isEmpty)
            #expect(await transport.sent.contains(where: { $0["method"] == .string(CancelTask.name) }) == false)
        }

        // Part 2: Batch decoded response path (handleResponse) on handshake 2025-11-25.
        do {
            let transport = ScriptedClientTransport()
            let client = try await connectHandshake(
                transport,
                capabilities: #"{"tools":{},"tasks":{"requests":{"tools":{"call":{}}}}}"#,
                configuration: .init(protocolMode: .handshake, tasks: .init())
            )
            defer { Task { await client.disconnect() } }

            let cancelled = try await client.send(
                Request<CallTool>(id: "reuse-task-batch", method: CallTool.name, params: .init(name: "slow")))
            _ = try await transport.message(3)
            try await client.cancelRequest("reuse-task-batch")
            await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
            #expect(await client.abandonedToolCallIDs.contains("reuse-task-batch"))

            let reused = try await client.send(
                Request<CallTool>(id: "reuse-task-batch", method: CallTool.name, params: .init(name: "fast")))
            #expect(await client.abandonedToolCallIDs.contains("reuse-task-batch") == false)
            #expect(await eventually {
                await transport.sent.count(where: {
                    $0["method"] == .string(CallTool.name) && $0["id"] == "reuse-task-batch"
                }) == 2
            })

            // Deliver inside a JSON-RPC batch so handleResponse (decoded path) runs.
            await transport.deliver(
                #"[{"jsonrpc":"2.0","id":"reuse-task-batch","result":{"task":{"taskId":"live-task-batch","status":"working","createdAt":"2026-09-21T14:13:20Z","lastUpdatedAt":"2026-09-21T14:13:20Z","ttl":null}}}]"#
            )
            let out = await outcome(within: .seconds(30)) { try await reused.value }
            #expect(!out.didTimeOut && out.error == nil)
            if case .returned(let res) = out {
                #expect(res.task?.taskID == "live-task-batch")
            }

            #expect(await client.abandonedToolTaskCancelCount == 0)
            #expect(await client.abandonedToolCallIDs.isEmpty)
            #expect(await transport.sent.contains(where: { $0["method"] == .string(CancelTask.name) }) == false)
        }
    }

    @Test("F21: refused empty fallback subscription stream is retired cleanly instead of leaking open")
    func refusedEmptyFallbackSubscriptionStreamIsRetired() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(
            transport,
            capabilities: #"{"resources":{"subscribe":true}}"#
        )
        defer { Task { await client.disconnect() } }

        // Start two concurrent subscribeToResource calls with no active stream and no list-change handlers:
        // openTask1 requests {a} (kept as fallback), openTask2 requests {a, b} (current).
        let subA = Task { try await client.subscribeToResource(uri: "test://a") }
        let listen1 = try await transport.message(2)
        #expect(listen1["method"] == .string(OpenSubscriptionStream.name))

        let subB = Task { try await client.subscribeToResource(uri: "test://b") }
        let listen2 = try await transport.message(3)
        #expect(listen2["method"] == .string(OpenSubscriptionStream.name))

        // Fallback listen1 acknowledges with empty {} (refusing test://a) while listen2 is still in flight.
        try await transport.acknowledge(listen1, notifications: #"{}"#)

        let outA = await outcome(within: .seconds(30)) { try await subA.value }
        #expect(!outA.didTimeOut)
        if case .invalidRequest? = outA.mcpError {
            // expected
        } else {
            Issue.record("Expected invalidRequest for refused test://a, got: \(outA)")
        }

        // The refused empty fallback stream must be retired immediately (cancelled and cleared).
        #expect(await eventually {
            await transport.sent.contains(where: {
                $0["method"] == .string(CancelledNotification.name)
                    && $0["params"]?.objectValue?["requestId"] == listen1["id"]
            })
        })
        #expect(await client.notificationStream == nil)

        // Now listen2 fails: subB fails, no empty stream remains open, and no retry is scheduled.
        try await transport.reply(to: listen2, body: #""error":{"code":-32603,"message":"failed"}"#)
        let outB = await outcome(within: .seconds(30)) { try await subB.value }
        #expect(!outB.didTimeOut && outB.error != nil)
        #expect(await client.notificationStream == nil)
        #expect(await client.hasScheduledNotificationStreamRetry == false)
    }

    @Test("F23: general notification handlers respect progress ordering while progress handlers use immediateResponses")
    func generalVsProgressHandlerImmediateResponses() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectHandshake(transport)
        defer { Task { await client.disconnect() } }

        // Part A: General notification handler does NOT bypass progress-before-response ordering.
        let genProgressEntered = Flag()
        let genProgressGate = AsyncStream<Void>.makeStream()
        let genProgressDone = Flag()
        let genHandlerDone = Flag()
        let genSawProgressBeforeResponse = RecordedBox<Bool>(false)
        let innerProgressReceived = Flag()
        let outerProgressDone = Flag()
        defer { genProgressGate.continuation.finish() }

        await client.addNotificationHandler(for: ProgressNotification.self) { message in
            if message.params.progressToken == .string("tok-general") {
                await genProgressEntered.set()
                for await _ in genProgressGate.stream { break }
                await genProgressDone.set()
            } else if message.params.progressToken == .string("tok-outer") {
                // Part B: Progress handler sends a request with its own progress token.
                // Because handlingNotificationQueue == .progress adds it to immediateResponses,
                // awaiting it must NOT deadlock even when tok-inner progress is queued behind us.
                let inner = try await client.startToolCall(
                    name: "inner-from-progress",
                    meta: Metadata(progressToken: .string("tok-inner"))
                )
                _ = try await inner.value
                await outerProgressDone.set()
            } else if message.params.progressToken == .string("tok-inner") {
                await innerProgressReceived.set()
            }
        }

        await client.addNotificationHandler(for: ResourceUpdatedNotification.self) { _ in
            let handle = try await client.startToolCall(
                name: "from-general",
                meta: Metadata(progressToken: .string("tok-general"))
            )
            _ = try await handle.value
            await genSawProgressBeforeResponse.set(await genProgressDone.isSet)
            await genHandlerDone.set()
        }

        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"uri":"test://trigger"}}"#
        )
        let genCall = try await transport.message(3)
        #expect(genCall["method"] == .string(CallTool.name))

        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-general","progress":1,"total":1}}"#
        )
        #expect(await eventually { await genProgressEntered.isSet })
        try await transport.reply(to: genCall, body: #""result":{"content":[{"type":"text","text":"gen-ok"}]}"#)

        // Probe Ping to ensure genCall's reply was processed and parked.
        let probe = try await client.send(Request<Ping>(id: "gen-order-probe", method: Ping.name, params: .init()))
        let sentProbe = try await transport.message(4)
        #expect(sentProbe["id"] == "gen-order-probe")
        try await transport.reply(to: sentProbe, body: #""result":{}"#)
        _ = try await probe.value

        #expect(await genHandlerDone.isSet == false)
        genProgressGate.continuation.finish()
        #expect(await eventually { await genHandlerDone.isSet })
        #expect(await genSawProgressBeforeResponse.value == true)

        // Part B: Progress handler awaits inner request with tok-inner while tok-inner progress is queued.
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-outer","progress":1}}"#
        )
        let innerCall = try await transport.message(5)
        #expect(innerCall["method"] == .string(CallTool.name))

        // Deliver tok-inner progress (queued behind tok-outer on progressInboundQueue) THEN innerCall reply.
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-inner","progress":1,"total":1}}"#
        )
        try await transport.reply(to: innerCall, body: #""result":{"content":[{"type":"text","text":"inner-ok"}]}"#)

        #expect(await eventually { await outerProgressDone.isSet })
        #expect(await eventually { await innerProgressReceived.isSet })
    }

    @Test("F23: same-connection wedged send failures and delayed task cancellation do not fail reused Request.id")
    func sameConnectionWedgedSendFailureAndDelayedCancelDoNotClobberReusedID() async throws {
        struct SameConnSendError: Error {}

        let transport = ScriptedClientTransport(releaseHeldSendsOnDisconnect: true)
        let client = try await connectHandshake(transport)
        defer {
            Task {
                await transport.releaseAllHeldSends()
                await client.disconnect()
            }
        }

        // Part A: transmit() catch token guard on the same connection.
        await transport.setWedgeSend(forMethod: Ping.name, enabled: true)
        let tx1 = try await client.send(Request<Ping>(id: "same-conn-tx", method: Ping.name, params: .init()))
        #expect(await eventually { await transport.heldSendCount() == 1 })

        try await client.cancelRequest("same-conn-tx")
        await #expect(throws: CancellationError.self) { _ = try await tx1.value }

        await transport.setWedgeSend(forMethod: Ping.name, enabled: false)
        let tx2 = try await client.send(Request<Ping>(id: "same-conn-tx", method: Ping.name, params: .init()))
        #expect(await eventually {
            await transport.sent.count(where: { $0["method"] == .string(Ping.name) && $0["id"] == "same-conn-tx" }) == 2
        })

        // Fail tx1's held send AFTER tx2 is active under the same ID on the same connection.
        await transport.failAllHeldSends(with: SameConnSendError())
        #expect(await eventually { await client.ignoredStaleTransmitFailureCount == 1 })

        await transport.deliver(#"{"jsonrpc":"2.0","id":"same-conn-tx","result":{}}"#)
        let tx2Out = await outcome(within: .seconds(30)) { try await tx2.value }
        #expect(!tx2Out.didTimeOut && tx2Out.error == nil)

        // Part B: sendBatch() catch token guard on the same connection.
        await transport.setWedgeBatchSends(true)
        let batchTask = Task {
            try await client.withBatch { batch in
                try await batch.add(Request<Ping>(id: "same-conn-batch", method: Ping.name, params: .init()))
            }
        }
        #expect(await eventually { await transport.heldSendCount() == 1 })

        try await client.cancelRequest("same-conn-batch")
        let batchReused = try await client.send(
            Request<Ping>(id: "same-conn-batch", method: Ping.name, params: .init()))
        #expect(await eventually {
            await transport.sent.contains(where: {
                $0["method"] == .string(Ping.name) && $0["id"] == "same-conn-batch"
            })
        })

        await transport.failAllHeldSends(with: SameConnSendError())
        await #expect(throws: SameConnSendError.self) { _ = try await batchTask.value }
        #expect(await client.ignoredStaleBatchFailureCount == 1)

        await transport.deliver(#"{"jsonrpc":"2.0","id":"same-conn-batch","result":{}}"#)
        let batchReusedOut = await outcome(within: .seconds(30)) { try await batchReused.value }
        #expect(!batchReusedOut.didTimeOut && batchReusedOut.error == nil)

        // Part C: delayed cancelCancelledTask token guard on the same connection.
        let delayed1 = try await client.send(
            Request<Ping>(id: "same-conn-delayed", method: Ping.name, params: .init()))
        #expect(await eventually {
            let sent = await transport.sent.contains(where: { $0["id"] == "same-conn-delayed" })
            let ready = await client.isRequestWaiterReady(id: "same-conn-delayed")
            return sent && ready
        })
        let (gen1, tok1) = try #require(await client.activeRequestIdentity(for: "same-conn-delayed"))
        try await client.cancelRequest("same-conn-delayed")
        await #expect(throws: CancellationError.self) { _ = try await delayed1.value }

        let delayed2 = try await client.send(
            Request<Ping>(id: "same-conn-delayed", method: Ping.name, params: .init()))
        #expect(await eventually {
            await transport.sent.count(where: {
                $0["method"] == .string(Ping.name) && $0["id"] == "same-conn-delayed"
            }) == 2
        })
        let cancelCountBeforeDelayed = await transport.sent.count(where: {
            $0["method"] == .string(CancelledNotification.name)
        })

        // Invoke stale cancelCancelledTask directly with delayed1's (gen1, tok1) while
        // delayed2 is active on the wire under the same ID.
        await client.cancelCancelledTask("same-conn-delayed", token: tok1, generation: gen1)
        #expect(await client.ignoredStaleCancelTaskCount == 1)

        await transport.deliver(#"{"jsonrpc":"2.0","id":"same-conn-delayed","result":{}}"#)
        let delayed2Out = await outcome(within: .seconds(30)) { try await delayed2.value }
        #expect(!delayed2Out.didTimeOut && delayed2Out.error == nil)
        #expect(
            await transport.sent.count(where: { $0["method"] == .string(CancelledNotification.name) })
                == cancelCountBeforeDelayed
        )
    }

    @Test("F23: cancelled fallback openNotificationStream acknowledgement is discarded instead of installed")
    func cancelledFallbackOpenNotificationStreamIsNotInstalled() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(
            transport,
            capabilities: #"{"resources":{"subscribe":true}}"#
        )
        defer { Task { await client.disconnect() } }

        // Keep wantedNotifications non-empty ({test://b}) while notificationStream == nil
        // and notificationStreamGeneration >= 1 (listenB unacknowledged).
        let subB = Task { try await client.subscribeToResource(uri: "test://b") }
        defer { subB.cancel() }
        let listenB = try await transport.message(2)
        #expect(listenB["method"] == .string(OpenSubscriptionStream.name))
        #expect(await client.notificationStream == nil)

        // Open a separate acknowledged Subscription to simulate a late fallback acknowledgement
        // arriving on a cancelled openNotificationStream task (generation 0 < current generation).
        let openingA = Task {
            try await client.listen(for: SubscriptionFilter(resourceSubscriptions: ["test://a"]))
        }
        let listenA = try await transport.message(3)
        try await transport.acknowledge(listenA, notifications: #"{"resourceSubscriptions":["test://a"]}"#)
        let openedA = try await openingA.value

        let connGen = await client.currentConnectionGeneration
        let installTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await client.installOpenedNotificationStream(
                openedA,
                wanted: SubscriptionFilter(resourceSubscriptions: ["test://a"]),
                generation: 0,
                connectionGeneration: connGen
            )
        }
        await installTask.value

        // Must NOT install the cancelled fallback stream, and MUST send notifications/cancelled for it.
        #expect(await client.notificationStream == nil)
        #expect(await eventually {
            await transport.sent.contains(where: {
                $0["method"] == .string(CancelledNotification.name)
                    && $0["params"]?.objectValue?["requestId"] == listenA["id"]
            })
        })
    }

    @Test("F23: batch fallback logs a single aggregated warning with counts and sanitized peer IDs")
    func batchFallbackLogsSingleAggregatedSanitizedWarning() async throws {
        let recorder = BatchLogRecorder()
        let transport = ScriptedClientTransport(logger: recorder.makeLogger())
        let client = try await connectHandshake(transport)
        defer { Task { await client.disconnect() } }

        let validHandle = try await client.send(Request<Ping>(id: "ok-1", method: Ping.name, params: .init()))
        let bad1 = try await client.send(Request<Ping>(id: "bad\r\n\u{001B}1", method: Ping.name, params: .init()))
        _ = try await transport.message(4)

        // Mixed batch: 1 valid response, 6 malformed answers (including control chars in peer ID),
        // and 2 invalid non-object primitives.
        await transport.deliver(
            #"[{"jsonrpc":"2.0","id":"bad\r\n\u001b1","error":{"code":"x","message":"m"}},{"jsonrpc":"2.0","id":"bad-2","error":{"code":"x","message":"m"}},{"jsonrpc":"2.0","id":"bad-3","error":{"code":"x","message":"m"}},{"jsonrpc":"2.0","id":"bad-4","error":{"code":"x","message":"m"}},{"jsonrpc":"2.0","id":"bad-5","error":{"code":"x","message":"m"}},{"jsonrpc":"2.0","id":"bad-6","error":{"code":"x","message":"m"}},42,"str",{"jsonrpc":"2.0","id":"ok-1","result":{}}]"#
        )

        let okOut = await outcome(within: .seconds(30)) { try await validHandle.value }
        #expect(!okOut.didTimeOut && okOut.error == nil)
        let badOut = await outcome(within: .seconds(30)) { try await bad1.value }
        #expect(!badOut.didTimeOut)
        if case .internalError? = badOut.mcpError {
            // expected
        } else {
            Issue.record("Expected internalError for malformed batch element, got: \(badOut)")
        }

        #expect(await eventually {
            recorder.entries.contains {
                $0.level == .warning && $0.message == "Malformed or unexpected elements in batch received by client"
            }
        })
        let batchWarnings = recorder.entries.filter {
            $0.level == .warning && $0.message == "Malformed or unexpected elements in batch received by client"
        }
        #expect(batchWarnings.count == 1)
        if let warning = batchWarnings.first {
            #expect(warning.metadata["malformedCount"] == "6")
            #expect(warning.metadata["invalidCount"] == "2")
            let sampleIDs = try #require(warning.metadata["sampleIDs"])
            let samples = sampleIDs.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            #expect(samples.count == 4)
            #expect(!sampleIDs.contains("\r"))
            #expect(!sampleIDs.contains("\n"))
            #expect(!sampleIDs.contains("\u{001B}"))
        }
    }

    // MARK: - Follow-up Review Regression Tests (F28, F29, F31)

    @Test("F28: stale RequestHandle.value(timeout:) cannot fail or cancel a newer request reusing the same ID")
    func staleHandleValueTimeoutDoesNotClobberReusedID() async throws {
        actor UncancellableGate {
            private var opened = false
            private var waiters: [CheckedContinuation<Void, Never>] = []

            func wait() async {
                guard !opened else { return }
                await withCheckedContinuation { waiters.append($0) }
            }

            func open() {
                opened = true
                let pending = waiters
                waiters.removeAll()
                for waiter in pending {
                    waiter.resume()
                }
            }
        }

        let transport = ScriptedClientTransport()
        let client = try await connectStateless(transport, clientCapabilities: [.elicitation])
        let inputGate = UncancellableGate()
        defer {
            Task {
                await inputGate.open()
                await client.disconnect()
            }
        }

        let elicitationEntered = Flag()
        await client.setElicitationHandler { _, _ in
            await elicitationEntered.set()
            // Stay suspended until explicitly released even after task cancellation so
            // handle1's MRTR task is still unwinding while handle1.value(timeout:) runs.
            await inputGate.wait()
            return .init(action: .decline)
        }

        // 1. Send handle1 (MRTR CallTool) with explicit ID "reuse-timeout-id".
        let handle1 = try await client.send(
            Request<CallTool>(id: "reuse-timeout-id", method: CallTool.name, params: .init(name: "ask")))
        let round1 = try await transport.message(2)
        #expect(round1["id"] == "reuse-timeout-id")

        // Enter the local elicitation handler.
        try await transport.reply(
            to: round1,
            body:
                #""result":{"content":[],"resultType":"input_required","inputRequests":{"q":{"method":"elicitation/create","params":{"message":"confirm","requestedSchema":{"type":"object","properties":{}}}}}}"#
        )
        #expect(await eventually { await elicitationEntered.isSet })

        // 2. Cancel handle1: removes handle1 from roundTrips immediately while its MRTR
        //    task is still unwinding inside the elicitation handler.
        try await client.cancelRequest("reuse-timeout-id")

        // 3. Immediately reuse the exact same explicit ID for handle2 on the same connection.
        let handle2 = try await client.send(
            Request<Ping>(id: "reuse-timeout-id", method: Ping.name, params: .init()))
        #expect(await eventually {
            await transport.sent.contains(where: {
                $0["method"] == .string(Ping.name) && $0["id"] == "reuse-timeout-id"
            })
        })

        // Inject a sleeper whose sleepUntil completes immediately if any watchdog timer is
        // scheduled, so lazy identity lookup would deterministically expire handle2.
        let timerWaitCalls = AttemptCounter()
        await client.setSleeper(
            AsyncSleeper(
                now: { ContinuousClock.now },
                sleepUntil: { _ in _ = timerWaitCalls.next() },
                sleepFor: { _ in },
                wallClock: { Date() },
                randomUnit: { 0.5 }
            )
        )

        // 4. Call handle1.value(timeout:) while handle1 is unwinding and handle2 is live.
        let staleWait = Task { try await handle1.value(timeout: .milliseconds(50)) }

        // A synthetic handle without registrationIdentity must also leave handle2 untouched
        // even while suspended past the timeout duration.
        let syntheticHandle = RequestHandle<Ping.Result>(
            id: "reuse-timeout-id",
            method: Ping.name,
            task: Task {
                await inputGate.wait()
                return Ping.Result()
            },
            progress: .empty,
            client: client
        )
        let syntheticWait = Task { try await syntheticHandle.value(timeout: .milliseconds(50)) }

        // Drive an unrelated probe round-trip before releasing inputGate so any mistakenly
        // scheduled watchdog task for either handle would have fired against handle2.
        let probe = try await client.send(Request<Ping>(id: "f28-probe", method: Ping.name, params: .init()))
        #expect(await eventually { await transport.sent.contains(where: { $0["id"] == "f28-probe" }) })
        await transport.deliver(#"{"jsonrpc":"2.0","id":"f28-probe","result":{}}"#)
        _ = try await probe.value

        await inputGate.open()
        let staleOut = await outcome(within: .seconds(30)) { try await staleWait.value }
        #expect(!staleOut.didTimeOut)
        #expect(staleOut.error is CancellationError)
        let syntheticOut = await outcome(within: .seconds(30)) { try await syntheticWait.value }
        #expect(!syntheticOut.didTimeOut && syntheticOut.error == nil)
        #expect(timerWaitCalls.next() == 1)  // 0 prior sleepUntil calls

        // 5. Deliver handle2's response: it must still be active and succeed with no cancellation sent.
        await transport.deliver(#"{"jsonrpc":"2.0","id":"reuse-timeout-id","result":{}}"#)
        let handle2Out = await outcome(within: .seconds(30)) { try await handle2.value }
        #expect(!handle2Out.didTimeOut && handle2Out.error == nil)
        #expect(
            await transport.sent.contains(where: {
                $0["method"] == .string(CancelledNotification.name)
                    && $0["params"]?.objectValue?["requestId"] == "reuse-timeout-id"
            }) == false
        )
    }

    @Test("F29: cancelled notificationStreamRetry whose sleep already returned does not drop a newer retry or bypass backoff")
    func cancelledNotificationStreamRetryDoesNotDropNewerRetry() async throws {
        actor RetrySleepController {
            private var callCount = 0
            private var firstEntered = false
            private var secondEntered = false
            private var firstReleased = false
            private var firstWaiter: CheckedContinuation<Void, Never>?
            private var secondCancelled = false

            func sleep() async throws {
                callCount += 1
                let index = callCount
                if index == 1 {
                    firstEntered = true
                    if !firstReleased {
                        // Return normally (without throwing CancellationError) when released
                        // to simulate a sleep that completed right as the task was cancelled.
                        await withCheckedContinuation { firstWaiter = $0 }
                    }
                    return
                }
                secondEntered = true
                do {
                    try await Task.sleep(for: .seconds(600))
                } catch {
                    secondCancelled = true
                    throw error
                }
            }

            func releaseFirst() {
                firstReleased = true
                let waiter = firstWaiter
                firstWaiter = nil
                waiter?.resume()
            }

            func hasFirstEntered() -> Bool { firstEntered }
            func hasSecondEntered() -> Bool { secondEntered }
            func wasSecondCancelled() -> Bool { secondCancelled }
        }

        let transport = ScriptedClientTransport()
        let client = try await connectStateless(
            transport,
            capabilities: #"{"tools":{"listChanged":true},"prompts":{"listChanged":true},"resources":{"subscribe":true}}"#
        )
        let sleepController = RetrySleepController()
        defer {
            Task {
                await sleepController.releaseFirst()
                await client.disconnect()
            }
        }

        await client.setSleeper(
            AsyncSleeper(
                now: { ContinuousClock.now },
                sleepUntil: { deadline in try await Task.sleep(until: deadline, clock: .continuous) },
                sleepFor: { _ in try await sleepController.sleep() },
                wallClock: { Date() },
                randomUnit: { 0.5 }
            )
        )

        // 1. Trigger listen #1 failure -> schedules retry1 parked in sleep #1.
        let reg1 = await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
        let listen1 = try await transport.message(2)
        #expect(listen1["method"] == .string(OpenSubscriptionStream.name))
        try await transport.reply(to: listen1, body: #""error":{"code":-32603,"message":"fail-1"}"#)
        #expect(await eventually { await sleepController.hasFirstEntered() })
        let retry1 = try #require(await client.notificationStreamRetry)

        // 2. Add a second handler -> cancels retry1, opens listen #2 -> fails -> schedules retry2.
        let reg2 = await client.addNotificationHandler(for: PromptListChangedNotification.self) { _ in }
        #expect(await eventually {
            await transport.sent.count(where: { $0["method"] == .string(OpenSubscriptionStream.name) }) == 2
        })
        let listen2 = try #require(
            await transport.sent.last(where: { $0["method"] == .string(OpenSubscriptionStream.name) }))
        try await transport.reply(to: listen2, body: #""error":{"code":-32603,"message":"fail-2"}"#)
        #expect(await eventually { await sleepController.hasSecondEntered() })
        let retry2 = try #require(await client.notificationStreamRetry)
        #expect(retry1 != retry2)

        // 3. Let cancelled retry1's sleep return normally and wait for retry1 to finish on Client.
        await sleepController.releaseFirst()
        await retry1.value

        // retry1 must NOT clear retry2 or trigger an immediate 3rd listen bypassing backoff.
        #expect(await client.hasScheduledNotificationStreamRetry)
        #expect(await client.notificationStreamRetry == retry2)
        #expect(
            await transport.sent.count(where: { $0["method"] == .string(OpenSubscriptionStream.name) }) == 2
        )

        // Removing both handlers must cancel retry2 cleanly (proving it was not orphaned).
        await reg1.remove()
        await reg2.remove()
        #expect(await client.hasScheduledNotificationStreamRetry == false)
        #expect(await eventually { await sleepController.wasSecondCancelled() })
    }

    @Test("F31: removing last list-change handler when notificationStream is nil cancels retry and fallback opens")
    func removingLastHandlerCancelsRetryAndFallbackOpensWhenStreamIsNil() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(
            transport,
            capabilities: #"{"tools":{"listChanged":true},"prompts":{"listChanged":true},"resources":{"subscribe":true}}"#
        )
        defer { Task { await client.disconnect() } }

        let retryEntered = Flag()
        let retryCancelled = Flag()
        await client.setSleeper(
            AsyncSleeper(
                now: { ContinuousClock.now },
                sleepUntil: { deadline in try await Task.sleep(until: deadline, clock: .continuous) },
                sleepFor: { _ in
                    await retryEntered.set()
                    do {
                        try await Task.sleep(for: .seconds(600))
                    } catch {
                        await retryCancelled.set()
                        throw error
                    }
                },
                wallClock: { Date() },
                randomUnit: { 0.5 }
            )
        )

        // 1. Open listen #1 (tools) and leave it unacknowledged so it stays as a fallback open.
        let reg1 = await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
        let listen1 = try await transport.message(2)
        #expect(listen1["method"] == .string(OpenSubscriptionStream.name))

        // 2. Add prompts handler -> listen #2 sent (open #1 stays as fallback since notificationStream == nil).
        let reg2 = await client.addNotificationHandler(for: PromptListChangedNotification.self) { _ in }
        #expect(await eventually {
            await transport.sent.count(where: { $0["method"] == .string(OpenSubscriptionStream.name) }) == 2
        })
        let listen2 = try #require(
            await transport.sent.last(where: { $0["method"] == .string(OpenSubscriptionStream.name) }))

        // 3. Remove prompts handler -> listen #3 sent for tools (opens #1 and #2 stay as fallbacks).
        await reg2.remove()
        #expect(await eventually {
            await transport.sent.count(where: { $0["method"] == .string(OpenSubscriptionStream.name) }) == 3
        })
        let listen3 = try #require(
            await transport.sent.last(where: { $0["method"] == .string(OpenSubscriptionStream.name) }))

        // 4. Fail listen #3: clears notificationStreamFilter to nil and schedules retry while
        //    notificationStream == nil and fallback opens #1 and #2 are still pending.
        try await transport.reply(to: listen3, body: #""error":{"code":-32603,"message":"transient"}"#)
        #expect(await eventually { await retryEntered.isSet })
        #expect(await client.notificationStream == nil)
        #expect(await client.hasScheduledNotificationStreamRetry)
        #expect(await client.hasPendingNotificationStreamOpens)

        // 5. Remove the last handler: wanted becomes empty while notificationStream == nil and
        //    notificationStreamFilter == nil. Both the retry timer and fallback opens must cancel immediately.
        await reg1.remove()
        #expect(await client.hasScheduledNotificationStreamRetry == false)
        #expect(await client.hasPendingNotificationStreamOpens == false)
        #expect(await eventually { await retryCancelled.isSet })
        #expect(await eventually {
            let cancelledIDs = await transport.sent
                .filter { $0["method"] == .string(CancelledNotification.name) }
                .compactMap { $0["params"]?.objectValue?["requestId"] }
            return cancelledIDs.contains(listen1["id"] ?? .null)
                && cancelledIDs.contains(listen2["id"] ?? .null)
        })
    }

    // MARK: - Identity-Guarded Handle/Subscription Cancel, Generation-Tagged Queue Context, and Fallback Cleanup

    @Test("Late RequestHandle.cancel() after completion or cancellation does not cancel a reused ID or emit stray notifications/cancelled")
    func lateHandleCancelDoesNotCancelReusedID() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectHandshake(transport, clientCapabilities: [.elicitation])
        defer { Task { await client.disconnect() } }

        // Part A: handle1 completed normally, then handle2 reuses the same explicit ID.
        let handle1 = try await client.send(
            Request<Ping>(id: "late-cancel-done", method: Ping.name, params: .init()))
        let sent1 = try await transport.message(3)
        #expect(sent1["id"] == "late-cancel-done")
        try await transport.reply(to: sent1, body: #""result":{}"#)
        _ = try await handle1.value

        let handle2 = try await client.send(
            Request<Ping>(id: "late-cancel-done", method: Ping.name, params: .init()))
        #expect(await eventually {
            await transport.sent.count(where: {
                $0["method"] == .string(Ping.name) && $0["id"] == "late-cancel-done"
            }) == 2
        })

        let cancelCountBeforeDone = await transport.sent.count(where: {
            $0["method"] == .string(CancelledNotification.name)
        })
        await handle1.cancel(reason: "late cancel after completion")

        // Round-trip a probe to flush any stray cancellation task before resolving handle2.
        let probe1 = try await client.send(Request<Ping>(id: "probe-done", method: Ping.name, params: .init()))
        #expect(await eventually { await transport.sent.contains(where: { $0["id"] == "probe-done" }) })
        await transport.deliver(#"{"jsonrpc":"2.0","id":"probe-done","result":{}}"#)
        _ = try await probe1.value

        await transport.deliver(#"{"jsonrpc":"2.0","id":"late-cancel-done","result":{}}"#)
        let out2 = await outcome(within: .seconds(30)) { try await handle2.value }
        #expect(!out2.didTimeOut && out2.error == nil)
        #expect(
            await transport.sent.count(where: { $0["method"] == .string(CancelledNotification.name) })
                == cancelCountBeforeDone
        )

        // Part B: handle3 cancelled via handle3.cancel(), then handle4 reuses the same explicit ID,
        // and handle3.cancel() is called again.
        let handle3 = try await client.send(
            Request<Ping>(id: "late-cancel-repeat", method: Ping.name, params: .init()))
        #expect(await eventually {
            await transport.sent.contains(where: {
                $0["method"] == .string(Ping.name) && $0["id"] == "late-cancel-repeat"
            })
        })
        await handle3.cancel(reason: "first cancel")
        await #expect(throws: CancellationError.self) { _ = try await handle3.value }
        #expect(await eventually {
            await transport.sent.contains(where: {
                $0["method"] == .string(CancelledNotification.name)
                    && $0["params"]?.objectValue?["requestId"] == "late-cancel-repeat"
            })
        })

        let handle4 = try await client.send(
            Request<Ping>(id: "late-cancel-repeat", method: Ping.name, params: .init()))
        #expect(await eventually {
            await transport.sent.count(where: {
                $0["method"] == .string(Ping.name) && $0["id"] == "late-cancel-repeat"
            }) == 2
        })
        let cancelCountAfterFirst = await transport.sent.count(where: {
            $0["method"] == .string(CancelledNotification.name)
        })

        await handle3.cancel(reason: "duplicate late cancel")

        let probe2 = try await client.send(Request<Ping>(id: "probe-repeat", method: Ping.name, params: .init()))
        #expect(await eventually { await transport.sent.contains(where: { $0["id"] == "probe-repeat" }) })
        await transport.deliver(#"{"jsonrpc":"2.0","id":"probe-repeat","result":{}}"#)
        _ = try await probe2.value

        await transport.deliver(#"{"jsonrpc":"2.0","id":"late-cancel-repeat","result":{}}"#)
        let out4 = await outcome(within: .seconds(30)) { try await handle4.value }
        #expect(!out4.didTimeOut && out4.error == nil)
        #expect(
            await transport.sent.count(where: { $0["method"] == .string(CancelledNotification.name) })
                == cancelCountAfterFirst
        )

        // Part C (F45): multi-round-trip CallTool handle reuse (ActiveRoundTrip.token identity).
        await client.setElicitationHandler { _, _ in
            .init(action: .accept, content: ["ok": .bool(true)])
        }

        // C1: MRTR handle completed normally, then a second MRTR CallTool reuses the same explicit ID.
        let mrtr1 = try await client.send(
            Request<CallTool>(id: "late-cancel-mrtr-done", method: CallTool.name, params: .init(name: "first")))
        #expect(await eventually {
            await transport.sent.contains(where: {
                $0["method"] == .string(CallTool.name) && $0["id"] == "late-cancel-mrtr-done"
            })
        })
        await transport.deliver(
            #"{"jsonrpc":"2.0","id":"late-cancel-mrtr-done","result":{"content":[{"type":"text","text":"mrtr1-ok"}]}}"#
        )
        _ = try await mrtr1.value

        let mrtr2 = try await client.send(
            Request<CallTool>(id: "late-cancel-mrtr-done", method: CallTool.name, params: .init(name: "second")))
        #expect(await eventually {
            await transport.sent.count(where: {
                $0["method"] == .string(CallTool.name) && $0["id"] == "late-cancel-mrtr-done"
            }) == 2
        })
        let staleCancelsBeforeMrtr1 = await client.ignoredStaleCancelRequestCount
        let cancelCountBeforeMrtr1 = await transport.sent.count(where: {
            $0["method"] == .string(CancelledNotification.name)
        })
        await mrtr1.cancel(reason: "late mrtr cancel after completion")
        #expect(await client.ignoredStaleCancelRequestCount == staleCancelsBeforeMrtr1 + 1)

        // Drive mrtr2 through an input_required round to confirm its ActiveRoundTrip entry stayed intact.
        let callCountBeforeRound2 = await transport.sent.count(where: { $0["method"] == .string(CallTool.name) })
        await transport.deliver(
            #"{"jsonrpc":"2.0","id":"late-cancel-mrtr-done","result":{"content":[],"resultType":"input_required","inputRequests":{"q":{"method":"elicitation/create","params":{"message":"confirm","requestedSchema":{"type":"object","properties":{}}}}}}}"#
        )
        #expect(await eventually {
            await transport.sent.count(where: { $0["method"] == .string(CallTool.name) })
                == callCountBeforeRound2 + 1
        })
        let mrtr2Round2 = try #require(
            await transport.sent.last(where: { $0["method"] == .string(CallTool.name) }))
        try await transport.reply(
            to: mrtr2Round2,
            body: #""result":{"content":[{"type":"text","text":"mrtr2-round2-ok"}]}"#
        )
        let mrtrOut2 = await outcome(within: .seconds(30)) { try await mrtr2.value }
        #expect(!mrtrOut2.didTimeOut && mrtrOut2.error == nil)
        if case .returned(let res) = mrtrOut2 {
            #expect(res.content == [.text("mrtr2-round2-ok")])
        }
        #expect(
            await transport.sent.count(where: { $0["method"] == .string(CancelledNotification.name) })
                == cancelCountBeforeMrtr1
        )

        // C2: MRTR handle cancelled via cancel(), then a new MRTR CallTool reuses the same explicit ID,
        // and cancel() is invoked again on the old MRTR handle.
        let mrtr3 = try await client.send(
            Request<CallTool>(id: "late-cancel-mrtr-repeat", method: CallTool.name, params: .init(name: "slow")))
        #expect(await eventually {
            await transport.sent.contains(where: {
                $0["method"] == .string(CallTool.name) && $0["id"] == "late-cancel-mrtr-repeat"
            })
        })
        await mrtr3.cancel(reason: "first mrtr cancel")
        await #expect(throws: CancellationError.self) { _ = try await mrtr3.value }
        #expect(await eventually {
            await transport.sent.contains(where: {
                $0["method"] == .string(CancelledNotification.name)
                    && $0["params"]?.objectValue?["requestId"] == "late-cancel-mrtr-repeat"
            })
        })

        let mrtr4 = try await client.send(
            Request<CallTool>(id: "late-cancel-mrtr-repeat", method: CallTool.name, params: .init(name: "fast")))
        #expect(await eventually {
            await transport.sent.count(where: {
                $0["method"] == .string(CallTool.name) && $0["id"] == "late-cancel-mrtr-repeat"
            }) == 2
        })
        let staleCancelsBeforeMrtr3 = await client.ignoredStaleCancelRequestCount
        let cancelCountAfterMrtr3 = await transport.sent.count(where: {
            $0["method"] == .string(CancelledNotification.name)
        })
        await mrtr3.cancel(reason: "duplicate late mrtr cancel")
        #expect(await client.ignoredStaleCancelRequestCount == staleCancelsBeforeMrtr3 + 1)

        await transport.deliver(
            #"{"jsonrpc":"2.0","id":"late-cancel-mrtr-repeat","result":{"content":[{"type":"text","text":"mrtr4-ok"}]}}"#
        )
        let mrtrOut4 = await outcome(within: .seconds(30)) { try await mrtr4.value }
        #expect(!mrtrOut4.didTimeOut && mrtrOut4.error == nil)
        if case .returned(let res) = mrtrOut4 {
            #expect(res.content == [.text("mrtr4-ok")])
        }
        #expect(
            await transport.sent.count(where: { $0["method"] == .string(CancelledNotification.name) })
                == cancelCountAfterMrtr3
        )
    }

    @Test("Late RequestHandle.cancel() and Subscription.cancel() after reconnect emit no stray cancellation and do not cancel same-ID requests on the new connection")
    func lateHandleAndSubscriptionCancelAfterReconnectDoNotAffectNewConnection() async throws {
        let t1 = ScriptedClientTransport()
        let client = try await connectStateless(t1)
        defer { Task { await client.disconnect() } }

        // Start a regular request and an acknowledged Subscription on Connection 1.
        let handle1 = try await client.send(
            Request<Ping>(id: "reconn-cancel-handle", method: Ping.name, params: .init()))
        let sentPing1 = try await t1.message(2)
        #expect(sentPing1["id"] == "reconn-cancel-handle")

        let listenTask1 = Task { try await client.listen(for: [.toolsListChanged]) }
        let sentListen1 = try await t1.message(3)
        #expect(sentListen1["method"] == .string(OpenSubscriptionStream.name))
        try await t1.acknowledge(sentListen1, notifications: #"{"toolsListChanged":true}"#)
        let subscription1 = try await listenTask1.value

        // Reconnect to Connection 2 (advancing connectionGeneration).
        let t2 = ScriptedClientTransport()
        let connecting2 = Task { try await client.connect(transport: t2) }
        let discover2 = try await t2.message(1)
        try await t2.reply(
            to: discover2,
            body:
                #""result":{"supportedVersions":["2026-07-28"],"capabilities":{"tools":{"listChanged":true},"resources":{"subscribe":true}},"resultType":"complete"}"#
        )
        _ = try await connecting2.value

        let oldHandleOut = await outcome(within: .seconds(30)) { try await handle1.value }
        #expect(oldHandleOut.mcpError == .connectionClosed)
        let oldSubOut = await outcome(within: .seconds(30)) { try await subscription1.waitUntilFinished() }
        #expect(oldSubOut.mcpError == .connectionClosed)

        // Reuse BOTH handle1.id and subscription1.id on Connection 2.
        let handle2 = try await client.send(
            Request<Ping>(id: "reconn-cancel-handle", method: Ping.name, params: .init()))
        let sameSubIDReq = try await client.send(
            Request<Ping>(id: subscription1.id, method: Ping.name, params: .init()))
        #expect(await eventually {
            let hasHandle2 = await t2.sent.contains(where: {
                $0["method"] == .string(Ping.name) && $0["id"] == "reconn-cancel-handle"
            })
            let hasSubID = await t2.sent.contains(where: {
                $0["method"] == .string(Ping.name) && $0["id"] == sentListen1["id"]
            })
            return hasHandle2 && hasSubID
        })

        // Late cancel on both Connection 1 handles must be no-ops on Connection 2.
        await handle1.cancel(reason: "stale handle from t1")
        await subscription1.cancel()

        // Flush with a probe Ping on t2.
        let probe = try await client.send(Request<Ping>(id: "reconn-probe", method: Ping.name, params: .init()))
        #expect(await eventually { await t2.sent.contains(where: { $0["id"] == "reconn-probe" }) })
        await t2.deliver(#"{"jsonrpc":"2.0","id":"reconn-probe","result":{}}"#)
        _ = try await probe.value

        #expect(await t2.sent.contains(where: { $0["method"] == .string(CancelledNotification.name) }) == false)

        // Both reused-ID requests on Connection 2 must still be pending and complete cleanly.
        await t2.deliver(#"{"jsonrpc":"2.0","id":"reconn-cancel-handle","result":{}}"#)
        let subIDJSON = String(decoding: try JSONEncoder().encode(try #require(sentListen1["id"])), as: UTF8.self)
        await t2.deliver(#"{"jsonrpc":"2.0","id":\#(subIDJSON),"result":{}}"#)
        let out2 = await outcome(within: .seconds(30)) { try await handle2.value }
        let outSameSub = await outcome(within: .seconds(30)) { try await sameSubIDReq.value }
        #expect(!out2.didTimeOut && out2.error == nil)
        #expect(!outSameSub.didTimeOut && outSameSub.error == nil)

        // Active Subscription.cancel() on Connection 2 still cancels once and is idempotent on repeat calls.
        let listenTask2 = Task { try await client.listen(for: [.toolsListChanged]) }
        #expect(await eventually {
            await t2.sent.contains(where: { $0["method"] == .string(OpenSubscriptionStream.name) })
        })
        let sentListen2 = try #require(
            await t2.sent.last(where: { $0["method"] == .string(OpenSubscriptionStream.name) }))
        try await t2.acknowledge(sentListen2, notifications: #"{"toolsListChanged":true}"#)
        let subscription2 = try await listenTask2.value

        await subscription2.cancel()
        await #expect(throws: CancellationError.self) { try await subscription2.waitUntilFinished() }
        #expect(await eventually {
            await t2.sent.count(where: {
                $0["method"] == .string(CancelledNotification.name)
                    && $0["params"]?.objectValue?["requestId"] == sentListen2["id"]
            }) == 1
        })

        // Calling cancel() again must not emit a duplicate notifications/cancelled.
        await subscription2.cancel()
        let probe2 = try await client.send(Request<Ping>(id: "reconn-probe-2", method: Ping.name, params: .init()))
        #expect(await eventually { await t2.sent.contains(where: { $0["id"] == "reconn-probe-2" }) })
        await t2.deliver(#"{"jsonrpc":"2.0","id":"reconn-probe-2","result":{}}"#)
        _ = try await probe2.value
        #expect(
            await t2.sent.count(where: {
                $0["method"] == .string(CancelledNotification.name)
                    && $0["params"]?.objectValue?["requestId"] == sentListen2["id"]
            }) == 1
        )
    }

    @Test("Connection 1 progress handler on Connection 2 respects progress ordering and does not spare Connection 2's progressInboundTask on reconnect")
    func staleGenerationProgressHandlerDoesNotBypassOrderingOrSpareNewConnectionQueue() async throws {
        let t1 = ScriptedClientTransport()
        let t2 = ScriptedClientTransport()
        let t3 = ScriptedClientTransport()
        let client = try await connectHandshake(t1, capabilities: #"{"tools":{}}"#)
        defer { Task { await client.disconnect() } }

        let t2Progress1Entered = Flag()
        let t2Progress1Gate = AsyncStream<Void>.makeStream()
        let t2Progress1Done = Flag()
        let t1HandlerT2CallDone = Flag()
        let t1HandlerSawProgressBeforeResponse = RecordedBox<Bool>(false)
        let t1ReconnectT3Gate = AsyncStream<Bool>.makeStream()
        let t1ReconnectedToT3 = Flag()
        let t1HandlerNotCancelledAfterT3 = RecordedBox<Bool>(false)
        let t2Progress2Entered = Flag()
        let t2Progress2Gate = AsyncStream<Void>.makeStream()
        let t2Progress2Cancelled = Flag()
        defer {
            t2Progress1Gate.continuation.finish()
            t1ReconnectT3Gate.continuation.finish()
            t2Progress2Gate.continuation.finish()
        }

        await client.addNotificationHandler(for: ProgressNotification.self) { message in
            switch message.params.progressToken {
            case .string("tok-t1-reconn"):
                // 1. Reconnect to t2 directly inside Connection 1's progress handler.
                _ = try await client.connect(transport: t2)

                // 2. Send a progress-tracked request on Connection 2 from this Connection 1
                //    progress handler. Because handlingNotificationQueue is tagged with gen1 != gen2,
                //    it MUST NOT be added to immediateResponses and MUST wait for tok-t2-order.
                let callHandle = try await client.startToolCall(
                    name: "t2-from-t1-handler",
                    meta: Metadata(progressToken: .string("tok-t2-order"))
                )
                _ = try await callHandle.value
                await t1HandlerSawProgressBeforeResponse.set(await t2Progress1Done.isSet)
                await t1HandlerT2CallDone.set()

                // 3. Wait until t2's own progressInboundTask is blocked inside tok-t2-cancel-check,
                //    then reconnect to t3 from this Connection 1 handler. detachConnection must NOT
                //    spare t2's progressInboundTask because detachedGeneration (gen2) != gen1.
                var shouldReconnectToT3 = false
                for await proceed in t1ReconnectT3Gate.stream {
                    shouldReconnectToT3 = proceed
                    break
                }
                guard shouldReconnectToT3 else { break }
                _ = try await client.connect(transport: t3)
                await t1HandlerNotCancelledAfterT3.set(!Task.isCancelled)
                await t1ReconnectedToT3.set()

            case .string("tok-t2-order"):
                await t2Progress1Entered.set()
                for await _ in t2Progress1Gate.stream { break }
                await t2Progress1Done.set()

            case .string("tok-t2-cancel-check"):
                await t2Progress2Entered.set()
                await withTaskCancellationHandler {
                    for await _ in t2Progress2Gate.stream { break }
                } onCancel: {
                    Task { await t2Progress2Cancelled.set() }
                }

            default:
                break
            }
        }

        // Trigger Connection 1's progress handler and complete the t2 handshake.
        await t1.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-t1-reconn","progress":1}}"#
        )
        let init2 = try await t2.message(1)
        try await t2.reply(
            to: init2,
            body:
                #""result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"s2","version":"1"}}"#
        )
        _ = try await t2.message(2)  // notifications/initialized

        // Connection 1's handler now sends t2-from-t1-handler on Connection 2.
        let call2 = try await t2.message(3)
        #expect(call2["method"] == .string(CallTool.name))

        // Deliver progress on t2 (blocked on t2Progress1Gate) and immediately reply to call2.
        await t2.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-t2-order","progress":1,"total":1}}"#
        )
        #expect(await eventually { await t2Progress1Entered.isSet })
        try await t2.reply(to: call2, body: #""result":{"content":[{"type":"text","text":"ordered-ok"}]}"#)

        // Round-trip a probe Ping on t2 to prove t2's receive loop read and parked call2's reply.
        let probe = try await client.send(Request<Ping>(id: "gen-order-probe", method: Ping.name, params: .init()))
        let sentProbe = try await t2.message(4)
        #expect(sentProbe["id"] == "gen-order-probe")
        try await t2.reply(to: sentProbe, body: #""result":{}"#)
        _ = try await probe.value

        // call2 MUST still be parked behind tok-t2-order (NOT bypassed via immediateResponses).
        #expect(await t1HandlerT2CallDone.isSet == false)

        // Release tok-t2-order: progress runs to completion before call2 resolves.
        t2Progress1Gate.continuation.finish()
        #expect(await eventually { await t1HandlerT2CallDone.isSet })
        #expect(await t1HandlerSawProgressBeforeResponse.value == true)

        // Park Connection 2's progressInboundTask on tok-t2-cancel-check, then trigger reconnect to t3
        // from Connection 1's still-running progress handler.
        await t2.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-t2-cancel-check","progress":1}}"#
        )
        #expect(await eventually { await t2Progress2Entered.isSet })

        t1ReconnectT3Gate.continuation.yield(true)
        t1ReconnectT3Gate.continuation.finish()
        let init3 = try await t3.message(1)
        try await t3.reply(
            to: init3,
            body:
                #""result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"s3","version":"1"}}"#
        )
        _ = try await t3.message(2)  // notifications/initialized

        #expect(await eventually { await t1ReconnectedToT3.isSet })
        #expect(await t1HandlerNotCancelledAfterT3.value == true)
        #expect(await eventually { await t2Progress2Cancelled.isSet })
    }

    @Test("scheduleNotificationStreamRetry clears pending fallback open when failing newer open empties wantedNotifications")
    func scheduleNotificationStreamRetryClearsPendingFallbackOpen() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(
            transport,
            capabilities: #"{"resources":{"subscribe":true}}"#
        )
        defer { Task { await client.disconnect() } }

        // 1. Open listen #1 for test://a and leave it unacknowledged (notificationStream == nil).
        let subA = Task { try await client.subscribeToResource(uri: "test://a") }
        let listen1 = try await transport.message(2)
        #expect(listen1["method"] == .string(OpenSubscriptionStream.name))

        // 2. Open listen #2 for [test://a, test://b]; listen #1 stays in pendingNotificationStreamOpens as fallback.
        let subB = Task { try await client.subscribeToResource(uri: "test://b") }
        let listen2 = try await transport.message(3)
        #expect(listen2["method"] == .string(OpenSubscriptionStream.name))
        #expect(await client.notificationStream == nil)
        #expect(await client.hasPendingNotificationStreamOpens)

        // 3. Fail listen #2 BEFORE listen #1 is acknowledged: failResourceWaiters removes both test://a and test://b,
        //    emptying wantedNotifications while notificationStream == nil and listen #1 is still pending.
        try await transport.reply(to: listen2, body: #""error":{"code":-32603,"message":"transient failure"}"#)

        let outA = await outcome(within: .seconds(30)) { try await subA.value }
        let outB = await outcome(within: .seconds(30)) { try await subB.value }
        #expect(!outA.didTimeOut && outA.error != nil)
        #expect(!outB.didTimeOut && outB.error != nil)

        // scheduleNotificationStreamRetry() must invoke refreshNotificationStream() to clear
        // pendingNotificationStreamOpens and cancel the orphaned fallback listen #1.
        #expect(await client.hasPendingNotificationStreamOpens == false)
        #expect(await client.notificationStream == nil)
        #expect(await client.hasScheduledNotificationStreamRetry == false)
        #expect(await eventually {
            await transport.sent.contains(where: {
                $0["method"] == .string(CancelledNotification.name)
                    && $0["params"]?.objectValue?["requestId"] == listen1["id"]
            })
        })
    }

    // MARK: - Follow-up Review Regression Tests (F34-F46)

    @Test("F34: parked progress response does not resolve a newer request reusing the same ID")
    func parkedProgressResponseDoesNotResolveReusedRequestID() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectHandshake(transport)
        defer { Task { await client.disconnect() } }

        let progressEntered = Flag()
        let progressGate = AsyncStream<Void>.makeStream()
        let progressFinished = Flag()
        defer { progressGate.continuation.finish() }

        await client.addNotificationHandler(for: ProgressNotification.self) { message in
            if message.params.progressToken == .string("tok-f34") {
                await progressEntered.set()
                for await _ in progressGate.stream { break }
                await progressFinished.set()
            }
        }

        // 1. Send Request 1 with explicit ID "parked-reuse" and progress token "tok-f34".
        let req1 = try await client.send(
            Request<CallTool>(
                id: "parked-reuse",
                method: CallTool.name,
                params: .init(name: "first"),
                meta: Metadata(progressToken: .string("tok-f34"))
            )
        )
        let sent1 = try await transport.message(3)
        #expect(sent1["id"] == "parked-reuse")

        // 2. Deliver progress notification (blocks handler) followed by Request 1's response -> parked.
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-f34","progress":1,"total":1}}"#
        )
        #expect(await eventually { await progressEntered.isSet })

        try await transport.reply(
            to: sent1,
            body: #""result":{"content":[{"type":"text","text":"stale-response-1"}]}"#
        )
        #expect(await eventually { await client.parkedResponseCount == 1 })

        // 3. Cancel Request 1 while its response is parked; removePendingRequest must purge it.
        try await client.cancelRequest("parked-reuse")
        await #expect(throws: CancellationError.self) { _ = try await req1.value }
        #expect(await client.parkedResponseCount == 0)

        // 4. Reuse the exact same explicit ID "parked-reuse" (and same progress token) on the same connection.
        let req2 = try await client.send(
            Request<CallTool>(
                id: "parked-reuse",
                method: CallTool.name,
                params: .init(name: "second"),
                meta: Metadata(progressToken: .string("tok-f34"))
            )
        )
        #expect(await eventually {
            await transport.sent.count(where: {
                $0["method"] == .string(CallTool.name) && $0["id"] == "parked-reuse"
            }) == 2
        })

        let req2Completed = Flag()
        let req2Task = Task {
            let result = try await req2.value
            await req2Completed.set()
            return result
        }

        // 5. Release the progress handler so progressHandled("tok-f34") drains.
        progressGate.continuation.finish()
        #expect(await eventually { await progressFinished.isSet })

        // Request 2 must NOT have been resolved with Request 1's stale response!
        #expect(await req2Completed.isSet == false)
        #expect(await client.isRequestActive(id: "parked-reuse"))

        // 6. Deliver Request 2's real response and verify it resolves cleanly.
        await transport.deliver(
            #"{"jsonrpc":"2.0","id":"parked-reuse","result":{"content":[{"type":"text","text":"real-response-2"}]}}"#
        )
        let req2Out = await outcome(within: .seconds(30)) { try await req2Task.value }
        #expect(!req2Out.didTimeOut && req2Out.error == nil)
        if case .returned(let res) = req2Out {
            #expect(res.content == [.text("real-response-2")])
        } else {
            Issue.record("Unexpected req2 outcome: \(req2Out)")
        }
    }

    @Test("F35: delayed timeout cancellation does not abort or cancel a reused explicit Request.id")
    func delayedTimeoutCancellationDoesNotAbortOrCancelReusedRequestID() async throws {
        // Part 1: Handshake entry guard — timeout cancellation pauses before sendTimeoutCancellation,
        // caller catches RequestTimeoutError and immediately reuses the same ID.
        do {
            let transport = ScriptedClientTransport()
            let client = try await connectHandshake(transport)
            let cancelHookEntered = Flag()
            let cancelHookGate = AsyncStream<Void>.makeStream()
            defer {
                cancelHookGate.continuation.finish()
                Task { await client.disconnect() }
            }

            await client.setSleeper(
                AsyncSleeper(
                    now: { ContinuousClock.now },
                    sleepUntil: { _ in },
                    sleepFor: { _ in },
                    wallClock: { Date() },
                    randomUnit: { 0.5 }
                )
            )
            await client.setBeforeTimeoutCancellationHook {
                await cancelHookEntered.set()
                for await _ in cancelHookGate.stream { break }
            }

            let req1 = try await client.send(
                Request<Ping>(id: "f35-handshake", method: Ping.name, params: .init()))
            _ = try await transport.message(3)

            await #expect(throws: RequestTimeoutError.self) {
                _ = try await req1.value(timeout: .milliseconds(50))
            }
            #expect(await eventually { await cancelHookEntered.isSet })

            // Immediately reuse "f35-handshake" on the same connection before delayed cancellation runs.
            await client.setBeforeTimeoutCancellationHook(nil)
            let req2 = try await client.send(
                Request<Ping>(id: "f35-handshake", method: Ping.name, params: .init()))
            #expect(await eventually {
                await transport.sent.count(where: {
                    $0["method"] == .string(Ping.name) && $0["id"] == "f35-handshake"
                }) == 2
            })

            // Release the delayed timeout cancellation and wait for it to finish.
            cancelHookGate.continuation.finish()
            #expect(await eventually { await client.inFlightTimeoutCancellationCount == 0 })

            // No notifications/cancelled may have been sent for the reused ID, and req2 must succeed.
            #expect(
                await transport.sent.contains(where: { $0["method"] == .string(CancelledNotification.name) }) == false
            )
            await transport.deliver(#"{"jsonrpc":"2.0","id":"f35-handshake","result":{}}"#)
            let out2 = await outcome(within: .seconds(30)) { try await req2.value }
            #expect(!out2.didTimeOut && out2.error == nil)
        }

        // Part 2: Stateless entry guard — delayed sendTimeoutCancellation must not call abandonRequest
        // or send notifications/cancelled after the timed-out ID is reused.
        do {
            let transport = ScriptedClientTransport()
            await transport.setAbandonRequestResult(true)
            let client = try await connectStateless(transport)
            let cancelHookEntered = Flag()
            let cancelHookGate = AsyncStream<Void>.makeStream()
            defer {
                cancelHookGate.continuation.finish()
                Task { await client.disconnect() }
            }

            await client.setSleeper(
                AsyncSleeper(
                    now: { ContinuousClock.now },
                    sleepUntil: { _ in },
                    sleepFor: { _ in },
                    wallClock: { Date() },
                    randomUnit: { 0.5 }
                )
            )
            await client.setBeforeTimeoutCancellationHook {
                await cancelHookEntered.set()
                for await _ in cancelHookGate.stream { break }
            }

            let req1 = try await client.send(
                Request<Ping>(id: "f35-stateless-entry", method: Ping.name, params: .init()))
            _ = try await transport.message(2)

            await #expect(throws: RequestTimeoutError.self) {
                _ = try await req1.value(timeout: .milliseconds(50))
            }
            #expect(await eventually { await cancelHookEntered.isSet })

            await client.setBeforeTimeoutCancellationHook(nil)
            let req2 = try await client.send(
                Request<Ping>(id: "f35-stateless-entry", method: Ping.name, params: .init()))
            #expect(await eventually {
                await transport.sent.count(where: {
                    $0["method"] == .string(Ping.name) && $0["id"] == "f35-stateless-entry"
                }) == 2
            })

            cancelHookGate.continuation.finish()
            #expect(await eventually { await client.inFlightTimeoutCancellationCount == 0 })

            #expect(await transport.abandonedRequestIDs.isEmpty)
            #expect(
                await transport.sent.contains(where: { $0["method"] == .string(CancelledNotification.name) }) == false
            )
            await transport.deliver(#"{"jsonrpc":"2.0","id":"f35-stateless-entry","result":{}}"#)
            let out2 = await outcome(within: .seconds(30)) { try await req2.value }
            #expect(!out2.didTimeOut && out2.error == nil)
        }

        // Part 3: Stateless post-abandonRequest guard — ID is reused while abandonRequest is suspended
        // and later returns false; must NOT fall through to send notifications/cancelled.
        do {
            let transport = ScriptedClientTransport()
            await transport.setAbandonRequestResult(false)
            await transport.setWedgeAbandonRequest(true)
            let client = try await connectStateless(transport)
            defer {
                Task {
                    await transport.releaseAllHeldAbandons(returning: false)
                    await client.disconnect()
                }
            }

            await client.setSleeper(
                AsyncSleeper(
                    now: { ContinuousClock.now },
                    sleepUntil: { _ in },
                    sleepFor: { _ in },
                    wallClock: { Date() },
                    randomUnit: { 0.5 }
                )
            )

            let req1 = try await client.send(
                Request<Ping>(id: "f35-stateless-post", method: Ping.name, params: .init()))
            _ = try await transport.message(2)

            await #expect(throws: RequestTimeoutError.self) {
                _ = try await req1.value(timeout: .milliseconds(50))
            }
            #expect(await eventually { await transport.heldAbandonCount() == 1 })

            let req2 = try await client.send(
                Request<Ping>(id: "f35-stateless-post", method: Ping.name, params: .init()))
            #expect(await eventually {
                await transport.sent.count(where: {
                    $0["method"] == .string(Ping.name) && $0["id"] == "f35-stateless-post"
                }) == 2
            })

            // Resume abandonRequest with false -> post-abandonRequest reuse guard must abort fallback notify.
            await transport.releaseAllHeldAbandons(returning: false)
            #expect(await eventually { await client.inFlightTimeoutCancellationCount == 0 })

            #expect(
                await transport.sent.contains(where: { $0["method"] == .string(CancelledNotification.name) }) == false
            )
            await transport.deliver(#"{"jsonrpc":"2.0","id":"f35-stateless-post","result":{}}"#)
            let out2 = await outcome(within: .seconds(30)) { try await req2.value }
            #expect(!out2.didTimeOut && out2.error == nil)
        }

        // Part 4: Stateless cancelRequest(_:reason:) post-abandonRequest reuse guard.
        // If abandonRequest suspends and the caller reuses the ID before abandonRequest returns false,
        // cancelRequest must not fall back to emitting notifications/cancelled for the new request.
        do {
            let transport = ScriptedClientTransport()
            await transport.setAbandonRequestResult(false)
            await transport.setWedgeAbandonRequest(true)
            let client = try await connectStateless(transport)
            defer {
                Task {
                    await transport.releaseAllHeldAbandons(returning: false)
                    await client.disconnect()
                }
            }

            let req1 = try await client.send(
                Request<Ping>(id: "f35-cancel-post", method: Ping.name, params: .init()))
            _ = try await transport.message(2)

            let cancelTask = Task {
                try await client.cancelRequest("f35-cancel-post", reason: "stale cancel")
            }
            #expect(await eventually { await transport.heldAbandonCount() == 1 })
            await #expect(throws: CancellationError.self) { _ = try await req1.value }

            let req2 = try await client.send(
                Request<Ping>(id: "f35-cancel-post", method: Ping.name, params: .init()))
            #expect(await eventually {
                await transport.sent.count(where: {
                    $0["method"] == .string(Ping.name) && $0["id"] == "f35-cancel-post"
                }) == 2
            })

            // Resume abandonRequest with false -> post-abandonRequest reuse guard must abort fallback notify.
            await transport.releaseAllHeldAbandons(returning: false)
            try await cancelTask.value

            #expect(
                await transport.sent.contains(where: { $0["method"] == .string(CancelledNotification.name) }) == false
            )
            await transport.deliver(#"{"jsonrpc":"2.0","id":"f35-cancel-post","result":{}}"#)
            let out2 = await outcome(within: .seconds(30)) { try await req2.value }
            #expect(!out2.didTimeOut && out2.error == nil)
        }
    }

    @Test("F36: late responses (raw, decoded, malformed) for unsent reused IDs are ignored and preserve unsentRequests")
    func lateResponseForUnsentReusedIDIsIgnoredAndPreservesUnsentRequest() async throws {
        let recorder = BatchLogRecorder()
        let transport = ScriptedClientTransport(logger: recorder.makeLogger())
        let client = try await connectHandshake(transport)
        defer { Task { await client.disconnect() } }

        // 1. Send and cancel three requests so the server might still send late replies for them.
        let oldRaw = try await client.send(Request<CallTool>(id: "unsent-raw", method: CallTool.name, params: .init(name: "a")))
        let oldDecoded = try await client.send(
            Request<CallTool>(id: "unsent-dec", method: CallTool.name, params: .init(name: "b")))
        let oldMalformed = try await client.send(
            Request<Ping>(id: "unsent-bad", method: Ping.name, params: .init()))
        _ = try await transport.message(5)

        try await client.cancelRequest("unsent-raw")
        try await client.cancelRequest("unsent-dec")
        try await client.cancelRequest("unsent-bad")
        await #expect(throws: CancellationError.self) { _ = try await oldRaw.value }
        await #expect(throws: CancellationError.self) { _ = try await oldDecoded.value }
        await #expect(throws: CancellationError.self) { _ = try await oldMalformed.value }

        // 2. Re-register all three IDs inside an open withBatch so they remain in unsentRequests.
        let batchAdded = Flag()
        let batchGate = AsyncStream<Void>.makeStream()
        defer { batchGate.continuation.finish() }

        let batchTask = Task {
            try await client.withBatch { batch in
                let hRaw = try await batch.add(
                    Request<CallTool>(id: "unsent-raw", method: CallTool.name, params: .init(name: "a2")))
                let hDec = try await batch.add(
                    Request<CallTool>(id: "unsent-dec", method: CallTool.name, params: .init(name: "b2")))
                let hBad = try await batch.add(
                    Request<Ping>(id: "unsent-bad", method: Ping.name, params: .init()))
                await batchAdded.set()
                for await _ in batchGate.stream { break }
                return (hRaw, hDec, hBad)
            }
        }
        #expect(await eventually { await batchAdded.isSet })

        // 3. Deliver late responses while all three IDs are still unsent:
        //    - single raw success for "unsent-raw" (handleRawSuccessResponse path)
        //    - batch decoded response for "unsent-dec" (handleResponse path)
        //    - single AND batch malformed responses for "unsent-bad" (receive loop malformed paths)
        await transport.deliver(
            #"{"jsonrpc":"2.0","id":"unsent-raw","result":{"content":[{"type":"text","text":"stale-raw"}]}}"#
        )
        await transport.deliver(
            #"[{"jsonrpc":"2.0","id":"unsent-dec","result":{"content":[{"type":"text","text":"stale-dec"}]}}]"#
        )
        await transport.deliver(#"{"jsonrpc":"2.0","id":"unsent-bad","error":{"code":"bad","message":"stale"}}"#)
        await transport.deliver(
            #"[{"jsonrpc":"2.0","id":"unsent-bad","error":{"code":"bad","message":"stale"}},42]"#
        )

        // Wait deterministically for all four deliveries (raw, decoded, single malformed, and
        // batch malformed) to be processed before checking active state and releasing the batch.
        #expect(await eventually {
            let ignored = await client.ignoredUnsentResponseCount
            let entries = recorder.entries
            let sawSingleMalformed = entries.contains {
                $0.level == .warning
                    && $0.message == "Unexpected message received by client (not single/batch response or notification)"
            }
            let sawBatchMalformed = entries.contains {
                $0.level == .warning
                    && $0.message == "Malformed or unexpected elements in batch received by client"
            }
            return ignored == 2 && sawSingleMalformed && sawBatchMalformed
        })

        // All three requests must STILL be active (not resolved or failed by late replies).
        #expect(await client.isRequestActive(id: "unsent-raw"))
        #expect(await client.isRequestActive(id: "unsent-dec"))
        #expect(await client.isRequestActive(id: "unsent-bad"))

        // 4. Release the batch: all three requests must transmit as one batch array and resolve with real replies.
        let rawCountBeforeBatch = await transport.rawSent.count
        batchGate.continuation.finish()
        let (hRaw, hDec, hBad) = try await batchTask.value
        #expect(await eventually { await transport.rawSent.count == rawCountBeforeBatch + 1 })

        let batchData = try #require(await transport.rawSent.last)
        let batchArray = try JSONDecoder().decode([Value].self, from: batchData)
        #expect(batchArray.count == 3)

        await transport.deliver(
            #"[{"jsonrpc":"2.0","id":"unsent-raw","result":{"content":[{"type":"text","text":"real-raw"}]}},{"jsonrpc":"2.0","id":"unsent-dec","result":{"content":[{"type":"text","text":"real-dec"}]}},{"jsonrpc":"2.0","id":"unsent-bad","result":{}}]"#
        )
        let outRaw = await outcome(within: .seconds(30)) { try await hRaw.value }
        let outDec = await outcome(within: .seconds(30)) { try await hDec.value }
        let outBad = await outcome(within: .seconds(30)) { try await hBad.value }

        if case .returned(let res) = outRaw {
            #expect(res.content == [.text("real-raw")])
        } else {
            Issue.record("Unexpected raw outcome: \(outRaw)")
        }
        if case .returned(let res) = outDec {
            #expect(res.content == [.text("real-dec")])
        } else {
            Issue.record("Unexpected decoded outcome: \(outDec)")
        }
        #expect(!outBad.didTimeOut && outBad.error == nil)

        let unsentWarnings = recorder.entries.filter {
            $0.level == .warning && $0.message == "Ignoring response for unsent request"
        }
        #expect(unsentWarnings.count == 2)
    }

    @Test("F37: waitForTask clamps extreme TaskOptions poll durations without trapping on overflow")
    func waitForTaskClampsExtremePollIntervalWithoutTrapping() async throws {
        let extremeOpts = Client.Configuration.TaskOptions(minimumPollInterval: .seconds(Int64.max))
        #expect(extremeOpts.pollInterval(suggested: nil) == .seconds(Int64.max))

        let transport = ScriptedClientTransport()
        let client = try await connectStateless(
            transport,
            capabilities: #"{"extensions":{"io.modelcontextprotocol/tasks":{}}}"#,
            configuration: .init(protocolMode: .automatic, tasks: extremeOpts)
        )
        defer { Task { await client.disconnect() } }

        // 1. Wakes promptly on task notification without trapping when timeout is .seconds(Int64.max).
        let waitNotify = Task {
            try await client.waitForTask("t-extreme-wake", timeout: .seconds(Int64.max))
        }
        #expect(await eventually { await client.taskPollerCount() == 1 })
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/tasks","params":{"taskId":"t-extreme-wake","status":"working","createdAt":"2026-09-21T14:13:20Z","lastUpdatedAt":"2026-09-21T14:13:20Z","ttlMs":null}}"#
        )
        let notifyOut = await outcome(within: .seconds(30)) { try await waitNotify.value }
        #expect(!notifyOut.didTimeOut && notifyOut.error == nil)
        #expect(await eventually { await client.taskPollerCount() == 0 })

        // 2. Wakes promptly on cancellation without trapping when timeout is .seconds(Int64.max).
        let waitCancel = Task {
            try await client.waitForTask("t-extreme-cancel", timeout: .seconds(Int64.max))
        }
        #expect(await eventually { await client.taskPollerCount() == 1 })
        waitCancel.cancel()
        let cancelOut = await outcome(within: .seconds(30)) { try await waitCancel.value }
        #expect(!cancelOut.didTimeOut)
        #expect(cancelOut.error is CancellationError)
        #expect(await eventually { await client.taskPollerCount() == 0 })
    }

    @Test("F38/F46: cancelNotificationStreamOnDisconnect covers abandonRequest, MCP-Method header, caller cancel, and debug logging")
    func disconnectNotificationStreamCancelBranchesAndDebugLogging() async throws {
        struct FakeCancelSendError: Error {}

        // Case 1: Stateless transport where abandonRequest(streamID) returns true short-circuits
        // without sending notifications/cancelled.
        do {
            let transport = ScriptedClientTransport()
            await transport.setAbandonRequestResult(true)
            let client = try await connectStateless(transport)
            defer { Task { await client.disconnect() } }
            await client.setDisconnectStreamCancelTimeout(.seconds(30))

            await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
            let listen = try await transport.message(2)
            try await transport.acknowledge(listen, notifications: #"{"toolsListChanged":true}"#)
            #expect(await eventually { await client.notificationStream != nil })

            let streamID = try #require(await client.notificationStream?.id)
            await client.disconnect()

            #expect(await transport.abandonedRequestIDs == [streamID])
            #expect(
                await transport.sent.contains(where: { $0["method"] == .string(CancelledNotification.name) }) == false
            )
            #expect(await transport.disconnectCount == 1)
        }

        // Case 2: Stateless transport where abandonRequest(streamID) wedges past disconnect timeout
        // completes promptly and logs timeout at .debug (F38 + F46).
        do {
            let recorder = BatchLogRecorder()
            let transport = ScriptedClientTransport(
                releaseHeldSendsOnDisconnect: true, logger: recorder.makeLogger())
            await transport.setWedgeAbandonRequest(true)
            let client = try await connectStateless(transport)
            defer {
                Task {
                    await transport.releaseAllHeldAbandons(returning: false)
                    await client.disconnect()
                }
            }
            await client.setDisconnectStreamCancelTimeout(.milliseconds(50))

            await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
            let listen = try await transport.message(2)
            try await transport.acknowledge(listen, notifications: #"{"toolsListChanged":true}"#)
            #expect(await eventually { await client.notificationStream != nil })

            let disconnected = await outcome(within: .seconds(30)) {
                await client.disconnect()
            }
            #expect(!disconnected.didTimeOut)
            #expect(await transport.disconnectCount == 1)
            #expect(await eventually {
                recorder.entries.contains(where: {
                    $0.level == .debug && $0.message == "Timed out cancelling notification stream on disconnect"
                })
            })
        }

        // Case 3: Stateless 2026-07-28 fallback when abandonRequest returns false propagates
        // MCP-Method: notifications/cancelled header and logs non-disconnect send errors at .debug (F38 + F46).
        do {
            let recorder = BatchLogRecorder()
            let transport = ScriptedClientTransport(logger: recorder.makeLogger())
            await transport.setAbandonRequestResult(false)
            let client = try await connectStateless(transport)
            defer { Task { await client.disconnect() } }
            await client.setDisconnectStreamCancelTimeout(.seconds(30))

            await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
            let listen = try await transport.message(2)
            try await transport.acknowledge(listen, notifications: #"{"toolsListChanged":true}"#)
            #expect(await eventually { await client.notificationStream != nil })

            await transport.failNextSend(forMethod: CancelledNotification.name, with: FakeCancelSendError())
            await client.disconnect()

            let sent = await transport.sent
            let options = await transport.sentOptions
            let cancelIndex = try #require(
                sent.firstIndex(where: {
                    $0["method"] == .string(CancelledNotification.name)
                        && $0["params"]?.objectValue?["requestId"] == listen["id"]
                })
            )
            #expect(options[cancelIndex].headers[HTTPHeaderName.mcpMethod] == CancelledNotification.name)
            #expect(await eventually {
                recorder.entries.contains(where: {
                    $0.level == .debug && $0.message == "Failed to send cancellation notification on disconnect"
                })
            })
        }

        // Case 4: Cancelling the task calling disconnect() while stream cancellation is wedged
        // unblocks promptly without waiting for the 600-second cancel timeout.
        do {
            let transport = ScriptedClientTransport(releaseHeldSendsOnDisconnect: true)
            let client = try await connectStateless(transport)
            defer {
                Task {
                    await transport.releaseAllHeldSends()
                    await client.disconnect()
                }
            }
            await client.setDisconnectStreamCancelTimeout(.seconds(600))

            await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
            let listen = try await transport.message(2)
            try await transport.acknowledge(listen, notifications: #"{"toolsListChanged":true}"#)
            #expect(await eventually { await client.notificationStream != nil })

            await transport.setWedgeCancellations(true)
            let disconnecting = Task { await client.disconnect() }
            #expect(await eventually { await transport.heldSendCount() == 1 })

            disconnecting.cancel()
            let finished = await outcome(within: .seconds(30)) {
                await disconnecting.value
            }
            #expect(!finished.didTimeOut, "Cancelling disconnect() while stream cancel was wedged did not unblock promptly")
            #expect(await transport.disconnectCount == 1)
            #expect(await client.isConnected == false)
        }
    }

    @Test("F40: scheduleNotificationStreamRetry cancels dangling retry task when failing replacement open empties wantedNotifications")
    func scheduleNotificationStreamRetryClearsDanglingRetryWhenWantedEmpties() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(
            transport,
            capabilities: #"{"tools":{"listChanged":true},"resources":{"subscribe":true}}"#
        )
        defer { Task { await client.disconnect() } }

        let retryEntered = Flag()
        let retryCancelled = Flag()
        await client.setSleeper(
            AsyncSleeper(
                now: { ContinuousClock.now },
                sleepUntil: { deadline in try await Task.sleep(until: deadline, clock: .continuous) },
                sleepFor: { _ in
                    await retryEntered.set()
                    do {
                        try await Task.sleep(for: .seconds(600))
                    } catch {
                        await retryCancelled.set()
                        throw error
                    }
                },
                wallClock: { Date() },
                randomUnit: { 0.5 }
            )
        )

        // 1. Open and acknowledge listen #1 for toolsListChanged.
        let reg = await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
        let listen1 = try await transport.message(2)
        try await transport.acknowledge(listen1, notifications: #"{"toolsListChanged":true}"#)
        #expect(await eventually { await client.notificationStream != nil })

        // 2. Subscribe to test://b -> opens replacement listen #2 (tools + test://b), left unacknowledged.
        let subB = Task { try await client.subscribeToResource(uri: "test://b") }
        #expect(await eventually {
            await transport.sent.filter { $0["method"]?.stringValue == OpenSubscriptionStream.name }.count == 2
        })

        // 3. Remove tools handler -> cancels listen #2 and opens replacement listen #3 for ONLY ["test://b"].
        await reg.remove()
        #expect(await eventually {
            await transport.sent.filter { $0["method"]?.stringValue == OpenSubscriptionStream.name }.count == 3
        })
        let listen3 = try #require(
            await transport.sent.filter { $0["method"]?.stringValue == OpenSubscriptionStream.name }.last)

        // 4. End active listen #1 while listen #3 is still in flight: notificationStreamEnded clears
        //    notificationStream and schedules notificationStreamRetry (parked in paused sleeper).
        try await transport.reply(to: listen1, body: #""result":{}"#)
        #expect(await eventually { await retryEntered.isSet })
        #expect(await client.notificationStream == nil)
        #expect(await client.hasScheduledNotificationStreamRetry)
        #expect(await client.hasPendingNotificationStreamOpens)

        // 5. Fail listen #3: failResourceWaiters removes test://b, emptying wantedNotifications while
        //    notificationStream == nil, pendingNotificationStreamOpens is empty, and notificationStreamRetry != nil.
        try await transport.reply(to: listen3, body: #""error":{"code":-32603,"message":"failed"}"#)
        let subOut = await outcome(within: .seconds(30)) { try await subB.value }
        #expect(!subOut.didTimeOut && subOut.error != nil)

        // scheduleNotificationStreamRetry() must invoke refreshNotificationStream() to cancel and clear the retry.
        #expect(await client.hasScheduledNotificationStreamRetry == false)
        #expect(await client.hasPendingNotificationStreamOpens == false)
        #expect(await eventually { await retryCancelled.isSet })
    }

    @Test("F41: identity-guarded stream cancellation does not emit stray notifications/cancelled for completed streams")
    func completedStreamDoesNotEmitStrayCancellation() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(transport)
        defer { Task { await client.disconnect() } }

        // 1. Open and acknowledge a listen stream, then let the server complete it cleanly.
        let listenTask = Task { try await client.listen(for: [.toolsListChanged]) }
        let listenReq = try await transport.message(2)
        try await transport.acknowledge(listenReq, notifications: #"{"toolsListChanged":true}"#)
        let opened = try await listenTask.value

        try await transport.reply(to: listenReq, body: #""result":{}"#)
        try await opened.waitUntilFinished()

        // 2. Install a live background stream so notificationStream != nil and generation 0 is
        //    superseded, hitting the cancellation branch in installOpenedNotificationStream.
        await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in }
        let liveListen = try await transport.message(3)
        try await transport.acknowledge(liveListen, notifications: #"{"toolsListChanged":true}"#)
        #expect(await eventually { await client.notificationStream != nil })

        let staleCancelsBefore = await client.ignoredStaleCancelRequestCount
        let connGen = await client.currentConnectionGeneration
        await client.installOpenedNotificationStream(
            opened,
            wanted: [.toolsListChanged],
            generation: 0,
            connectionGeneration: connGen
        )

        // The spawned `opened.cancel()` task must see the stream is no longer active and emit NO cancellation.
        #expect(await eventually { await client.ignoredStaleCancelRequestCount == staleCancelsBefore + 1 })
        #expect(
            await transport.sent.contains(where: {
                $0["method"] == .string(CancelledNotification.name)
                    && $0["params"]?.objectValue?["requestId"] == listenReq["id"]
            }) == false
        )
    }

    @Test("F45: stale tools/list response from an older connection generation does not overwrite new connection tool metadata")
    func staleListToolsResponseDoesNotOverwriteNewConnectionMetadata() async throws {
        let t1 = ScriptedClientTransport()
        let client = try await connectStateless(
            t1,
            capabilities: #"{"tools":{}}"#
        )
        defer { Task { await client.disconnect() } }

        let gen1 = await client.currentConnectionGeneration

        // Reconnect to t2 and list t2's tool with taskSupport + x-mcp-header parameter.
        let t2 = ScriptedClientTransport()
        let connecting2 = Task { try await client.connect(transport: t2) }
        let discover2 = try await t2.message(1)
        try await t2.reply(
            to: discover2,
            body: #""result":{"supportedVersions":["2026-07-28"],"capabilities":{"tools":{}},"resultType":"complete"}"#
        )
        _ = try await connecting2.value

        let listTask = Task { try await client.listTools() }
        let listReq = try await t2.message(2)
        #expect(listReq["method"] == .string(ListTools.name))
        try await t2.reply(
            to: listReq,
            body:
                #""result":{"tools":[{"name":"new-tool","inputSchema":{"type":"object","properties":{"region":{"type":"string","x-mcp-header":"Region"}}},"execution":{"taskSupport":"optional"}}]}"#
        )
        let listed = try await listTask.value
        #expect(listed.tools.map(\.name) == ["new-tool"])
        #expect(await client.toolTaskSupport == ["new-tool": .optional])
        #expect(await client.toolHeaderParameters["new-tool"]?.map(\.headerName) == ["Mcp-Param-Region"])

        // Deliver a stale first-page ListTools.Result from Connection 1's generation containing both
        // a valid tool and a tool with an invalid x-mcp-header annotation.
        let staleTool = Tool(
            name: "old-tool",
            description: nil,
            inputSchema: [
                "type": "object",
                "properties": ["tenant": ["type": "string", "x-mcp-header": "Tenant"]],
            ],
            execution: .init(taskSupport: .required)
        )
        let invalidHeaderTool = Tool(
            name: "bad-header-tool",
            description: nil,
            inputSchema: [
                "type": "object",
                "properties": ["bad": ["type": "string", "x-mcp-header": "Invalid Header Name!"]],
            ]
        )
        let staleReturn = await client.recordTools(
            ListTools.Result(tools: [staleTool, invalidHeaderTool]),
            firstPage: true,
            generation: gen1,
            usesStandardHeaders: true
        )
        // Cache state of Connection 2 must remain untouched, while invalid x-mcp-header tools are still filtered.
        #expect(staleReturn?.tools.map(\.name) == ["old-tool"])
        #expect(await client.toolTaskSupport == ["new-tool": .optional])
        #expect(await client.toolHeaderParameters.keys.sorted() == ["new-tool"])
        #expect(await client.toolHeaderParameters["new-tool"]?.map(\.headerName) == ["Mcp-Param-Region"])
    }

    @Test("NotificationQueueContext scopes sparing to the owning Client instance across two generation-1 clients")
    func notificationQueueContextIncludesClientIdentityAcrossTwoClients() async throws {
        let transportA = ScriptedClientTransport()
        let clientA = try await connectHandshake(transportA)
        defer { Task { await clientA.disconnect() } }

        let transportB = ScriptedClientTransport()
        let clientB = try await connectHandshake(transportB)
        defer { Task { await clientB.disconnect() } }

        let bHandlerEntered = Flag()
        let bHandlerCancelled = Flag()

        await clientB.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
            await bHandlerEntered.set()
            do {
                try await Task.sleep(for: .seconds(30))
            } catch is CancellationError {
                await bHandlerCancelled.set()
            } catch {}
        }

        // Park clientB's generation-1 general notification queue inside its handler.
        await transportB.deliver(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#)
        #expect(await eventually { await bHandlerEntered.isSet })

        // Disconnect clientB from inside clientA's generation-1 general notification handler.
        // Because NotificationQueueContext includes clientID, clientB must NOT falsely spare its
        // own inboundTask (instead it cancels clientB's handler immediately).
        let aHandlerDone = Flag()
        let aCancelledDuringBDisconnect = Flag()
        await clientA.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
            await clientB.disconnect()
            if Task.isCancelled {
                await aCancelledDuringBDisconnect.set()
            }
            await aHandlerDone.set()
        }

        await transportA.deliver(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#)
        #expect(await eventually { await aHandlerDone.isSet })
        #expect(await eventually { await bHandlerCancelled.isSet })
        #expect(!(await aCancelledDuringBDisconnect.isSet))
    }

    @Test("disconnect() called from inside a notification handler runs transport.disconnect() with Task.isCancelled == false")
    func disconnectInsideNotificationHandlerRunsTransportDisconnectUncancelled() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectHandshake(transport)
        defer { Task { await client.disconnect() } }

        let handlerDone = Flag()
        let cancelledAfterDisconnect = Flag()
        await client.addNotificationHandler(for: ToolListChangedNotification.self) { _ in
            await client.disconnect()
            if Task.isCancelled {
                await cancelledAfterDisconnect.set()
            }
            await handlerDone.set()
        }

        await transport.deliver(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#)
        #expect(await eventually { await handlerDone.isSet })
        #expect(await transport.disconnectCount == 1)
        #expect(await transport.disconnectSawCancelled == false)
        #expect(await cancelledAfterDisconnect.isSet)
    }

    // MARK: - Wave B1.2: Bounded Client Notification Queues

    @Test("B1.2: inboundQueue bounds flood with rate-limited warning while preserving inline control notifications, progress, and RPCs")
    func inboundQueueBoundsFloodAndPreservesInlineAndRPCs() async throws {
        let recorder = BatchLogRecorder()
        let transport = ScriptedClientTransport(logger: recorder.makeLogger(label: "b12-inbound"))
        let client = try await connectHandshake(
            transport,
            capabilities: #"{"tools":{},"logging":{},"experimental":{},"extensions":{"io.modelcontextprotocol/tasks":{}}}"#,
            configuration: .init(protocolMode: .handshake, tasks: .init())
        )
        defer { Task { await client.disconnect() } }

        let capacity = Client.notificationQueueCapacity
        let overflowCount = 500
        let firstLogEntered = Flag()
        let logGate = AsyncStream<Void>.makeStream()
        defer { logGate.continuation.finish() }
        let singleDropEntered = Flag()
        let singleDropGate = AsyncStream<Void>.makeStream()
        defer { singleDropGate.continuation.finish() }
        let handledPayloads = RecordedBox<[String]>([])

        await client.addNotificationHandler(for: LogMessageNotification.self) { message in
            let text = message.params.data.stringValue ?? ""
            let count = await handledPayloads.modify { list -> Int in
                list.append(text)
                return list.count
            }
            if count == 1 {
                await firstLogEntered.set()
                for await _ in logGate.stream { break }
            } else if text == "single-drop-0" {
                await singleDropEntered.set()
                for await _ in singleDropGate.stream { break }
            }
        }

        let progressSeen = Flag()
        await client.addNotificationHandler(for: ProgressNotification.self) { _ in
            await progressSeen.set()
        }

        // 1. Trigger the slow log handler on `inboundTask`.
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"log-0"}}"#
        )
        #expect(await eventually { await firstLogEntered.isSet })

        // 2. Flood `capacity + overflowCount` notifications while `inboundTask` is blocked.
        for index in 1...(capacity + overflowCount) {
            await transport.deliver(
                #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"log-\#(index)"}}"#
            )
        }

        // 3. While `inboundQueue` is completely full and blocked, verify RPCs, progress,
        //    inline `notifications/cancelled`, and inline task wakeups all work promptly.
        let pingHandle = try await client.send(Request<Ping>(id: "b12-ping", method: Ping.name, params: .init()))
        let pingReq = try await transport.message(3)
        #expect(pingReq["id"] == "b12-ping")
        try await transport.reply(to: pingReq, body: #""result":{}"#)
        let pingOutcome = await outcome(within: .seconds(30)) { try await pingHandle.value }
        #expect(!pingOutcome.didTimeOut && pingOutcome.error == nil)

        // Now we know the receive loop has processed all flooded notifications ahead of `ping`.
        #expect(await client.droppedInboundNotificationCount == overflowCount)

        // Rate-limited logging: only ONE warning emitted for the entire 500-message drop burst.
        let initialWarnings = recorder.entries.filter {
            $0.level == .warning && $0.message.contains("client notification queue is full")
        }
        #expect(initialWarnings.count == 1)
        #expect(initialWarnings.first?.metadata["queue"] == "general")
        #expect(initialWarnings.first?.metadata["method"] == LogMessageNotification.name)
        #expect(initialWarnings.first?.metadata["capacity"] == "\(capacity)")
        #expect(initialWarnings.first?.metadata["byteCapacity"] == "\(Client.notificationQueueByteCapacity)")

        // Progress + CallTool still run on their isolated queue without blocking.
        let toolHandle = try await client.startToolCall(
            name: "fast",
            meta: Metadata(progressToken: .string("b12-tok"))
        )
        let toolReq = try await transport.message(4)
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"b12-tok","progress":1,"total":1}}"#
        )
        try await transport.reply(
            to: toolReq,
            body: #""result":{"content":[{"type":"text","text":"ok"}]}"#
        )
        let toolOutcome = await outcome(within: .seconds(30)) { try await toolHandle.value }
        #expect(!toolOutcome.didTimeOut && toolOutcome.error == nil)
        #expect(await progressSeen.isSet)

        // Inline `notifications/cancelled` is never dropped under a general notification flood.
        let cancelTarget = try await client.send(Request<Ping>(id: "b12-cancel", method: Ping.name, params: .init()))
        _ = try await transport.message(5)
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"b12-cancel","reason":"abort"}}"#
        )
        let cancelOutcome = await outcome(within: .seconds(30)) { try await cancelTarget.value }
        #expect(!cancelOutcome.didTimeOut)
        #expect(cancelOutcome.error is CancellationError)

        // Inline `notifications/tasks/status` wakeup is never dropped under a general notification flood.
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/tasks/status","params":{"taskId":"b12-task","status":"working","createdAt":"2026-09-21T14:13:20Z","lastUpdatedAt":"2026-09-21T14:13:20Z","ttlMs":null}}"#
        )
        let wakeOutcome = await outcome(within: .seconds(30)) {
            try await client.waitForTask("b12-task", timeout: .seconds(60))
        }
        #expect(!wakeOutcome.didTimeOut && wakeOutcome.error == nil)

        // 4. Unblock the log handler, drain the bounded 1 + capacity messages, and verify exact
        //    FIFO `.bufferingOldest` payload ordering (`log-0` through `log-\(capacity)`).
        logGate.continuation.finish()
        #expect(await eventually { await handledPayloads.value.count == 1 + capacity })
        let expectedFIFO = (0...capacity).map { "log-\($0)" }
        #expect(await handledPayloads.value == expectedFIFO)

        // Draining the general queue to empty must flush the burst summary immediately,
        // without waiting for another notification or disconnect().
        #expect(
            await eventually {
                recorder.entries.contains {
                    $0.level == .warning
                        && $0.message.contains("while client notification queue was full")
                        && $0.metadata["queue"] == "general"
                }
            }
        )
        let summaryAfterDrain = recorder.entries.filter {
            $0.level == .warning && $0.message.contains("while client notification queue was full")
        }
        #expect(summaryAfterDrain.count == 1)
        #expect(summaryAfterDrain.first?.metadata["queue"] == "general")
        #expect(summaryAfterDrain.first?.metadata["droppedCount"] == "\(overflowCount)")

        // Delivering follow-up notifications must not emit a duplicate burst summary.
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"after-burst-1"}}"#
        )
        #expect(await eventually { await handledPayloads.value.count == 2 + capacity })
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"after-burst-2"}}"#
        )
        #expect(await eventually { await handledPayloads.value.count == 3 + capacity })

        let summaryWarnings = recorder.entries.filter {
            $0.level == .warning && $0.message.contains("while client notification queue was full")
        }
        #expect(summaryWarnings.count == 1)

        // 5. A subsequent single-drop burst emits one fresh initial warning and NO summary warning
        //    (since droppedCount == 1 was already reported by the initial warning).
        let beforeSingleBurstCount = await handledPayloads.value.count
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"single-drop-0"}}"#
        )
        #expect(await eventually { await singleDropEntered.isSet })
        for index in 1...(capacity + 1) {
            await transport.deliver(
                #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"single-drop-\#(index)"}}"#
            )
        }
        let ping2 = try await client.send(Request<Ping>(id: "b12-ping-2", method: Ping.name, params: .init()))
        let pingReq2 = try await transport.message(6)
        try await transport.reply(to: pingReq2, body: #""result":{}"#)
        _ = try await ping2.value
        #expect(await client.droppedInboundNotificationCount == overflowCount + 1)

        singleDropGate.continuation.finish()
        #expect(await eventually { await handledPayloads.value.count == beforeSingleBurstCount + 1 + capacity })
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"after-single-drop"}}"#
        )
        #expect(await eventually { await handledPayloads.value.count == beforeSingleBurstCount + 2 + capacity })

        let allInitialWarnings = recorder.entries.filter {
            $0.level == .warning && $0.message.contains("client notification queue is full")
        }
        let allSummaryWarnings = recorder.entries.filter {
            $0.level == .warning && $0.message.contains("while client notification queue was full")
        }
        #expect(allInitialWarnings.count == 2)
        #expect(allSummaryWarnings.count == 1)
    }

    @Test("B1.2: progressInboundQueue bounds flood without stranding parkedResponses or RequestHandle.progress")
    func progressInboundQueueBoundsFloodWithoutStrandingParkedResponses() async throws {
        let recorder = BatchLogRecorder()
        let transport = ScriptedClientTransport(logger: recorder.makeLogger(label: "b12-progress"))
        let client = try await connectHandshake(transport)
        defer { Task { await client.disconnect() } }

        let capacity = Client.notificationQueueCapacity
        let overflowA = 200
        let overflowB = 5
        let firstProgressEntered = Flag()
        let progressGate = AsyncStream<Void>.makeStream()
        defer { progressGate.continuation.finish() }
        let handledProgress = Counter()

        await client.addNotificationHandler(for: ProgressNotification.self) { _ in
            await handledProgress.increment()
            if await handledProgress.value == 1 {
                await firstProgressEntered.set()
                for await _ in progressGate.stream { break }
            }
        }

        let handleA = try await client.startToolCall(
            name: "work-a",
            meta: Metadata(progressToken: .string("tok-a"))
        )
        let reqA = try await transport.message(3)
        let handleB = try await client.startToolCall(
            name: "work-b",
            meta: Metadata(progressToken: .string("tok-b"))
        )
        let reqB = try await transport.message(4)

        // Collect handleB's inline per-request progress stream concurrently while `progressInboundQueue` floods.
        let handleBProgressTask = Task {
            var values: [Double] = []
            for await update in handleB.progress {
                values.append(update.progress)
            }
            return values
        }

        // 1. Block `progressInboundTask` on the first progress notification for tok-a.
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-a","progress":0}}"#
        )
        #expect(await eventually { await firstProgressEntered.isSet })

        // 2. Fill `progressInboundQueue` with `capacity` queued + `overflowA` dropped for tok-a.
        for index in 1...(capacity + overflowA) {
            await transport.deliver(
                #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-a","progress":\#(index)}}"#
            )
        }

        // 3. Deliver `overflowB` progress notifications for tok-b while queue is full (all dropped
        //    from `progressInboundQueue`, so `queuedProgress["tok-b"]` must remain 0, while
        //    `handleB.progress` still receives every update inline).
        for index in 1...overflowB {
            await transport.deliver(
                #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-b","progress":\#(index)}}"#
            )
        }

        // 4. Reply to both Call B and Call A while `progressGate` is still blocked.
        try await transport.reply(
            to: reqB,
            body: #""result":{"content":[{"type":"text","text":"b-done"}]}"#
        )
        try await transport.reply(
            to: reqA,
            body: #""result":{"content":[{"type":"text","text":"a-done"}]}"#
        )

        // Call B MUST resolve immediately despite its dropped global progress notifications,
        // and its inline RequestHandle.progress stream MUST have delivered all 5 updates.
        let outcomeB = await outcome(within: .seconds(30)) { try await handleB.value }
        #expect(!outcomeB.didTimeOut && outcomeB.error == nil)
        if case .returned(let resultB) = outcomeB {
            #expect(resultB.content == [.text("b-done")])
        }
        let inlineProgressB = await outcome(within: .seconds(30)) { await handleBProgressTask.value }
        #expect(!inlineProgressB.didTimeOut)
        if case .returned(let values) = inlineProgressB {
            #expect(values == (1...overflowB).map(Double.init))
        }

        // Verify exact drop count, single parked response (Call A), and rate-limited warning metadata.
        #expect(await eventually { await client.parkedResponseCount == 1 })
        #expect(await client.droppedProgressNotificationCount == overflowA + overflowB)
        let initialWarnings = recorder.entries.filter {
            $0.level == .warning && $0.message.contains("client progress queue is full")
        }
        #expect(initialWarnings.count == 1)
        #expect(initialWarnings.first?.metadata["queue"] == "progress")
        #expect(initialWarnings.first?.metadata["method"] == ProgressNotification.name)
        #expect(initialWarnings.first?.metadata["capacity"] == "\(capacity)")
        #expect(initialWarnings.first?.metadata["byteCapacity"] == "\(Client.notificationQueueByteCapacity)")

        // 5. Unblock `progressGate`: Call A's `1 + capacity` queued notifications drain and
        //    Call A's parked response unparks cleanly (the `overflowA` dropped notifications
        //    never inflated `queuedProgress["tok-a"]`).
        progressGate.continuation.finish()
        let outcomeA = await outcome(within: .seconds(30)) { try await handleA.value }
        #expect(!outcomeA.didTimeOut && outcomeA.error == nil)
        if case .returned(let resultA) = outcomeA {
            #expect(resultA.content == [.text("a-done")])
        }
        #expect(await handledProgress.value == 1 + capacity)
        #expect(await client.parkedResponseCount == 0)

        // Burst summary flushes as soon as the queue drains empty (without waiting for disconnect).
        #expect(
            await eventually {
                recorder.entries.contains {
                    $0.level == .warning && $0.message.contains("while client notification queue was full")
                }
            }
        )
        let summaryWarningsBeforeDisconnect = recorder.entries.filter {
            $0.level == .warning && $0.message.contains("while client notification queue was full")
        }
        #expect(summaryWarningsBeforeDisconnect.count == 1)
        #expect(summaryWarningsBeforeDisconnect.first?.metadata["queue"] == "progress")
        #expect(summaryWarningsBeforeDisconnect.first?.metadata["droppedCount"] == "\(overflowA + overflowB)")

        // Disconnecting must not emit a duplicate burst summary.
        await client.disconnect()
        let summaryWarnings = recorder.entries.filter {
            $0.level == .warning && $0.message.contains("while client notification queue was full")
        }
        #expect(summaryWarnings.count == 1)
    }

    @Test("B1.2: notification queues enforce per-queue byte cap below entry-count cap, allow single oversized item on empty queue, and reclaim bytes on drain")
    func notificationQueueByteCapBoundsLargePayloadsAndReclaimsBytes() async throws {
        let recorder = BatchLogRecorder()
        let transport = ScriptedClientTransport(logger: recorder.makeLogger(label: "b12-bytecap"))
        let client = try await connectHandshake(transport)
        defer { Task { await client.disconnect() } }

        let byteCap = 2048
        await client.setNotificationQueueByteCapacity(byteCap)

        // 1. General inboundQueue byte cap (< 1024 entries, > 2 KiB bytes).
        let logEntered = Flag()
        let logGate = AsyncStream<Void>.makeStream()
        defer { logGate.continuation.finish() }
        let oversizedLogEntered = Flag()
        let oversizedLogGate = AsyncStream<Void>.makeStream()
        defer { oversizedLogGate.continuation.finish() }
        let handledLogTexts = RecordedBox<[String]>([])

        await client.addNotificationHandler(for: LogMessageNotification.self) { message in
            let text = message.params.data.stringValue ?? ""
            let count = await handledLogTexts.modify { list -> Int in
                list.append(text)
                return list.count
            }
            if count == 1 {
                await logEntered.set()
                for await _ in logGate.stream { break }
            } else if text == "oversized-seed" {
                await oversizedLogEntered.set()
                for await _ in oversizedLogGate.stream { break }
            }
        }

        let padding = String(repeating: "x", count: 800)
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"seed"}}"#
        )
        #expect(await eventually { await logEntered.isSet })

        let totalLargeLogs = 12
        for index in 0..<totalLargeLogs {
            await transport.deliver(
                #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"big-\#(index)-\#(padding)"}}"#
            )
        }

        // Fence with a Ping so all 12 deliveries have been processed by the receive loop.
        let ping1 = try await client.send(Request<Ping>(id: "byte-ping-1", method: Ping.name, params: .init()))
        let pingReq1 = try await transport.message(3)
        try await transport.reply(to: pingReq1, body: #""result":{}"#)
        _ = try await ping1.value

        let droppedLogs = await client.droppedInboundNotificationCount
        #expect(droppedLogs > 0)
        #expect(droppedLogs < totalLargeLogs)
        let queuedLogs = totalLargeLogs - droppedLogs

        // Unblock and drain; verify bytes were reclaimed by delivering 2 more ~900 B notifications
        // without triggering any new drops.
        logGate.continuation.finish()
        #expect(await eventually { await handledLogTexts.value.count == 1 + queuedLogs })

        for index in 0..<2 {
            await transport.deliver(
                #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"after-\#(index)-\#(padding)"}}"#
            )
        }
        #expect(await eventually { await handledLogTexts.value.count == 3 + queuedLogs })
        #expect(await client.droppedInboundNotificationCount == droppedLogs)

        // 1b. Empty-queue oversized notification exemption on general queue: a single payload
        //     exceeding `byteCap` (3,000 B > 2,048 B) is accepted on an empty blocked queue,
        //     while a subsequent small notification is dropped until the oversized item drains.
        let oversizedPayload = String(repeating: "z", count: 3000)
        let countBeforeOversizedLog = await handledLogTexts.value.count
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"oversized-seed"}}"#
        )
        #expect(await eventually { await oversizedLogEntered.isSet })
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"huge-\#(oversizedPayload)"}}"#
        )
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"dropped-after-huge"}}"#
        )
        let ping2 = try await client.send(Request<Ping>(id: "byte-ping-2", method: Ping.name, params: .init()))
        let pingReq2 = try await transport.message(4)
        try await transport.reply(to: pingReq2, body: #""result":{}"#)
        _ = try await ping2.value
        #expect(await client.droppedInboundNotificationCount == droppedLogs + 1)

        oversizedLogGate.continuation.finish()
        #expect(await eventually { await handledLogTexts.value.count == countBeforeOversizedLog + 2 })
        let logTexts = await handledLogTexts.value
        #expect(logTexts.contains("huge-\(oversizedPayload)"))
        #expect(!logTexts.contains("dropped-after-huge"))

        // 2. Progress queue byte cap also drops excess large progress payloads without stranding parkedResponses.
        let progEntered = Flag()
        let progGate = AsyncStream<Void>.makeStream()
        defer { progGate.continuation.finish() }
        let oversizedProgEntered = Flag()
        let oversizedProgGate = AsyncStream<Void>.makeStream()
        defer { oversizedProgGate.continuation.finish() }
        let handledProgMessages = RecordedBox<[String]>([])

        await client.addNotificationHandler(for: ProgressNotification.self) { message in
            let text = message.params.message ?? ""
            let count = await handledProgMessages.modify { list -> Int in
                list.append(text)
                return list.count
            }
            if count == 1 {
                await progEntered.set()
                for await _ in progGate.stream { break }
            } else if text == "oversized-prog-seed" {
                await oversizedProgEntered.set()
                for await _ in oversizedProgGate.stream { break }
            }
        }

        let handle = try await client.startToolCall(
            name: "big-progress",
            meta: Metadata(progressToken: .string("tok-big"))
        )
        let toolReq = try await transport.message(5)

        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-big","progress":0}}"#
        )
        #expect(await eventually { await progEntered.isSet })

        let totalLargeProg = 10
        for index in 1...totalLargeProg {
            await transport.deliver(
                #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-big","progress":\#(index),"message":"\#(padding)"}}"#
            )
        }
        try await transport.reply(
            to: toolReq,
            body: #""result":{"content":[{"type":"text","text":"big-ok"}]}"#
        )

        #expect(await eventually { await client.parkedResponseCount == 1 })
        let droppedProg = await client.droppedProgressNotificationCount
        #expect(droppedProg > 0)
        #expect(droppedProg < totalLargeProg)

        progGate.continuation.finish()
        let callOutcome = await outcome(within: .seconds(30)) { try await handle.value }
        #expect(!callOutcome.didTimeOut && callOutcome.error == nil)
        #expect(await handledProgMessages.value.count == 1 + (totalLargeProg - droppedProg))
        #expect(await client.parkedResponseCount == 0)

        // 2b. Empty-queue oversized notification exemption on progress queue.
        let countBeforeOversizedProg = await handledProgMessages.value.count
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-huge","progress":0,"message":"oversized-prog-seed"}}"#
        )
        #expect(await eventually { await oversizedProgEntered.isSet })
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-huge","progress":1,"message":"huge-prog-\#(oversizedPayload)"}}"#
        )
        await transport.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"tok-huge","progress":2,"message":"dropped-prog-after-huge"}}"#
        )
        let ping3 = try await client.send(Request<Ping>(id: "byte-ping-3", method: Ping.name, params: .init()))
        let pingReq3 = try await transport.message(6)
        try await transport.reply(to: pingReq3, body: #""result":{}"#)
        _ = try await ping3.value
        #expect(await client.droppedProgressNotificationCount == droppedProg + 1)

        oversizedProgGate.continuation.finish()
        #expect(await eventually { await handledProgMessages.value.count == countBeforeOversizedProg + 2 })
        let progTexts = await handledProgMessages.value
        #expect(progTexts.contains("huge-prog-\(oversizedPayload)"))
        #expect(!progTexts.contains("dropped-prog-after-huge"))

        let initialByteCapWarnings = recorder.entries.filter {
            $0.level == .warning
                && $0.metadata["byteCapacity"] == "\(byteCap)"
                && !$0.message.contains("while client notification queue was full")
        }
        // Two bursts per queue (regular byte-cap burst + empty-queue oversized follow-up drop).
        #expect(initialByteCapWarnings.count == 4)
        #expect(Set(initialByteCapWarnings.compactMap { $0.metadata["queue"] }) == ["general", "progress"])
    }

    @Test(
        "B1.2: sustained notification flood logs one warning until drain and byte cap accepts exact fill",
        .timeLimit(.minutes(2))
    )
    func sustainedFloodWarningHysteresisAndExactByteFillBoundary() async throws {
        // 1. Sustained flood hysteresis: handler processes notifications one-by-one while the
        //    queue remains saturated at byteCapacity; must log only 1 initial drop warning and
        //    0 mid-burst summaries until the queue actually drains empty.
        do {
            let recorder = BatchLogRecorder()
            let transport = ScriptedClientTransport(logger: recorder.makeLogger(label: "b12-hysteresis"))
            let client = try await connectHandshake(transport)
            defer { Task { await client.disconnect() } }

            let sampleFrame = Data(
                #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"step-00"}}"#.utf8
            )
            // Byte cap holds exactly 2 frames in the queue (while 1 is in the handler).
            let byteCap = sampleFrame.count * 2
            await client.setNotificationQueueByteCapacity(byteCap)

            let stepGates = Mutex<[AsyncStream<Void>.Continuation]>([])
            let handledCount = Counter()
            await client.addNotificationHandler(for: LogMessageNotification.self) { _ in
                let gate = AsyncStream<Void>.makeStream()
                stepGates.withLock { $0.append(gate.continuation) }
                for await _ in gate.stream {}
                await handledCount.increment()
            }

            // Deliver 1 item into the handler, wait until it enters the handler so the queue is
            // empty, then deliver 5 more frames (2 enqueue, 3 drop).
            await transport.deliver(
                #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"step-00"}}"#
            )
            #expect(await eventually { stepGates.withLock { !$0.isEmpty } })
            for index in 1..<6 {
                let tag = String(format: "step-%02d", index)
                await transport.deliver(
                    #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"\#(tag)"}}"#
                )
            }
            let ping1 = try await client.send(Request<Ping>(id: "hyst-1", method: Ping.name, params: .init()))
            let req1 = try await transport.message(3)
            try await transport.reply(to: req1, body: #""result":{}"#)
            _ = try await ping1.value
            #expect(await client.droppedInboundNotificationCount == 3)

            // Step through 4 handled items while flooding 2 more frames each step (1 enqueues, 1 drops).
            for round in 0..<4 {
                #expect(await eventually { stepGates.withLock { !$0.isEmpty } })
                let cont = stepGates.withLock { $0.removeFirst() }
                cont.finish()
                let expectedHandled = round + 1
                #expect(await eventually { await handledCount.value == expectedHandled })
                // Wait for the next buffered item to enter the handler before flooding.
                #expect(await eventually { stepGates.withLock { !$0.isEmpty } })
                for offset in 0..<2 {
                    let tag = String(format: "step-%02d", 10 + round * 2 + offset)
                    await transport.deliver(
                        #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"\#(tag)"}}"#
                    )
                }
                let ping = try await client.send(
                    Request<Ping>(id: .string("hyst-r-\(round)"), method: Ping.name, params: .init())
                )
                let req = try await transport.message(4 + round)
                try await transport.reply(to: req, body: #""result":{}"#)
                _ = try await ping.value
            }

            let midBurstInitial = recorder.entries.filter {
                $0.level == .warning && $0.message.contains("Dropped incoming notification because")
            }
            let midBurstSummary = recorder.entries.filter {
                $0.level == .warning && $0.message.contains("while client notification queue was full")
            }
            #expect(midBurstInitial.count == 1)
            #expect(midBurstSummary.isEmpty)

            // Drain remaining queued items (1 in handler + 2 queued = 3 remaining -> 7 total)
            // and verify exactly 1 summary warning fires with total dropped count.
            let totalDropped = await client.droppedInboundNotificationCount
            #expect(totalDropped == 7)
            for target in 5...7 {
                #expect(await eventually { stepGates.withLock { !$0.isEmpty } })
                let cont = stepGates.withLock { $0.removeFirst() }
                cont.finish()
                #expect(await eventually { await handledCount.value == target })
            }
            #expect(
                await eventually {
                    recorder.entries.contains {
                        $0.level == .warning && $0.message.contains("while client notification queue was full")
                    }
                }
            )
            let finalInitial = recorder.entries.filter {
                $0.level == .warning && $0.message.contains("Dropped incoming notification because")
            }
            let finalSummary = recorder.entries.filter {
                $0.level == .warning && $0.message.contains("while client notification queue was full")
            }
            #expect(finalInitial.count == 1)
            #expect(finalSummary.count == 1)
            #expect(finalSummary.first?.metadata["droppedCount"] == "\(totalDropped)")
        }

        // 2. Exact-fill byte-cap boundary: sum of queued frames == byteCap fits (0 drops);
        //    1 additional notification over byteCap drops.
        do {
            let transport = ScriptedClientTransport()
            let client = try await connectHandshake(transport)
            defer { Task { await client.disconnect() } }

            let f1 = #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"exact-1"}}"#
            let f2 = #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"exact-2"}}"#
            let f3 = #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"x"}}"#
            let exactCap = f1.utf8.count + f2.utf8.count
            await client.setNotificationQueueByteCapacity(exactCap)

            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            let entered = Flag()
            let received = RecordedBox<[String]>([])
            await client.addNotificationHandler(for: LogMessageNotification.self) { msg in
                let text = msg.params.data.stringValue ?? ""
                if text == "seed" {
                    await entered.set()
                    for await _ in gate.stream { break }
                }
                await received.modify { $0.append(text) }
            }

            await transport.deliver(
                #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"seed"}}"#
            )
            #expect(await eventually { await entered.isSet })

            await transport.deliver(f1)
            await transport.deliver(f2)
            let pingExact = try await client.send(Request<Ping>(id: "exact-1", method: Ping.name, params: .init()))
            let reqExact = try await transport.message(3)
            try await transport.reply(to: reqExact, body: #""result":{}"#)
            _ = try await pingExact.value
            #expect(await client.droppedInboundNotificationCount == 0)

            await transport.deliver(f3)
            let pingOver = try await client.send(Request<Ping>(id: "exact-2", method: Ping.name, params: .init()))
            let reqOver = try await transport.message(4)
            try await transport.reply(to: reqOver, body: #""result":{}"#)
            _ = try await pingOver.value
            #expect(await client.droppedInboundNotificationCount == 1)

            gate.continuation.finish()
            #expect(await eventually { await received.value == ["seed", "exact-1", "exact-2"] })
        }
    }

    @Test(
        "B1.2: disconnect mid-burst flushes drop summaries for both queues and resets queued bytes across reconnect",
        .timeLimit(.minutes(2))
    )
    func disconnectMidBurstFlushesDropSummariesAndResetsQueuedBytesOnReconnect() async throws {
        let recorder = BatchLogRecorder()
        let transport1 = ScriptedClientTransport(logger: recorder.makeLogger(label: "b12-disc-1"))
        let client = try await connectHandshake(transport1)
        defer { Task { await client.disconnect() } }

        let logSample = #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"c1-1"}}"#
        let progSample = #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"t1","progress":1}}"#
        // Exact byte capacity to hold 2 frames on either queue (Connection 1 and Connection 2 frames match byte length).
        let byteCap = max(logSample.utf8.count * 2, progSample.utf8.count * 2)
        await client.setNotificationQueueByteCapacity(byteCap)

        let c1LogEntered = Flag()
        let c1LogGate = AsyncStream<Void>.makeStream()
        defer { c1LogGate.continuation.finish() }
        let c1ProgEntered = Flag()
        let c1ProgGate = AsyncStream<Void>.makeStream()
        defer { c1ProgGate.continuation.finish() }
        let c2LogEntered = Flag()
        let c2LogGate = AsyncStream<Void>.makeStream()
        defer { c2LogGate.continuation.finish() }
        let c2ProgEntered = Flag()
        let c2ProgGate = AsyncStream<Void>.makeStream()
        defer { c2ProgGate.continuation.finish() }
        let c2LogsHandled = RecordedBox<[String]>([])
        let c2ProgsHandled = RecordedBox<[Double]>([])

        await client.addNotificationHandler(for: LogMessageNotification.self) { msg in
            let text = msg.params.data.stringValue ?? ""
            if text == "seed-c1" {
                await c1LogEntered.set()
                for await _ in c1LogGate.stream { break }
            } else if text == "seed-c2" {
                await c2LogEntered.set()
                for await _ in c2LogGate.stream { break }
            } else if text.hasPrefix("c2-") {
                await c2LogsHandled.modify { $0.append(text) }
            }
        }
        await client.addNotificationHandler(for: ProgressNotification.self) { msg in
            if msg.params.message == "seed-c1" {
                await c1ProgEntered.set()
                for await _ in c1ProgGate.stream { break }
            } else if msg.params.message == "seed-c2" {
                await c2ProgEntered.set()
                for await _ in c2ProgGate.stream { break }
            } else if msg.params.progressToken == .string("t2") {
                await c2ProgsHandled.modify { $0.append(msg.params.progress) }
            }
        }

        // Block both queues on Connection 1.
        await transport1.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"seed-c1"}}"#
        )
        await transport1.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"t","progress":0,"message":"seed-c1"}}"#
        )
        #expect(await eventually {
            let logReady = await c1LogEntered.isSet
            let progReady = await c1ProgEntered.isSet
            return logReady && progReady
        })

        // Enqueue 2 frames (fills byteCap) + drop 3 frames on each queue.
        for i in 1...5 {
            await transport1.deliver(
                #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"c1-\#(i)"}}"#
            )
            await transport1.deliver(
                #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"t1","progress":\#(i)}}"#
            )
        }
        let ping1 = try await client.send(Request<Ping>(id: "disc-fence-1", method: Ping.name, params: .init()))
        let req1 = try await transport1.message(3)
        try await transport1.reply(to: req1, body: #""result":{}"#)
        _ = try await ping1.value

        let generalDropped = await client.droppedInboundNotificationCount
        let progressDropped = await client.droppedProgressNotificationCount
        #expect(generalDropped == 3)
        #expect(progressDropped == 3)
        // Mid-burst before disconnect: no summary warning yet.
        #expect(
            recorder.entries.filter {
                $0.level == .warning && $0.message.contains("while client notification queue was full")
            }.isEmpty
        )

        // Disconnect mid-burst without draining the blocked handlers.
        await client.disconnect()
        c1LogGate.continuation.finish()
        c1ProgGate.continuation.finish()

        let summaries = recorder.entries.filter {
            $0.level == .warning && $0.message.contains("while client notification queue was full")
        }
        let generalSummaries = summaries.filter { $0.metadata["queue"] == "general" }
        let progressSummaries = summaries.filter { $0.metadata["queue"] == "progress" }
        #expect(summaries.count == 2)
        #expect(generalSummaries.count == 1)
        #expect(progressSummaries.count == 1)
        #expect(generalSummaries.first?.metadata["droppedCount"] == "\(generalDropped)")
        #expect(progressSummaries.first?.metadata["droppedCount"] == "\(progressDropped)")

        // Reconnect the same Client on a fresh transport; queued byte counters must be reset to 0
        // so 2 frames fitting within byteCap enqueue on each queue with 0 new drops.
        let transport2 = ScriptedClientTransport(logger: recorder.makeLogger(label: "b12-disc-2"))
        let reconnecting = Task { try await client.connect(transport: transport2) }
        let initReq2 = try await transport2.message(1)
        try await transport2.reply(
            to: initReq2,
            body: #""result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"s","version":"1"}}"#
        )
        _ = try await reconnecting.value
        _ = try await transport2.message(2) // notifications/initialized

        await transport2.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"seed-c2"}}"#
        )
        await transport2.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"t2","progress":0,"message":"seed-c2"}}"#
        )
        #expect(await eventually {
            let logReady = await c2LogEntered.isSet
            let progReady = await c2ProgEntered.isSet
            return logReady && progReady
        })

        // Deliver 2 frames per queue (each pair <= byteCap). If stale bytes from Connection 1 had
        // leaked across disconnect(), these would drop immediately.
        await transport2.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"c2-1"}}"#
        )
        await transport2.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"c2-2"}}"#
        )
        await transport2.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"t2","progress":1}}"#
        )
        await transport2.deliver(
            #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"t2","progress":2}}"#
        )
        let ping2 = try await client.send(Request<Ping>(id: "disc-fence-2", method: Ping.name, params: .init()))
        let req2 = try await transport2.message(3)
        try await transport2.reply(to: req2, body: #""result":{}"#)
        _ = try await ping2.value

        #expect(await client.droppedInboundNotificationCount == generalDropped)
        #expect(await client.droppedProgressNotificationCount == progressDropped)

        c2LogGate.continuation.finish()
        c2ProgGate.continuation.finish()
        #expect(await eventually { await c2LogsHandled.value == ["c2-1", "c2-2"] })
        #expect(await eventually { await c2ProgsHandled.value == [1, 2] })
    }

    @Test("B3a: abandoned large tool-call response extracts taskId off-actor and cancels the task")
    func abandonedLargeToolCallCancelsTaskOffActor() async throws {
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(transport)
        defer { Task { await client.disconnect() } }

        let callTask = Task { try await client.callTool(name: "slow_job") }
        let callReq = try await transport.message(2)
        let callID = try #require(callReq["id"])

        // Cancel the call before the response arrives so its ID enters `abandonedToolCalls`.
        callTask.cancel()
        _ = await callTask.result
        #expect(await eventually { await client.abandonedToolCallIDs.contains { id in
            switch (id, callID) {
            case (.string(let s), .string(let expected)): s == expected
            case (.number(let n), .int(let expected)): n == expected
            default: false
            }
        }})

        // Deliver a response larger than `offActorDecodeThreshold` containing a taskId.
        let padding = String(repeating: "x", count: AnyPendingRequest.offActorDecodeThreshold + 1024)
        let idJSON = String(decoding: try MCPJSON.makeEncoder().encode(callID), as: UTF8.self)
        await transport.deliver(
            #"{"jsonrpc":"2.0","id":\#(idJSON),"result":{"padding":"\#(padding)","taskId":"abandoned-task-42","status":"working"}}"#
        )

        #expect(await eventually { await client.abandonedToolTaskCancelCount == 1 })
        #expect(await eventually {
            await transport.sent.contains { msg in
                msg["method"]?.stringValue == CancelTask.name
                    && msg["params"]?.objectValue?["taskId"]?.stringValue == "abandoned-task-42"
            }
        })
        // Even with `tasks/cancel` left unanswered, the extraction task finishes and releases `resultData`.
        #expect(await eventually { await client.abandonedToolTaskExitCount == 1 })

        // Deliver a large abandoned non-task result (no `tasks/cancel`) and a large abandoned
        // response with an escaped `\u0074askId` key exercising the off-actor fallback decoder.
        let nonTaskCall = Task { try await client.callTool(name: "slow_non_task") }
        #expect(await eventually {
            await transport.sent.contains {
                $0["method"]?.stringValue == CallTool.name
                    && $0["params"]?.objectValue?["name"]?.stringValue == "slow_non_task"
            }
        })
        let nonTaskReq = try #require(await transport.sent.last {
            $0["method"]?.stringValue == CallTool.name
                && $0["params"]?.objectValue?["name"]?.stringValue == "slow_non_task"
        })
        let nonTaskID = try #require(nonTaskReq["id"])
        nonTaskCall.cancel()
        _ = await nonTaskCall.result
        #expect(await eventually { await client.abandonedToolCallIDs.contains { id in
            switch (id, nonTaskID) {
            case (.string(let s), .string(let expected)): s == expected
            case (.number(let n), .int(let expected)): n == expected
            default: false
            }
        }})
        let nonTaskIDJSON = String(decoding: try MCPJSON.makeEncoder().encode(nonTaskID), as: UTF8.self)
        await transport.deliver(
            #"{"jsonrpc":"2.0","id":\#(nonTaskIDJSON),"result":{"content":[{"type":"text","text":"\#(padding)"}]}}"#
        )
        // Synchronize `nonTaskCall`'s off-actor extraction before delivering `escapedCall`.
        #expect(await eventually { await client.abandonedToolTaskInspectionCount == 2 })
        #expect(await client.abandonedToolTaskCancelCount == 1)

        let escapedCall = Task { try await client.callTool(name: "slow_escaped_task") }
        #expect(await eventually {
            await transport.sent.contains {
                $0["method"]?.stringValue == CallTool.name
                    && $0["params"]?.objectValue?["name"]?.stringValue == "slow_escaped_task"
            }
        })
        let escapedReq = try #require(await transport.sent.last {
            $0["method"]?.stringValue == CallTool.name
                && $0["params"]?.objectValue?["name"]?.stringValue == "slow_escaped_task"
        })
        let escapedID = try #require(escapedReq["id"])
        escapedCall.cancel()
        _ = await escapedCall.result
        #expect(await eventually { await client.abandonedToolCallIDs.contains { id in
            switch (id, escapedID) {
            case (.string(let s), .string(let expected)): s == expected
            case (.number(let n), .int(let expected)): n == expected
            default: false
            }
        }})
        let escapedIDJSON = String(decoding: try MCPJSON.makeEncoder().encode(escapedID), as: UTF8.self)
        await transport.deliver(
            #"{"jsonrpc":"2.0","id":\#(escapedIDJSON),"result":{"padding":"\#(padding)","\u0074askId":"abandoned-escaped-99","status":"working"}}"#
        )

        #expect(await eventually { await client.abandonedToolTaskInspectionCount == 3 })
        #expect(await eventually { await client.abandonedToolTaskCancelCount == 2 })
        #expect(await eventually {
            await transport.sent.contains { msg in
                msg["method"]?.stringValue == CancelTask.name
                    && msg["params"]?.objectValue?["taskId"]?.stringValue == "abandoned-escaped-99"
            }
        })
        #expect(await eventually { await client.abandonedToolTaskExitCount == 3 })
    }

    @Test("B3a: disconnect and reconnect cancels stale off-actor abandoned taskId extraction")
    func abandonedLargeToolCallDisconnectCancelsStaleExtraction() async throws {
        actor ExtractionGate {
            private var entered = false
            private var exited = false
            private var released = false
            private var cancelled = false
            private var waiter: CheckedContinuation<Void, Never>?

            var isEntered: Bool { entered }
            var isExited: Bool { exited }
            var sawCancelled: Bool { cancelled }

            func pause() async {
                entered = true
                if !released {
                    await withCheckedContinuation { continuation in
                        waiter = continuation
                    }
                }
                cancelled = Task.isCancelled
                exited = true
            }

            func release() {
                released = true
                let c = waiter
                waiter = nil
                c?.resume()
            }
        }

        let gate = ExtractionGate()
        let transport1 = ScriptedClientTransport()
        let client = try await connectStateless(transport1)
        await client.setAfterAbandonedTaskExtraction { await gate.pause() }
        defer {
            Task {
                await gate.release()
                await client.setAfterAbandonedTaskExtraction(nil)
                await client.disconnect()
            }
        }

        let callTask = Task { try await client.callTool(name: "stale_job") }
        let callReq = try await transport1.message(2)
        let callID = try #require(callReq["id"])
        callTask.cancel()
        _ = await callTask.result
        #expect(await eventually { await client.abandonedToolCallIDs.contains { id in
            switch (id, callID) {
            case (.string(let s), .string(let expected)): s == expected
            case (.number(let n), .int(let expected)): n == expected
            default: false
            }
        }})

        // Deliver a large abandoned task response and wait until the off-actor extraction has
        // already parsed `"stale-task-77"` and paused at the gate before disconnecting and
        // reconnecting on transport2. Releasing the gate afterwards guarantees the generation
        // guard in `finishAbandonedTaskExtraction` rejects the stale taskId.
        let largePadding = String(repeating: "y", count: 256 * 1024)
        let idJSON = String(decoding: try MCPJSON.makeEncoder().encode(callID), as: UTF8.self)
        await transport1.deliver(
            #"{"jsonrpc":"2.0","id":\#(idJSON),"result":{"padding":"\#(largePadding)","taskId":"stale-task-77","status":"working"}}"#
        )
        #expect(await eventually { await gate.isEntered })
        #expect(await client.abandonedToolCallIDs.isEmpty)
        await client.disconnect()

        let transport2 = ScriptedClientTransport()
        let connectTask = Task { try await client.connect(transport: transport2) }
        let discoverReq = try await transport2.message(1)
        let discoverID = try #require(discoverReq["id"])
        let discoverIDJSON = String(decoding: try MCPJSON.makeEncoder().encode(discoverID), as: UTF8.self)
        await transport2.deliver(
            #"{"jsonrpc":"2.0","id":\#(discoverIDJSON),"result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{}}}}"#
        )
        _ = try await connectTask.value

        // Release the stale extraction after reconnect and wait until `finishAbandonedTaskExtraction`
        // actually runs on the Client actor before asserting both task cancellation and the
        // generation guard rejected it.
        await gate.release()
        #expect(await eventually { await gate.isExited })
        #expect(await gate.sawCancelled)
        #expect(await eventually { await client.abandonedToolTaskFinishCount == 1 })

        // Issue a normal call on transport2 and verify no stale `tasks/cancel` was ever sent there.
        let freshCall = Task { try await client.callTool(name: "fresh_ping") }
        let freshReq = try await transport2.message(2)
        let freshID = try #require(freshReq["id"])
        let freshIDJSON = String(decoding: try MCPJSON.makeEncoder().encode(freshID), as: UTF8.self)
        await transport2.deliver(
            #"{"jsonrpc":"2.0","id":\#(freshIDJSON),"result":{"resultType":"complete","content":[{"type":"text","text":"ok"}]}}"#
        )
        _ = try await freshCall.value

        #expect(await client.abandonedToolTaskInspectionCount == 0)
        #expect(await client.abandonedToolTaskCancelCount == 0)
        let sentOnNew = await transport2.sent
        #expect(!sentOnNew.contains { $0["method"]?.stringValue == CancelTask.name })
    }

    @Test("B3a: saturated off-actor abandoned taskId pool does not deadlock the receive loop")
    func abandonedLargeToolCallSaturatedPoolDoesNotDeadlockReceiveLoop() async throws {
        // Holds the first 4 concurrent off-actor extractions until a 5th extraction arrives,
        // deterministically filling all 4 pool slots so the 5th hits the inline backpressure branch.
        actor SaturationGate {
            private let threshold: Int
            private var entered = 0
            private var released = false
            private var waiters: [CheckedContinuation<Void, Never>] = []

            init(threshold: Int) { self.threshold = threshold }

            func enter() async {
                entered += 1
                if released || entered >= threshold {
                    released = true
                    let pending = waiters
                    waiters.removeAll()
                    for c in pending { c.resume() }
                    return
                }
                await withCheckedContinuation { continuation in
                    waiters.append(continuation)
                }
            }

            func releaseAll() {
                released = true
                let pending = waiters
                waiters.removeAll()
                for c in pending { c.resume() }
            }
        }

        let gate = SaturationGate(threshold: 5)
        let transport = ScriptedClientTransport()
        let client = try await connectStateless(transport)
        await client.setAfterAbandonedTaskExtraction { await gate.enter() }
        defer {
            Task {
                await gate.releaseAll()
                await client.setAfterAbandonedTaskExtraction(nil)
                await client.disconnect()
            }
        }

        let burstCount = 8
        var abandonedIDs: [Value] = []
        abandonedIDs.reserveCapacity(burstCount)

        for i in 0..<burstCount {
            let toolName = "burst_job_\(i)"
            let callTask = Task { try await client.callTool(name: toolName) }
            #expect(await eventually {
                await transport.sent.contains {
                    $0["method"]?.stringValue == CallTool.name
                        && $0["params"]?.objectValue?["name"]?.stringValue == toolName
                }
            })
            let req = try #require(await transport.sent.last {
                $0["method"]?.stringValue == CallTool.name
                    && $0["params"]?.objectValue?["name"]?.stringValue == toolName
            })
            let reqID = try #require(req["id"])
            abandonedIDs.append(reqID)
            callTask.cancel()
            _ = await callTask.result
        }
        #expect(await eventually { await client.abandonedToolCallIDs.count == burstCount })

        // Deliver all 8 large abandoned task responses back-to-back (> 4 pool limit) without
        // answering any `tasks/cancel`: the receive loop must enter the saturated branch and never
        // suspend waiting on `cancelTask`.
        let largePadding = String(repeating: "z", count: 128 * 1024)
        for (i, reqID) in abandonedIDs.enumerated() {
            let idJSON = String(decoding: try MCPJSON.makeEncoder().encode(reqID), as: UTF8.self)
            await transport.deliver(
                #"{"jsonrpc":"2.0","id":\#(idJSON),"result":{"padding":"\#(largePadding)","taskId":"burst-task-\#(i)","status":"working"}}"#
            )
        }

        // Verify the saturated inline branch was actually exercised, all 8 `tasks/cancel` requests
        // are emitted, and a subsequent normal call completes without deadlocking.
        #expect(await eventually { await client.abandonedToolTaskInspectionCount == burstCount })
        #expect(await eventually { await client.abandonedToolTaskCancelCount == burstCount })
        #expect(await client.abandonedToolTaskSaturatedCount >= 1)
        #expect(await eventually {
            let cancelledTaskIDs = Set(await transport.sent.compactMap { msg -> String? in
                guard msg["method"]?.stringValue == CancelTask.name else { return nil }
                return msg["params"]?.objectValue?["taskId"]?.stringValue
            })
            return (0..<burstCount).allSatisfy { cancelledTaskIDs.contains("burst-task-\($0)") }
        })

        let followUpCall = Task { try await client.callTool(name: "after_burst") }
        #expect(await eventually {
            await transport.sent.contains {
                $0["method"]?.stringValue == CallTool.name
                    && $0["params"]?.objectValue?["name"]?.stringValue == "after_burst"
            }
        })
        let followUpReq = try #require(await transport.sent.last {
            $0["method"]?.stringValue == CallTool.name
                && $0["params"]?.objectValue?["name"]?.stringValue == "after_burst"
        })
        let followUpIDJSON = String(decoding: try MCPJSON.makeEncoder().encode(try #require(followUpReq["id"])), as: UTF8.self)
        await transport.deliver(
            #"{"jsonrpc":"2.0","id":\#(followUpIDJSON),"result":{"resultType":"complete","content":[{"type":"text","text":"alive"}]}}"#
        )
        let followUpResult = try await followUpCall.value
        #expect(followUpResult.content == [.text("alive")])
    }

    @Test("B3a: reconnect while receive loop is paused in saturated abandoned taskId branch cancels stale extraction")
    func abandonedLargeToolCallSaturatedDisconnectCancelsStaleExtraction() async throws {
        // Holds all 5 concurrent extractions (4 pooled + 1 saturated inline on the receive loop)
        // until the client reconnects on transport2, then records whether each task observed cancellation.
        actor HoldAllGate {
            private var entered = 0
            private var exited = 0
            private var cancelled = 0
            private var released = false
            private var waiters: [CheckedContinuation<Void, Never>] = []

            var enteredCount: Int { entered }
            var exitedCount: Int { exited }
            var cancelledCount: Int { cancelled }

            func pause() async {
                entered += 1
                if !released {
                    await withCheckedContinuation { continuation in
                        waiters.append(continuation)
                    }
                }
                if Task.isCancelled {
                    cancelled += 1
                }
                exited += 1
            }

            func releaseAll() {
                released = true
                let pending = waiters
                waiters.removeAll()
                for c in pending { c.resume() }
            }
        }

        let gate = HoldAllGate()
        let transport1 = ScriptedClientTransport()
        let client = try await connectStateless(transport1)
        await client.setAfterAbandonedTaskExtraction { await gate.pause() }
        defer {
            Task {
                await gate.releaseAll()
                await client.setAfterAbandonedTaskExtraction(nil)
                await client.disconnect()
            }
        }

        let totalAbandoned = 5
        var abandonedIDs: [Value] = []
        abandonedIDs.reserveCapacity(totalAbandoned)
        for i in 0..<totalAbandoned {
            let toolName = "sat_disc_job_\(i)"
            let callTask = Task { try await client.callTool(name: toolName) }
            #expect(await eventually {
                await transport1.sent.contains {
                    $0["method"]?.stringValue == CallTool.name
                        && $0["params"]?.objectValue?["name"]?.stringValue == toolName
                }
            })
            let req = try #require(await transport1.sent.last {
                $0["method"]?.stringValue == CallTool.name
                    && $0["params"]?.objectValue?["name"]?.stringValue == toolName
            })
            abandonedIDs.append(try #require(req["id"]))
            callTask.cancel()
            _ = await callTask.result
        }
        #expect(await eventually { await client.abandonedToolCallIDs.count == totalAbandoned })

        // Deliver 5 large responses: 4 fill the pool and pause; the 5th enters the saturated
        // inline branch on the receive loop and pauses at the gate.
        let largePadding = String(repeating: "w", count: 128 * 1024)
        for (i, reqID) in abandonedIDs.enumerated() {
            let idJSON = String(decoding: try MCPJSON.makeEncoder().encode(reqID), as: UTF8.self)
            await transport1.deliver(
                #"{"jsonrpc":"2.0","id":\#(idJSON),"result":{"padding":"\#(largePadding)","taskId":"sat-stale-\#(i)","status":"working"}}"#
            )
        }
        #expect(await eventually { await gate.enteredCount == totalAbandoned })
        #expect(await client.abandonedToolTaskSaturatedCount == 1)

        // Reconnect on transport2 (calls releaseConnection(), cancelling both the receive loop
        // paused in the saturated branch and all 4 pooled extraction tasks, and advancing
        // connectionGeneration).
        let transport2 = ScriptedClientTransport()
        let connectTask = Task { try await client.connect(transport: transport2) }
        let discoverReq = try await transport2.message(1)
        let discoverID = try #require(discoverReq["id"])
        let discoverIDJSON = String(decoding: try MCPJSON.makeEncoder().encode(discoverID), as: UTF8.self)
        await transport2.deliver(
            #"{"jsonrpc":"2.0","id":\#(discoverIDJSON),"result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{}}}}"#
        )
        _ = try await connectTask.value

        // Release all 5 paused extractions and verify every one observed cancellation and hit its
        // generation guard without sending any stale `tasks/cancel` on transport2.
        await gate.releaseAll()
        #expect(await eventually { await gate.exitedCount == totalAbandoned })
        #expect(await gate.cancelledCount == totalAbandoned)
        #expect(await eventually { await client.abandonedToolTaskFinishCount == totalAbandoned })

        let freshCall = Task { try await client.callTool(name: "fresh_after_saturated_reconnect") }
        let freshReq = try await transport2.message(2)
        let freshID = try #require(freshReq["id"])
        let freshIDJSON = String(decoding: try MCPJSON.makeEncoder().encode(freshID), as: UTF8.self)
        await transport2.deliver(
            #"{"jsonrpc":"2.0","id":\#(freshIDJSON),"result":{"resultType":"complete","content":[{"type":"text","text":"ok"}]}}"#
        )
        _ = try await freshCall.value

        #expect(await client.abandonedToolTaskInspectionCount == 0)
        #expect(await client.abandonedToolTaskCancelCount == 0)
        let sentOnNew = await transport2.sent
        #expect(!sentOnNew.contains { $0["method"]?.stringValue == CancelTask.name })
    }
}
