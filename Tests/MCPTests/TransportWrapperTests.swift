import Foundation
import Logging
import Synchronization
import Testing

@testable import MCP

#if HTTPClient && canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// `TransportWrapper` forwarding, the no-op hook defaults, and the behavior the
// SDK transports keep behind a wrapper.

/// Records every requirement and hook called on it, in order.
private actor RecordingInner: Transport {
    nonisolated let logger = Logger(label: "test.recording-inner") { _ in SwiftLogNoOpLogHandler() }
    nonisolated let isSessionless = true

    /// What `authorizationEnd(of:)` returns.
    static let authorizationEnded = ContinuousClock.now
    /// What `authorizationDuration(of:since:)` returns.
    static let authorizationElapsed: Duration = .seconds(3)
    /// What `httpRequest(for:)` returns.
    static let request = HTTPRequest(method: "POST", headers: ["X-Inner": "1"], path: "/inner")

    private(set) var calls: [String] = []
    private(set) var sentOptions: [TransportSendOptions] = []
    private let stream: AsyncThrowingStream<Data, Swift.Error>
    private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation

    init() {
        (stream, continuation) = AsyncThrowingStream.makeStream()
    }

    func connect() async throws { calls.append("connect") }

    func disconnect() async {
        calls.append("disconnect")
        continuation.finish()
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        calls.append("send")
        sentOptions.append(options)
    }

    func receive() async -> AsyncThrowingStream<Data, Swift.Error> {
        calls.append("receive")
        return stream
    }

    func didNegotiate(protocolVersion version: String) async {
        calls.append("didNegotiate(\(version))")
    }

    func abandonRequest(_ id: ID) async -> Bool {
        calls.append("abandonRequest(\(id))")
        return true
    }

    func authorizationEnd(of id: ID) async -> ContinuousClock.Instant? {
        calls.append("authorizationEnd(\(id))")
        return Self.authorizationEnded
    }

    func authorizationDuration(of id: ID, since start: ContinuousClock.Instant) async -> Duration? {
        calls.append("authorizationDuration(\(id))")
        return Self.authorizationElapsed
    }

    func prepare(servingProtocolVersions versions: [String]) async {
        calls.append("prepare(\(versions.joined(separator: ",")))")
    }

    func httpRequest(for id: ID) async -> HTTPRequest? {
        calls.append("httpRequest(\(id))")
        return Self.request
    }
}

/// A wrapper that implements nothing itself.
private actor PassThrough: TransportWrapper {
    nonisolated let wrapped: any Transport
    init(_ wrapped: any Transport) { self.wrapped = wrapped }
}

/// A wrapper that implements only `send(_:options:)`.
private actor SendCounting: TransportWrapper {
    nonisolated let wrapped: any Transport
    private(set) var sent = 0

    init(_ wrapped: any Transport) { self.wrapped = wrapped }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        sent += 1
        try await wrapped.send(data, options: options)
    }
}

/// A wrapper whose `didNegotiate(version:)` only nearly matches the hook
/// `didNegotiate(protocolVersion:)`.
private actor NearMissWrapper: TransportWrapper {
    nonisolated let wrapped: any Transport
    private(set) var nearMissCalls = 0

    init(_ wrapped: any Transport) { self.wrapped = wrapped }

    func didNegotiate(version: String) async {
        nearMissCalls += 1
    }
}

#if HTTPClient
/// A wrapper that records the session ID of the HTTP client transport it
/// wraps each time `didNegotiate(protocolVersion:)` reaches it.
private actor SessionIDAtNegotiation: TransportWrapper {
    nonisolated let wrapped: any Transport
    private let transport: HTTPClientTransport
    private(set) var sessionIDs: [String?] = []

    init(_ transport: HTTPClientTransport) {
        self.wrapped = transport
        self.transport = transport
    }

    func didNegotiate(protocolVersion version: String) async {
        sessionIDs.append(await transport.sessionID)
        await wrapped.didNegotiate(protocolVersion: version)
    }
}
#endif

/// Implements the requirements that have no default, and nothing else.
private actor MinimalTransport: Transport {
    nonisolated let logger = Logger(label: "test.minimal") { _ in SwiftLogNoOpLogHandler() }
    private(set) var sentOptions: [TransportSendOptions] = []

    func connect() async throws {}
    func disconnect() async {}
    func send(_ data: Data, options: TransportSendOptions) async throws { sentOptions.append(options) }
    func receive() -> AsyncThrowingStream<Data, Swift.Error> { AsyncThrowingStream { $0.finish() } }
}

