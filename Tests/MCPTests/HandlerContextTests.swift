import Foundation
import Synchronization
import Testing

#if canImport(Darwin)
    import Darwin.POSIX
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

#if canImport(System)
    import System
#else
    @preconcurrency import SystemPackage
#endif

@testable import MCP

/// Holds one value written once from a handler and awaited by the test.
private actor CapturedValue<T: Sendable> {
    private var value: T?
    private var waiters: [CheckedContinuation<T, Never>] = []

    func set(_ newValue: T) {
        value = newValue
        let pending = waiters
        waiters = []
        for waiter in pending {
            waiter.resume(returning: newValue)
        }
    }

    func get() async -> T {
        if let value { return value }
        return await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

/// A one-shot signal gate for synchronizing concurrent test tasks without sleeps.
private actor TestGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        opened = true
        let pending = waiters
        waiters = []
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

/// Calls every operation on `context` and verifies each throws the expected error.
@available(*, deprecated)
private func expectAllOperationsThrow(
    _ expectedError: MCPError,
    on context: Server.HandlerContext,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    await #expect(throws: expectedError, sourceLocation: sourceLocation) {
        try await context.notify(ResourceListChangedNotification.message())
    }
    await #expect(throws: expectedError, sourceLocation: sourceLocation) {
        try await context.reportProgress(1, total: 2, message: "late")
    }
    await #expect(throws: expectedError, sourceLocation: sourceLocation) {
        try await context.log(level: .info, logger: "test", data: .string("late"))
    }
    await #expect(throws: expectedError, sourceLocation: sourceLocation) {
        try await context.log(level: .info, logger: "test", data: "late")
    }
    await #expect(throws: expectedError, sourceLocation: sourceLocation) {
        _ = try await context.requestInput(["q": .elicitation(message: "late")])
    }
    await #expect(throws: expectedError, sourceLocation: sourceLocation) {
        _ = try await context.requestElicitation(message: "late")
    }
    await #expect(throws: expectedError, sourceLocation: sourceLocation) {
        _ = try await context.requestElicitation(
            message: "late",
            url: URL(string: "https://example.com/auth")!,
            elicitationID: "elicit-late"
        )
    }
    await #expect(throws: expectedError, sourceLocation: sourceLocation) {
        _ = try await context.requestSampling(
            messages: [.user(.text("late"))],
            maxTokens: 16
        )
    }
}

/// Calls every operation on `context` and verifies each throws `CancellationError`.
@available(*, deprecated)
private func expectAllOperationsThrowCancellation(
    on context: Server.HandlerContext,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    await #expect(throws: CancellationError.self, sourceLocation: sourceLocation) {
        try await context.notify(ResourceListChangedNotification.message())
    }
    await #expect(throws: CancellationError.self, sourceLocation: sourceLocation) {
        try await context.reportProgress(1, total: 2, message: "cancelled")
    }
    await #expect(throws: CancellationError.self, sourceLocation: sourceLocation) {
        try await context.log(level: .info, logger: "test", data: .string("cancelled"))
    }
    await #expect(throws: CancellationError.self, sourceLocation: sourceLocation) {
        try await context.log(level: .info, logger: "test", data: "cancelled")
    }
    await #expect(throws: CancellationError.self, sourceLocation: sourceLocation) {
        _ = try await context.requestInput(["q": .elicitation(message: "cancelled")])
    }
    await #expect(throws: CancellationError.self, sourceLocation: sourceLocation) {
        _ = try await context.requestElicitation(message: "cancelled")
    }
    await #expect(throws: CancellationError.self, sourceLocation: sourceLocation) {
        _ = try await context.requestElicitation(
            message: "cancelled",
            url: URL(string: "https://example.com/auth")!,
            elicitationID: "elicit-cancelled"
        )
    }
    await #expect(throws: CancellationError.self, sourceLocation: sourceLocation) {
        _ = try await context.requestSampling(
            messages: [.user(.text("cancelled"))],
            maxTokens: 16
        )
    }
}

private func collectStreamData(_ stream: AsyncThrowingStream<Data, any Error>) async throws -> Data {
    var result = Data()
    for try await chunk in stream {
        result.append(chunk)
    }
    return result
}

private func nextJSON(
    from iterator: inout AsyncThrowingStream<Data, any Error>.AsyncIterator
) async throws -> [String: Value] {
    let data = try #require(try await iterator.next())
    return try JSONDecoder().decode([String: Value].self, from: data)
}

private func makeHandshakeInitializeJSON(id: String = "init") -> Data {
    let payload: [String: Any] = [
        "jsonrpc": "2.0",
        "id": id,
        "method": "initialize",
        "params": [
            "protocolVersion": Version.v2025_11_25,
            "capabilities": [
                "sampling": [:] as [String: Any],
                "elicitation": ["form": [:] as [String: Any], "url": [:] as [String: Any]],
            ] as [String: Any],
            "clientInfo": ["name": "test-client", "version": "1.0"],
        ] as [String: Any],
    ]
    return try! JSONSerialization.data(withJSONObject: payload)
}

