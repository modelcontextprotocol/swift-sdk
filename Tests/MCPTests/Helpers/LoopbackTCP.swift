import Foundation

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

#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
    /// TCP sockets on the loopback interface (`127.0.0.1`), shared by loopback test
    /// servers and transport disconnect tests (`ECONNRESET` via ``reset(_:)``).
    enum LoopbackTCP {
        /// Creates an IPv4 TCP stream socket with close-on-exec set portably across Darwin, Glibc,
        /// and Musl.
        static func makeStreamSocket() -> Int32 {
            #if canImport(Glibc)
                let stream =
                    Int32(SOCK_STREAM.rawValue) | Int32(bitPattern: Glibc.SOCK_CLOEXEC.rawValue)
                return Glibc.socket(AF_INET, stream, 0)
            #elseif canImport(Musl)
                let stream = SOCK_STREAM | Musl.SOCK_CLOEXEC
                return Musl.socket(AF_INET, stream, 0)
            #else
                let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
                CloseOnExec.mark(fd)
                return fd
            #endif
        }

        /// Builds an IPv4 loopback (`127.0.0.1`) socket address for `port` (0 picks an ephemeral port).
        static func makeLoopbackAddress(port: UInt16 = 0) -> sockaddr_in {
            var address = sockaddr_in()
            #if canImport(Darwin)
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = in_addr_t(0x7F00_0001).bigEndian
            return address
        }

        /// Binds and listens on `127.0.0.1:0`, returning the listening socket and assigned port.
        static func bindListener(backlog: Int32 = 16) throws -> (socket: Int32, port: Int) {
            let listener = makeStreamSocket()
            guard listener >= 0 else { throw Errno(rawValue: errno) }

            var address = makeLoopbackAddress(port: 0)
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    bind(listener, sockaddrPtr, length) == 0
                        && listen(listener, backlog) == 0
                        && getsockname(listener, sockaddrPtr, &length) == 0
                }
            }
            guard bound else {
                let error = Errno(rawValue: errno)
                _ = close(listener)
                throw error
            }
            return (listener, Int(UInt16(bigEndian: address.sin_port)))
        }

        /// Connects briefly to `127.0.0.1:<port>` to unblock a thread waiting in `accept`.
        static func wakeListener(onPort port: Int) {
            let wake = makeStreamSocket()
            guard wake >= 0 else { return }
            var address = makeLoopbackAddress(port: UInt16(port))
            _ = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(wake, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            _ = close(wake)
        }

        /// Accepts one connection on `listener`, retrying on `EINTR`, marking `FD_CLOEXEC`, and
        /// disabling `SIGPIPE` on Darwin.
        static func acceptConnection(on listener: Int32) -> Int32 {
            var connection: Int32
            repeat {
                connection = accept(listener, nil, nil)
            } while connection < 0 && errno == EINTR
            // Swift's Glibc overlay does not export `accept4` without a C shim; mark close-on-exec
            // immediately after `accept`.
            CloseOnExec.mark(connection)
            #if canImport(Darwin)
                if connection >= 0 {
                    var noSigPipe: Int32 = 1
                    _ = setsockopt(
                        connection, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                }
            #endif
            return connection
        }

        /// Reads up to `count` bytes from `fd` into `buffer`, retrying on `EINTR`.
        static func readOnce(_ fd: Int32, into buffer: inout [UInt8], count: Int) -> Int {
            while true {
                let result = read(fd, &buffer, count)
                if result < 0 && errno == EINTR { continue }
                return result
            }
        }

        /// Writes all bytes of `data` to `fd`, retrying on `EINTR` and suppressing `SIGPIPE`.
        @discardableResult
        static func writeAll(_ data: Data, to fd: Int32) -> Bool {
            data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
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
                        return false
                    }
                    if written == 0 { return false }
                    offset += written
                }
                return true
            }
        }

        /// Returns the two ends of a new TCP connection on 127.0.0.1 as `(accepted, client)`,
        /// so callers passing the second element to ``reset(_:)`` close the atomically
        /// `SOCK_CLOEXEC` client descriptor on Linux.
        static func connectedPair() throws -> (Int32, Int32) {
            let (listener, port) = try bindListener(backlog: 1)
            defer { _ = close(listener) }

            let client = makeStreamSocket()
            guard client >= 0 else { throw Errno(rawValue: errno) }
            var address = makeLoopbackAddress(port: UInt16(port))
            let connected = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else {
                let error = Errno(rawValue: errno)
                _ = close(client)
                throw error
            }
            // The connection is in the listen backlog already, so this returns at once.
            let server = acceptConnection(on: listener)
            guard server >= 0 else {
                let error = Errno(rawValue: errno)
                _ = close(client)
                throw error
            }
            return (server, client)
        }

        /// Closes `socket` with a reset instead of a normal close (`SO_LINGER` with a zero
        /// timeout), so the other end's next read fails with `ECONNRESET`.
        static func reset(_ socket: Int32) {
            var option = linger(l_onoff: 1, l_linger: 0)
            _ = setsockopt(socket, SOL_SOCKET, SO_LINGER, &option, socklen_t(MemoryLayout<linger>.size))
            _ = close(socket)
        }
    }
#endif
