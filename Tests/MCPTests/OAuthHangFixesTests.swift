import Crypto
import Foundation
import Synchronization
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

#if canImport(CryptoKit)
    import CryptoKit
    import Dispatch
#endif

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

// SlowlorisHTTPServer uses POSIX sockets.
#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
    // MARK: - Loopback TCP test server for slowloris and oversized responses

    /// A minimal loopback HTTP/1.1 TCP server that can trickle bytes slowly,
    /// stall indefinitely, or stream oversized responses for testing `oauthData`
    /// timeouts and body caps on both Darwin and Linux.
    private final class SlowlorisHTTPServer: Sendable {
        enum Behavior: Sendable {
            /// Sends HTTP 200 headers with chunked transfer encoding, then trickles
            /// 1 byte every `interval` until the client disconnects or server stops.
            case trickleBody(interval: Duration)
            /// Accepts and reads the request, then stalls without sending headers.
            case stallHeaders
            /// Sends HTTP 200 with the specified `Content-Length` header and body.
            case fixed(contentLength: Int, body: Data)
            /// Sends HTTP 200 with chunked transfer encoding (no `Content-Length`)
            /// and streams `chunkSize` chunks up to `totalBytes`, or indefinitely
            /// until the client disconnects / server stops when `totalBytes` is `nil`.
            case chunkedStream(totalBytes: Int?, chunkSize: Int)
            /// Sends HTTP 200 with chunked transfer encoding (no `Content-Length`)
            /// and streams `data` in chunks of `chunkSize`.
            case chunkedData(Data, chunkSize: Int)
            /// Sends HTTP 302 with `Location` header and a small finite HTML body.
            case redirect(location: String, body: Data)
            /// Sends HTTP 302 with `Location` header and chunked transfer encoding,
            /// then trickles 1 byte every `interval` until the client disconnects.
            case redirectTrickleBody(location: String, interval: Duration)
            /// Sends HTTP 302 with `Location` header and chunked transfer encoding
            /// streaming `chunkSize` chunks up to `totalBytes`, or indefinitely
            /// until the client disconnects / server stops when `totalBytes` is `nil`.
            case redirectChunkedStream(location: String, totalBytes: Int?, chunkSize: Int)
            /// Accepts and reads the request, then closes the socket immediately
            /// without sending any HTTP response headers.
            case closeImmediately
        }

        let port: Int
        var baseURL: String { "http://127.0.0.1:\(port)" }

        private let listener: Int32
        private let state = Mutex<State>(State())

        private struct State {
            var stopped = false
            var acceptedCount = 0
            var disconnectedCount = 0
            var requestedPaths: [String] = []
            var receivedHeadersByPath: [String: [String: String]] = [:]
            var routes: [String: Behavior] = [:]
            var activeConnections: Set<Int32> = []
        }

        var acceptedCount: Int { state.withLock { $0.acceptedCount } }
        var disconnectedCount: Int { state.withLock { $0.disconnectedCount } }
        var requestedPaths: [String] { state.withLock { $0.requestedPaths } }

        func receivedHeaders(forPath path: String) -> [String: String]? {
            state.withLock { $0.receivedHeadersByPath[path] }
        }

        func setRoute(_ path: String, behavior: Behavior) {
            state.withLock { $0.routes[path] = behavior }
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
                guard !s.stopped else { return false }
                s.stopped = true
                for fd in s.activeConnections {
                    _ = shutdown(fd, Int32(SHUT_RDWR))
                }
                return true
            }
            if shouldWake {
                LoopbackTCP.wakeListener(onPort: port)
            }
        }

        private func isStopped() -> Bool {
            state.withLock { $0.stopped }
        }

        private func acceptLoop() {
            defer { _ = close(listener) }
            while true {
                let connection = LoopbackTCP.acceptConnection(on: listener)
                guard connection >= 0 else { return }
                let admitted = state.withLock { s -> Bool in
                    guard !s.stopped else { return false }
                    s.activeConnections.insert(connection)
                    return true
                }
                guard admitted else {
                    _ = close(connection)
                    return
                }
                let fd = connection
                let worker = Thread { [self] in
                    defer {
                        state.withLock { _ = $0.activeConnections.remove(fd) }
                        _ = close(fd)
                    }
                    handleConnection(fd)
                }
                worker.start()
            }
        }

        private func handleConnection(_ fd: Int32) {
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            let separator = Data("\r\n\r\n".utf8)
            while !isStopped(), data.range(of: separator) == nil {
                let count = LoopbackTCP.readOnce(fd, into: &buffer, count: buffer.count)
                guard count > 0 else { return }
                data.append(contentsOf: buffer[..<count])
            }
            guard let headEnd = data.range(of: separator) else { return }
            let headerLines = String(decoding: data[..<headEnd.lowerBound], as: UTF8.self)
                .components(separatedBy: "\r\n")
            let firstLine = headerLines.first ?? ""
            let target = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let pathOnly = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
            var headers: [String: String] = [:]
            for line in headerLines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[name] = value
            }

            let behavior = state.withLock { s -> Behavior? in
                s.acceptedCount += 1
                s.requestedPaths.append(pathOnly)
                s.receivedHeadersByPath[pathOnly] = headers
                return s.routes[target] ?? s.routes[pathOnly]
            }
            defer {
                state.withLock { $0.disconnectedCount += 1 }
            }

            guard let behavior else {
                _ = LoopbackTCP.writeAll(
                    Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), to: fd)
                return
            }

            switch behavior {
            case .trickleBody(let interval):
                let header = Data(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
                        .utf8)
                guard LoopbackTCP.writeAll(header, to: fd) else { return }
                trickleOneByteChunks(every: interval, to: fd)

            case .stallHeaders:
                var probe: UInt8 = 0
                while !isStopped() {
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
                    let ready = poll(&pfd, 1, 25)
                    if ready < 0 {
                        if errno == EINTR { continue }
                        return
                    }
                    if ready > 0 {
                        let n = recv(fd, &probe, 1, 0)
                        if n < 0 && errno == EINTR { continue }
                        if n <= 0 { return }
                    }
                }

            case .fixed(let contentLength, let body):
                let header = Data(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(contentLength)\r\nConnection: close\r\n\r\n"
                        .utf8)
                guard LoopbackTCP.writeAll(header, to: fd) else { return }
                if !body.isEmpty {
                    _ = LoopbackTCP.writeAll(body, to: fd)
                }

            case .chunkedStream(let totalBytes, let chunkSize):
                let header = Data(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
                        .utf8)
                guard LoopbackTCP.writeAll(header, to: fd) else { return }
                writeChunkedStream(totalBytes: totalBytes, chunkSize: chunkSize, to: fd)

            case .chunkedData(let body, let chunkSize):
                let header = Data(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
                        .utf8)
                guard LoopbackTCP.writeAll(header, to: fd) else { return }
                let crlf = Data("\r\n".utf8)
                var offset = body.startIndex
                while offset < body.endIndex && !isStopped() {
                    let end = body.index(offset, offsetBy: chunkSize, limitedBy: body.endIndex) ?? body.endIndex
                    let slice = Data(body[offset..<end])
                    let chunkHeader = Data("\(String(slice.count, radix: 16))\r\n".utf8)
                    guard LoopbackTCP.writeAll(chunkHeader, to: fd),
                        LoopbackTCP.writeAll(slice, to: fd),
                        LoopbackTCP.writeAll(crlf, to: fd)
                    else { return }
                    offset = end
                }
                if !isStopped() {
                    _ = LoopbackTCP.writeAll(Data("0\r\n\r\n".utf8), to: fd)
                }

            case .redirect(let location, let body):
                let header = Data(
                    "HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Type: text/html\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                        .utf8)
                guard LoopbackTCP.writeAll(header, to: fd) else { return }
                if !body.isEmpty {
                    _ = LoopbackTCP.writeAll(body, to: fd)
                }

            case .redirectTrickleBody(let location, let interval):
                let header = Data(
                    "HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Type: text/html\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
                        .utf8)
                guard LoopbackTCP.writeAll(header, to: fd) else { return }
                trickleOneByteChunks(every: interval, to: fd)

            case .redirectChunkedStream(let location, let totalBytes, let chunkSize):
                let header = Data(
                    "HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Type: text/html\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
                        .utf8)
                guard LoopbackTCP.writeAll(header, to: fd) else { return }
                writeChunkedStream(totalBytes: totalBytes, chunkSize: chunkSize, to: fd)

            case .closeImmediately:
                return
            }
        }

        private func writeChunkedStream(totalBytes: Int?, chunkSize: Int, to fd: Int32) {
            let payload = Data(repeating: UInt8(ascii: "a"), count: chunkSize)
            let fullChunkHeader = Data("\(String(chunkSize, radix: 16))\r\n".utf8)
            let crlf = Data("\r\n".utf8)
            if let totalBytes {
                var remaining = totalBytes
                while remaining > 0 && !isStopped() {
                    let n = min(remaining, chunkSize)
                    let chunkHeader = n == chunkSize ? fullChunkHeader : Data("\(String(n, radix: 16))\r\n".utf8)
                    let slice = n == chunkSize ? payload : Data(payload.prefix(n))
                    guard LoopbackTCP.writeAll(chunkHeader, to: fd),
                        LoopbackTCP.writeAll(slice, to: fd),
                        LoopbackTCP.writeAll(crlf, to: fd)
                    else { return }
                    remaining -= n
                }
                if !isStopped() {
                    _ = LoopbackTCP.writeAll(Data("0\r\n\r\n".utf8), to: fd)
                }
            } else {
                while !isStopped() {
                    guard LoopbackTCP.writeAll(fullChunkHeader, to: fd),
                        LoopbackTCP.writeAll(payload, to: fd),
                        LoopbackTCP.writeAll(crlf, to: fd)
                    else { return }
                }
            }
        }

        private func trickleOneByteChunks(every interval: Duration, to fd: Int32) {
            let oneByteChunk = Data("1\r\n \r\n".utf8)
            var probe: UInt8 = 0
            while !isStopped() {
                guard LoopbackTCP.writeAll(oneByteChunk, to: fd) else { return }
                let nextChunkAt = ContinuousClock.now + interval
                while !isStopped() {
                    let remaining = ContinuousClock.now.duration(to: nextChunkAt)
                    if remaining <= .zero { break }
                    let components = remaining.components
                    let remainingMillis =
                        Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
                    let waitMillis = Int32(clamping: min(50, max(1, Int(remainingMillis.rounded(.up)))))
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
                    let ready = poll(&pfd, 1, waitMillis)
                    if ready < 0 {
                        if errno == EINTR { continue }
                        return
                    }
                    if ready > 0 {
                        let n = recv(fd, &probe, 1, 0)
                        if n < 0 && errno == EINTR { continue }
                        if n <= 0 { return }
                    }
                }
            }
        }
    }
#endif

/// `HTTPURLResponse` subclass whose `expectedContentLength` is always unknown (`-1`)
/// so tests deterministically exercise the `Content-Length` header fallback.
///
/// `@unchecked Sendable`: adds no mutable state to `HTTPURLResponse`; only overrides
/// `expectedContentLength` to return `-1`.
private final class UnknownExpectedLengthHTTPURLResponse: HTTPURLResponse, @unchecked Sendable {
    override var expectedContentLength: Int64 { -1 }
}

// MARK: - H5: OAuth fetch timeout & response body size bounds