/// What a caller of the hooks got back.
private struct HookResults {
    let abandoned: Bool
    let authorizationEnd: ContinuousClock.Instant?
    let authorizationDuration: Duration?
    let request: HTTPRequest?
}

private let message = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
private let options = TransportSendOptions(relatedRequestID: .string("r1"), headers: ["Mcp-Param-A": "1"])

/// The calls ``exercise(existential:)`` and ``exercise(generic:)`` make, as
/// ``RecordingInner`` records them.
private let expectedCalls = [
    "connect", "receive", "send", "didNegotiate(2025-11-25)", "abandonRequest(7)", "authorizationEnd(7)",
    "authorizationDuration(7)", "prepare(2026-07-28,2025-11-25)", "httpRequest(7)", "disconnect",
]

/// Calls every requirement and hook through `any Transport`, as `Client` and `Server` do.
private func exercise(existential transport: any Transport) async throws -> HookResults {
    try await transport.connect()
    _ = await transport.receive()
    try await transport.send(message, options: options)
    await transport.didNegotiate(protocolVersion: "2025-11-25")
    let abandoned = await transport.abandonRequest(.number(7))
    let ended = await transport.authorizationEnd(of: .number(7))
    let duration = await transport.authorizationDuration(of: .number(7), since: .now)
    await transport.prepare(servingProtocolVersions: ["2026-07-28", "2025-11-25"])
    let request = await transport.httpRequest(for: .number(7))
    await transport.disconnect()
    return HookResults(
        abandoned: abandoned, authorizationEnd: ended, authorizationDuration: duration, request: request)
}

/// Calls every requirement and hook through a generic `T: Transport`.
private func exercise<T: Transport>(generic transport: T) async throws -> HookResults {
    try await transport.connect()
    _ = await transport.receive()
    try await transport.send(message, options: options)
    await transport.didNegotiate(protocolVersion: "2025-11-25")
    let abandoned = await transport.abandonRequest(.number(7))
    let ended = await transport.authorizationEnd(of: .number(7))
    let duration = await transport.authorizationDuration(of: .number(7), since: .now)
    await transport.prepare(servingProtocolVersions: ["2026-07-28", "2025-11-25"])
    let request = await transport.httpRequest(for: .number(7))
    await transport.disconnect()
    return HookResults(
        abandoned: abandoned, authorizationEnd: ended, authorizationDuration: duration, request: request)
}

/// Checks that the results are what ``RecordingInner`` returns.
private func expectInnerResults(_ results: HookResults, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(results.abandoned, sourceLocation: sourceLocation)
    #expect(results.authorizationEnd == RecordingInner.authorizationEnded, sourceLocation: sourceLocation)
    #expect(results.authorizationDuration == RecordingInner.authorizationElapsed, sourceLocation: sourceLocation)
    #expect(results.request?.path == RecordingInner.request.path, sourceLocation: sourceLocation)
    #expect(results.request?.value(forHeader: "X-Inner") == "1", sourceLocation: sourceLocation)
}

@Suite("Transport wrapper forwarding")
struct TransportWrapperForwardingTests {
    @Test("A wrapper that overrides nothing forwards every requirement and hook through any Transport")
    func passThroughForwardsThroughExistential() async throws {
        let inner = RecordingInner()
        let results = try await exercise(existential: PassThrough(inner))
        #expect(await inner.calls == expectedCalls)
        #expect(await inner.sentOptions == [options])
        expectInnerResults(results)
    }

    @Test("A wrapper that overrides only send forwards every hook through a generic Transport")
    func sendOnlyWrapperForwardsThroughGeneric() async throws {
        let inner = RecordingInner()
        let wrapper = SendCounting(inner)
        let results = try await exercise(generic: wrapper)
        #expect(await inner.calls == expectedCalls)
        #expect(await inner.sentOptions == [options])
        #expect(await wrapper.sent == 1)
        expectInnerResults(results)

        // And through `any Transport`, with the `send(_:)` convenience.
        let again = RecordingInner()
        let existential: any Transport = SendCounting(again)
        expectInnerResults(try await exercise(existential: existential))
        try await existential.send(message)
        #expect(await again.calls == expectedCalls + ["send"])
        #expect(await again.sentOptions == [options, TransportSendOptions()])
    }