private func makeCallToolJSON(
    id: String,
    tool: String = "probe",
    progressToken: String? = "tok-1",
    stateless: Bool = false
) -> Data {
    var meta: [String: Any] = [:]
    if let progressToken {
        meta["progressToken"] = progressToken
    }
    if stateless {
        meta["io.modelcontextprotocol/protocolVersion"] = Version.v2026_07_28
        meta["io.modelcontextprotocol/clientCapabilities"] = [
            "elicitation": ["form": [:] as [String: Any], "url": [:] as [String: Any]]
        ]
        meta["io.modelcontextprotocol/clientInfo"] = ["name": "stateless-client", "version": "2.0"]
        meta["io.modelcontextprotocol/logLevel"] = "warning"
    }
    var params: [String: Any] = ["name": tool]
    if !meta.isEmpty {
        params["_meta"] = meta
    }
    let payload: [String: Any] = [
        "jsonrpc": "2.0",
        "id": id,
        "method": "tools/call",
        "params": params,
    ]
    return try! JSONSerialization.data(withJSONObject: payload)
}

@Suite("Handler context")
struct HandlerContextTests {
    @Test("App-made context operations throw notConnected")
    @available(*, deprecated)
    func appMadeContextThrowsNotConnected() async {
        let context = Server.HandlerContext(
            requestID: .string("req-1"),
            method: CallTool.name,
            meta: Metadata(progressToken: .string("p1")),
            httpRequest: HTTPRequest(method: "POST", headers: ["X-Test": "1"]),
            protocolVersion: Version.v2025_11_25,
            clientCapabilities: .init(sampling: .init(), elicitation: .init(form: .init(), url: .init())),
            clientInfo: .init(name: "unit", version: "1.0"),
            logLevel: .info,
            isStateless: false
        )

        #expect(context.requestID == .string("req-1"))
        #expect(context.method == CallTool.name)
        #expect(context.meta?.progressToken == .string("p1"))
        #expect(context.httpRequest?.value(forHeader: "X-Test") == "1")
        #expect(context.protocolVersion == Version.v2025_11_25)
        #expect(context.clientInfo?.name == "unit")
        #expect(context.logLevel == .info)
        #expect(!context.isStateless)

        await expectAllOperationsThrow(.notConnected, on: context)

        // Also when meta has no progressToken.
        let noToken = Server.HandlerContext(requestID: 2, method: CallTool.name)
        await #expect(throws: MCPError.notConnected) {
            try await noToken.reportProgress(0.5)
        }
    }

    @Test("Active context operations succeed on a handshake connection")
    @available(*, deprecated)
    func activeContextOperationsHandshake() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(
            name: "test-server",
            version: "1.0",
            capabilities: .init(logging: .init(), resources: .init(listChanged: true), tools: .init()),
            configuration: .strict
        )

        let receivedNotifications = Counter()
        let receivedProgress = CapturedValue<ProgressNotification.Parameters>()
        let receivedLogs = CapturedValue<LogMessageNotification.Parameters>()
        let receivedURL = CapturedValue<String>()

        await server.setHandler(for: CallTool.self) { params, _ in
            let context = try #require(Server.currentHandlerContext)
            #expect(context.method == CallTool.name)
            try await context.notify(ResourceListChangedNotification.message())
            try await context.reportProgress(1, total: 2, message: "half")
            try await context.log(level: .info, logger: "handler", data: "hello")

            let input = try await context.requestInput(["confirm": .elicitation(message: "Proceed?")])
            #expect(input["confirm"]?.elicitation?.action == .accept)

            let form = try await context.requestElicitation(message: "Form?")
            #expect(form.action == .accept)

            let urlResult = try await context.requestElicitation(
                message: "Sign in",
                url: URL(string: "https://example.com/login")!,
                elicitationID: "elicit-url-1"
            )
            #expect(urlResult.action == .accept)

            let sample = try await context.requestSampling(
                messages: [.user(.text("Hi"))],
                maxTokens: 32
            )
            #expect(sample.model == "test-model")
            return .init(content: [.text(text: params.name)])
        }

        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }

        let client = Client(
            name: "test-client",
            version: "1.0",
            capabilities: .init(
                sampling: .init(),
                elicitation: .init(form: .init(), url: .init())
            ),
            configuration: .handshake
        )
        await client.onNotification(ResourceListChangedNotification.self) { _ in
            await receivedNotifications.increment()
        }
        await client.onNotification(ProgressNotification.self) { message in
            await receivedProgress.set(message.params)
        }
        await client.onNotification(LogMessageNotification.self) { message in
            await receivedLogs.set(message.params)
        }
        await client.withElicitationHandler { params in
            if case .url(let urlParams) = params {
                await receivedURL.set(urlParams.url)
            }
            return .init(action: .accept, content: ["ok": .bool(true)])
        }
        await client.withSamplingHandler { _ in
            CreateSamplingMessage.Result(
                model: "test-model",
                stopReason: .endTurn,
                role: .assistant,
                content: .text("reply")
            )
        }
        _ = try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect() } }

        let handle = try await client.send(
            CallTool.request(
                .init(name: "run"),
                meta: Metadata(progressToken: .string("p-active"))
            )
        )
        let result = try await handle.value
        #expect(result.content == [.text(text: "run")])

        #expect(await eventually { await receivedNotifications.value == 1 })
        let progress = await receivedProgress.get()
        #expect(progress.progressToken == .string("p-active"))
        #expect(progress.progress == 1)
        #expect(progress.total == 2)
        #expect(progress.message == "half")
        let log = await receivedLogs.get()
        #expect(log.level == .info)
        #expect(log.logger == "handler")
        #expect(log.data == .string("hello"))
        #expect(await receivedURL.get() == "https://example.com/login")
    }

    @Test("At 2026-07-28, server-to-client requests throw invalidRequest and log obeys logLevel")
    @available(*, deprecated)
    func statelessOperationsAndRefusal() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(
            name: "stateless-server",
            version: "1.0",
            capabilities: .init(logging: .init(), tools: .init())
        )

        let logLevels = Mutex<[LogLevel]>([])
        await server.setHandler(for: CallTool.self) { _, _ in
            let context = try #require(Server.currentHandlerContext)
            #expect(context.isStateless)
            #expect(context.logLevel == .warning)

            // Below warning: filtered out. At/above warning: sent.
            try await context.log(level: .info, data: "dropped")
            try await context.log(level: .error, data: "kept")
            // No progressToken: returns without sending.
            try await context.reportProgress(1, total: 1)

            // Server-to-client requests are refused with guidance to return an input-required result.
            do {
                _ = try await context.requestInput(["a": .elicitation(message: "Ask")])
                Issue.record("Expected invalidRequest from requestInput at 2026-07-28")
            } catch let error as MCPError {
                guard case .invalidRequest(let detail) = error else {
                    Issue.record("Unexpected error: \(error)")
                    return .init(content: [])
                }
                #expect(detail?.contains("return an input-required result") == true)
            }

            do {
                _ = try await context.requestElicitation(message: "Form")
                Issue.record("Expected invalidRequest from requestElicitation(form) at 2026-07-28")
            } catch let error as MCPError {
                guard case .invalidRequest(let detail) = error else {
                    Issue.record("Unexpected error: \(error)")
                    return .init(content: [])
                }
                #expect(detail?.contains("return an input-required result") == true)
            }

            do {
                _ = try await context.requestElicitation(
                    message: "URL",
                    url: URL(string: "https://example.com")!,
                    elicitationID: "u1"
                )
                Issue.record("Expected invalidRequest from requestElicitation(url) at 2026-07-28")
            } catch let error as MCPError {
                guard case .invalidRequest(let detail) = error else {
                    Issue.record("Unexpected error: \(error)")
                    return .init(content: [])
                }
                #expect(detail?.contains("return an input-required result") == true)
            }

            do {
                _ = try await context.requestSampling(messages: [.user(.text("Hi"))], maxTokens: 8)
                Issue.record("Expected invalidRequest from requestSampling at 2026-07-28")
            } catch let error as MCPError {
                guard case .invalidRequest(let detail) = error else {
                    Issue.record("Unexpected error: \(error)")
                    return .init(content: [])
                }
                #expect(detail?.contains("return an input-required result") == true)
            }

            return .init(content: [.text(text: "ok")])
        }

        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }

        let client = Client(
            name: "stateless-client",
            version: "1.0",
            configuration: .init(logLevel: .warning)
        )
        await client.onNotification(LogMessageNotification.self) { message in
            logLevels.withLock { $0.append(message.params.level) }
        }
        _ = try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect() } }

        _ = try await client.callTool(name: "check")
        #expect(await eventually { logLevels.withLock { $0 == [.error] } })
    }

    @Test("After return over InMemoryTransport, every operation throws requestFinished and sends nothing")
    @available(*, deprecated)
    func operationsAfterReturnInMemory() async throws {
        let (peerTransport, serverTransport) = InMemoryTransport.makePair()
        let captured = CapturedValue<Server.HandlerContext>()

        let server = Server(
            name: "test-server",
            version: "1.0",
            capabilities: .init(logging: .init(), resources: .init(listChanged: true), tools: .init())
        )
        await server.setHandler(for: CallTool.self) { _, _ in
            let context = try #require(Server.currentHandlerContext)
            await captured.set(context)
            return .init(content: [.text(text: "done")])
        }

        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }
        try await peerTransport.connect()
        defer { Task { await peerTransport.disconnect() } }

        var incoming = (await peerTransport.receive()).makeAsyncIterator()

        try await peerTransport.send(makeHandshakeInitializeJSON(id: "init"))
        _ = try await nextJSON(from: &incoming)
        try await peerTransport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))

        try await peerTransport.send(makeCallToolJSON(id: "c1", progressToken: "tok-1"))
        let response = try await nextJSON(from: &incoming)
        #expect(response["id"] == .string("c1"))
        #expect(response["result"] != nil)

        let context = await captured.get()
        // Data properties stay readable after return.
        #expect(context.requestID == .string("c1"))
        #expect(context.method == CallTool.name)
        #expect(context.meta?.progressToken == .string("tok-1"))
        #expect(context.protocolVersion == Version.v2025_11_25)
        #expect(context.clientInfo?.name == "test-client")
        #expect(context.clientCapabilities?.elicitation != nil)

        await expectAllOperationsThrow(.requestFinished, on: context)

        // Verify nothing was written after the response by sending a ping and checking it is the very next frame.
        try await peerTransport.send(Data(#"{"jsonrpc":"2.0","id":"after","method":"ping"}"#.utf8))
        let next = try await nextJSON(from: &incoming)
        #expect(next["id"] == .string("after"))
        #expect(next["result"] != nil)
    }

    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test("After return over StdioTransport, every operation throws requestFinished and writes no frame")
        @available(*, deprecated)
        func operationsAfterReturnStdio() async throws {
            let (serverIn, clientOut) = try FileDescriptor.pipe()
            let (clientIn, serverOut) = try FileDescriptor.pipe()
            defer {
                try? serverIn.close()
                try? clientOut.close()
                try? clientIn.close()
                try? serverOut.close()
            }

            let serverTransport = StdioTransport(input: serverIn, output: serverOut, logger: nil)
            let clientTransport = StdioTransport(input: clientIn, output: clientOut, logger: nil)
            let captured = CapturedValue<Server.HandlerContext>()

            let server = Server(
                name: "stdio-server",
                version: "1.0",
                capabilities: .init(logging: .init(), resources: .init(listChanged: true), tools: .init())
            )
            await server.setHandler(for: CallTool.self) { _, _ in
                let context = try #require(Server.currentHandlerContext)
                await captured.set(context)
                return .init(content: [.text(text: "stdio-done")])
            }

            try await server.start(transport: serverTransport)
            defer { Task { await server.stop() } }
            try await clientTransport.connect()
            defer { Task { await clientTransport.disconnect() } }

            var incoming = (await clientTransport.receive()).makeAsyncIterator()

            try await clientTransport.send(makeHandshakeInitializeJSON(id: "init"))
            _ = try await nextJSON(from: &incoming)
            try await clientTransport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))

            try await clientTransport.send(makeCallToolJSON(id: "s1", progressToken: "tok-stdio"))
            let response = try await nextJSON(from: &incoming)
            #expect(response["id"] == .string("s1"))

            let context = await captured.get()
            await expectAllOperationsThrow(.requestFinished, on: context)

            // Next frame on the pipe must be our subsequent ping response — nothing leaked from the finished context.
            try await clientTransport.send(Data(#"{"jsonrpc":"2.0","id":"s2","method":"ping"}"#.utf8))
            let next = try await nextJSON(from: &incoming)
            #expect(next["id"] == .string("s2"))
        }
    #endif

    @Test("After return over StatefulHTTPServerTransport, every operation throws requestFinished and GET/POST receive nothing")
    @available(*, deprecated)
    func operationsAfterReturnStatefulHTTP() async throws {
        let transport = StatefulHTTPServerTransport(validators: [])
        let captured = CapturedValue<Server.HandlerContext>()

        let server = Server(
            name: "stateful-http",
            version: "1.0",
            capabilities: .init(logging: .init(), resources: .init(listChanged: true), tools: .init())
        )
        await server.setHandler(for: CallTool.self) { _, _ in
            let context = try #require(Server.currentHandlerContext)
            await captured.set(context)
            return .init(content: [.text(text: "http-done")])
        }

        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        // Initialize session
        let initResponse = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Accept": "application/json, text/event-stream",
                ],
                body: makeHandshakeInitializeJSON(id: "init")
            )
        )
        guard case .stream(let initStream, let initHeaders) = initResponse else {
            Issue.record("Expected stream response for initialize, got \(initResponse)")
            return
        }
        let sessionID = try #require(initHeaders[HTTPHeaderName.sessionID])
        _ = try await collectStreamData(initStream)

        // Open standalone GET stream to verify nothing leaks onto it after handler return.
        let getResponse = await transport.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: [
                    "Accept": "text/event-stream",
                    "Mcp-Session-Id": sessionID,
                ]
            )
        )
        guard case .stream(let getStream, _) = getResponse else {
            Issue.record("Expected GET SSE stream, got \(getResponse)")
            return
        }
        let getBytes = Task { try await collectStreamData(getStream) }

        // Call tool
        let callResponse = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Accept": "application/json, text/event-stream",
                    "Mcp-Session-Id": sessionID,
                    "X-Custom": "stateful",
                ],
                body: makeCallToolJSON(id: "h1", progressToken: "tok-http")
            )
        )
        guard case .stream(let callStream, _) = callResponse else {
            Issue.record("Expected stream response for tools/call, got \(callResponse)")
            return
        }
        let postData = try await collectStreamData(callStream)
        let postText = String(decoding: postData, as: UTF8.self)
        #expect(postText.contains(#""id":"h1""#))
        #expect(postText.contains("http-done"))

        let context = await captured.get()
        #expect(context.httpRequest?.value(forHeader: "X-Custom") == "stateful")
        await expectAllOperationsThrow(.requestFinished, on: context)

        // End session and assert GET stream received no notifications/requests at all.
        await server.stop()
        let getData = try await getBytes.value
        let getText = String(decoding: getData, as: UTF8.self)
        #expect(!getText.contains("notifications/"))
        #expect(!getText.contains("elicitation/"))
        #expect(!getText.contains("sampling/"))
    }

    @Test("After return over StatelessHTTPServerTransport, every operation throws requestFinished and writes no frame")
    @available(*, deprecated)
    func operationsAfterReturnStatelessHTTP() async throws {
        let transport = StatelessHTTPServerTransport(validators: [], keepAliveInterval: nil)
        let captured = CapturedValue<Server.HandlerContext>()

        let server = Server(
            name: "stateless-http",
            version: "1.0",
            capabilities: .init(logging: .init(), resources: .init(listChanged: true), tools: .init())
        )
        await server.setHandler(for: CallTool.self) { _, _ in
            let context = try #require(Server.currentHandlerContext)
            await captured.set(context)
            return .init(content: [.text(text: "stateless-done")])
        }

        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let response = await transport.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Accept": "application/json, text/event-stream",
                    "MCP-Protocol-Version": Version.v2026_07_28,
                    "Mcp-Method": CallTool.name,
                    "Mcp-Name": "probe",
                    "X-Caller": "stateless",
                ],
                body: makeCallToolJSON(id: "st1", progressToken: "tok-st", stateless: true)
            )
        )
        let bodyData: Data
        switch response {
        case .data(let data, _, _):
            bodyData = data
        case .stream(let stream, _):
            bodyData = try await collectStreamData(stream)
        default:
            Issue.record("Unexpected HTTP response: \(response)")
            return
        }
        let bodyText = String(decoding: bodyData, as: UTF8.self)
        #expect(bodyText.contains(#""id":"st1""#))
        #expect(bodyText.contains("stateless-done"))

        let context = await captured.get()
        #expect(context.httpRequest?.value(forHeader: "X-Caller") == "stateless")
        #expect(context.isStateless)
        await expectAllOperationsThrow(.requestFinished, on: context)
    }

    @Test("A Task.detached outliving the handler gets requestFinished while data stays readable")
    @available(*, deprecated)
    func detachedTaskOutlivingHandler() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let releaseDetached = TestGate()
        let detachedOutcome = CapturedValue<Bool>()

        let server = Server(
            name: "detached-server",
            version: "1.0",
            capabilities: .init(logging: .init(), resources: .init(listChanged: true), tools: .init())
        )
        await server.setHandler(for: CallTool.self) { _, _ in
            let context = try #require(Server.currentHandlerContext)
            Task.detached {
                await releaseDetached.wait()
                let dataOK =
                    context.requestID != .string("")
                    && context.method == CallTool.name
                    && context.meta?.progressToken == .string("det-tok")
                    && context.protocolVersion == Version.v2025_11_25
                    && context.clientInfo?.name == "detached-client"
                await expectAllOperationsThrow(.requestFinished, on: context)
                await detachedOutcome.set(dataOK)
            }
            return .init(content: [.text(text: "returned")])
        }

        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }

        let client = Client(
            name: "detached-client",
            version: "1.0",
            capabilities: .init(sampling: .init(), elicitation: .init(form: .init(), url: .init())),
            configuration: .handshake
        )
        _ = try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect() } }

        let result = try await client.send(
            CallTool.request(.init(name: "spawn"), meta: Metadata(progressToken: .string("det-tok")))
        ).value
        #expect(result.content == [.text(text: "returned")])

        await releaseDetached.open()
        #expect(await detachedOutcome.get() == true)
    }

    @Test("After notifications/cancelled, handler and detached task operations throw CancellationError and no response is sent")
    @available(*, deprecated)
    func cancelledRequestThrowsCancellationError() async throws {
        let (peerTransport, serverTransport) = InMemoryTransport.makePair()
        let handlerStarted = TestGate()
        let handlerChecked = TestGate()
        let detachedChecked = TestGate()

        let server = Server(
            name: "cancel-server",
            version: "1.0",
            capabilities: .init(logging: .init(), resources: .init(listChanged: true), tools: .init())
        )
        await server.setHandler(for: CallTool.self) { _, _ in
            let context = try #require(Server.currentHandlerContext)
            let cancelledGate = TestGate()

            Task.detached {
                await cancelledGate.wait()
                await expectAllOperationsThrowCancellation(on: context)
                await detachedChecked.open()
            }

            await handlerStarted.open()
            do {
                try await Task.sleep(for: .seconds(60))
            } catch is CancellationError {
                await expectAllOperationsThrowCancellation(on: context)
                await handlerChecked.open()
                await cancelledGate.open()
                throw CancellationError()
            }
            return .init(content: [.text(text: "unreachable")])
        }

        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }
        try await peerTransport.connect()
        defer { Task { await peerTransport.disconnect() } }

        var incoming = (await peerTransport.receive()).makeAsyncIterator()

        try await peerTransport.send(makeHandshakeInitializeJSON(id: "init"))
        _ = try await nextJSON(from: &incoming)
        try await peerTransport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))

        try await peerTransport.send(makeCallToolJSON(id: "cancel-me", progressToken: "tok-cancel"))
        await handlerStarted.wait()

        try await peerTransport.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"cancel-me"}}"#.utf8)
        )

        await handlerChecked.wait()
        await detachedChecked.wait()

        // No response may be sent for cancel-me; the next message must be our ping response.
        try await peerTransport.send(Data(#"{"jsonrpc":"2.0","id":"after-cancel","method":"ping"}"#.utf8))
        let next = try await nextJSON(from: &incoming)
        #expect(next["id"] == .string("after-cancel"))
        #expect(next["result"] != nil)
    }

    @Test("Ordering race: child task calling notify in a loop never produces a notification after the response")
    func orderingRaceNotificationsPrecedeResponse() async throws {
        let (peerTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(
            name: "race-server",
            version: "1.0",
            capabilities: .init(tools: .init())
        )
        await server.setHandler(for: CallTool.self) { _, _ in
            let context = try #require(Server.currentHandlerContext)
            let started = TestGate()
            let spammer = Task.detached {
                await started.open()
                var count = 0
                while count < 200 {
                    count += 1
                    do {
                        try await context.reportProgress(Double(count), total: 200)
                    } catch {
                        break
                    }
                }
            }
            await started.wait()
            // Return immediately while the detached task is actively sending progress notifications.
            _ = spammer
            return .init(content: [.text(text: "done")])
        }

        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }
        try await peerTransport.connect()
        defer { Task { await peerTransport.disconnect() } }

        var incoming = (await peerTransport.receive()).makeAsyncIterator()

        try await peerTransport.send(makeHandshakeInitializeJSON(id: "init"))
        _ = try await nextJSON(from: &incoming)
        try await peerTransport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))

        for iteration in 0..<100 {
            let reqID = "race-\(iteration)"
            let token = "tok-\(iteration)"
            try await peerTransport.send(makeCallToolJSON(id: reqID, progressToken: token))

            // Read every frame until we see the response for reqID.
            var sawResponse = false
            while !sawResponse {
                let message = try await nextJSON(from: &incoming)
                if message["id"] == .string(reqID) {
                    sawResponse = true
                } else {
                    // Must be a progress notification for this iteration's token.
                    #expect(message["method"] == .string(ProgressNotification.name))
                    #expect(message["params"]?.objectValue?["progressToken"]?.stringValue == token)
                }
            }

            // Send a barrier ping; no progress notification for `token` may arrive before the ping response.
            let barrierID = "barrier-\(iteration)"
            try await peerTransport.send(Data(#"{"jsonrpc":"2.0","id":"\#(barrierID)","method":"ping"}"#.utf8))
            let barrier = try await nextJSON(from: &incoming)
            #expect(barrier["id"] == .string(barrierID))
        }
    }

    @Test("runAsTask at 2025-11-25: task keeps reporting progress until terminal status, handlerContext stops after CreateTaskResult")
    func runAsTaskProgressLifetime() async throws {
        let (peerTransport, serverTransport) = InMemoryTransport.makePair()
        let manager = TaskManager()
        let server = Server(
            name: "task-progress-server",
            version: "1.0",
            capabilities: .init(tools: .init())
        )
        await server.serveTasks(with: manager)

        let allowTaskWork = TestGate()
        let taskContextCapture = CapturedValue<TaskContext>()
        let handlerContextFinishedInTask = CapturedValue<Bool>()

        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [
                Tool(
                    name: "work",
                    description: "Task work",
                    inputSchema: ["type": "object"],
                    execution: .init(taskSupport: .optional)
                ),
                Tool(
                    name: "cancelable",
                    description: "Cancelable task work",
                    inputSchema: ["type": "object"],
                    execution: .init(taskSupport: .optional)
                ),
            ])
        }

        await server.setHandler(for: CallTool.self) { params, _ in
            let context = try #require(Server.currentHandlerContext)
            switch params.name {
            case "work":
                return try await context.runAsTask { task in
                    await taskContextCapture.set(task)
                    await allowTaskWork.wait()
                    // Handler already returned CreateTaskResult: handlerContext.reportProgress must throw requestFinished.
                    var handlerStopped = false
                    do {
                        try await task.handlerContext.reportProgress(1, total: 2)
                    } catch MCPError.requestFinished {
                        handlerStopped = true
                    }
                    await handlerContextFinishedInTask.set(handlerStopped)
                    // Task's own progress still works while the task is running.
                    try await task.reportProgress(1, total: 2, message: "running")
                    return .init(content: [.text(text: "completed")])
                }
            case "cancelable":
                return try await context.runAsTask { task in
                    await taskContextCapture.set(task)
                    try await task.waitUntilFinished()
                }
            default:
                throw MCPError.invalidParams("Unknown tool")
            }
        }

        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }
        try await peerTransport.connect()
        defer { Task { await peerTransport.disconnect() } }

        var incoming = (await peerTransport.receive()).makeAsyncIterator()

        // Initialize with 2025-11-25 task capability
        let initBody = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": "init",
            "method": "initialize",
            "params": [
                "protocolVersion": Version.v2025_11_25,
                "capabilities": [
                    "tasks": [
                        "requests": ["tools": ["call": [:] as [String: Any]]]
                    ]
                ],
                "clientInfo": ["name": "task-client", "version": "1.0"],
            ] as [String: Any],
        ] as [String: Any])
        try await peerTransport.send(initBody)
        _ = try await nextJSON(from: &incoming)
        try await peerTransport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))

        // 1. Complete a task normally
        let call1 = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": "t1",
            "method": "tools/call",
            "params": [
                "name": "work",
                "task": [:] as [String: Any],
                "_meta": ["progressToken": "task-tok-1"],
            ] as [String: Any],
        ] as [String: Any])
        try await peerTransport.send(call1)
        let createReply = try await nextJSON(from: &incoming)
        #expect(createReply["id"] == .string("t1"))
        let taskID = try #require(
            createReply["result"]?.objectValue?["task"]?.objectValue?["taskId"]?.stringValue)

        // Let the task run now that CreateTaskResult has been sent and the handler has returned.
        await allowTaskWork.open()
        #expect(await handlerContextFinishedInTask.get() == true)

        // Expect the progress notification from the running task.
        var sawProgress = false
        while !sawProgress {
            let msg = try await nextJSON(from: &incoming)
            if msg["method"] == .string(ProgressNotification.name) {
                #expect(msg["params"]?.objectValue?["progressToken"]?.stringValue == "task-tok-1")
                #expect(msg["params"]?.objectValue?["message"]?.stringValue == "running")
                sawProgress = true
            }
        }

        // Wait for task to reach terminal status.
        #expect(await eventually {
            (try? await manager.record(id: taskID))?.status == .completed
        })

        let completedTaskContext = await taskContextCapture.get()
        await #expect(throws: MCPError.requestFinished) {
            try await completedTaskContext.reportProgress(2, total: 2, message: "after-complete")
        }

        // 2. Cancel a task and assert reportProgress throws requestFinished afterwards.
        let cancelledTaskCapture = CapturedValue<TaskContext>()
        await server.setHandler(for: CallTool.self) { _, _ in
            let context = try #require(Server.currentHandlerContext)
            return try await context.runAsTask { task in
                await cancelledTaskCapture.set(task)
                try await task.waitUntilFinished()
            }
        }
        let call2 = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": "t2",
            "method": "tools/call",
            "params": [
                "name": "cancelable",
                "task": [:] as [String: Any],
                "_meta": ["progressToken": "task-tok-2"],
            ] as [String: Any],
        ] as [String: Any])
        try await peerTransport.send(call2)

        var taskID2: String?
        while taskID2 == nil {
            let msg = try await nextJSON(from: &incoming)
            if msg["id"] == .string("t2") {
                taskID2 = msg["result"]?.objectValue?["task"]?.objectValue?["taskId"]?.stringValue
            }
        }
        let cancelledTask = await cancelledTaskCapture.get()
        _ = try await manager.cancel(id: try #require(taskID2))

        await #expect(throws: MCPError.requestFinished) {
            try await cancelledTask.reportProgress(1, total: 2, message: "after-cancel")
        }
    }

    @Test("TaskContext.requestElicitation URL overload sends url elicitation")
    func taskContextURLElicitation() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let manager = TaskManager()
        let server = Server(
            name: "task-url-elicit",
            version: "1.0",
            capabilities: .init(tools: .init())
        )
        await server.serveTasks(with: manager)
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [
                Tool(
                    name: "auth",
                    description: "Needs URL auth",
                    inputSchema: ["type": "object"],
                    execution: .init(taskSupport: .optional)
                )
            ])
        }
        await server.setHandler(for: CallTool.self) { _, _ in
            let context = try #require(Server.currentHandlerContext)
            return try await context.runAsTask { task in
                let result = try await task.requestElicitation(
                    message: "Authorize",
                    url: URL(string: "https://example.com/oauth")!,
                    elicitationID: "elicit-task-url"
                )
                return .init(content: [.text(text: result.action.rawValue)])
            }
        }

        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }

        let receivedURL = CapturedValue<String>()
        let client = Client(
            name: "url-client",
            version: "1.0",
            capabilities: .init(elicitation: .init(form: .init(), url: .init())),
            configuration: .handshake
        )
        await client.withElicitationHandler { params in
            if case .url(let urlParams) = params {
                await receivedURL.set(urlParams.url)
            }
            return .init(action: .accept)
        }
        _ = try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect() } }

        let result = try await client.callTool(name: "auth")
        #expect(result.content == [.text(text: "accept")])
        #expect(await receivedURL.get() == "https://example.com/oauth")
    }

    @Test("setHandler replaces defaults before and after start, and defaults do not overwrite app handlers")
    func setHandlerReplacesDefaults() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(
            name: "override-server",
            version: "1.0",
            capabilities: .init(tools: .init())
        )
        let customInitCalled = Flag()
        let customPingCount = Counter()
        let customGetTaskCalled = Flag()

        // App handler registered before start is NOT replaced by start's defaults.
        await server.setHandler(for: Initialize.self) { params, context in
            #expect(context.method == Initialize.name)
            await customInitCalled.set()
            return Initialize.Result(
                protocolVersion: params.protocolVersion,
                capabilities: .init(tools: .init()),
                serverInfo: .init(name: "custom-init", version: "9.9")
            )
        }
        await server.setHandler(for: GetTask.self) { params, _ in
            await customGetTaskCalled.set()
            return TaskSnapshot(
                taskID: params.taskID,
                status: .completed,
                createdAt: "2026-01-01T00:00:00Z",
                lastUpdatedAt: "2026-01-01T00:00:00Z"
            )
        }
        // serveTasks installs defaults only where no app handler exists.
        await server.serveTasks()

        #expect(await !server.isRunning)
        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }
        #expect(await server.isRunning)

        // App handler registered AFTER start replaces start's default Ping handler.
        await server.setHandler(for: Ping.self) { _, context in
            #expect(context.method == Ping.name)
            await customPingCount.increment()
            return Empty()
        }

        let client = Client(name: "client", version: "1.0", configuration: .handshake)
        let initResult = try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect() } }

        #expect(await customInitCalled.isSet)
        #expect(initResult.serverInfo?.name == "custom-init")

        try await client.ping()
        #expect(await customPingCount.value == 1)

        let task = try await client.send(GetTask.request(.init(taskID: "custom-1"))).value
        #expect(await customGetTaskCalled.isSet)
        #expect(task.taskID == "custom-1")

        await server.stop()
        #expect(await !server.isRunning)
    }

    @Test("addNotificationHandler runs handlers in order and remove() unregisters idempotently")
    func addNotificationHandlerOrderAndRemoval() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(name: "notif-server", version: "1.0")

        let log = Mutex<[String]>([])
        let first = await server.addNotificationHandler(for: RootsListChangedNotification.self) { _ in
            log.withLock { $0.append("first") }
        }
        let second = await server.addNotificationHandler(for: RootsListChangedNotification.self) { _ in
            log.withLock { $0.append("second") }
        }

        try await server.start(transport: serverTransport)
        defer { Task { await server.stop() } }

        let client = Client(name: "notif-client", version: "1.0", configuration: .handshake)
        _ = try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect() } }

        try await client.notify(RootsListChangedNotification.message())
        #expect(await eventually { log.withLock { $0 } == ["first", "second"] })

        // Remove first; calling remove() twice is a no-op.
        await first.remove()
        await first.remove()

        try await client.notify(RootsListChangedNotification.message())
        #expect(await eventually { log.withLock { $0 } == ["first", "second", "second"] })

        // Remove second; further notifications invoke neither.
        await second.remove()
        try await client.notify(RootsListChangedNotification.message())
        try await client.ping()
        #expect(log.withLock { $0 } == ["first", "second", "second"])
    }
}
