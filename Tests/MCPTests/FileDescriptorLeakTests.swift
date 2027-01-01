import Foundation
import Synchronization
import Testing

@testable import MCP

#if HTTPClient && canImport(FoundationNetworking)
    import FoundationNetworking
#endif

#if canImport(Darwin)
    import Darwin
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

#if canImport(Network)
    import Dispatch
    import Network
#endif

/// Fast, CI-safe socket and transport teardown regression checks for transport and OAuth lifecycles.
///
/// Instead of counting process-wide file descriptors (which can fluctuate when other Swift
/// Testing suites run concurrently in the same process), each network test binds a dedicated
/// ephemeral loopback port and inspects only descriptors matching that port while the test
/// server still owns it: `getpeername` counts client sockets (asserted to return to `0`),
/// and `getsockname` counts accepted server sockets while the `NWListener` still owns its
/// port. For `StdioTransport` (which never closes caller-owned descriptors), the test
/// verifies that every transport instance is deallocated after `disconnect()` while the
/// pipe descriptors are still open.
@Suite("File Descriptor Leak Regression Tests", .serialized, .timeLimit(.minutes(2)))
struct FileDescriptorLeakTests {
    private struct WeakBox<T: AnyObject & Sendable>: Sendable {
        private(set) weak var object: T?
        init(_ object: T) { self.object = object }
    }

    private final class InvalidationFlag: Sendable {
        private let flag = Atomic<Bool>(false)
        var isSet: Bool { flag.load(ordering: .acquiring) }
        func set() { flag.store(true, ordering: .releasing) }
    }

    #if HTTPClient
    /// Observes `URLSession` invalidation without creating a retain cycle; also lets
    /// `WeakBox` verify that both the session and any Darwin `ForwardingSessionDelegate`
    /// wrapping it have been released.
    private final class SessionInvalidationObserver: NSObject, URLSessionDelegate, @unchecked Sendable {
        // Stored state is a Sendable atomic flag; NSObject does not conform to Sendable on Linux.
        let invalidated: InvalidationFlag

        init(invalidated: InvalidationFlag) {
            self.invalidated = invalidated
        }