    @Test("A wrapper of a wrapper forwards to the innermost transport")
    func nestedWrappersForward() async throws {
        let inner = RecordingInner()
        let results = try await exercise(existential: PassThrough(SendCounting(inner)))
        #expect(await inner.calls == expectedCalls)
        expectInnerResults(results)
    }

    @Test("isSessionless and logger forward without await")
    func nonisolatedMembersForward() {
        let inner = RecordingInner()
        let wrapper = PassThrough(inner)
        let existential: any Transport = wrapper
        // Both read synchronously: these lines would not compile with `await`.
        #expect(wrapper.isSessionless)
        #expect(existential.isSessionless)
        #expect(wrapper.logger.label == "test.recording-inner")
        #expect(existential.logger.label == "test.recording-inner")
        #expect(!PassThrough(MinimalTransport()).isSessionless)
    }

    @Test("A transport that implements only the requirements without defaults gets the no-op hooks")
    func defaultsDoNothing() async throws {
        let minimal = MinimalTransport()
        let transport: any Transport = minimal
        await transport.didNegotiate(protocolVersion: "2025-11-25")
        #expect(await transport.abandonRequest(.number(1)) == false)
        #expect(await transport.authorizationEnd(of: .number(1)) == nil)
        #expect(await transport.authorizationDuration(of: .number(1), since: .now) == nil)
        await transport.prepare(servingProtocolVersions: Version.stateless + Version.handshake)
        #expect(await transport.httpRequest(for: .number(1)) == nil)
        #expect(transport.isSessionless == false)

        // `send(_:)` is a convenience for `send(_:options:)` with no options.
        try await transport.send(message)
        #expect(await minimal.sentOptions == [TransportSendOptions()])
    }

    // Pins compiler behavior: a method whose signature only nearly matches a
    // requirement is not a witness, and Swift gives no warning for it. The
    // `TransportWrapper` doc comment warns about this.
    @Test("A near-miss hook is not called")
    func nearMissIsNotCalled() async throws {
        let inner = RecordingInner()
        let wrapper = NearMissWrapper(inner)
        let transport: any Transport = wrapper
        await transport.didNegotiate(protocolVersion: "2026-07-28")
        #expect(await wrapper.nearMissCalls == 0)
        #expect(await inner.calls == ["didNegotiate(2026-07-28)"])
    }

    @Test("A hook called on a concrete SDK transport runs its implementation, not the default")
    func concreteCallsReachWitnesses() async throws {
        // An `async` call on the concrete type picks the `async` default when the
        // implementation is synchronous, so the SDK's implementations are `async`.
        #if HTTPClient
        let client = HTTPClientTransport(endpoint: URL(string: "http://127.0.0.1:9/mcp")!, opensStandaloneStream: false)
        await client.didNegotiate(protocolVersion: "2026-07-28")
        #expect(await client.protocolVersion == "2026-07-28")
        #expect(await client.abandonRequest(.number(1)))
        await client.disconnect()
        #endif

        let stateless = StatelessHTTPServerTransport()
        #expect(stateless.isSessionless)
        await stateless.prepare(servingProtocolVersions: ["2026-07-28"])
        let response = await stateless.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json", "Accept": "application/json",
                    HTTPHeaderName.protocolVersion: "2099-01-01",
                ],
                body: Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}"#.utf8)))
        let body = try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
        #expect(body.objectValue?["error"]?.objectValue?["data"]?.objectValue?["supported"] == ["2026-07-28"])
        #expect(await stateless.httpRequest(for: .string("unknown")) == nil)
        #expect(!StatefulHTTPServerTransport().isSessionless)
    }
}

// MARK: - Behavior behind a wrapper