@Suite("OAuth Hang Fixes", .serialized)
struct OAuthHangFixesTests {
    /// Escalating timeouts for slowloris timeout tests: keeps local runs fast while
    /// retrying with a wider timeout if a loaded CI runner times out before the
    /// expected server-accept or gate-queuing precondition is observed.
    private static let slowlorisTimeouts: [Duration] = [.seconds(1), .seconds(4), .seconds(12)]

    // SlowlorisHTTPServer uses POSIX sockets.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test("Slowloris server trickling 1 byte every 100ms fails promptly within OAuth fetch timeout", .timeLimit(.minutes(2)))
        func slowlorisTricklingBodyTimesOut() async throws {
            for (index, timeout) in Self.slowlorisTimeouts.enumerated() {
                let isLast = index == Self.slowlorisTimeouts.count - 1
                let server = try SlowlorisHTTPServer()
                defer { server.stop() }
                server.setRoute("/prm", behavior: .trickleBody(interval: .milliseconds(100)))

                let session = URLSession(configuration: .ephemeral)
                defer { session.invalidateAndCancel() }

                let request = URLRequest(url: URL(string: "\(server.baseURL)/prm")!)
                do {
                    _ = try await session.oauthData(
                        for: request,
                        redirects: .validated,
                        validator: OAuthURLPolicy(),
                        timeout: timeout
                    )
                    Issue.record("Expected slowloris fetch to fail with URLError(.timedOut)")
                    return
                } catch let error as URLError {
                    #expect(error.code == .timedOut)
                    #expect(error.localizedDescription.contains("timed out"))
                    guard error.code == .timedOut else { return }
                } catch {
                    Issue.record("Expected URLError(.timedOut), got \(error)")
                    return
                }

                let accepted = await eventually(within: isLast ? .seconds(30) : .milliseconds(500)) {
                    server.acceptedCount >= 1
                }
                if !accepted && !isLast { continue }

                #expect(accepted)
                // Underlying URLSession task must have been cancelled so the server observes disconnect.
                #expect(await eventually { server.disconnectedCount >= 1 })
                return
            }
        }

        @Test("Slowloris PRM discovery times out and releases OAuthAuthorizer gate for concurrent and subsequent callers", .timeLimit(.minutes(2)))
        func slowlorisPRMReleasesAuthorizerGate() async throws {
            let fastServer = try LoopbackHTTPServer()
            defer { fastServer.stop() }
            let issuer = "\(fastServer.baseURL)"
            let prmBody = try JSONSerialization.data(withJSONObject: [
                "resource": "\(fastServer.baseURL)/mcp",
                "authorization_servers": [issuer],
            ])
            let asBody = try JSONSerialization.data(withJSONObject: [
                "issuer": issuer,
                "token_endpoint": "\(fastServer.baseURL)/token",
            ])
            let tokenBody = try JSONSerialization.data(withJSONObject: [
                "access_token": "recovered-token",
                "token_type": "Bearer",
                "expires_in": 3600,
            ])
            fastServer.routes = [
                "/good-prm": (200, ["Content-Type": "application/json"], prmBody),
                "/.well-known/oauth-authorization-server": (200, ["Content-Type": "application/json"], asBody),
                "/token": (200, ["Content-Type": "application/json"], tokenBody),
            ]

            let endpoint = URL(string: "\(fastServer.baseURL)/mcp")!
            let fastChallenge = HTTPAuthorizationChallenge(
                statusCode: 401,
                headers: ["WWW-Authenticate": "Bearer resource_metadata=\"\(fastServer.baseURL)/good-prm\""],
                endpoint: endpoint
            )

            for (index, timeout) in Self.slowlorisTimeouts.enumerated() {
                let isLast = index == Self.slowlorisTimeouts.count - 1
                let slowServer = try SlowlorisHTTPServer()
                defer { slowServer.stop() }
                slowServer.setRoute("/slow-prm", behavior: .trickleBody(interval: .milliseconds(100)))

                var config = OAuthConfiguration.clientCredentials(
                    authentication: .clientSecretBasic(clientID: "client-id", clientSecret: "secret")
                )
                config.allowLoopbackHTTPAuthorizationServerEndpoints = true
                let authorizer = OAuthAuthorizer(configuration: config)

                let session = URLSession(configuration: .ephemeral)
                defer { session.invalidateAndCancel() }

                let slowChallenge = HTTPAuthorizationChallenge(
                    statusCode: 401,
                    headers: ["WWW-Authenticate": "Bearer resource_metadata=\"\(slowServer.baseURL)/slow-prm\""],
                    endpoint: endpoint
                )

                // Start both callers immediately against the slowloris PRM URL so the second
                // caller queues on `authorizer.gate` while the first holds it.
                let caller1 = Task<Result<HTTPChallengeResult, any Error>, Never> {
                    await OAuthFetchLimits.$timeout.withValue(timeout) {
                        do {
                            return .success(try await authorizer.handleChallenge(slowChallenge, session: session))
                        } catch {
                            return .failure(error)
                        }
                    }
                }

                let caller2 = Task<Result<HTTPChallengeResult, any Error>, Never> {
                    await OAuthFetchLimits.$timeout.withValue(timeout) {
                        do {
                            return .success(try await authorizer.handleChallenge(slowChallenge, session: session))
                        } catch {
                            return .failure(error)
                        }
                    }
                }

                let result1 = await caller1.value
                let result2 = await caller2.value

                switch result1 {
                case .success:
                    Issue.record("Expected slowloris PRM discovery to fail")
                    return
                case .failure(let error):
                    #expect((error as? OAuthAuthorizationError)?.code == .metadataUnavailable)
                }
                switch result2 {
                case .success:
                    Issue.record("Expected concurrent waiter behind failed slowloris discovery to fail promptly")
                    return
                case .failure(let error):
                    #expect((error as? OAuthAuthorizationError)?.code == .metadataUnavailable)
                }

                // Confirm one caller queued on `authorizer.gate` behind the other and the active
                // caller reached the slowloris server before the timeout fired.
                let queued = authorizer.gate.totalWaiters >= 1
                let accepted = await eventually(within: isLast ? .seconds(30) : .milliseconds(500)) {
                    slowServer.acceptedCount >= 1
                }
                if (!queued || !accepted) && !isLast { continue }

                #expect(queued)
                #expect(accepted)
                #expect(await eventually { slowServer.disconnectedCount >= 1 })
                // Caller 2 must have reused Caller 1's recorded failure without issuing a second slowloris fetch.
                #expect(slowServer.acceptedCount == 1)

                // The gate must now be released so a subsequent challenge against a healthy server succeeds.
                let recovered = try await authorizer.handleChallenge(fastChallenge, session: session)
                #expect(recovered == .retry)
                let headers = try await authorizer.authorizationHeaders(for: endpoint, method: "POST")
                #expect(headers["Authorization"] == "Bearer recovered-token")
                return
            }
        }

