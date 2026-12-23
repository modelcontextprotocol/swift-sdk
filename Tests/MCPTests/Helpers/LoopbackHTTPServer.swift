import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
    /// An HTTP/1.1 loopback server answering each path with a fixed response for tests
    /// that need a real `URLSession` (redirects, which swift-corelibs-foundation can't
    /// take from a `URLProtocol`, or persistent keep-alive connections).
    ///
    /// It listens on 127.0.0.1 and records the head and body of each request. By default
    /// (`keepAlive: false`) it serves one request per connection with `Connection: close`;
    /// pass `keepAlive: true` to serve multiple sequential requests per keep-alive connection
    /// across concurrent connections so pooled client connections remain open until the client
    /// closes or invalidates them.
    final class LoopbackHTTPServer: @unchecked Sendable {
        typealias Route = (status: Int, headers: [String: String], body: Data)

        /// A request the server read: its method and path, and its headers with
        /// lowercased names.
        struct Request: Sendable {
            let method: String
            let path: String
            let headers: [String: String]
            let body: Data
        }

        let port: Int
        private let socket: Int32
        private let keepAlive: Bool
        private let lock = NSLock()
        private var received: [Request] = []
        private var table: [String: Route] = [:]
        private var responder: (@Sendable (Request) -> Route?)?
        private var stopped = false
        private var listenerClosed = false
        private var activeWorkers = 0
        private var activeConnections: Set<Int32> = []

        /// The base URL, `http://127.0.0.1:<port>`.
        var baseURL: String { "http://127.0.0.1:\(port)" }
        /// The paths requested, in order.
        var requested: [String] { lock.withLock { received.map(\.path) } }
        /// The requests read, in order.
        var requests: [Request] { lock.withLock { received } }
        var routes: [String: Route] {
            get { lock.withLock { table } }
            set { lock.withLock { table = newValue } }
        }
        /// Answers a request before ``routes``, which answer when it returns `nil`.
        var respond: (@Sendable (Request) -> Route?)? {
            get { lock.withLock { responder } }
            set { lock.withLock { responder = newValue } }
        }

        private var isFullyClosed: Bool {
            lock.withLock { listenerClosed && activeWorkers == 0 && activeConnections.isEmpty }
        }

        init(keepAlive: Bool = false) throws {
            let (listener, assignedPort) = try LoopbackTCP.bindListener()
            self.socket = listener
            self.port = assignedPort
            self.keepAlive = keepAlive
            let thread = Thread { [self] in serve() }
            thread.start()
        }

        /// Reads one HTTP/1.1 request (head and `Content-Length` body) from `connection`,
        /// returning `nil` on EOF or read error before a complete request arrives.
        static func readRequest(from connection: Int32) -> Request? {
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            let separator = Data("\r\n\r\n".utf8)
            while data.range(of: separator) == nil {
                let count = LoopbackTCP.readOnce(connection, into: &buffer, count: buffer.count)
                guard count > 0 else { return nil }
                data.append(contentsOf: buffer[..<count])
            }
            let headEnd = data.range(of: separator)!
            let lines = String(decoding: data[..<headEnd.lowerBound], as: UTF8.self)
                .components(separatedBy: "\r\n")
            let requestLine = lines.first?.split(separator: " ") ?? []
            let method = requestLine.first.map(String.init) ?? ""
            let path = requestLine.dropFirst().first.map(String.init) ?? ""
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...]
                    .trimmingCharacters(in: .whitespaces)
            }
            // The body is read before the answer: closing a connection with unread
            // bytes resets it, and the client may lose the response.
            var body = Data(data[headEnd.upperBound...])
            let length = headers["content-length"].flatMap(Int.init) ?? 0
            while body.count < length {
                let count = LoopbackTCP.readOnce(
                    connection, into: &buffer, count: min(buffer.count, length - body.count))
                guard count > 0 else { return nil }
                body.append(contentsOf: buffer[..<count])
            }
            return Request(method: method, path: path, headers: headers, body: body)
        }

        /// Signals the accept loop to stop, shuts down any in-flight client sockets,
        /// and wakes the blocked `accept` call via a synchronous loopback connection.
        /// Idempotent; safe to call from `defer` inside `async` tests.
        func stop() {
            let shouldWake = lock.withLock { () -> Bool in
                let wasStopped = stopped
                stopped = true
                for fd in activeConnections {
                    _ = shutdown(fd, Int32(SHUT_RDWR))
                }
                return !wasStopped && !listenerClosed
            }
            if shouldWake {
                LoopbackTCP.wakeListener(onPort: port)
            }
        }

        /// Signals the server to stop and asynchronously waits up to `timeout` until
        /// the accept thread and all connection workers have closed their sockets.
        /// Returns `true` when fully closed before `timeout`.
        @discardableResult
        func stopAndWait(timeout: Duration = .seconds(30)) async -> Bool {
            stop()
            return await eventually(within: timeout) { self.isFullyClosed }
        }

        private func serve() {
            defer {
                _ = close(socket)
                lock.withLock { listenerClosed = true }
            }
            while true {
                let connection = LoopbackTCP.acceptConnection(on: socket)
                guard connection >= 0 else { return }
                let admitted = lock.withLock { () -> Bool in
                    guard !stopped else { return false }
                    activeConnections.insert(connection)
                    if keepAlive { activeWorkers += 1 }
                    return true
                }
                guard admitted else {
                    _ = close(connection)
                    return
                }
                if keepAlive {
                    let worker = Thread { [self] in
                        defer {
                            lock.withLock { _ = activeConnections.remove(connection) }
                            _ = close(connection)
                            lock.withLock { activeWorkers -= 1 }
                        }
                        handleKeepAlive(connection)
                    }
                    worker.start()
                } else {
                    _ = answerOnce(connection, allowKeepAlive: false)
                    lock.withLock { _ = activeConnections.remove(connection) }
                    _ = close(connection)
                }
            }
        }

        private func handleKeepAlive(_ connection: Int32) {
            while !lock.withLock({ stopped }) {
                guard answerOnce(connection, allowKeepAlive: true) else { return }
            }
        }

        private func answerOnce(_ connection: Int32, allowKeepAlive: Bool) -> Bool {
            guard let request = Self.readRequest(from: connection) else { return false }
            let (responder, route, isStopped) = lock.withLock {
                () -> ((@Sendable (Request) -> Route?)?, Route?, Bool) in
                received.append(request)
                return (self.responder, table[request.path], stopped)
            }
            let answer = responder?(request) ?? route ?? (404, [:], Data())
            let stayOpen =
                allowKeepAlive
                && !isStopped
                && request.headers["connection"]?.lowercased() != "close"
            let connectionHeader = stayOpen ? "keep-alive" : "close"
            var head =
                "HTTP/1.1 \(answer.status) Status\r\n"
                + "Content-Length: \(answer.body.count)\r\n"
                + "Connection: \(connectionHeader)\r\n"
            for (name, value) in answer.headers { head += "\(name): \(value)\r\n" }
            let response = Data((head + "\r\n").utf8) + answer.body
            guard LoopbackTCP.writeAll(response, to: connection) else { return false }
            return stayOpen
        }
    }
#endif