#if swift(>=6.1) && HTTPClient
    @Suite("Wrapped transports keep their behavior", .timeLimit(.minutes(2)))
    struct WrappedTransportBehaviorTests {
        @Test("A wrapped HTTP client sends the negotiated MCP-Protocol-Version after initialize")
        func negotiatedVersionHeader() async throws {
            let host = WrappedServerProtocol.host(.handshake)
            // Starts with an older version, so only didNegotiate can set 2025-11-25.
            let transport = WrappedServerProtocol.transport(host: host, protocolVersion: Version.v2025_06_18)
            let client = Client(info: .init(name: "c", version: "1"), configuration: .handshake)
            let result = try await client.connect(transport: PassThrough(transport))
            #expect(result.protocolVersion == Version.v2025_11_25)
            try await client.ping()

            let requests = WrappedServerProtocol.state.requests(to: host)
            #expect(requests.map(\.method) == [Initialize.name, InitializedNotification.name, Ping.name])
            #expect(requests.first?.protocolVersion == Version.v2025_06_18)
            #expect(requests.dropFirst().allSatisfy { $0.protocolVersion == Version.v2025_11_25 })
            await client.disconnect()
        }

        @Test("A wrapped HTTP client drops its session after server/discover")
        func statelessSwitch() async throws {
            let host = WrappedServerProtocol.host(.stateless)
            // With a timeout this long, only a session ID can open the GET stream before
            // didNegotiate stops it.
            let transport = WrappedServerProtocol.transport(
                host: host, opensStandaloneStream: true, sessionIDWaitTimeout: .seconds(3600))
            let wrapper = SessionIDAtNegotiation(transport)
            let client = Client(info: .init(name: "c", version: "1"))
            let result = try await client.connect(transport: wrapper)
            #expect(result.protocolVersion == Version.v2026_07_28)
            // The server set Mcp-Session-Id on its reply to server/discover, a 2026-07-28
            // request: the transport never took it, not even before didNegotiate.
            #expect(await wrapper.sessionIDs == [nil])
            #expect(await transport.sessionID == nil)
            #expect(await transport.protocolVersion == Version.v2026_07_28)

            try await client.ping()  // server/discover again
            #expect(await transport.sessionID == nil)
            let requests = WrappedServerProtocol.state.requests(to: host)
            #expect(requests.map(\.method) == [DiscoverServer.name, DiscoverServer.name])
            #expect(requests.allSatisfy { $0.sessionID == nil })
            #expect(requests.allSatisfy { $0.httpMethod == "POST" })
            await client.disconnect()
        }

        @Test("A wrapped HTTP client opens no GET stream after server/discover")
        func noGETStreamAfterDiscover() async throws {
            // With streaming, the GET stream opens once its wait for a session ID times out,
            // unless the switch to 2026-07-28 that didNegotiate makes has stopped it. An attempt
            // whose connect outlasted the timeout tests nothing, so it runs again with the next.
            for timeout in Self.discoveryTimeouts {
                let host = WrappedServerProtocol.host(.sessionless)
                let start = ContinuousClock.now
                let transport = WrappedServerProtocol.transport(
                    host: host, opensStandaloneStream: true, sessionIDWaitTimeout: timeout)
                let client = Client(info: .init(name: "c", version: "1"))
                let result = try await client.connect(transport: PassThrough(transport))
                guard ContinuousClock.now < start + timeout else {
                    await client.disconnect()
                    continue
                }
                #expect(result.protocolVersion == Version.v2026_07_28)
                #expect(await transport.protocolVersion == Version.v2026_07_28)

                // An absence: wait past the timeout for a GET that must not come.
                let deadline = start + timeout + .milliseconds(500)
                var opened = false
                while !opened, ContinuousClock.now < deadline {
                    opened = WrappedServerProtocol.state.requests(to: host).contains { $0.httpMethod == "GET" }
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(!opened)
                #expect(WrappedServerProtocol.state.requests(to: host).map(\.method) == [DiscoverServer.name])
                await client.disconnect()
                return
            }
            Issue.record("connect outlasted every session ID timeout")
        }

        @Test("Cancelling a stateless request closes the wrapped transport's POST")
        func cancellationClosesPOST() async throws {
            let host = WrappedServerProtocol.host(.stateless)
            let transport = WrappedServerProtocol.transport(host: host)
            let client = Client(info: .init(name: "c", version: "1"))
            _ = try await client.connect(transport: PassThrough(transport))

            let call = try await client.startToolCall(name: "slow", arguments: [:])
            #expect(await eventually { WrappedServerProtocol.state.requests(to: host).contains { $0.method == CallTool.name } })
            try await client.cancelRequest(call.id, reason: "test")

            await #expect(throws: CancellationError.self) { _ = try await call.value }
            #expect(await eventually { WrappedServerProtocol.state.stoppedMethods(of: host) == [CallTool.name] })
            // Closing the POST told the server: no notifications/cancelled.
            #expect(!WrappedServerProtocol.state.requests(to: host).contains { $0.method == CancelledNotification.name })
            await client.disconnect()
        }

        /// The discovery timeouts to try, shortest first: a loaded machine can
        /// start the sign-in after a short timeout ran out, and then the attempt
        /// tests nothing.
        static let discoveryTimeouts: [Duration] = [.seconds(1), .seconds(4), .seconds(12)]

        @Test("Signing in through a wrapped transport does not count against the discovery timeout")
        func signInThroughWrapper() async throws {
            for timeout in Self.discoveryTimeouts {
                let start = ContinuousClock.now
                let host = WrappedServerProtocol.host(.signIn)
                let authorizer = HeldSignInAuthorizer()
                let transport = WrappedServerProtocol.transport(host: host, authorizer: authorizer)
                let client = Client(
                    info: .init(name: "c", version: "1"),
                    configuration: .init(protocolMode: .automatic, discoveryTimeout: timeout))
                let connecting = Task { try await client.connect(transport: PassThrough(transport)) }

                let deadline = start + timeout
                while authorizer.firstSignInStart == nil, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                guard let started = authorizer.firstSignInStart, started < deadline else {
                    authorizer.release()
                    _ = await outcome(within: .seconds(30)) { try await connecting.value }
                    await client.disconnect()
                    continue
                }
                // The client's discovery timer reached the transport's authorizationEnd(of:)
                // through the wrapper, and waits for the sign-in.
                #expect(await eventually(within: timeout + .seconds(10)) { await transport.authorizationWaiterCount == 1 })
                authorizer.release()

                let result = await outcome(within: .seconds(30)) { try await connecting.value }
                guard case .returned(let info) = result else {
                    Issue.record("connect did not return: \(result)")
                    connecting.cancel()
                    await client.disconnect()
                    return
                }
                #expect(info.protocolVersion == Version.v2026_07_28)
                #expect(authorizer.challenges == 1)
                await client.disconnect()
                return
            }
            Issue.record("The sign-in of server/discover started after every discovery timeout")
        }

        @Test("A handler behind a wrapped stateful transport reads httpRequest")
        func statefulHTTPContext() async throws {
            let transport = StatefulHTTPServerTransport()
            let server = Server(info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()))
            let captured = CapturedAuthorization()
            await server.setHandler(for: CallTool.self) { _, context in
                await captured.set(context.httpRequest?.value(forHeader: "Authorization"))
                return CallTool.Result(content: [.text("ok")])
            }
            try await server.start(transport: PassThrough(transport))
            defer { Task { await server.stop() } }

            let initialize = await transport.handleRequest(
                statefulPOST(
                    #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#
                ))
            let sessionID = try #require(initialize.headers[HTTPHeaderName.sessionID])
            _ = try await responseText(of: initialize)
            _ = await transport.handleRequest(
                statefulPOST(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, sessionID: sessionID))

            let call = await transport.handleRequest(
                statefulPOST(
                    #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"whoami"}}"#,
                    sessionID: sessionID, authorization: "Bearer wrapped"))
            #expect(try await responseText(of: call).contains(#""result""#))
            #expect(await captured.value == "Bearer wrapped")
        }

        @Test("A server behind a wrapped stateless transport serves handshake requests without initialize")
        func statelessServesHandshakeRequests() async throws {
            let transport = StatelessHTTPServerTransport()
            // A strict server refuses requests before `initialize`, unless the
            // transport is sessionless.
            let server = Server(
                info: .init(name: "s", version: "1"), capabilities: .init(tools: .init()), configuration: .init(isStrict: true))
            await server.setHandler(for: ListTools.self) { _, _ in
                .init(tools: [Tool(name: "t", description: nil, inputSchema: ["type": "object"])])
            }
            try await server.start(transport: PassThrough(transport))
            defer { Task { await server.stop() } }

            let response = await transport.handleRequest(
                statelessPOST(#"{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{}}"#, version: "2025-11-25"))
            #expect(response.statusCode == 200)
            let body = try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
            #expect(body.objectValue?["result"]?.objectValue?["tools"]?.arrayValue?.count == 1)
        }

        @Test("prepare reaches a wrapped stateless transport: -32022 lists the server's versions")
        func prepareReachesStatelessTransport() async throws {
            let transport = StatelessHTTPServerTransport()
            let server = Server(info: .init(name: "s", version: "1"), configuration: .init(protocolVersions: ["2026-07-28"]))
            try await server.start(transport: PassThrough(transport))
            defer { Task { await server.stop() } }

            let response = await transport.handleRequest(
                statelessPOST(#"{"jsonrpc":"2.0","id":4,"method":"tools/list","params":{}}"#, version: "2099-01-01"))
            #expect(response.statusCode == 400)
            let body = try JSONDecoder().decode(Value.self, from: try #require(response.bodyData))
            let error = body.objectValue?["error"]?.objectValue
            #expect(error?["code"] == -32022)
            #expect(error?["data"]?.objectValue?["supported"] == ["2026-07-28"])
        }
    }

    private actor CapturedAuthorization {
        private(set) var value: String?
        func set(_ value: String?) { self.value = value }
    }

    private func statefulPOST(_ body: String, sessionID: String? = nil, authorization: String? = nil) -> HTTPRequest {
        var headers = ["Content-Type": "application/json", "Accept": "application/json, text/event-stream"]
        if let sessionID {
            headers[HTTPHeaderName.sessionID] = sessionID
            headers[HTTPHeaderName.protocolVersion] = Version.v2025_11_25
        }
        headers[HTTPHeaderName.authorization] = authorization
        return HTTPRequest(method: "POST", headers: headers, body: Data(body.utf8), path: "/mcp")
    }

    private func statelessPOST(_ body: String, version: String) -> HTTPRequest {
        HTTPRequest(
            method: "POST",
            headers: [
                "Content-Type": "application/json", "Accept": "application/json",
                HTTPHeaderName.protocolVersion: version,
            ],
            body: Data(body.utf8))
    }

    /// The body of `response`, read until it holds a JSON-RPC response.
    private func responseText(of response: HTTPResponse) async throws -> String {
        guard case .stream(let stream) = response.body else {
            return String(decoding: response.bodyData ?? Data(), as: UTF8.self)
        }
        var text = ""
        for try await chunk in stream {
            text += String(decoding: chunk, as: UTF8.self)
            if text.contains(#""result""#) || text.contains(#""error""#) { break }
        }
        return text
    }

    /// A Streamable HTTP server for the wrapped client tests, by host:
    ///
    /// - `handshake`: answers `initialize` with a session, other requests with
    ///   an empty result, notifications with 202.
    /// - `stateless`: answers `server/discover` for 2026-07-28 with
    ///   `Mcp-Session-Id` set, never answers `tools/call`, and records when its
    ///   POST stops.
    /// - `sessionless`: as `stateless`, without `Mcp-Session-Id`.
    /// - `signIn`: answers 401 to a request without credentials, else as
    ///   `stateless`.
    ///
    /// Every host is unique to one test, so tests can run in parallel.
    private final class WrappedServerProtocol: URLProtocol {
        enum Kind: String { case handshake, stateless, sessionless, signIn = "sign-in" }

        struct Recorded: Sendable {
            let httpMethod: String
            let method: String?
            let protocolVersion: String?
            let sessionID: String?
        }

        // @unchecked Sendable: every mutable field is read and written under `lock`.
        final class State: @unchecked Sendable {
            private let lock = NSLock()
            private var recorded: [String: [Recorded]] = [:]
            private var stopped: [String: [String]] = [:]

            func record(_ request: Recorded, host: String) {
                lock.withLock { recorded[host, default: []].append(request) }
            }
            func stop(_ method: String, host: String) {
                lock.withLock { stopped[host, default: []].append(method) }
            }
            /// The requests `host` received, in order.
            func requests(to host: String) -> [Recorded] { lock.withLock { recorded[host] ?? [] } }
            /// The methods of the requests to `host` whose loading stopped before an answer.
            func stoppedMethods(of host: String) -> [String] { lock.withLock { stopped[host] ?? [] } }
        }

        static let state = State()

        static func host(_ kind: Kind) -> String { "\(UUID().uuidString).\(kind.rawValue).test" }

        static func transport(
            host: String, opensStandaloneStream: Bool = false, sessionIDWaitTimeout: Duration = .seconds(10),
            protocolVersion: String = Version.latestHandshake, authorizer: (any HTTPClientAuthorizer)? = nil
        ) -> HTTPClientTransport {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [WrappedServerProtocol.self]
            return HTTPClientTransport(
                endpoint: URL(string: "https://\(host)/mcp")!, configuration: configuration,
                opensStandaloneStream: opensStandaloneStream,
                sessionIDWaitTimeout: sessionIDWaitTimeout, protocolVersion: protocolVersion,
                authorizer: authorizer)
        }

        /// The method of the request this instance is loading, while it waits for an answer.
        private var unanswered: String?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let host = request.url?.host ?? ""
            let message = (try? JSONSerialization.jsonObject(with: body())) as? [String: Any] ?? [:]
            let method = message["method"] as? String
            Self.state.record(
                Recorded(
                    httpMethod: request.httpMethod ?? "",
                    method: method,
                    protocolVersion: request.value(forHTTPHeaderField: HTTPHeaderName.protocolVersion),
                    sessionID: request.value(forHTTPHeaderField: HTTPHeaderName.sessionID)),
                host: host)
            guard request.httpMethod == "POST" else { return reply(405) }
            if host.hasSuffix(".sign-in.test"), request.value(forHTTPHeaderField: "Authorization") == nil {
                return reply(401, headers: ["WWW-Authenticate": "Bearer"])
            }
            guard let method, let id = message["id"] else { return reply(202) }
            let idJSON = String(decoding: (try? JSONSerialization.data(withJSONObject: [id])) ?? Data("[0]".utf8), as: UTF8.self)
                .dropFirst().dropLast()
            switch method {
            case Initialize.name:
                reply(
                    200,
                    #"{"jsonrpc":"2.0","id":\#(idJSON),"result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"wrapped","version":"0"}}}"#,
                    headers: [HTTPHeaderName.sessionID: "session-1"])
            case DiscoverServer.name where !host.hasSuffix(".handshake.test"):
                reply(
                    200,
                    #"{"jsonrpc":"2.0","id":\#(idJSON),"result":{"supportedVersions":["2026-07-28"],"capabilities":{"tools":{}},"resultType":"complete"}}"#,
                    headers: host.hasSuffix(".sessionless.test") ? [:] : [HTTPHeaderName.sessionID: "session-1"])
            case CallTool.name where !host.hasSuffix(".handshake.test"):
                unanswered = method
            default:
                reply(200, #"{"jsonrpc":"2.0","id":\#(idJSON),"result":{}}"#)
            }
        }

        override func stopLoading() {
            guard let unanswered else { return }
            Self.state.stop(unanswered, host: request.url?.host ?? "")
        }

        private func reply(_ status: Int, _ body: String = "", headers: [String: String] = [:]) {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"].merging(headers) { $1 })!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        private func body() -> Data {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
            return data
        }
    }

    /// Signs in on a 401, like a user at a browser, until ``release()``; then
    /// authorizes every request.
    private final class HeldSignInAuthorizer: HTTPClientAuthorizer {
        private struct State {
            var signedIn = false
            var released = false
            var challengeCount = 0
            var firstChallenge: ContinuousClock.Instant?
            var waiting: [CheckedContinuation<Void, Never>] = []
        }

        private let state = Mutex(State())

        var maximumAuthorizationAttempts: Int { 2 }
        var challenges: Int { state.withLock { $0.challengeCount } }
        /// When the first sign-in started, if one has.
        var firstSignInStart: ContinuousClock.Instant? { state.withLock { $0.firstChallenge } }

        /// Ends every sign-in, and lets later ones end at once.
        func release() {
            let pending = state.withLock { state in
                state.released = true
                defer { state.waiting = [] }
                return state.waiting
            }
            for continuation in pending { continuation.resume() }
        }

        func prepare(for endpoint: URL, session: URLSession) async throws {}

        func authorizationHeaders(for url: URL, method: String) throws -> [String: String] {
            state.withLock { $0.signedIn ? ["Authorization": "Bearer signed-in"] : [:] }
        }

        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
            -> HTTPChallengeResult
        {
            state.withLock { state in
                state.challengeCount += 1
                if state.firstChallenge == nil { state.firstChallenge = .now }
            }
            // The continuation is resumed after the lock is released.
            await withCheckedContinuation { continuation in
                let now = state.withLock { state in
                    if !state.released { state.waiting.append(continuation) }
                    return state.released
                }
                if now { continuation.resume() }
            }
            state.withLock { $0.signedIn = true }
            return .retry
        }
    }
#endif
