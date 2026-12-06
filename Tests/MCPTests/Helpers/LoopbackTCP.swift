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

/// TCP sockets on the loopback interface, for tests that need a read to fail: after
/// ``reset(_:)`` on one end, a read on the other fails with `ECONNRESET`.
enum LoopbackTCP {
    /// Returns the two ends of a new TCP connection on 127.0.0.1.
    static func connectedPair() throws -> (Int32, Int32) {
        #if canImport(Glibc)
            let stream = Int32(SOCK_STREAM.rawValue)
        #else
            let stream = SOCK_STREAM
        #endif
        let listener = socket(AF_INET, stream, 0)
        guard listener >= 0 else { throw Errno(rawValue: errno) }
        defer { _ = close(listener) }

        var address = sockaddr_in()
        #if canImport(Darwin)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = in_addr_t(0x7F00_0001).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        // Port 0: the system picks a free port, which `getsockname` reads back.
        try withUnsafeMutablePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                guard bind(listener, address, length) == 0, listen(listener, 1) == 0,
                    getsockname(listener, address, &length) == 0
                else { throw Errno(rawValue: errno) }
            }
        }

        let client = socket(AF_INET, stream, 0)
        guard client >= 0 else { throw Errno(rawValue: errno) }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, length) }
        }
        guard connected == 0 else {
            let error = Errno(rawValue: errno)
            _ = close(client)
            throw error
        }
        // The connection is in the listen backlog already, so this returns at once.
        let server = accept(listener, nil, nil)
        guard server >= 0 else {
            let error = Errno(rawValue: errno)
            _ = close(client)
            throw error
        }
        return (client, server)
    }

    /// Closes `socket` with a reset instead of a normal close (`SO_LINGER` with a zero
    /// timeout), so the other end's next read fails with `ECONNRESET`.
    static func reset(_ socket: Int32) {
        var option = linger(l_onoff: 1, l_linger: 0)
        _ = setsockopt(socket, SOL_SOCKET, SO_LINGER, &option, socklen_t(MemoryLayout<linger>.size))
        _ = close(socket)
    }
}