        @Test("Oversized OAuth response with Content-Length > 1 MiB is rejected cleanly", .timeLimit(.minutes(2)))
        func oversizedContentLengthRejected() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            let overLimit = OAuthFetchLimits.defaultMaximumResponseBytes + 1
            server.setRoute("/big-cl", behavior: .fixed(contentLength: overLimit, body: Data()))

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let request = URLRequest(url: URL(string: "\(server.baseURL)/big-cl")!)
            do {
                _ = try await session.oauthData(
                    for: request,
                    redirects: .validated,
                    validator: OAuthURLPolicy()
                )
                Issue.record("Expected oversized Content-Length response to fail")
            } catch let error as URLError {
                #expect(error.code == .dataLengthExceedsMaximum)
                #expect(error.localizedDescription.contains("\(OAuthFetchLimits.defaultMaximumResponseBytes)"))
            } catch {
                Issue.record("Expected URLError(.dataLengthExceedsMaximum), got \(error)")
            }
        }

        @Test("Oversized chunked OAuth response without Content-Length (> 1 MiB) is rejected while streaming", .timeLimit(.minutes(2)))
        func oversizedChunkedBodyRejected() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            // Stream 32 KiB chunks indefinitely until the client aborts once past 1 MiB.
            server.setRoute("/big-chunked", behavior: .chunkedStream(totalBytes: nil, chunkSize: 32 << 10))

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let request = URLRequest(url: URL(string: "\(server.baseURL)/big-chunked")!)
            do {
                _ = try await session.oauthData(
                    for: request,
                    redirects: .validated,
                    validator: OAuthURLPolicy()
                )
                Issue.record("Expected oversized chunked response to fail")
            } catch let error as URLError {
                #expect(error.code == .dataLengthExceedsMaximum)
                #expect(error.localizedDescription.contains("\(OAuthFetchLimits.defaultMaximumResponseBytes)"))
            } catch {
                Issue.record("Expected URLError(.dataLengthExceedsMaximum), got \(error)")
            }

            // Because the server never terminates the chunked stream on its own,
            // observing a server-side disconnect before server.stop() proves early abort.
            #expect(await eventually { server.disconnectedCount >= 1 })
        }

        @Test("OAuth response of exact 1 MiB limit succeeds", .timeLimit(.minutes(2)))
        func exactLimitBodySucceeds() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            let limit = OAuthFetchLimits.defaultMaximumResponseBytes
            server.setRoute("/exact-limit", behavior: .chunkedStream(totalBytes: limit, chunkSize: 64 << 10))

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let request = URLRequest(url: URL(string: "\(server.baseURL)/exact-limit")!)
            let (data, response) = try await session.oauthData(
                for: request,
                redirects: .validated,
                validator: OAuthURLPolicy()
            )
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(data.count == limit)
        }

        @Test("Oversized PRM document fails OAuthDiscoveryClient cleanly", .timeLimit(.minutes(2)))
        func oversizedPRMDocumentFailsDiscovery() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            let limit = OAuthFetchLimits.defaultMaximumResponseBytes
            // Serve a valid PRM JSON document padded past 1 MiB without Content-Length
            // so removing the 1 MiB streaming cap would make discovery succeed and fail this test.
            let padding = String(repeating: "a", count: limit + 1024)
            let validOversizedPRM = Data(
                #"{"resource":"https://mcp.example.com/mcp","authorization_servers":["https://auth.example.com"],"padding":"\#(padding)"}"#
                    .utf8
            )
            #expect(validOversizedPRM.count > limit)
            let decoded = try JSONDecoder().decode(DiscoveredProtectedResourceMetadata.self, from: validOversizedPRM)
            #expect(decoded.authorizationServers == [URL(string: "https://auth.example.com")!])

            server.setRoute("/huge-prm", behavior: .chunkedData(validOversizedPRM, chunkSize: 32 << 10))

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let discovery = OAuthDiscoveryClient(
                metadataDiscovery: DefaultOAuthMetadataDiscovery(),
                urlValidator: OAuthURLPolicy()
            )
            let prmURL = URL(string: "\(server.baseURL)/huge-prm")!
            let error = await #expect(throws: OAuthAuthorizationError.self) {
                _ = try await discovery.fetchProtectedResourceMetadata(
                    candidates: [prmURL],
                    fallbackIssuer: nil,
                    session: session
                )
            }
            #expect(error?.code == .metadataUnavailable)
            #expect(error?.detail?.contains("\(limit)") == true)
        }

        @Test("Multi-candidate slowloris PRM discovery stops within shared discovery timeout", .timeLimit(.minutes(2)))
        func multiCandidateSlowlorisPRMDiscoveryStopsWithinDiscoveryTimeout() async throws {
            let perRequestTimeout: Duration = .seconds(30)
            for (index, discoveryTimeout) in Self.slowlorisTimeouts.enumerated() {
                let isLast = index == Self.slowlorisTimeouts.count - 1
                let server = try SlowlorisHTTPServer()
                defer { server.stop() }
                let candidates = (0..<5).map { idx -> URL in
                    let path = "/slow-prm-\(idx)"
                    server.setRoute(path, behavior: .stallHeaders)
                    return URL(string: "\(server.baseURL)\(path)")!
                }

                let session = URLSession(configuration: .ephemeral)
                defer { session.invalidateAndCancel() }

                let discovery = OAuthDiscoveryClient(
                    metadataDiscovery: DefaultOAuthMetadataDiscovery(),
                    urlValidator: OAuthURLPolicy()
                )

                let error = await OAuthFetchLimits.$timeout.withValue(perRequestTimeout) {
                    await OAuthFetchLimits.$discoveryTimeout.withValue(discoveryTimeout) {
                        await #expect(throws: OAuthAuthorizationError.self) {
                            _ = try await discovery.fetchProtectedResourceMetadata(
                                candidates: candidates,
                                fallbackIssuer: nil,
                                session: session
                            )
                        }
                    }
                }
                // Verifies `fetchTimeout = min(OAuthFetchLimits.timeout, remaining)` clamped below `$timeout`.
                #expect(error?.code == .metadataUnavailable)
                #expect(error?.detail?.contains("timed out") == true)
                #expect(error?.detail?.contains("\(perRequestTimeout)") == false)

                let accepted = await eventually(within: isLast ? .seconds(30) : .milliseconds(500)) {
                    server.acceptedCount >= 1
                }
                if !accepted && !isLast { continue }

                // Candidate 1 consumed the entire shared discovery budget; remaining candidates must not be probed.
                #expect(accepted)
                #expect(await eventually { server.disconnectedCount >= 1 })
                #expect(server.acceptedCount == 1)
                return
            }
        }

        @Test("Multi-candidate slowloris AS discovery stops within shared discovery timeout", .timeLimit(.minutes(2)))
        func multiCandidateSlowlorisASDiscoveryStopsWithinDiscoveryTimeout() async throws {
            let perRequestTimeout: Duration = .seconds(30)
            for (index, discoveryTimeout) in Self.slowlorisTimeouts.enumerated() {
                let isLast = index == Self.slowlorisTimeouts.count - 1
                let server = try SlowlorisHTTPServer()
                defer { server.stop() }
                let issuers = (0..<4).map { idx -> URL in
                    let issuer = URL(string: "\(server.baseURL)/issuer-\(idx)")!
                    for url in DefaultOAuthMetadataDiscovery().authorizationServerMetadataURLs(for: issuer) {
                        server.setRoute(url.path, behavior: .stallHeaders)
                    }
                    return issuer
                }

                let session = URLSession(configuration: .ephemeral)
                defer { session.invalidateAndCancel() }

                let discovery = OAuthDiscoveryClient(
                    metadataDiscovery: DefaultOAuthMetadataDiscovery(),
                    urlValidator: OAuthURLPolicy(allowLoopbackHTTPForAuthorizationServer: true)
                )

                let error = await OAuthFetchLimits.$timeout.withValue(perRequestTimeout) {
                    await OAuthFetchLimits.$discoveryTimeout.withValue(discoveryTimeout) {
                        await #expect(throws: OAuthAuthorizationError.self) {
                            _ = try await discovery.fetchAuthorizationServerMetadata(
                                candidates: issuers,
                                trustedIssuer: nil,
                                reportRefused: true,
                                allowingLoopback: true,
                                session: session
                            )
                        }
                    }
                }
                // Verifies `fetchTimeout = min(OAuthFetchLimits.timeout, remaining)` clamped below `$timeout`.
                #expect(error?.code == .metadataUnavailable)
                #expect(error?.detail?.contains("timed out") == true)
                #expect(error?.detail?.contains("\(perRequestTimeout)") == false)

                let accepted = await eventually(within: isLast ? .seconds(30) : .milliseconds(500)) {
                    server.acceptedCount >= 1
                }
                if !accepted && !isLast { continue }

                // The first well-known URL consumed the shared discovery budget; remaining issuers/URLs must not be probed.
                #expect(accepted)
                #expect(await eventually { server.disconnectedCount >= 1 })
                #expect(server.acceptedCount == 1)
                return
            }
        }

        @Test("Zero discovery timeout throws metadataUnavailable instead of synthesizing fallback metadata", .timeLimit(.minutes(2)))
        func zeroDiscoveryTimeoutThrowsUnavailableInsteadOfFallback() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            server.setRoute("/prm-zero", behavior: .stallHeaders)

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let discovery = OAuthDiscoveryClient(
                metadataDiscovery: DefaultOAuthMetadataDiscovery(),
                urlValidator: OAuthURLPolicy(allowLoopbackHTTPForAuthorizationServer: true)
            )
            let prmURL = URL(string: "\(server.baseURL)/prm-zero")!
            let fallbackIssuer = URL(string: "https://fallback.example.com")!

            let prmError = await #expect(throws: OAuthAuthorizationError.self) {
                _ = try await discovery.fetchProtectedResourceMetadata(
                    candidates: [prmURL],
                    fallbackIssuer: fallbackIssuer,
                    session: session,
                    discoveryTimeout: .zero
                )
            }
            #expect(prmError?.code == .metadataUnavailable)
            #expect(prmError?.url == prmURL.absoluteString)
            #expect(prmError?.detail?.contains("timed out") == true)

            let issuer = URL(string: "\(server.baseURL)/as-zero")!
            let asError = await #expect(throws: OAuthAuthorizationError.self) {
                _ = try await discovery.fetchAuthorizationServerMetadata(
                    candidates: [issuer],
                    trustedIssuer: nil,
                    reportRefused: true,
                    allowingLoopback: true,
                    session: session,
                    discoveryTimeout: .zero
                )
            }
            #expect(asError?.code == .metadataUnavailable)
            #expect(asError?.detail?.contains("timed out") == true)
            #expect(server.acceptedCount == 0)
        }

        @Test("Pre-cancelled discovery task with zero discovery timeout throws CancellationError", .timeLimit(.minutes(2)))
        func preCancelledDiscoveryWithZeroTimeoutThrowsCancellationError() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let discovery = OAuthDiscoveryClient(
                metadataDiscovery: DefaultOAuthMetadataDiscovery(),
                urlValidator: OAuthURLPolicy(allowLoopbackHTTPForAuthorizationServer: true)
            )
            let prmURL = URL(string: "\(server.baseURL)/prm-cancelled")!
            let issuer = URL(string: "\(server.baseURL)/as-cancelled")!

            let prmTask = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await discovery.fetchProtectedResourceMetadata(
                    candidates: [prmURL],
                    fallbackIssuer: URL(string: "https://fallback.example.com")!,
                    session: session,
                    discoveryTimeout: .zero
                )
            }
            await #expect(throws: CancellationError.self) {
                _ = try await prmTask.value
            }

            let asTask = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await discovery.fetchAuthorizationServerMetadata(
                    candidates: [issuer],
                    trustedIssuer: nil,
                    reportRefused: true,
                    allowingLoopback: true,
                    session: session,
                    discoveryTimeout: .zero
                )
            }
            await #expect(throws: CancellationError.self) {
                _ = try await asTask.value
            }

            #expect(server.acceptedCount == 0)
        }

        @Test("Non-positive oauthData and oauthResponse timeouts fail immediately without connecting", .timeLimit(.minutes(2)))
        func nonPositiveOAuthTimeoutFailsImmediatelyWithoutConnecting() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            server.setRoute("/never-reached", behavior: .stallHeaders)

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let request = URLRequest(url: URL(string: "\(server.baseURL)/never-reached")!)
            for timeout: Duration in [.zero, .milliseconds(-1)] {
                do {
                    _ = try await session.oauthData(
                        for: request,
                        redirects: .validated,
                        validator: OAuthURLPolicy(),
                        timeout: timeout
                    )
                    Issue.record("Expected oauthData with timeout \(timeout) to fail with URLError(.timedOut)")
                } catch let error as URLError {
                    #expect(error.code == .timedOut)
                    #expect(error.localizedDescription.contains("timed out"))
                } catch {
                    Issue.record("Expected URLError(.timedOut), got \(error)")
                }

                do {
                    _ = try await session.oauthResponse(
                        for: request,
                        redirects: .none,
                        validator: OAuthURLPolicy(),
                        timeout: timeout
                    )
                    Issue.record("Expected oauthResponse with timeout \(timeout) to fail with URLError(.timedOut)")
                } catch let error as URLError {
                    #expect(error.code == .timedOut)
                    #expect(error.localizedDescription.contains("timed out"))
                } catch {
                    Issue.record("Expected URLError(.timedOut), got \(error)")
                }
            }
            #expect(server.acceptedCount == 0)
        }

        @Test("AS discovery caps untrusted authorization_servers candidates probed", .timeLimit(.minutes(2)))
        func authorizationServerDiscoveryCapsUntrustedCandidates() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            let totalCandidates = OAuthFetchLimits.maxAuthorizationServerCandidates + 4
            let issuers = (0..<totalCandidates).map { URL(string: "\(server.baseURL)/issuer-\($0)")! }

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let discovery = OAuthDiscoveryClient(
                metadataDiscovery: DefaultOAuthMetadataDiscovery(),
                urlValidator: OAuthURLPolicy(allowLoopbackHTTPForAuthorizationServer: true)
            )

            await #expect(throws: OAuthAuthorizationError.self) {
                _ = try await discovery.fetchAuthorizationServerMetadata(
                    candidates: issuers,
                    trustedIssuer: nil,
                    reportRefused: true,
                    allowingLoopback: true,
                    session: session
                )
            }

            let requested = server.requestedPaths
            #expect(requested.contains { $0.contains("issuer-0") })
            #expect(requested.contains { $0.contains("issuer-\(OAuthFetchLimits.maxAuthorizationServerCandidates - 1)") })
            for skipped in OAuthFetchLimits.maxAuthorizationServerCandidates..<totalCandidates {
                #expect(!requested.contains { $0.contains("issuer-\(skipped)") })
            }
        }

        @Test("Validated 302 redirect to slowloris endpoint respects total OAuth fetch timeout", .timeLimit(.minutes(2)))
        func validatedRedirectToSlowlorisTimesOut() async throws {
            for (index, timeout) in Self.slowlorisTimeouts.enumerated() {
                let isLast = index == Self.slowlorisTimeouts.count - 1
                let server = try SlowlorisHTTPServer()
                defer { server.stop() }
                server.setRoute(
                    "/redirect-to-slow",
                    behavior: .redirect(location: "\(server.baseURL)/slow-target", body: Data())
                )
                server.setRoute("/slow-target", behavior: .trickleBody(interval: .milliseconds(100)))

                let session = URLSession(configuration: .ephemeral)
                defer { session.invalidateAndCancel() }

                let request = URLRequest(url: URL(string: "\(server.baseURL)/redirect-to-slow")!)
                do {
                    _ = try await session.oauthData(
                        for: request,
                        redirects: .validated,
                        validator: OAuthURLPolicy(),
                        timeout: timeout
                    )
                    Issue.record("Expected redirected slowloris fetch to fail with URLError(.timedOut)")
                    return
                } catch let error as URLError {
                    #expect(error.code == .timedOut)
                    #expect(error.localizedDescription.contains("timed out"))
                    guard error.code == .timedOut else { return }
                } catch {
                    Issue.record("Expected URLError(.timedOut), got \(error)")
                    return
                }

                let acceptedBoth = await eventually(within: isLast ? .seconds(30) : .milliseconds(500)) {
                    server.acceptedCount >= 2
                }
                if !acceptedBoth && !isLast { continue }

                #expect(acceptedBoth)
                #expect(await eventually { server.disconnectedCount >= 2 })
                return
            }
        }

        @Test("Validated 302 redirect to oversized endpoint respects 1 MiB response cap", .timeLimit(.minutes(2)))
        func validatedRedirectToOversizedEndpointRejected() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            server.setRoute(
                "/redirect-to-big",
                behavior: .redirect(location: "\(server.baseURL)/big-target", body: Data())
            )
            server.setRoute("/big-target", behavior: .chunkedStream(totalBytes: nil, chunkSize: 32 << 10))

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let request = URLRequest(url: URL(string: "\(server.baseURL)/redirect-to-big")!)
            do {
                _ = try await session.oauthData(
                    for: request,
                    redirects: .validated,
                    validator: OAuthURLPolicy()
                )
                Issue.record("Expected redirected oversized fetch to fail with URLError(.dataLengthExceedsMaximum)")
            } catch let error as URLError {
                #expect(error.code == .dataLengthExceedsMaximum)
                #expect(error.localizedDescription.contains("\(OAuthFetchLimits.defaultMaximumResponseBytes)"))
            } catch {
                Issue.record("Expected URLError(.dataLengthExceedsMaximum), got \(error)")
            }

            #expect(await eventually { server.acceptedCount >= 2 })
            #expect(await eventually { server.disconnectedCount >= 2 })
        }

        @Test("Cancelling caller task during oauthData throws CancellationError, not URLError or timeout", .timeLimit(.minutes(2)))
        func callerCancellationThrowsCancellationNotTimeout() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            server.setRoute("/stalled", behavior: .stallHeaders)

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let request = URLRequest(url: URL(string: "\(server.baseURL)/stalled")!)
            let fetchTask = Task<Result<Data, any Error>, Never> {
                do {
                    let (data, _) = try await session.oauthData(
                        for: request,
                        redirects: .validated,
                        validator: OAuthURLPolicy(),
                        timeout: .seconds(30)
                    )
                    return .success(data)
                } catch {
                    return .failure(error)
                }
            }

            #expect(await eventually { server.acceptedCount >= 1 })
            fetchTask.cancel()

            switch await fetchTask.value {
            case .success:
                Issue.record("Expected cancelled fetch to throw")
            case .failure(let error):
                #expect(error is CancellationError, "Expected CancellationError, got \(error)")
            }
            #expect(await eventually { server.disconnectedCount >= 1 })
        }

        @Test("oauthData with credentialed httpAdditionalHeaders times out cleanly and tears down temporary session", .timeLimit(.minutes(2)))
        func credentialedHeadersSlowlorisTimesOut() async throws {
            for (index, timeout) in Self.slowlorisTimeouts.enumerated() {
                let isLast = index == Self.slowlorisTimeouts.count - 1
                let server = try SlowlorisHTTPServer()
                defer { server.stop() }
                server.setRoute("/cred-slow", behavior: .trickleBody(interval: .milliseconds(100)))

                let configuration = URLSessionConfiguration.ephemeral
                configuration.httpAdditionalHeaders = [
                    "Authorization": "Bearer cfg-token",
                    "Cookie": "sid=cfg",
                ]
                let session = URLSession(configuration: configuration)
                defer { session.invalidateAndCancel() }

                let request = URLRequest(url: URL(string: "\(server.baseURL)/cred-slow")!)
                do {
                    _ = try await session.oauthData(
                        for: request,
                        redirects: .validated,
                        validator: OAuthURLPolicy(),
                        timeout: timeout
                    )
                    Issue.record("Expected credentialed slowloris fetch to fail with URLError(.timedOut)")
                    return
                } catch let error as URLError {
                    #expect(error.code == .timedOut)
                    guard error.code == .timedOut else { return }
                } catch {
                    Issue.record("Expected URLError(.timedOut), got \(error)")
                    return
                }

                let accepted = await eventually(within: isLast ? .seconds(30) : .milliseconds(500)) {
                    server.acceptedCount >= 1
                }
                if !accepted && !isLast { continue }

                #expect(accepted)
                #expect(await eventually { server.disconnectedCount >= 1 })
                #expect(server.receivedHeaders(forPath: "/cred-slow")?["authorization"] == "Bearer cfg-token")
                #expect(server.receivedHeaders(forPath: "/cred-slow")?["cookie"] == "sid=cfg")
                #expect(session.configuration.httpAdditionalHeaders?["Authorization"] as? String == "Bearer cfg-token")
                return
            }
        }

        @Test("Cancelling caller task during oauthData with credentialed httpAdditionalHeaders throws CancellationError", .timeLimit(.minutes(2)))
        func credentialedHeadersCancellationThrowsCancellationError() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            server.setRoute("/cred-stalled", behavior: .stallHeaders)

            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpAdditionalHeaders = [
                "Authorization": "Bearer cfg-token",
            ]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }

            let request = URLRequest(url: URL(string: "\(server.baseURL)/cred-stalled")!)
            let fetchTask = Task<Result<Data, any Error>, Never> {
                do {
                    let (data, _) = try await session.oauthData(
                        for: request,
                        redirects: .validated,
                        validator: OAuthURLPolicy(),
                        timeout: .seconds(30)
                    )
                    return .success(data)
                } catch {
                    return .failure(error)
                }
            }

            #expect(await eventually { server.acceptedCount >= 1 })
            fetchTask.cancel()

            switch await fetchTask.value {
            case .success:
                Issue.record("Expected cancelled credentialed fetch to throw")
            case .failure(let error):
                #expect(error is CancellationError, "Expected CancellationError, got \(error)")
            }
            #expect(await eventually { server.disconnectedCount >= 1 })
        }

        @Test("Headless AuthorizationCodeFlow times out when authorization endpoint stalls headers", .timeLimit(.minutes(2)))
        func headlessAuthorizationSlowlorisHeadersTimesOut() async throws {
            let flow = AuthorizationCodeFlow()
            let redirectURI = URL(string: "https://app.example.com/callback")!

            for (index, timeout) in Self.slowlorisTimeouts.enumerated() {
                let isLast = index == Self.slowlorisTimeouts.count - 1
                let server = try SlowlorisHTTPServer()
                defer { server.stop() }
                server.setRoute("/authorize-stall", behavior: .stallHeaders)

                let session = URLSession(configuration: .ephemeral)
                defer { session.invalidateAndCancel() }

                let authURL = URL(string: "\(server.baseURL)/authorize-stall?response_type=code&state=s1")!
                var timedOut = false
                await OAuthFetchLimits.$timeout.withValue(timeout) {
                    do {
                        _ = try await flow.perform(
                            authorizationURL: authURL,
                            redirectURI: redirectURI,
                            state: "s1",
                            delegate: nil,
                            session: session
                        )
                        Issue.record("Expected headless authorization request to time out")
                    } catch let error as URLError {
                        #expect(error.code == .timedOut)
                        timedOut = error.code == .timedOut
                    } catch {
                        Issue.record("Expected URLError(.timedOut), got \(error)")
                    }
                }
                guard timedOut else { return }

                let accepted = await eventually(within: isLast ? .seconds(30) : .milliseconds(500)) {
                    server.acceptedCount >= 1
                }
                if !accepted && !isLast { continue }

                #expect(accepted)
                #expect(await eventually { server.disconnectedCount >= 1 })
                return
            }
        }

        @Test("Cancelling headless AuthorizationCodeFlow throws CancellationError", .timeLimit(.minutes(2)))
        func headlessAuthorizationCancellationThrowsCancellationError() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            server.setRoute("/authorize-cancel", behavior: .stallHeaders)

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let flow = AuthorizationCodeFlow()
            let authURL = URL(string: "\(server.baseURL)/authorize-cancel?response_type=code&state=sc")!
            let redirectURI = URL(string: "https://app.example.com/callback")!

            let task = Task<Result<String, any Error>, Never> {
                do {
                    return .success(
                        try await flow.perform(
                            authorizationURL: authURL,
                            redirectURI: redirectURI,
                            state: "sc",
                            delegate: nil,
                            session: session
                        )
                    )
                } catch {
                    return .failure(error)
                }
            }

            #expect(await eventually { server.acceptedCount >= 1 })
            task.cancel()

            switch await task.value {
            case .success:
                Issue.record("Expected cancelled headless authorization request to throw")
            case .failure(let error):
                #expect(error is CancellationError, "Expected CancellationError, got \(error)")
            }
            #expect(await eventually { server.disconnectedCount >= 1 })
        }

        @Test("Headless AuthorizationCodeFlow discards oversized 200 body without buffering it", .timeLimit(.minutes(2)))
        func headlessAuthorizationOversized200AbortsBodyEarly() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            // Stream 32 KiB chunks indefinitely until the client aborts after reading headers.
            server.setRoute("/authorize-big", behavior: .chunkedStream(totalBytes: nil, chunkSize: 32 << 10))

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let flow = AuthorizationCodeFlow()
            let authURL = URL(string: "\(server.baseURL)/authorize-big?response_type=code&state=s2")!
            let redirectURI = URL(string: "https://app.example.com/callback")!

            let error = await #expect(throws: OAuthAuthorizationError.self) {
                _ = try await flow.perform(
                    authorizationURL: authURL,
                    redirectURI: redirectURI,
                    state: "s2",
                    delegate: nil,
                    session: session
                )
            }
            #expect(error == .authorizationResponseMissingRedirectLocation)
            // Because the server never terminates the chunked stream on its own,
            // observing a server-side disconnect before server.stop() proves early abort.
            #expect(await eventually { server.disconnectedCount >= 1 })
        }

        @Test("Headless AuthorizationCodeFlow extracts code from 302 Location without following redirect", .timeLimit(.minutes(2)))
        func headlessAuthorizationRedirectSucceeds() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            let redirectURI = URL(string: "https://app.example.com/callback")!
            server.setRoute(
                "/authorize-ok",
                behavior: .redirect(
                    location: "\(redirectURI.absoluteString)?code=headless-code&state=s3",
                    body: Data("<html><body>Redirecting...</body></html>".utf8)
                )
            )

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let flow = AuthorizationCodeFlow()
            let authURL = URL(string: "\(server.baseURL)/authorize-ok?response_type=code&state=s3")!

            let code = try await flow.perform(
                authorizationURL: authURL,
                redirectURI: redirectURI,
                state: "s3",
                delegate: nil,
                session: session
            )
            #expect(code == "headless-code")
        }

        @Test("Headless AuthorizationCodeFlow handles 302 with slowloris trickling body without hanging", .timeLimit(.minutes(2)))
        func headlessAuthorizationSlowlorisRedirectDoesNotHang() async throws {
            let redirectURI = URL(string: "https://app.example.com/callback")!
            let flow = AuthorizationCodeFlow()

            #if canImport(FoundationNetworking)
                // swift-corelibs-foundation buffers a 3xx body until EOF before invoking
                // willPerformHTTPRedirection or didReceive response, so oauthPerform's
                // bounded timeout is what guarantees the request never hangs indefinitely.
                for (index, timeout) in Self.slowlorisTimeouts.enumerated() {
                    let isLast = index == Self.slowlorisTimeouts.count - 1
                    let server = try SlowlorisHTTPServer()
                    defer { server.stop() }
                    server.setRoute(
                        "/authorize-redirect-slow",
                        behavior: .redirectTrickleBody(
                            location: "\(redirectURI.absoluteString)?code=headless-code&state=s4",
                            interval: .milliseconds(100)
                        )
                    )

                    let session = URLSession(configuration: .ephemeral)
                    defer { session.invalidateAndCancel() }

                    let authURL = URL(string: "\(server.baseURL)/authorize-redirect-slow?response_type=code&state=s4")!
                    let error = await #expect(throws: URLError.self) {
                        _ = try await OAuthFetchLimits.$timeout.withValue(timeout) {
                            try await flow.perform(
                                authorizationURL: authURL,
                                redirectURI: redirectURI,
                                state: "s4",
                                delegate: nil,
                                session: session
                            )
                        }
                    }
                    #expect(error?.code == .timedOut)
                    guard error?.code == .timedOut else { return }

                    let accepted = await eventually(within: isLast ? .seconds(30) : .milliseconds(500)) {
                        server.acceptedCount >= 1
                    }
                    if !accepted && !isLast { continue }

                    #expect(accepted)
                    #expect(await eventually { server.disconnectedCount >= 1 })
                    return
                }
            #else
                let server = try SlowlorisHTTPServer()
                defer { server.stop() }
                server.setRoute(
                    "/authorize-redirect-slow",
                    behavior: .redirectTrickleBody(
                        location: "\(redirectURI.absoluteString)?code=headless-code&state=s4",
                        interval: .milliseconds(100)
                    )
                )

                let session = URLSession(configuration: .ephemeral)
                defer { session.invalidateAndCancel() }

                let authURL = URL(string: "\(server.baseURL)/authorize-redirect-slow?response_type=code&state=s4")!
                // On Apple platforms, DarwinStreamingTaskDelegate resolves directly from
                // willPerformHTTPRedirection as soon as headers arrive without waiting for the 30s timeout.
                let code = try await OAuthFetchLimits.$timeout.withValue(.seconds(30)) {
                    try await flow.perform(
                        authorizationURL: authURL,
                        redirectURI: redirectURI,
                        state: "s4",
                        delegate: nil,
                        session: session
                    )
                }
                #expect(code == "headless-code")
                #expect(await eventually { server.acceptedCount >= 1 })
                #expect(await eventually { server.disconnectedCount >= 1 })
            #endif
        }

        @Test("Headless AuthorizationCodeFlow aborts slowloris 200 body immediately without waiting for timeout", .timeLimit(.minutes(2)))
        func headlessAuthorizationSlowloris200BodyAbortsImmediately() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            server.setRoute("/authorize-200-slow", behavior: .trickleBody(interval: .milliseconds(100)))

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let flow = AuthorizationCodeFlow()
            let authURL = URL(string: "\(server.baseURL)/authorize-200-slow?response_type=code&state=s5")!
            let redirectURI = URL(string: "https://app.example.com/callback")!

            let error = await #expect(throws: OAuthAuthorizationError.self) {
                _ = try await OAuthFetchLimits.$timeout.withValue(.seconds(30)) {
                    try await flow.perform(
                        authorizationURL: authURL,
                        redirectURI: redirectURI,
                        state: "s5",
                        delegate: nil,
                        session: session
                    )
                }
            }
            #expect(error == .authorizationResponseMissingRedirectLocation)
            #expect(await eventually { server.disconnectedCount >= 1 })
        }

        @Test("oauthResponse with validated redirects follows 302 to 200 and cancels response body", .timeLimit(.minutes(2)))
        func oauthResponseValidatedRedirectFollowsTo200AndCancelsBody() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            server.setRoute(
                "/redirect-to-200",
                behavior: .redirect(location: "\(server.baseURL)/final-200", body: Data())
            )
            server.setRoute("/final-200", behavior: .trickleBody(interval: .milliseconds(100)))

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let request = URLRequest(url: URL(string: "\(server.baseURL)/redirect-to-200")!)
            let response = try await session.oauthResponse(
                for: request,
                redirects: .validated,
                validator: OAuthURLPolicy(),
                timeout: .seconds(30)
            )
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 200)
            #expect(http.url?.path == "/final-200")
            #expect(await eventually { server.acceptedCount >= 2 })
            #expect(await eventually { server.disconnectedCount >= 2 })
            #expect(server.requestedPaths == ["/redirect-to-200", "/final-200"])
        }

        @Test("oauthResponse with validated redirects follows allowed 302 and stops at disallowed 302", .timeLimit(.minutes(2)))
        func oauthResponseValidatedRedirectDeclinesDisallowedSecondHop() async throws {
            let disallowedTarget = "http://169.254.169.254/blocked"
            #if canImport(FoundationNetworking)
                // swift-corelibs-foundation buffers a declined 3xx body until EOF before
                // delivering headers, so oauthResponse relies on timeout to avoid hanging.
                for (index, timeout) in Self.slowlorisTimeouts.enumerated() {
                    let isLast = index == Self.slowlorisTimeouts.count - 1
                    let server = try SlowlorisHTTPServer()
                    defer { server.stop() }
                    server.setRoute(
                        "/hop-1",
                        behavior: .redirect(location: "\(server.baseURL)/hop-2", body: Data())
                    )
                    server.setRoute(
                        "/hop-2",
                        behavior: .redirectTrickleBody(location: disallowedTarget, interval: .milliseconds(100))
                    )

                    let session = URLSession(configuration: .ephemeral)
                    defer { session.invalidateAndCancel() }

                    let request = URLRequest(url: URL(string: "\(server.baseURL)/hop-1")!)
                    let error = await #expect(throws: URLError.self) {
                        _ = try await session.oauthResponse(
                            for: request,
                            redirects: .validated,
                            validator: OAuthURLPolicy(),
                            timeout: timeout
                        )
                    }
                    #expect(error?.code == .timedOut)
                    guard error?.code == .timedOut else { return }

                    let acceptedBoth = await eventually(within: isLast ? .seconds(30) : .milliseconds(500)) {
                        server.acceptedCount >= 2
                    }
                    if !acceptedBoth && !isLast { continue }

                    #expect(acceptedBoth)
                    #expect(await eventually { server.disconnectedCount >= 2 })
                    #expect(server.requestedPaths == ["/hop-1", "/hop-2"])
                    return
                }
            #else
                let server = try SlowlorisHTTPServer()
                defer { server.stop() }
                server.setRoute(
                    "/hop-1",
                    behavior: .redirect(location: "\(server.baseURL)/hop-2", body: Data())
                )
                server.setRoute(
                    "/hop-2",
                    behavior: .redirectTrickleBody(location: disallowedTarget, interval: .milliseconds(100))
                )

                let session = URLSession(configuration: .ephemeral)
                defer { session.invalidateAndCancel() }

                let request = URLRequest(url: URL(string: "\(server.baseURL)/hop-1")!)
                // On Apple platforms, DarwinStreamingTaskDelegate follows hop-1 and resolves
                // immediately from willPerformHTTPRedirection when hop-2 is declined.
                let response = try await session.oauthResponse(
                    for: request,
                    redirects: .validated,
                    validator: OAuthURLPolicy(),
                    timeout: .seconds(30)
                )
                let http = try #require(response as? HTTPURLResponse)
                #expect(http.statusCode == 302)
                #expect(http.url?.path == "/hop-2")
                #expect(http.value(forHTTPHeaderField: "Location") == disallowedTarget)
                #expect(await eventually { server.acceptedCount >= 2 })
                #expect(await eventually { server.disconnectedCount >= 2 })
                #expect(server.requestedPaths == ["/hop-1", "/hop-2"])
            #endif
        }

        @Test("oauthResponse with validated redirects returns finite disallowed second-hop 302 on all platforms", .timeLimit(.minutes(2)))
        func oauthResponseValidatedRedirectDeclinesDisallowedSecondHopFinite() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            let disallowedTarget = "http://169.254.169.254/blocked"
            server.setRoute(
                "/hop-1",
                behavior: .redirect(location: "\(server.baseURL)/hop-2", body: Data())
            )
            server.setRoute(
                "/hop-2",
                behavior: .redirect(location: disallowedTarget, body: Data("<html>redirect</html>".utf8))
            )

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let request = URLRequest(url: URL(string: "\(server.baseURL)/hop-1")!)
            let response = try await session.oauthResponse(
                for: request,
                redirects: .validated,
                validator: OAuthURLPolicy(),
                timeout: .seconds(30)
            )
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 302)
            #expect(http.url?.path == "/hop-2")
            #expect(http.value(forHTTPHeaderField: "Location") == disallowedTarget)
            #expect(await eventually { server.acceptedCount >= 2 })
            #expect(await eventually { server.disconnectedCount >= 2 })
            #expect(server.requestedPaths == ["/hop-1", "/hop-2"])
        }

        @Test("oauthResponse propagates pre-header transport error when server closes socket immediately", .timeLimit(.minutes(2)))
        func oauthResponsePropagatesPreHeaderTransportError() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            server.setRoute("/drop", behavior: .closeImmediately)

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let request = URLRequest(url: URL(string: "\(server.baseURL)/drop")!)
            let error = await #expect(throws: URLError.self) {
                _ = try await session.oauthResponse(
                    for: request,
                    redirects: .none,
                    validator: OAuthURLPolicy(),
                    timeout: .seconds(30)
                )
            }
            #expect(error?.code != .timedOut)
            #expect(error?.code != .cancelled)
            #expect(await eventually { server.acceptedCount >= 1 })
            #expect(await eventually { server.disconnectedCount >= 1 })
        }

        @Test("oauthResponse with credentialed httpAdditionalHeaders handles declined 3xx and tears down temporary session", .timeLimit(.minutes(2)))
        func oauthResponseCredentialedSessionNoneRedirectsAndTeardown() async throws {
            let redirectTarget = "https://app.example.com/callback?code=ok"
            #if canImport(FoundationNetworking)
                for (index, timeout) in Self.slowlorisTimeouts.enumerated() {
                    let isLast = index == Self.slowlorisTimeouts.count - 1
                    let server = try SlowlorisHTTPServer()
                    defer { server.stop() }
                    server.setRoute(
                        "/cred-302",
                        behavior: .redirectTrickleBody(location: redirectTarget, interval: .milliseconds(100))
                    )

                    let configuration = URLSessionConfiguration.ephemeral
                    configuration.httpAdditionalHeaders = [
                        "Authorization": "Bearer secret-header",
                        "Cookie": "sid=secret",
                    ]
                    let session = URLSession(configuration: configuration)
                    defer { session.invalidateAndCancel() }

                    let request = URLRequest(url: URL(string: "\(server.baseURL)/cred-302")!)
                    let error = await #expect(throws: URLError.self) {
                        _ = try await session.oauthResponse(
                            for: request,
                            redirects: .none,
                            validator: OAuthURLPolicy(),
                            timeout: timeout
                        )
                    }
                    #expect(error?.code == .timedOut)
                    guard error?.code == .timedOut else { return }

                    let accepted = await eventually(within: isLast ? .seconds(30) : .milliseconds(500)) {
                        server.acceptedCount >= 1
                    }
                    if !accepted && !isLast { continue }

                    #expect(accepted)
                    #expect(await eventually { server.disconnectedCount >= 1 })
                    #expect(server.receivedHeaders(forPath: "/cred-302")?["authorization"] == "Bearer secret-header")
                    #expect(server.receivedHeaders(forPath: "/cred-302")?["cookie"] == "sid=secret")
                    #expect(session.configuration.httpAdditionalHeaders?["Authorization"] as? String == "Bearer secret-header")
                    return
                }
            #else
                let server = try SlowlorisHTTPServer()
                defer { server.stop() }
                server.setRoute(
                    "/cred-302",
                    behavior: .redirectTrickleBody(location: redirectTarget, interval: .milliseconds(100))
                )

                let configuration = URLSessionConfiguration.ephemeral
                configuration.httpAdditionalHeaders = [
                    "Authorization": "Bearer secret-header",
                    "Cookie": "sid=secret",
                ]
                let session = URLSession(configuration: configuration)
                defer { session.invalidateAndCancel() }

                let request = URLRequest(url: URL(string: "\(server.baseURL)/cred-302")!)
                let response = try await session.oauthResponse(
                    for: request,
                    redirects: .none,
                    validator: OAuthURLPolicy(),
                    timeout: .seconds(30)
                )
                let http = try #require(response as? HTTPURLResponse)
                #expect(http.statusCode == 302)
                #expect(http.value(forHTTPHeaderField: "Location") == redirectTarget)
                #expect(await eventually { server.acceptedCount >= 1 })
                #expect(await eventually { server.disconnectedCount >= 1 })
                #expect(server.receivedHeaders(forPath: "/cred-302")?["authorization"] == "Bearer secret-header")
                #expect(server.receivedHeaders(forPath: "/cred-302")?["cookie"] == "sid=secret")
                #expect(session.configuration.httpAdditionalHeaders?["Authorization"] as? String == "Bearer secret-header")
            #endif
        }

        @Test("oauthResponse with credentialed httpAdditionalHeaders returns finite declined 302 on all platforms", .timeLimit(.minutes(2)))
        func oauthResponseCredentialedSessionNoneRedirectsFinite() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            let disallowedServer = try SlowlorisHTTPServer()
            defer { disallowedServer.stop() }
            let redirectTarget = "\(disallowedServer.baseURL)/must-not-follow"
            server.setRoute(
                "/cred-302",
                behavior: .redirect(location: redirectTarget, body: Data("<html>redirect</html>".utf8))
            )
            disallowedServer.setRoute(
                "/must-not-follow",
                behavior: .fixed(contentLength: 2, body: Data("ok".utf8))
            )

            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpAdditionalHeaders = [
                "Authorization": "Bearer secret-header",
                "Cookie": "sid=secret",
            ]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }

            let request = URLRequest(url: URL(string: "\(server.baseURL)/cred-302")!)
            let response = try await session.oauthResponse(
                for: request,
                redirects: .none,
                validator: OAuthURLPolicy(),
                timeout: .seconds(30)
            )
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 302)
            #expect(http.value(forHTTPHeaderField: "Location") == redirectTarget)
            #expect(await eventually { server.acceptedCount >= 1 })
            #expect(await eventually { server.disconnectedCount >= 1 })
            #expect(disallowedServer.acceptedCount == 0)
            #expect(server.receivedHeaders(forPath: "/cred-302")?["authorization"] == "Bearer secret-header")
            #expect(server.receivedHeaders(forPath: "/cred-302")?["cookie"] == "sid=secret")
            #expect(session.configuration.httpAdditionalHeaders?["Authorization"] as? String == "Bearer secret-header")
        }

        @Test("oauthData returns empty Data and 3xx response on declined finite redirects across all platforms", .timeLimit(.minutes(2)))
        func oauthDataFiniteDeclined3xxReturnsEmptyDataOnAllPlatforms() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            let redirectTarget = "http://169.254.169.254/blocked"
            // Body intentionally exceeds maximumResponseBytes (16 bytes) so both Darwin and Linux
            // prove declined 3xx responses short-circuit to (Data(), response) without body checks.
            server.setRoute(
                "/declined-302",
                behavior: .redirect(location: redirectTarget, body: Data(repeating: 0x58, count: 256))
            )

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let (dataNone, respNone) = try await session.oauthData(
                for: URLRequest(url: URL(string: "\(server.baseURL)/declined-302")!),
                redirects: .none,
                validator: OAuthURLPolicy(),
                timeout: .seconds(30),
                maximumResponseBytes: 16
            )
            #expect(dataNone.isEmpty)
            #expect((respNone as? HTTPURLResponse)?.statusCode == 302)
            #expect((respNone as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location") == redirectTarget)

            let (dataValidated, respValidated) = try await session.oauthData(
                for: URLRequest(url: URL(string: "\(server.baseURL)/declined-302")!),
                redirects: .validated,
                validator: OAuthURLPolicy(),
                timeout: .seconds(30),
                maximumResponseBytes: 16
            )
            #expect(dataValidated.isEmpty)
            #expect((respValidated as? HTTPURLResponse)?.statusCode == 302)
            #expect((respValidated as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location") == redirectTarget)
        }

        @Test("oauthData clamps extreme timeout durations without trapping on overflow", .timeLimit(.minutes(2)))
        func oauthDataClampsExtremeTimeoutWithoutTrapping() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            server.setRoute("/ok", behavior: .fixed(contentLength: 2, body: Data("ok".utf8)))

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let (data, response) = try await session.oauthData(
                for: URLRequest(url: URL(string: "\(server.baseURL)/ok")!),
                redirects: .none,
                validator: OAuthURLPolicy(),
                timeout: .seconds(Int64.max)
            )
            #expect(data == Data("ok".utf8))
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
        }
    #endif

    #if !canImport(FoundationNetworking)
        @Test("ServerCard.fetch short-circuits declined 3xx redirects with trickling bodies without hanging on Apple platforms", .timeLimit(.minutes(2)))
        func serverCardFetchShortCircuitsDeclined3xxWithTricklingBody() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            // Declined redirect to a private IP whose body trickles indefinitely; DarwinStreamingTaskDelegate
            // must cancel and resolve immediately on willPerformHTTPRedirection instead of waiting on the body.
            server.setRoute(
                "/.well-known/mcp.json",
                behavior: .redirectTrickleBody(
                    location: "http://169.254.169.254/metadata",
                    interval: .milliseconds(50)
                )
            )

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let url = URL(string: "\(server.baseURL)/.well-known/mcp.json")!
            let error = await #expect(throws: ServerCardError.self) {
                _ = try await ServerCard.fetch(from: url, ifNoneMatch: nil, session: session)
            }
            #expect(error?.reason == .insecureURL)
        }
    #endif

    #if !canImport(FoundationNetworking)
        @Test("oauthData on Apple platforms resolves declined 3xx slowloris and oversized bodies immediately without buffering", .timeLimit(.minutes(2)))
        func oauthDataDeclined3xxSlowlorisAndOversizedResolveImmediately() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            let disallowedTarget = "http://169.254.169.254/blocked"
            let noneTarget = "https://app.example.com/callback?code=declined"

            server.setRoute(
                "/none-slow",
                behavior: .redirectTrickleBody(location: noneTarget, interval: .milliseconds(100))
            )
            server.setRoute(
                "/none-oversized",
                behavior: .redirectChunkedStream(location: noneTarget, totalBytes: nil, chunkSize: 32 << 10)
            )
            server.setRoute(
                "/validated-slow",
                behavior: .redirectTrickleBody(location: disallowedTarget, interval: .milliseconds(100))
            )
            server.setRoute(
                "/validated-oversized",
                behavior: .redirectChunkedStream(location: disallowedTarget, totalBytes: nil, chunkSize: 32 << 10)
            )

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let cases: [(path: String, policy: OAuthRedirectGuard.Policy, expectedLocation: String)] = [
                ("/none-slow", .none, noneTarget),
                ("/none-oversized", .none, noneTarget),
                ("/validated-slow", .validated, disallowedTarget),
                ("/validated-oversized", .validated, disallowedTarget),
            ]

            for (index, testCase) in cases.enumerated() {
                let request = URLRequest(url: URL(string: "\(server.baseURL)\(testCase.path)")!)
                let (data, response) = try await session.oauthData(
                    for: request,
                    redirects: testCase.policy,
                    validator: OAuthURLPolicy(),
                    timeout: .seconds(30)
                )
                let http = try #require(response as? HTTPURLResponse)
                #expect(http.statusCode == 302)
                #expect(http.value(forHTTPHeaderField: "Location") == testCase.expectedLocation)
                #expect(data.isEmpty)

                let expectedCount = index + 1
                #expect(await eventually { server.acceptedCount >= expectedCount })
                #expect(await eventually { server.disconnectedCount >= expectedCount })
            }
        }
    #endif

    // SlowlorisHTTPServer uses POSIX sockets.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test("Pre-cancelled oauthData and oauthResponse calls with zero timeout throw CancellationError", .timeLimit(.minutes(2)))
        func preCancelledOAuthCallsWithZeroTimeoutThrowCancellationError() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            server.setRoute("/never-reached", behavior: .stallHeaders)

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            let request = URLRequest(url: URL(string: "\(server.baseURL)/never-reached")!)

            let dataTask = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await session.oauthData(
                    for: request,
                    redirects: .validated,
                    validator: OAuthURLPolicy(),
                    timeout: .zero
                )
            }
            await #expect(throws: CancellationError.self) {
                _ = try await dataTask.value
            }

            let responseTask = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await session.oauthResponse(
                    for: request,
                    redirects: .none,
                    validator: OAuthURLPolicy(),
                    timeout: .zero
                )
            }
            await #expect(throws: CancellationError.self) {
                _ = try await responseTask.value
            }

            #expect(server.acceptedCount == 0)
        }

        @Test("oauthData with maximumResponseBytes 0 allows 0-byte response and rejects 1-byte response", .timeLimit(.minutes(2)))
        func zeroMaximumResponseBytesAllowsEmptyAndRejectsOneByte() async throws {
            let server = try SlowlorisHTTPServer()
            defer { server.stop() }
            server.setRoute("/empty", behavior: .fixed(contentLength: 0, body: Data()))
            server.setRoute("/one-byte-cl", behavior: .fixed(contentLength: 1, body: Data("x".utf8)))
            server.setRoute("/one-byte-chunked", behavior: .chunkedData(Data("x".utf8), chunkSize: 1))

            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            for limit in [0, -1] {
                let (data, response) = try await session.oauthData(
                    for: URLRequest(url: URL(string: "\(server.baseURL)/empty")!),
                    redirects: .validated,
                    validator: OAuthURLPolicy(),
                    maximumResponseBytes: limit
                )
                #expect((response as? HTTPURLResponse)?.statusCode == 200)
                #expect(data.isEmpty)
            }

            for path in ["/one-byte-cl", "/one-byte-chunked"] {
                do {
                    _ = try await session.oauthData(
                        for: URLRequest(url: URL(string: "\(server.baseURL)\(path)")!),
                        redirects: .validated,
                        validator: OAuthURLPolicy(),
                        maximumResponseBytes: 0
                    )
                    Issue.record("Expected 1-byte response at \(path) to fail with maximumResponseBytes: 0")
                } catch let error as URLError {
                    #expect(error.code == .dataLengthExceedsMaximum)
                    #expect(error.localizedDescription.contains("0 bytes"))
                } catch {
                    Issue.record("Expected URLError(.dataLengthExceedsMaximum), got \(error)")
                }
            }
        }
    #endif

    @Test("Oversized Content-Length header is rejected when expectedContentLength is unknown", .timeLimit(.minutes(2)))
    func oversizedContentLengthHeaderRejectedWhenExpectedContentLengthUnknown() async throws {
        let url = URL(string: "https://example.com/metadata")!
        let oversized = try #require(
            UnknownExpectedLengthHTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": " 1025 "]
            )
        )
        #expect(oversized.expectedContentLength == -1)

        // Direct boundary checks on the shared declared-length validator.
        try OAuthFetchLimits.validateDeclaredResponseLength(oversized, maximumResponseBytes: 1025)
        do {
            try OAuthFetchLimits.validateDeclaredResponseLength(oversized, maximumResponseBytes: 1024)
            Issue.record("Expected Content-Length 1025 to fail against 1024-byte cap")
        } catch let error as URLError {
            #expect(error.code == .dataLengthExceedsMaximum)
            #expect(error.localizedDescription.contains("1024"))
        }

        let oneByte = try #require(
            UnknownExpectedLengthHTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "1"]
            )
        )
        #expect(oneByte.expectedContentLength == -1)
        do {
            try OAuthFetchLimits.validateDeclaredResponseLength(oneByte, maximumResponseBytes: 0)
            Issue.record("Expected Content-Length 1 to fail against 0-byte cap")
        } catch let error as URLError {
            #expect(error.code == .dataLengthExceedsMaximum)
            #expect(error.localizedDescription.contains("0 bytes"))
        }

        // End-to-end verification through `URLSession.oauthData` with an isolated URLProtocol
        // delivering the oversized-header response and an empty body. Direct calls above bind
        // the `expectedContentLength == -1` Content-Length header fallback on every platform;
        // on Darwin, CFNetwork re-bridges HTTPURLResponse across URLProtocol so this block
        // verifies pre-body declared-length rejection end-to-end (and exercises the subclass
        // `-1` path end-to-end on swift-corelibs-foundation).
        #if swift(>=6.1)
            let (session, key) = makeIsolatedSession()
            defer { session.invalidateAndCancel() }
            await IsolatedMockURLProtocol.setHandler(key: key) { _ in
                (oversized, Data())
            }
            do {
                _ = try await session.oauthData(
                    for: URLRequest(url: url),
                    redirects: .none,
                    validator: OAuthURLPolicy(),
                    maximumResponseBytes: 1024
                )
                Issue.record("Expected oauthData to reject oversized Content-Length header when expectedContentLength is unknown")
            } catch let error as URLError {
                #expect(error.code == .dataLengthExceedsMaximum)
                #expect(error.localizedDescription.contains("1024"))
            }
        #endif
    }

    // SlowlorisHTTPServer uses POSIX sockets.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test("oauthResponse with credentialed httpAdditionalHeaders strips credentials on cross-origin validated redirect", .timeLimit(.minutes(2)))
        func oauthResponseCredentialedSessionStripsCredentialsCrossOrigin() async throws {
            let originServer = try SlowlorisHTTPServer()
            defer { originServer.stop() }
            let otherOriginServer = try SlowlorisHTTPServer()
            defer { otherOriginServer.stop() }
            #expect(originServer.port != otherOriginServer.port)

            originServer.setRoute(
                "/cross-origin",
                behavior: .redirect(location: "\(otherOriginServer.baseURL)/target", body: Data())
            )
            otherOriginServer.setRoute("/target", behavior: .trickleBody(interval: .milliseconds(100)))

            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpAdditionalHeaders = [
                "Authorization": "Bearer secret-header",
                "Cookie": "sid=secret",
                "X-Trace-ID": "trace-123",
            ]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }

            let request = URLRequest(url: URL(string: "\(originServer.baseURL)/cross-origin")!)
            let response = try await session.oauthResponse(
                for: request,
                redirects: .validated,
                validator: OAuthURLPolicy(),
                timeout: .seconds(30)
            )
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 200)
            #expect(http.url?.path == "/target")
            #expect(http.url?.port == otherOriginServer.port)

            #expect(await eventually { originServer.acceptedCount >= 1 })
            #expect(await eventually { otherOriginServer.acceptedCount >= 1 })
            #expect(await eventually { originServer.disconnectedCount >= 1 })
            #expect(await eventually { otherOriginServer.disconnectedCount >= 1 })

            let originHeaders = originServer.receivedHeaders(forPath: "/cross-origin")
            #expect(originHeaders?["authorization"] == "Bearer secret-header")
            #expect(originHeaders?["cookie"] == "sid=secret")
            #expect(originHeaders?["x-trace-id"] == "trace-123")

            let targetHeaders = otherOriginServer.receivedHeaders(forPath: "/target")
            #expect(targetHeaders?["authorization"] == nil)
            #expect(targetHeaders?["cookie"] == nil)
            #expect(targetHeaders?["x-trace-id"] == "trace-123")
            #expect(session.configuration.httpAdditionalHeaders?["Authorization"] as? String == "Bearer secret-header")
        }
    #endif

    // MARK: - H4: SecureEnclaveSigning off-pool execution

    #if canImport(CryptoKit)
        /// Sendable reference box wrapping a `Mutex` so Swift 6.1 tasks can safely share
        /// mutable state across `@Sendable` closures without capturing noncopyable `Mutex`.
        private final class LockedBox<Value: Sendable>: Sendable {
            private let mutex: Mutex<Value>

            init(_ value: Value) {
                self.mutex = Mutex(value)
            }

            var value: Value {
                get { mutex.withLock { $0 } }
                set { mutex.withLock { $0 = newValue } }
            }

            func withLock<R: Sendable>(_ body: (inout Value) -> R) -> R {
                mutex.withLock { body(&$0) }
            }
        }

        /// Idempotent one-shot semaphore signal for releasing a blocked worker thread at most once.
        private final class OneShotSignal: Sendable {
            private let semaphore = DispatchSemaphore(value: 0)
            private let signaled = Mutex(false)

            func wait() {
                semaphore.wait()
            }

            func signal() {
                let shouldSignal = signaled.withLock { already -> Bool in
                    if already { return false }
                    already = true
                    return true
                }
                if shouldSignal {
                    semaphore.signal()
                }
            }
        }

        @Test("SecureEnclave.P256.Signing.PrivateKey.signature(for:) remains synchronous in async contexts")
        func secureEnclaveSignatureRemainsSynchronousInAsyncContext() async {
            // Compile-time regression test: adding `public func signature(for data: Data) async throws`
            // on `SecureEnclave.P256.Signing.PrivateKey` would shadow CryptoKit's generic synchronous
            // `signature<D: DataProtocol>(for:)` here and break compilation without `await`.
            func signSynchronouslyInAsyncContext(
                _ key: SecureEnclave.P256.Signing.PrivateKey,
                data: Data
            ) async throws -> P256.Signing.ECDSASignature {
                try key.signature(for: data)
            }
            let asSigningKey: (SecureEnclave.P256.Signing.PrivateKey) -> any OAuthSigningKey = { $0 }
            _ = (signSynchronouslyInAsyncContext, asSigningKey)
        }

        @Test("SecureEnclaveSigning runs signing on dedicated non-cooperative queue and returns valid signature", .timeLimit(.minutes(2)))
        func secureEnclaveSigningRunsOffCooperativePool() async throws {
            let softwareKey = P256.Signing.PrivateKey()
            let message = Data("header.payload".utf8)
            let ranOnDedicatedQueue = LockedBox(false)

            let signature = try await SecureEnclaveSigning.sign(message) { input in
                dispatchPrecondition(condition: .onQueue(SecureEnclaveSigning.queue))
                ranOnDedicatedQueue.value = true
                return try softwareKey.signature(for: input)
            }

            #expect(ranOnDedicatedQueue.value)
            #expect(softwareKey.publicKey.isValidSignature(signature, for: message))
        }

        @Test("SecureEnclaveSigning skips signing and throws CancellationError when task is cancelled before start", .timeLimit(.minutes(2)))
        func secureEnclaveSigningRespectsPreCancellation() async throws {
            let invoked = LockedBox(false)
            let softwareKey = P256.Signing.PrivateKey()
            let queue = SecureEnclaveSigning.makeQueue(label: "test.secure-enclave.pre-cancel")

            let task = Task {
                // Cancel before calling sign.
                withUnsafeCurrentTask { $0?.cancel() }
                return try await SecureEnclaveSigning.sign(Data("abc".utf8), on: queue) { input in
                    invoked.value = true
                    return try softwareKey.signature(for: input)
                }
            }

            await #expect(throws: CancellationError.self) {
                _ = try await task.value
            }
            #expect(!invoked.value)
        }

        @Test("SecureEnclaveSigning cancels queued waiter immediately without waiting for in-flight signing", .timeLimit(.minutes(2)))
        func secureEnclaveSigningCancelsQueuedWaiterImmediately() async throws {
            let softwareKey = P256.Signing.PrivateKey()
            let queue = SecureEnclaveSigning.makeQueue(label: "test.secure-enclave.queued-cancel")
            let enteredQueue = LockedBox(false)
            let release = OneShotSignal()
            defer { release.signal() }
            let secondEnqueued = Flag()
            let secondInvoked = LockedBox(false)

            // Task 1 occupies the dedicated serial queue until `release.signal()` runs.
            let first = Task {
                try await SecureEnclaveSigning.sign(Data("first".utf8), on: queue) { input in
                    enteredQueue.value = true
                    release.wait()
                    return try softwareKey.signature(for: input)
                }
            }

            #expect(await eventually { enteredQueue.value })

            // Task 2 queues behind Task 1.
            let second = Task {
                try await SecureEnclaveSigning.sign(
                    Data("second".utf8),
                    on: queue,
                    onEnqueued: { Task { await secondEnqueued.set() } }
                ) { input in
                    secondInvoked.value = true
                    return try softwareKey.signature(for: input)
                }
            }

            // Wait deterministically until Task 2 is queued in `.waiting`, then cancel it while Task 1 is blocked.
            #expect(await eventually { await secondEnqueued.isSet })
            second.cancel()

            // Task 2 must fail with CancellationError BEFORE Task 1 is released.
            await #expect(throws: CancellationError.self) {
                _ = try await second.value
            }

            // Now release Task 1, drain the serial queue so Task 2's cancelled block has dequeued,
            // and verify Task 1 succeeds while Task 2's closure never ran.
            release.signal()
            let sig1 = try await first.value
            #expect(softwareKey.publicKey.isValidSignature(sig1, for: Data("first".utf8)))
            await withCheckedContinuation { continuation in
                queue.async { continuation.resume() }
            }
            #expect(!secondInvoked.value)
        }

        @Test("SecureEnclaveSigning cancels in-flight operation immediately and discards late result", .timeLimit(.minutes(2)))
        func secureEnclaveSigningCancelsInFlightOperationImmediately() async throws {
            let softwareKey = P256.Signing.PrivateKey()
            let queue = SecureEnclaveSigning.makeQueue(label: "test.secure-enclave.in-flight-cancel")
            let started = LockedBox(false)
            let finished = LockedBox(false)
            let release = OneShotSignal()
            defer { release.signal() }

            let task = Task {
                try await SecureEnclaveSigning.sign(Data("in-flight".utf8), on: queue) { input in
                    started.value = true
                    release.wait()
                    let signature = try softwareKey.signature(for: input)
                    finished.value = true
                    return signature
                }
            }

            // Wait until the closure is actively executing in `.running`.
            #expect(await eventually { started.value })
            task.cancel()

            // Caller must unwind immediately with CancellationError BEFORE the blocked IPC returns.
            await #expect(throws: CancellationError.self) {
                _ = try await task.value
            }

            // Release the blocked operation and drain the queue to confirm late completion is safely discarded.
            release.signal()
            await withCheckedContinuation { continuation in
                queue.async { continuation.resume() }
            }
            #expect(finished.value)
        }

        @Test("SecureEnclaveSigning propagates error thrown by signing operation", .timeLimit(.minutes(2)))
        func secureEnclaveSigningPropagatesOperationError() async throws {
            struct TestSigningError: Error, Equatable {}
            let queue = SecureEnclaveSigning.makeQueue(label: "test.secure-enclave.error")

            await #expect(throws: TestSigningError.self) {
                _ = try await SecureEnclaveSigning.sign(Data("boom".utf8), on: queue) { _ in
                    throw TestSigningError()
                }
            }
        }

        @Test("Per-signer SecureEnclaveSigning queues isolate a blocked key from other signers", .timeLimit(.minutes(2)))
        func secureEnclaveSigningPerSignerQueuesIsolateBlockedKeys() async throws {
            let key1 = P256.Signing.PrivateKey()
            let key2 = P256.Signing.PrivateKey()
            let queue1 = SecureEnclaveSigning.makeQueue(label: "test.secure-enclave.signer-1")
            let queue2 = SecureEnclaveSigning.makeQueue(label: "test.secure-enclave.signer-2")

            let key1Blocked = LockedBox(false)
            let releaseKey1 = OneShotSignal()
            defer { releaseKey1.signal() }

            let task1 = Task {
                try await SecureEnclaveSigning.sign(Data("msg1".utf8), on: queue1) { input in
                    key1Blocked.value = true
                    releaseKey1.wait()
                    return try key1.signature(for: input)
                }
            }

            #expect(await eventually { key1Blocked.value })

            // An unrelated signer on queue2 must complete immediately while queue1 is stalled.
            let sig2 = try await SecureEnclaveSigning.sign(Data("msg2".utf8), on: queue2) { input in
                dispatchPrecondition(condition: .onQueue(queue2))
                return try key2.signature(for: input)
            }
            #expect(key2.publicKey.isValidSignature(sig2, for: Data("msg2".utf8)))

            releaseKey1.signal()
            let sig1 = try await task1.value
            #expect(key1.publicKey.isValidSignature(sig1, for: Data("msg1".utf8)))
        }

        private struct MockOffPoolSigningKey: OffCooperativePoolSigningKey {
            private let underlying: P256.Signing.PrivateKey
            private let onOffPoolSign: (@Sendable () -> Void)?

            init(
                underlying: P256.Signing.PrivateKey = P256.Signing.PrivateKey(),
                onOffPoolSign: (@Sendable () -> Void)? = nil
            ) {
                self.underlying = underlying
                self.onOffPoolSign = onOffPoolSign
            }

            var publicKey: P256.Signing.PublicKey { underlying.publicKey }

            func signature(for data: Data) async throws -> P256.Signing.ECDSASignature {
                Issue.record("Expected OffCooperativePoolSigningKey to sign via signatureOffCooperativePool(for:)")
                return try underlying.signature(for: data)
            }

            func signatureOffCooperativePool(for data: Data) throws -> P256.Signing.ECDSASignature {
                onOffPoolSign?()
                return try underlying.signature(for: data)
            }
        }

        @Test("SecureEnclaveSigningQueue skips queue allocation for software keys and isolates per-signer queues")
        func secureEnclaveSigningQueueWiringForSoftwareAndOffPoolKeys() throws {
            let softwareQueue = SecureEnclaveSigningQueue(
                for: P256.Signing.PrivateKey(),
                label: "test.secure-enclave.software"
            )
            #expect(softwareQueue.dispatchQueue == nil)

            let softwareDPoP = DPoPProofSigner(configuration: .ephemeral())
            #expect(softwareDPoP.signingQueue.dispatchQueue == nil)

            let softwareJWT = OAuthConfiguration.TokenEndpointAuthentication.privateKeyJWT(
                clientID: "client-software",
                key: P256.Signing.PrivateKey()
            )
            #expect(softwareJWT.signingQueue?.dispatchQueue == nil)

            let dpop1 = DPoPProofSigner(configuration: OAuthConfiguration.DPoP(key: MockOffPoolSigningKey()))
            let dpop2 = DPoPProofSigner(configuration: OAuthConfiguration.DPoP(key: MockOffPoolSigningKey()))
            let dpopQueue1 = try #require(dpop1.signingQueue.dispatchQueue)
            let dpopQueue2 = try #require(dpop2.signingQueue.dispatchQueue)
            #expect(dpopQueue1 !== dpopQueue2)
            #expect(dpopQueue1 !== SecureEnclaveSigning.queue)
            #expect(dpopQueue2 !== SecureEnclaveSigning.queue)

            let jwt1 = OAuthConfiguration.TokenEndpointAuthentication.privateKeyJWT(
                clientID: "client-1",
                key: MockOffPoolSigningKey()
            )
            let jwt2 = OAuthConfiguration.TokenEndpointAuthentication.privateKeyJWT(
                clientID: "client-2",
                key: MockOffPoolSigningKey()
            )
            let jwtQueue1 = try #require(jwt1.signingQueue?.dispatchQueue)
            let jwtQueue2 = try #require(jwt2.signingQueue?.dispatchQueue)
            #expect(jwtQueue1 !== jwtQueue2)
            #expect(jwtQueue1 !== SecureEnclaveSigning.queue)
            #expect(jwtQueue2 !== SecureEnclaveSigning.queue)
        }

        @Test("DPoPProofSigner and privateKeyJWT forward distinct per-signer queues that isolate blocked keys", .timeLimit(.minutes(2)))
        func dpopAndPrivateKeyJWTSignersIsolateBlockedOffPoolKeys() async throws {
            // 1. DPoPProofSigner per-signer queue wiring and isolation
            let dpopKey1Blocked = LockedBox(false)
            let releaseDPoPKey1 = OneShotSignal()
            defer { releaseDPoPKey1.signal() }

            let dpopKey1 = MockOffPoolSigningKey {
                dispatchPrecondition(condition: .notOnQueue(SecureEnclaveSigning.queue))
                dpopKey1Blocked.value = true
                releaseDPoPKey1.wait()
            }
            let dpopKey2RanOffSharedQueue = LockedBox(false)
            let dpopKey2 = MockOffPoolSigningKey {
                dispatchPrecondition(condition: .notOnQueue(SecureEnclaveSigning.queue))
                dpopKey2RanOffSharedQueue.value = true
            }
            let dpopSigner1 = DPoPProofSigner(configuration: OAuthConfiguration.DPoP(key: dpopKey1))
            let dpopSigner2 = DPoPProofSigner(configuration: OAuthConfiguration.DPoP(key: dpopKey2))
            let targetURL = URL(string: "https://resource.example.com/mcp")!

            let dpopTask1 = Task {
                try await dpopSigner1.proof(method: "POST", url: targetURL, accessToken: nil, server: .resourceServer)
            }
            #expect(await eventually { dpopKey1Blocked.value })

            // Unrelated DPoP signer completes immediately while dpopSigner1 is blocked.
            let proof2 = try await dpopSigner2.proof(
                method: "POST", url: targetURL, accessToken: nil, server: .resourceServer
            )
            #expect(proof2.split(separator: ".").count == 3)
            #expect(dpopKey2RanOffSharedQueue.value)

            releaseDPoPKey1.signal()
            let proof1 = try await dpopTask1.value
            #expect(proof1.split(separator: ".").count == 3)

            // 2. privateKeyJWT per-signer queue wiring and isolation
            let jwtKey1Blocked = LockedBox(false)
            let releaseJWTKey1 = OneShotSignal()
            defer { releaseJWTKey1.signal() }

            let jwtKey1 = MockOffPoolSigningKey {
                dispatchPrecondition(condition: .notOnQueue(SecureEnclaveSigning.queue))
                jwtKey1Blocked.value = true
                releaseJWTKey1.wait()
            }
            let jwtKey2RanOffSharedQueue = LockedBox(false)
            let jwtKey2 = MockOffPoolSigningKey {
                dispatchPrecondition(condition: .notOnQueue(SecureEnclaveSigning.queue))
                jwtKey2RanOffSharedQueue.value = true
            }
            let jwtAuth1 = OAuthConfiguration.TokenEndpointAuthentication.privateKeyJWT(
                clientID: "client-1",
                key: jwtKey1
            )
            let jwtAuth2 = OAuthConfiguration.TokenEndpointAuthentication.privateKeyJWT(
                clientID: "client-2",
                key: jwtKey2
            )
            let tokenEndpoint = URL(string: "https://auth.example.com/token")!

            let jwtTask1 = Task {
                var request = URLRequest(url: tokenEndpoint)
                var body: [String: String] = [:]
                try await jwtAuth1.apply(
                    to: &request, bodyParameters: &body, tokenEndpoint: tokenEndpoint, issuer: "https://auth.example.com"
                )
                return body[OAuthParameterName.clientAssertion]
            }
            #expect(await eventually { jwtKey1Blocked.value })

            // Unrelated privateKeyJWT signer completes immediately while jwtAuth1 is blocked.
            var request2 = URLRequest(url: tokenEndpoint)
            var body2: [String: String] = [:]
            try await jwtAuth2.apply(
                to: &request2, bodyParameters: &body2, tokenEndpoint: tokenEndpoint, issuer: "https://auth.example.com"
            )
            #expect(body2[OAuthParameterName.clientAssertion]?.split(separator: ".").count == 3)
            #expect(jwtKey2RanOffSharedQueue.value)

            releaseJWTKey1.signal()
            let assertion1 = try await jwtTask1.value
            #expect(assertion1?.split(separator: ".").count == 3)
        }
    #endif

    // MARK: - Eventually.swift cancelled-task sleep/yield fix

    @Test("eventually inside a cancelled task yields cleanly and resolves when another task flips the flag", .timeLimit(.minutes(2)))
    func eventuallyInCancelledTaskYieldsAndResolves() async throws {
        let flag = Flag()
        let polls = Counter()

        let waiter = Task<Bool, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            #expect(Task.isCancelled)
            return await eventually {
                await polls.increment()
                return await flag.isSet
            }
        }

        #expect(await eventually { await polls.value >= 2 })
        await flag.set()

        let resolved = await waiter.value
        #expect(resolved)
    }

    @Test("eventually inside a cancelled task sleeps between polls instead of busy-spinning", .timeLimit(.minutes(2)))
    func eventuallyInCancelledTaskDoesNotBusySpin() async throws {
        let polls = Counter()

        let waiter = Task<Bool, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            #expect(Task.isCancelled)
            return await eventually(within: .milliseconds(50)) {
                await polls.increment()
                return false
            }
        }

        let resolved = await waiter.value
        #expect(!resolved)
        // Without the detached-sleep fix, 50ms of tight spinning produces thousands of polls.
        // With a 5ms detached sleep per iteration, 50ms allows ~10 polls (generous upper bound: 30).
        let count = await polls.value
        #expect(count > 0 && count < 30, "Expected bounded polling in cancelled task, got \(count) polls")
    }

    @Test("eventually exits promptly when an initially uncancelled task is cancelled mid-wait", .timeLimit(.minutes(2)))
    func eventuallyExitsPromptlyOnMidWaitCancellation() async throws {
        let entered = Flag()
        let postCancelPolls = Counter()
        let waiter = Task<Bool, Never> {
            await eventually(within: .seconds(300)) {
                await entered.set()
                if Task.isCancelled { await postCancelPolls.increment() }
                return false
            }
        }
        #expect(await eventually { await entered.isSet })
        waiter.cancel()
        let resolved = await waiter.value
        #expect(!resolved)
        #expect(await postCancelPolls.value <= 2)
    }
}
