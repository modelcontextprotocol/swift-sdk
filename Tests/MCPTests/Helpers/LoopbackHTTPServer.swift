import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// An HTTP/1.1 server answering each path with a fixed response, one request
/// per connection, for tests that need a real `URLSession` (redirects, which
/// swift-corelibs-foundation can't take from a `URLProtocol`).
///
/// It listens on 127.0.0.1 and records the head of each request.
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
    private let lock = NSLock()
    private var received: [Request] = []
    private var table: [String: Route] = [:]
    private var responder: (@Sendable (Request) -> Route?)?
    private var stopped = false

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

    init() throws {
        let (listener, assignedPort) = try LoopbackTCP.bindListener()
        self.socket = listener
        self.port = assignedPort
        let thread = Thread { [self] in serve() }
        thread.start()
    }

    /// Stops accepting: a connection wakes the blocked `accept`.
    func stop() {
        lock.withLock { stopped = true }
        LoopbackTCP.wakeListener(onPort: port)
    }

    private func serve() {
        defer { _ = close(socket) }
        while true {
            let connection = LoopbackTCP.acceptConnection(on: socket)
            guard connection >= 0, !lock.withLock({ stopped }) else {
                if connection >= 0 { _ = close(connection) }
                return
            }
            answer(connection)
            _ = close(connection)
        }
    }

    private func answer(_ connection: Int32) {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        while data.range(of: separator) == nil {
            let count = LoopbackTCP.readOnce(connection, into: &buffer, count: buffer.count)
            guard count > 0 else { return }
            data.append(contentsOf: buffer[..<count])
        }
        let headEnd = data.range(of: separator)!
        let lines = String(decoding: data[..<headEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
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
            let count = LoopbackTCP.readOnce(connection, into: &buffer, count: min(buffer.count, length - body.count))
            guard count > 0 else { break }
            body.append(contentsOf: buffer[..<count])
        }
        let request = Request(method: method, path: path, headers: headers, body: body)
        let (responder, route) = lock.withLock { () -> ((@Sendable (Request) -> Route?)?, Route?) in
            received.append(request)
            return (self.responder, table[path])
        }
        let answer = responder?(request) ?? route ?? (404, [:], Data())
        var head = "HTTP/1.1 \(answer.status) Status\r\nContent-Length: \(answer.body.count)\r\nConnection: close\r\n"
        for (name, value) in answer.headers { head += "\(name): \(value)\r\n" }
        let response = Data((head + "\r\n").utf8) + answer.body
        LoopbackTCP.writeAll(response, to: connection)
    }
}