        func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
            invalidated.set()
        }
    }
    #endif

    private static func extractJSONID(from data: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let id = obj["id"]
        else { return "1" }
        if let n = id as? Int { return "\(n)" }
        if let s = id as? String { return "\"\(s)\"" }
        return "1"
    }

    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        private static func openFileDescriptors() -> [Int32] {
            #if canImport(Darwin)
                let path = "/dev/fd"
            #else
                let path = "/proc/self/fd"
            #endif
            if let entries = try? FileManager.default.contentsOfDirectory(atPath: path) {
                return entries.compactMap { Int32($0) }
            }
            var limit = rlimit()
            #if canImport(Glibc)
                let nofile = Int32(RLIMIT_NOFILE.rawValue)
            #else
                let nofile = RLIMIT_NOFILE
            #endif
            let maxFD: Int32 =
                if getrlimit(nofile, &limit) == 0 {
                    Int32(min(UInt64(limit.rlim_cur), 65536))
                } else {
                    4096
                }
            var result: [Int32] = []
            for fd in 0..<maxFD {
                if fcntl(fd, F_GETFD) != -1 || errno != EBADF {
                    result.append(fd)
                }
            }
            return result
        }

        private static func addressMatchesLoopbackPort(_ storage: sockaddr_storage, port: UInt16) -> Bool {
            let family = Int32(storage.ss_family)
            if family == AF_INET {
                return withUnsafePointer(to: storage) { ptr in
                    ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                        let addr = sin.pointee
                        return UInt16(bigEndian: addr.sin_port) == port
                            && UInt32(bigEndian: addr.sin_addr.s_addr) == 0x7F00_0001
                    }
                }
            } else if family == AF_INET6 {
                return withUnsafePointer(to: storage) { ptr in
                    ptr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                        let addr = sin6.pointee
                        guard UInt16(bigEndian: addr.sin6_port) == port else { return false }
                        return withUnsafeBytes(of: addr.sin6_addr) { raw in
                            guard raw.count == 16 else { return false }
                            let isV6Loopback =
                                raw[0..<15].allSatisfy { $0 == 0 } && raw[15] == 1
                            let isMappedV4Loopback =
                                raw[0..<10].allSatisfy { $0 == 0 }
                                && raw[10] == 0xFF && raw[11] == 0xFF
                                && raw[12] == 127 && raw[13] == 0 && raw[14] == 0 && raw[15] == 1
                            return isV6Loopback || isMappedV4Loopback
                        }
                    }
                }
            }
            return false
        }

        private static func peerMatchesLoopbackPort(_ fd: Int32, port: UInt16) -> Bool {
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let rc = withUnsafeMutablePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    getpeername(fd, sockaddrPtr, &length)
                }
            }
            return rc == 0 && addressMatchesLoopbackPort(storage, port: port)
        }

        private static func localMatchesLoopbackPort(_ fd: Int32, port: UInt16) -> Bool {
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let rc = withUnsafeMutablePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    getsockname(fd, sockaddrPtr, &length)
                }
            }
            return rc == 0 && addressMatchesLoopbackPort(storage, port: port)
        }

        /// Counts open descriptors in this process whose remote peer is loopback `port`
        /// (client sockets connected to a test server listening on `port`).
        private static func openClientSockets(toPort port: Int) -> Int {
            guard let target = UInt16(exactly: port) else { return 0 }
            var count = 0
            for fd in openFileDescriptors() {
                if peerMatchesLoopbackPort(fd, port: target) {
                    count += 1
                }
            }
            return count
        }

        /// Counts open descriptors in this process whose local endpoint is loopback `port`
        /// (the listening socket plus any accepted server sockets while the listener owns `port`).
        private static func openLocalSockets(onPort port: Int) -> Int {
            guard let target = UInt16(exactly: port) else { return 0 }
            var count = 0
            for fd in openFileDescriptors() {
                if localMatchesLoopbackPort(fd, port: target) {
                    count += 1
                }
            }
            return count
        }

        private static func expectActiveClientSocket(
            toPort port: Int,
            message: String,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async {
            let observed = await eventually(within: .seconds(30)) {
                openClientSockets(toPort: port) >= 1
            }
            #expect(observed, "\(message)", sourceLocation: sourceLocation)
        }

        @discardableResult
        private static func expectClientSocketsClosed(
            toPort port: Int,
            context: String,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async -> Bool {
            let closed = await eventually(within: .seconds(30)) {
                openClientSockets(toPort: port) == 0
            }
            let remaining = openClientSockets(toPort: port)
            #expect(
                closed,
                "Expected 0 open client sockets to port \(port) \(context), found \(remaining)",
                sourceLocation: sourceLocation)
            return closed
        }

        /// Minimal POSIX HTTP/1.1 loopback server answering `2025-11-25` JSON POST requests
        /// and holding `GET /mcp` SSE streams open until the client disconnects or the server stops.
        private final class StreamingSSELoopbackServer: Sendable {
            private struct State {
                var stopped = false
                var listenerClosed = false
                var activeWorkers = 0
                var activeConnections: Set<Int32> = []
            }

            let port: Int
            var baseURL: String { "http://127.0.0.1:\(port)" }

            private let listener: Int32
            private let state = Mutex(State())
            private let getStreamsOpened = Atomic<Int>(0)
            private let sessionCounter = Atomic<Int>(0)

            var openedGETStreamCount: Int {
                getStreamsOpened.load(ordering: .relaxed)
            }

            private var isFullyClosed: Bool {
                state.withLock { $0.listenerClosed && $0.activeWorkers == 0 && $0.activeConnections.isEmpty }
            }

            init() throws {
                let (sock, assignedPort) = try LoopbackTCP.bindListener()
                self.listener = sock
                self.port = assignedPort
                let thread = Thread { [self] in acceptLoop() }
                thread.start()
            }

            func stop() {
                let shouldWake = state.withLock { s -> Bool in
                    let wasStopped = s.stopped
                    s.stopped = true
                    for fd in s.activeConnections {
                        _ = shutdown(fd, Int32(SHUT_RDWR))
                    }
                    return !wasStopped && !s.listenerClosed
                }
                if shouldWake {
                    LoopbackTCP.wakeListener(onPort: port)
                }
            }

            @discardableResult
            func stopAndWait(timeout: Duration = .seconds(30)) async -> Bool {
                stop()
                return await eventually(within: timeout) { self.isFullyClosed }
            }

            private func acceptLoop() {
                defer {
                    _ = close(listener)
                    state.withLock { $0.listenerClosed = true }
                }
                while true {
                    let fd = LoopbackTCP.acceptConnection(on: listener)
                    guard fd >= 0 else { return }
                    let admitted = state.withLock { s -> Bool in
                        guard !s.stopped else { return false }
                        s.activeConnections.insert(fd)
                        s.activeWorkers += 1
                        return true
                    }
                    guard admitted else {
                        _ = close(fd)
                        return
                    }
                    let worker = Thread { [self] in
                        defer {
                            state.withLock { _ = $0.activeConnections.remove(fd) }
                            _ = close(fd)
                            state.withLock { $0.activeWorkers -= 1 }
                        }
                        handleConnection(fd)
                    }
                    worker.start()
                }
            }

            private func handleConnection(_ fd: Int32) {
                guard let request = LoopbackHTTPServer.readRequest(from: fd) else { return }

                if request.method == "GET" {
                    let head =
                        "HTTP/1.1 200 OK\r\n"
                        + "Content-Type: text/event-stream\r\n"
                        + "Cache-Control: no-cache\r\n"
                        + "Connection: close\r\n\r\n"
                        + ": open\n\n"
                    LoopbackTCP.writeAll(Data(head.utf8), to: fd)
                    _ = getStreamsOpened.wrappingAdd(1, ordering: .relaxed)
                    // Hold the SSE stream open until the client closes or stop() shuts down `fd`.
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    while LoopbackTCP.readOnce(fd, into: &buffer, count: buffer.count) > 0 {}
                    return
                }

                if request.method == "DELETE" {
                    let head = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    LoopbackTCP.writeAll(Data(head.utf8), to: fd)
                    return
                }

                let bodyStr = String(decoding: request.body, as: UTF8.self)
                let id = FileDescriptorLeakTests.extractJSONID(from: request.body)

                if bodyStr.contains("\"notifications/initialized\"") {
                    let head = "HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    LoopbackTCP.writeAll(Data(head.utf8), to: fd)
                    return
                }

                let responseBody: Data
                var extraHeaders = ""
                if bodyStr.contains("\"initialize\"") {
                    let sid = "fd-sess-\(sessionCounter.wrappingAdd(1, ordering: .relaxed).newValue)"
                    responseBody = Data(
                        """
                        {"jsonrpc":"2.0","id":\(id),"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"fd-sse","version":"1.0"}}}
                        """.utf8)
                    extraHeaders = "Mcp-Session-Id: \(sid)\r\nMCP-Protocol-Version: 2025-11-25\r\n"
                } else {
                    responseBody = Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{}}".utf8)
                    extraHeaders = "MCP-Protocol-Version: 2025-11-25\r\n"
                }

                let head =
                    "HTTP/1.1 200 OK\r\n"
                    + "Content-Type: application/json\r\n"
                    + extraHeaders
                    + "Content-Length: \(responseBody.count)\r\n"
                    + "Connection: close\r\n\r\n"
                LoopbackTCP.writeAll(Data(head.utf8) + responseBody, to: fd)
            }
        }

        /// Accepts loopback TCP connections and holds them open without writing bytes so a
        /// TLS `NWConnection` reliably completes the TCP handshake (allocating a real OS socket)
        /// and stalls in TLS negotiation for deterministic mid-dial cancellation testing.
        private final class StalledTCPAcceptor: Sendable {
            private struct State {
                var stopped = false
                var closed = false
                var accepted: [Int32] = []
            }

            let port: Int
            private let listener: Int32
            private let state = Mutex(State())

            var acceptedCount: Int {
                state.withLock { $0.accepted.count }
            }

            private var isFullyClosed: Bool {
                state.withLock { $0.closed }
            }

            init() throws {
                let (sock, assignedPort) = try LoopbackTCP.bindListener()
                self.listener = sock
                self.port = assignedPort
                let thread = Thread { [self] in acceptLoop() }
                thread.start()
            }

            @discardableResult
            func stopAndWait(timeout: Duration = .seconds(30)) async -> Bool {
                let shouldWake = state.withLock { s -> Bool in
                    let wasStopped = s.stopped
                    s.stopped = true
                    for fd in s.accepted {
                        _ = shutdown(fd, Int32(SHUT_RDWR))
                    }
                    return !wasStopped && !s.closed
                }
                if shouldWake {
                    LoopbackTCP.wakeListener(onPort: port)
                }
                return await eventually(within: timeout) { self.isFullyClosed }
            }

            private func acceptLoop() {
                defer {
                    _ = close(listener)
                    let fds = state.withLock { s -> [Int32] in
                        let fds = s.accepted
                        s.accepted.removeAll()
                        return fds
                    }
                    for fd in fds { _ = close(fd) }
                    state.withLock { $0.closed = true }
                }
                while true {
                    let fd = LoopbackTCP.acceptConnection(on: listener)
                    guard fd >= 0 else { return }
                    let kept = state.withLock { s -> Bool in
                        guard !s.stopped else { return false }
                        s.accepted.append(fd)
                        return true
                    }
                    if !kept {
                        _ = close(fd)
                        return
                    }
                }
            }
        }

        @Test("StdioTransport releases all transport instances across 80 connect/send/disconnect cycles")
        func stdioPipeCyclesReleaseTransports() async throws {
            func oneCycle() async throws {
                let pipeA = try CloseOnExec.makePipe()
                let pipeB = try CloseOnExec.makePipe()
                var pipesClosed = (false, false, false, false)
                defer {
                    if !pipesClosed.0 { try? pipeA.readEnd.close() }
                    if !pipesClosed.1 { try? pipeA.writeEnd.close() }
                    if !pipesClosed.2 { try? pipeB.readEnd.close() }
                    if !pipesClosed.3 { try? pipeB.writeEnd.close() }
                }

                let weakSender: WeakBox<StdioTransport>
                let weakReceiver: WeakBox<StdioTransport>
                do {
                    let sender = StdioTransport(input: pipeB.readEnd, output: pipeA.writeEnd)
                    let receiver = StdioTransport(input: pipeA.readEnd, output: pipeB.writeEnd)
                    weakSender = WeakBox(sender)
                    weakReceiver = WeakBox(receiver)
                    do {
                        try await sender.connect()
                        try await receiver.connect()
                        let stream = await receiver.receive()
                        var iter = stream.makeAsyncIterator()
                        for i in 0..<3 {
                            let frame = Data(#"{"jsonrpc":"2.0","id":\#(i),"method":"ping"}"#.utf8)
                            try await sender.send(frame)
                            let received = try await iter.next()
                            #expect(received == frame)
                        }
                    } catch {
                        await sender.disconnect()
                        await receiver.disconnect()
                        throw error
                    }
                    await sender.disconnect()
                    await receiver.disconnect()
                }

                // Verify both transports deallocate while all four pipe ends are still open,
                // so EOF from closing the pipes cannot mask a readTask disconnect() left running.
                let released = await eventually(within: .seconds(30)) {
                    weakSender.object == nil && weakReceiver.object == nil
                }
                try #require(
                    released,
                    "Expected StdioTransport instances to deallocate after disconnect() while pipes are still open")

                // Close with `try` so accidental closure of caller-owned FDs fails with EBADF.
                pipesClosed.0 = true
                try pipeA.readEnd.close()
                pipesClosed.1 = true
                try pipeA.writeEnd.close()
                pipesClosed.2 = true
                try pipeB.readEnd.close()
                pipesClosed.3 = true
                try pipeB.writeEnd.close()
            }

            for _ in 0..<80 {
                try await oneCycle()
            }
        }

        #if HTTPClient
        @Test("HTTPClientTransport closes all sockets across 50 clean disconnect and 50 drop cycles with open GET SSE streams")
        func httpClientCyclesDoNotLeakSockets() async throws {
            let server = try StreamingSSELoopbackServer()
            let endpoint = try #require(URL(string: "\(server.baseURL)/mcp"))

            func oneCleanSSECycle(verifyActiveSocket: Bool = false) async throws -> HTTPClientTransport {
                let beforeGET = server.openedGETStreamCount
                let transport = HTTPClientTransport(
                    endpoint: endpoint,
                    configuration: HTTPClientTransport.defaultConfiguration,
                    opensStandaloneStream: true)
                let client = Client(
                    info: .init(name: "fd-test", version: "1.0"),
                    configuration: .strictHandshake)
                do {
                    _ = try await client.connect(transport: transport)
                    let streamOpened = await eventually(within: .seconds(30)) {
                        server.openedGETStreamCount > beforeGET
                    }
                    try #require(streamOpened, "Expected HTTPClientTransport to open standalone GET SSE stream")
                    if verifyActiveSocket {
                        await Self.expectActiveClientSocket(
                            toPort: server.port,
                            message: "Expected port-scoped socket counter to observe active SSE client socket")
                    }
                    try await client.ping()
                } catch {
                    await client.disconnect()
                    throw error
                }
                await client.disconnect()
                return transport
            }

            func oneDropSSECycle() async throws -> WeakBox<HTTPClientTransport> {
                let beforeGET = server.openedGETStreamCount
                let transport = HTTPClientTransport(
                    endpoint: endpoint,
                    configuration: HTTPClientTransport.defaultConfiguration,
                    opensStandaloneStream: true,
                    protocolVersion: Version.latestHandshake)
                let weakRef = WeakBox(transport)
                try await transport.connect()
                try await transport.send(
                    Data(
                        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"fd-drop","version":"1.0"}}}"#
                            .utf8))
                try await transport.send(
                    Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                let streamOpened = await eventually(within: .seconds(30)) {
                    server.openedGETStreamCount > beforeGET
                }
                try #require(streamOpened, "Expected dropped HTTPClientTransport to have an open GET SSE stream")
                return weakRef
            }

            do {
                let streamsBeforeMeasured = server.openedGETStreamCount
                var cleanTransports: [HTTPClientTransport] = []
                cleanTransports.reserveCapacity(50)
                for i in 0..<50 {
                    cleanTransports.append(try await oneCleanSSECycle(verifyActiveSocket: i == 0))
                }

                // Keep all 50 clean transports alive across the socket check so teardown is
                // verified against `disconnect()` itself rather than `HTTPClientTransport.deinit`.
                await Self.expectClientSocketsClosed(
                    toPort: server.port,
                    context: "after 50 clean SSE disconnect cycles (before transport deinit)")
                cleanTransports.removeAll()

                var dropped: [WeakBox<HTTPClientTransport>] = []
                dropped.reserveCapacity(50)
                for _ in 0..<50 {
                    dropped.append(try await oneDropSSECycle())
                }

                #expect(
                    server.openedGETStreamCount - streamsBeforeMeasured >= 100,
                    "Expected at least 100 GET SSE streams across 50 clean + 50 drop cycles")

                let droppedSnapshot = dropped
                let allReleased = await eventually(within: .seconds(30)) {
                    droppedSnapshot.allSatisfy { $0.object == nil }
                }
                #expect(allReleased, "Dropped HTTPClientTransport instances were not deallocated cleanly")

                await Self.expectClientSocketsClosed(
                    toPort: server.port,
                    context: "after 50 clean + 50 drop SSE cycles")
            } catch {
                await server.stopAndWait()
                throw error
            }

            let stopped = await server.stopAndWait()
            #expect(stopped, "StreamingSSELoopbackServer did not finish closing within timeout")
        }

        @Test("OAuthAuthorizer closes all keep-alive sockets across 50 discovery, token, and 401 retry cycles")
        func oauthTokenCyclesDoNotLeakSockets() async throws {
            let server = try LoopbackHTTPServer(keepAlive: true)
            let tokenCounter = Atomic<Int>(0)
            let validToken = Mutex<String>("")
            let baseURL = server.baseURL

            server.respond = { request in
                switch request.path {
                case "/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/mcp":
                    let body = Data(
                        """
                        {"resource":"\(baseURL)/mcp","authorization_servers":["\(baseURL)"],"scopes_supported":["mcp:tools"]}
                        """.utf8)
                    return (200, ["Content-Type": "application/json"], body)

                case "/.well-known/oauth-authorization-server":
                    let body = Data(
                        """
                        {"issuer":"\(baseURL)","token_endpoint":"\(baseURL)/token","token_endpoint_auth_methods_supported":["client_secret_basic"]}
                        """.utf8)
                    return (200, ["Content-Type": "application/json"], body)

                case "/token":
                    let n = tokenCounter.wrappingAdd(1, ordering: .relaxed).newValue
                    let tok = "fd-tok-\(n)"
                    validToken.withLock { $0 = tok }
                    let body = Data(
                        """
                        {"access_token":"\(tok)","token_type":"Bearer","expires_in":3600}
                        """.utf8)
                    return (200, ["Content-Type": "application/json"], body)

                default:
                    let expected = validToken.withLock { $0 }
                    if expected.isEmpty || request.headers["authorization"] != "Bearer \(expected)" {
                        return (
                            401,
                            [
                                "WWW-Authenticate":
                                    "Bearer resource_metadata=\"\(baseURL)/.well-known/oauth-protected-resource/mcp\""
                            ],
                            Data()
                        )
                    }
                    let id = Self.extractJSONID(from: request.body)
                    let reply = Data(
                        """
                        {"jsonrpc":"2.0","id":\(id),"result":{"resultType":"immediate","supportedVersions":["2026-07-28"],"capabilities":{"tools":{}},"serverInfo":{"name":"oauth-fd","version":"1.0"}}}
                        """.utf8)
                    return (200, ["Content-Type": "application/json", "MCP-Protocol-Version": "2026-07-28"], reply)
                }
            }

            let endpoint = try #require(URL(string: "\(baseURL)/mcp"))

            typealias ObservedSession = (flag: InvalidationFlag, weakObserver: WeakBox<SessionInvalidationObserver>)

            func oneOAuthCycle(
                index: Int,
                verifyKeepAliveSocket: Bool = false
            ) async throws -> (transport: HTTPClientTransport, observed: ObservedSession?) {
                validToken.withLock { $0 = "" }
                var oauthCfg = OAuthConfiguration.clientCredentials(
                    authentication: .clientSecretBasic(clientID: "fd-client", clientSecret: "fd-secret"))
                oauthCfg.allowLoopbackHTTPAuthorizationServerEndpoints = true
                let authorizer = OAuthAuthorizer(configuration: oauthCfg)
                let urlCfg = HTTPClientTransport.defaultConfiguration
                let transport: HTTPClientTransport
                let observedInvalidation: ObservedSession?
                if index.isMultiple(of: 2) {
                    // Pass an unstripped session with an invalidation delegate directly via the
                    // internal initializer so URLSession.withSeparatedCredentials(for:_:) (in
                    // HTTPRedirects.swift) allocates and invalidates its temporary
                    // ForwardingSessionDelegate and fetchSession on Darwin. `didBecomeInvalidWithError`
                    // proves the outer session invalidated (ForwardingSessionDelegate does not forward
                    // it), and `weakObserver` release proves both the outer session and every temporary
                    // ForwardingSessionDelegate (which retains its target strongly) were released.
                    urlCfg.httpAdditionalHeaders = ["Cookie": "fdtest=1"]
                    let flag = InvalidationFlag()
                    let observer = SessionInvalidationObserver(invalidated: flag)
                    observedInvalidation = (flag, WeakBox(observer))
                    transport = HTTPClientTransport(
                        endpoint: endpoint,
                        session: URLSession(configuration: urlCfg, delegate: observer, delegateQueue: nil),
                        opensStandaloneStream: false,
                        authorizer: authorizer)
                } else {
                    observedInvalidation = nil
                    transport = HTTPClientTransport(
                        endpoint: endpoint,
                        configuration: urlCfg,
                        opensStandaloneStream: false,
                        authorizer: authorizer)
                }
                let client = Client(info: .init(name: "oauth-fd", version: "1.0"))
                do {
                    _ = try await client.connect(transport: transport)
                    if verifyKeepAliveSocket {
                        await Self.expectActiveClientSocket(
                            toPort: server.port,
                            message: "Expected keep-alive client socket to port \(server.port) to remain open before disconnect")
                    }
                    validToken.withLock { $0 = "expired-\(index)" }
                    try await client.ping()
                } catch {
                    await client.disconnect()
                    throw error
                }
                await client.disconnect()
                return (transport, observedInvalidation)
            }

            do {
                var retainedTransports: [HTTPClientTransport] = []
                retainedTransports.reserveCapacity(50)
                var observedSessions: [ObservedSession] = []
                observedSessions.reserveCapacity(25)

                for i in 0..<50 {
                    let cycle = try await oneOAuthCycle(index: i, verifyKeepAliveSocket: i == 0)
                    retainedTransports.append(cycle.transport)
                    if let observed = cycle.observed { observedSessions.append(observed) }
                }

                // Check invalidation while all 50 transports are still alive so `disconnect()`
                // itself — not `HTTPClientTransport.deinit` — must invalidate every session.
                let sessionsSnapshot = observedSessions
                let allInvalidated = await eventually(within: .seconds(30)) {
                    sessionsSnapshot.allSatisfy { $0.flag.isSet && $0.weakObserver.object == nil }
                }
                let uninvalidated = sessionsSnapshot.count { !$0.flag.isSet }
                let retained = sessionsSnapshot.count { $0.weakObserver.object != nil }
                #expect(
                    allInvalidated,
                    "Expected all 25 injected OAuth URLSessions and delegates to invalidate and release on disconnect(), uninvalidated=\(uninvalidated), retained=\(retained)")

                #if !canImport(FoundationNetworking)
                    // On Apple platforms, CFNetwork closes pooled keep-alive sockets immediately
                    // on `invalidateAndCancel()` even while the transport still holds `session`.
                    await Self.expectClientSocketsClosed(
                        toPort: server.port,
                        context: "after 50 OAuth disconnect cycles (before transport deinit)")
                    retainedTransports.removeAll()
                #else
                    // On swift-corelibs-foundation, libcurl's CURLM keep-alive cache is cleaned up
                    // in `URLSession.deinit` once the invalidated transport leaves scope.
                    retainedTransports.removeAll()
                    await Self.expectClientSocketsClosed(
                        toPort: server.port,
                        context: "after 50 OAuth cycles")
                #endif
            } catch {
                await server.stopAndWait()
                throw error
            }

            let stopped = await server.stopAndWait()
            #expect(stopped, "LoopbackHTTPServer did not finish closing within timeout")
        }
        #endif
    #endif

    #if canImport(Network)
        /// Cancellation-safe loopback TCP `NWListener` helper for real `Network.framework`
        /// socket tests with bounded, race-free connection teardown.
        private final class LoopbackNWListener: Sendable {
            private final class StartupGate: Sendable {
                private struct State {
                    var continuation: CheckedContinuation<NWEndpoint.Port, any Swift.Error>?
                    var cancelled = false
                    var finished = false
                }

                private let state = Mutex(State())

                func register(_ continuation: CheckedContinuation<NWEndpoint.Port, any Swift.Error>) -> Bool {
                    state.withLock { s in
                        if s.cancelled || Task.isCancelled {
                            s.cancelled = true
                            s.finished = true
                            return false
                        }
                        s.continuation = continuation
                        return true
                    }
                }

                func finish(_ result: Result<NWEndpoint.Port, any Swift.Error>) {
                    let continuation = state.withLock {
                        s -> CheckedContinuation<NWEndpoint.Port, any Swift.Error>? in
                        guard !s.finished else { return nil }
                        s.finished = true
                        let cont = s.continuation
                        s.continuation = nil
                        return cont
                    }
                    continuation?.resume(with: result)
                }

                func cancel() {
                    let continuation = state.withLock {
                        s -> CheckedContinuation<NWEndpoint.Port, any Swift.Error>? in
                        s.cancelled = true
                        guard !s.finished else { return nil }
                        s.finished = true
                        let cont = s.continuation
                        s.continuation = nil
                        return cont
                    }
                    continuation?.resume(throwing: CancellationError())
                }
            }

            private final class ConnectionTracker: Sendable {
                private struct State {
                    var closed = false
                    var activeCount = 0
                    var tasks: [Task<Void, Never>] = []
                }

                private let state = Mutex(State())

                var activeCount: Int {
                    state.withLock { $0.activeCount }
                }

                func admit(_ body: @escaping @Sendable () async -> Void) -> Bool {
                    state.withLock { s in
                        guard !s.closed else { return false }
                        s.activeCount += 1
                        let task = Task { [self] in
                            defer { self.state.withLock { $0.activeCount -= 1 } }
                            await body()
                        }
                        s.tasks.append(task)
                        return true
                    }
                }

                func close() {
                    state.withLock { $0.closed = true }
                }

                func takeAll() -> [Task<Void, Never>] {
                    state.withLock { s in
                        let copy = s.tasks
                        s.tasks.removeAll()
                        return copy
                    }
                }
            }

            let port: NWEndpoint.Port
            private let listener: NWListener
            private let queue: DispatchQueue
            private let tracker: ConnectionTracker

            private init(
                listener: NWListener,
                port: NWEndpoint.Port,
                queue: DispatchQueue,
                tracker: ConnectionTracker
            ) {
                self.listener = listener
                self.port = port
                self.queue = queue
                self.tracker = tracker
            }

            static func start(
                label: String,
                onConnection: @escaping @Sendable (NWConnection) async -> Void
            ) async throws -> LoopbackNWListener {
                let queue = DispatchQueue(label: label)
                let params = NWParameters.tcp
                params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
                let listener = try NWListener(using: params)
                let tracker = ConnectionTracker()
                let startup = StartupGate()

                let port: NWEndpoint.Port
                do {
                    port = try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { continuation in
                            guard startup.register(continuation) else {
                                continuation.resume(throwing: CancellationError())
                                return
                            }

                            listener.stateUpdateHandler = { [weak listener] state in
                                switch state {
                                case .ready:
                                    if let assignedPort = listener?.port {
                                        startup.finish(.success(assignedPort))
                                    }
                                case .failed(let error):
                                    startup.finish(.failure(error))
                                case .cancelled:
                                    startup.finish(.failure(CancellationError()))
                                default:
                                    break
                                }
                            }

                            listener.newConnectionHandler = { connection in
                                let admitted = tracker.admit {
                                    await onConnection(connection)
                                }
                                if !admitted {
                                    connection.cancel()
                                }
                            }

                            listener.start(queue: queue)
                        }
                    } onCancel: {
                        listener.cancel()
                        startup.cancel()
                    }
                } catch {
                    tracker.close()
                    listener.stateUpdateHandler = nil
                    listener.newConnectionHandler = nil
                    listener.cancel()
                    _ = await Self.drain(queue: queue, tracker: tracker, cancel: true, timeout: .seconds(30))
                    throw error
                }

                return LoopbackNWListener(
                    listener: listener,
                    port: port,
                    queue: queue,
                    tracker: tracker
                )
            }

            private static func drain(
                queue: DispatchQueue,
                tracker: ConnectionTracker,
                cancel: Bool,
                timeout: Duration
            ) async -> Bool {
                let flushed = Atomic<Bool>(false)
                queue.async { flushed.store(true, ordering: .releasing) }
                guard await eventually(within: timeout, { flushed.load(ordering: .acquiring) }) else {
                    return false
                }
                let tasks = tracker.takeAll()
                if cancel {
                    for task in tasks { task.cancel() }
                }
                let drained = await eventually(within: timeout) { tracker.activeCount == 0 }
                if !drained && !cancel {
                    for task in tasks { task.cancel() }
                }
                return drained
            }

            /// Flushes `queue` and waits up to `timeout` for all tracked connection tasks to finish.
            @discardableResult
            func drainTasks(cancel: Bool, timeout: Duration = .seconds(30)) async -> Bool {
                await Self.drain(queue: queue, tracker: tracker, cancel: cancel, timeout: timeout)
            }

            /// Stops accepting connections, cancels any late callbacks arriving on `queue`,
            /// and cancels/awaits all tracked connection tasks within `timeout`.
            @discardableResult
            func stop(timeout: Duration = .seconds(30)) async -> Bool {
                tracker.close()
                listener.stateUpdateHandler = nil
                listener.newConnectionHandler = nil
                listener.cancel()
                return await drainTasks(cancel: true, timeout: timeout)
            }
        }

        @Test("NetworkTransport closes all sockets across 45 TCP and 35 cancelled TLS dial cycles")
        func networkTransportCyclesDoNotLeakSockets() async throws {
            let serverErrors = Mutex<[String]>([])
            let listener = try await LoopbackNWListener.start(label: "test.mcp.fd-leak.network") { connection in
                let serverTransport = NetworkTransport(connection: connection)
                let server = Server(info: .init(name: "nw-fd-s", version: "1.0"))
                do {
                    try await server.start(transport: serverTransport)
                    try await withTaskCancellationHandler {
                        try await server.waitUntilFinished()
                    } onCancel: {
                        connection.cancel()
                    }
                } catch {
                    // Cancelling `connection` in `onCancel` during listener teardown ends
                    // `waitUntilFinished()` with a transport error while the task is cancelled.
                    if !Task.isCancelled {
                        serverErrors.withLock { $0.append("\(error)") }
                    }
                }
                await server.stop()
                await serverTransport.disconnect()
            }
            let listenerPort = Int(listener.port.rawValue)
            let baselineListenerSockets = Self.openLocalSockets(onPort: listenerPort)

            func oneCycle(verifyActiveSocket: Bool = false) async throws {
                let conn = NWConnection(host: .ipv4(.loopback), port: listener.port, using: .tcp)
                let transport = NetworkTransport(connection: conn)
                let client = Client(
                    info: .init(name: "nw-fd-c", version: "1.0"),
                    configuration: .strictHandshake)
                do {
                    _ = try await client.connect(transport: transport)
                    if verifyActiveSocket {
                        let observed = await eventually(within: .seconds(30)) {
                            Self.openClientSockets(toPort: listenerPort) >= 1
                                && Self.openLocalSockets(onPort: listenerPort) > baselineListenerSockets
                        }
                        #expect(
                            observed,
                            "Expected port-scoped socket counters to observe active client and server NWConnection sockets on port \(listenerPort)")
                    }
                    try await client.ping()
                } catch {
                    await client.disconnect()
                    throw error
                }
                await client.disconnect()
            }

            let stalledAcceptor: StalledTCPAcceptor
            do {
                stalledAcceptor = try StalledTCPAcceptor()
            } catch {
                await listener.stop()
                throw error
            }
            do {
                try await oneCycle(verifyActiveSocket: true)
                for _ in 1..<45 { try await oneCycle() }
                let drained = await listener.drainTasks(cancel: false)
                #expect(drained, "Server connection tasks did not finish after 45 TCP cycles")

                // Check both client sockets (`getpeername`) and accepted server sockets (`getsockname`)
                // while `listener` still owns `listenerPort` so concurrent suites cannot reuse the port.
                let tcpSocketsClosed = await eventually(within: .seconds(30)) {
                    Self.openClientSockets(toPort: listenerPort) == 0
                        && Self.openLocalSockets(onPort: listenerPort) == baselineListenerSockets
                }
                let remainingTCPClient = Self.openClientSockets(toPort: listenerPort)
                let remainingTCPServer = Self.openLocalSockets(onPort: listenerPort) - baselineListenerSockets
                #expect(
                    tcpSocketsClosed,
                    "Expected 0 open TCP client/server sockets on port \(listenerPort) after 45 cycles, found client=\(remainingTCPClient), server=\(remainingTCPServer)")

                // Exercise real mid-dial cancellation: connect a TLS NWConnection to a raw TCP
                // acceptor that holds the socket without sending ServerHello, wait until the
                // acceptor has actually accepted the TCP socket (proving the OS socket exists
                // and NWConnection has started), then cancel and verify clean teardown.
                let stalledPort = try #require(NWEndpoint.Port(rawValue: UInt16(stalledAcceptor.port)))
                for i in 0..<35 {
                    let beforeAccepted = stalledAcceptor.acceptedCount
                    let conn = NWConnection(host: .ipv4(.loopback), port: stalledPort, using: .tls)
                    let transport = NetworkTransport(connection: conn)
                    let connectTask = Task { try await transport.connect() }
                    let accepted = await eventually(within: .seconds(30)) {
                        stalledAcceptor.acceptedCount > beforeAccepted
                    }
                    try #require(
                        accepted,
                        "Expected StalledTCPAcceptor to accept TLS dial TCP socket before cancellation")
                    if i == 0 {
                        await Self.expectActiveClientSocket(
                            toPort: stalledAcceptor.port,
                            message: "Expected port-scoped socket counter to observe stalled TLS client socket on port \(stalledAcceptor.port)")
                    }
                    connectTask.cancel()
                    do {
                        try await connectTask.value
                        Issue.record("Expected cancelled mid-dial connect() to throw CancellationError")
                    } catch is CancellationError {
                        // Expected
                    } catch {
                        Issue.record("Expected CancellationError from cancelled mid-dial connect(), got: \(error)")
                    }
                    if i.isMultiple(of: 2) {
                        // Verify cancelling connect() alone closes the NWConnection socket before
                        // disconnect() (which also keeps `transport` alive across this check).
                        let closedOnCancel = await Self.expectClientSocketsClosed(
                            toPort: stalledAcceptor.port,
                            context: "after cancelling TLS connect() (before disconnect())")
                        if !closedOnCancel {
                            await transport.disconnect()
                            break
                        }
                    }
                    await transport.disconnect()
                }

                await Self.expectClientSocketsClosed(
                    toPort: stalledAcceptor.port,
                    context: "after 35 cancelled TLS dials")
            } catch {
                await stalledAcceptor.stopAndWait()
                await listener.stop()
                let unexpectedServerErrors = serverErrors.withLock { $0 }
                #expect(
                    unexpectedServerErrors.isEmpty,
                    "Unexpected server errors in NetworkTransport leak test: \(unexpectedServerErrors)")
                throw error
            }

            let acceptorStopped = await stalledAcceptor.stopAndWait()
            #expect(acceptorStopped, "StalledTCPAcceptor did not finish closing within timeout")

            let listenerStopped = await listener.stop()
            #expect(listenerStopped, "LoopbackNWListener did not stop cleanly within timeout")
            let unexpectedServerErrors = serverErrors.withLock { $0 }
            #expect(
                unexpectedServerErrors.isEmpty,
                "Unexpected server errors in NetworkTransport leak test: \(unexpectedServerErrors)")
        }

        @Test("Dropped NetworkTransport instances deallocate and close all sockets without disconnect()")
        func droppedNetworkTransportsReleaseAndCloseSockets() async throws {
            let listener = try await LoopbackNWListener.start(label: "test.mcp.fd-leak.network-drop") { connection in
                let serverTransport = NetworkTransport(connection: connection)
                let server = Server(info: .init(name: "nw-drop-s", version: "1.0"))
                do {
                    try await server.start(transport: serverTransport)
                    try await withTaskCancellationHandler {
                        try await server.waitUntilFinished()
                    } onCancel: {
                        connection.cancel()
                    }
                } catch {
                    // Dropping the client transport cancels its NWConnection, which closes
                    // the peer connection cleanly or with a reset.
                }
                await server.stop()
                await serverTransport.disconnect()
            }
            let listenerPort = Int(listener.port.rawValue)
            let baselineListenerSockets = Self.openLocalSockets(onPort: listenerPort)

            func oneDropCycle(
                verifyActiveSocket: Bool = false
            ) async throws -> (weakTransport: WeakBox<NetworkTransport>, receiveLoop: Task<Void, Never>) {
                let conn = NWConnection(host: .ipv4(.loopback), port: listener.port, using: .tcp)
                let transport = NetworkTransport(connection: conn)
                let weakRef = WeakBox(transport)
                try await transport.connect()
                let receiveLoop = try #require(await transport.receiveLoopTask)
                // Exchange a real JSON-RPC ping so `runReceiveLoop` processes a live TCP frame
                // and returns to a pending `NWConnection.receive(...)` before dropping `transport`.
                var iterator = (await transport.receive()).makeAsyncIterator()
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8))
                let reply = try await iterator.next()
                #expect(reply != nil)
                if verifyActiveSocket {
                    let observed = await eventually(within: .seconds(30)) {
                        Self.openClientSockets(toPort: listenerPort) >= 1
                            && Self.openLocalSockets(onPort: listenerPort) > baselineListenerSockets
                    }
                    withExtendedLifetime(transport) {}
                    #expect(
                        observed,
                        "Expected port-scoped socket counters to observe active client and server NWConnection sockets on port \(listenerPort)")
                }
                // Deliberately drop without calling `transport.disconnect()` or `conn.cancel()`.
                return (weakRef, receiveLoop)
            }

            do {
                var dropped: [(weakTransport: WeakBox<NetworkTransport>, receiveLoop: Task<Void, Never>)] = []
                dropped.reserveCapacity(35)
                dropped.append(try await oneDropCycle(verifyActiveSocket: true))
                for _ in 1..<35 {
                    dropped.append(try await oneDropCycle())
                }

                let droppedSnapshot = dropped
                let allReleased = await eventually(within: .seconds(30)) {
                    droppedSnapshot.allSatisfy { $0.weakTransport.object == nil }
                }
                let retained = droppedSnapshot.count { $0.weakTransport.object != nil }
                #expect(
                    allReleased,
                    "Expected all 35 dropped NetworkTransport instances to deallocate without disconnect(), retained=\(retained)")

                let loopsEnded = await outcome(within: .seconds(30)) {
                    for entry in droppedSnapshot {
                        await entry.receiveLoop.value
                    }
                }
                #expect(!loopsEnded.didTimeOut, "Dropped NetworkTransport receiveLoopTasks did not exit within timeout")
                #expect(loopsEnded.error == nil)

                let drained = await listener.drainTasks(cancel: false)
                #expect(drained, "Server connection tasks did not finish after 35 dropped NetworkTransport cycles")

                let tcpSocketsClosed = await eventually(within: .seconds(30)) {
                    Self.openClientSockets(toPort: listenerPort) == 0
                        && Self.openLocalSockets(onPort: listenerPort) == baselineListenerSockets
                }
                let remainingClient = Self.openClientSockets(toPort: listenerPort)
                let remainingServer = Self.openLocalSockets(onPort: listenerPort) - baselineListenerSockets
                #expect(
                    tcpSocketsClosed,
                    "Expected 0 open TCP client/server sockets on port \(listenerPort) after 35 drop cycles, found client=\(remainingClient), server=\(remainingServer)")
            } catch {
                await listener.stop()
                throw error
            }

            let listenerStopped = await listener.stop()
            #expect(listenerStopped, "LoopbackNWListener did not stop cleanly within timeout")
        }
    #endif
}
