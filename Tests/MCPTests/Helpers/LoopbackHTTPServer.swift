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
/// It listens on every IPv4 address on Linux and on 127.0.0.1 on Apple
/// platforms, and records the head of each request.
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
        #if canImport(Glibc)
            let stream = Int32(SOCK_STREAM.rawValue)
        #else
            let stream = SOCK_STREAM
        #endif
        let socket = Self.makeSocket(stream)
        self.socket = socket
        var address = sockaddr_in()
        #if canImport(Darwin)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_addr.s_addr = in_addr_t(0x7F00_0001).bigEndian
        #else
            address.sin_addr = in_addr(s_addr: INADDR_ANY)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                bind(socket, address, length) == 0 && listen(socket, 16) == 0
                    && getsockname(socket, address, &length) == 0
            }
        }
        guard bound else {
            _ = close(socket)
            throw URLError(.cannotConnectToHost)
        }
        port = Int(UInt16(bigEndian: address.sin_port))
        let thread = Thread { [self] in serve() }
        thread.start()
    }

    private static func makeSocket(_ type: Int32) -> Int32 {
        #if canImport(Darwin)
            Darwin.socket(AF_INET, type, 0)
        #elseif canImport(Glibc)
            Glibc.socket(AF_INET, type, 0)
        #else
            Musl.socket(AF_INET, type, 0)
        #endif
    }

    /// Stops accepting: a connection wakes the blocked `accept`.
    func stop() {
        lock.withLock { stopped = true }
        #if canImport(Glibc)
            let wake = Self.makeSocket(Int32(SOCK_STREAM.rawValue))
        #else
            let wake = Self.makeSocket(SOCK_STREAM)
        #endif
        var address = sockaddr_in()
        #if canImport(Darwin)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = in_addr_t(0x7F00_0001).bigEndian
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(wake, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        _ = close(wake)
    }

    private func serve() {
        defer { _ = close(socket) }
        while true {
            var connection: Int32
            repeat {
                connection = accept(socket, nil, nil)
            } while connection < 0 && errno == EINTR
            guard connection >= 0, !lock.withLock({ stopped }) else {
                if connection >= 0 { _ = close(connection) }
                return
            }
            #if canImport(Darwin)
                var noSigPipe: Int32 = 1
                _ = setsockopt(
                    connection, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            #endif
            answer(connection)
            _ = close(connection)
        }
    }

    private static func readOnce(_ fd: Int32, into buffer: inout [UInt8], count: Int) -> Int {
        while true {
            let result = read(fd, &buffer, count)
            if result < 0 && errno == EINTR { continue }
            return result
        }
    }

    private static func writeAll(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written: Int
                #if canImport(Darwin)
                    written = write(fd, base.advanced(by: offset), raw.count - offset)
                #else
                    written = send(fd, base.advanced(by: offset), raw.count - offset, Int32(MSG_NOSIGNAL))
                #endif
                if written < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if written == 0 { return }
                offset += written
            }
        }
    }

    private func answer(_ connection: Int32) {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        while data.range(of: separator) == nil {
            let count = Self.readOnce(connection, into: &buffer, count: buffer.count)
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
            let count = Self.readOnce(connection, into: &buffer, count: min(buffer.count, length - body.count))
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
        Self.writeAll(response, to: connection)
    }
}
