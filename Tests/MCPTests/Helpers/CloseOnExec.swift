#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#elseif canImport(ucrt)
    import ucrt
#endif

#if canImport(System)
    import System
#else
    @preconcurrency import SystemPackage
#endif

#if canImport(Glibc) || canImport(Musl)
    import CMCPTestHelpers
#endif

#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
    /// Helpers for creating test pipes, sockets, and duplicated descriptors with `FD_CLOEXEC`
    /// set so concurrent exit-test child processes on Linux cannot inherit parent test
    /// descriptors and delay or suppress EOF, `ECONNRESET`, or `EPIPE`.
    enum CloseOnExec {
        /// Sets `FD_CLOEXEC` on `fd`.
        static func mark(_ fd: Int32) {
            guard fd >= 0 else { return }
            let flags = fcntl(fd, F_GETFD)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
            }
        }

        /// Creates a pipe whose descriptors have `FD_CLOEXEC` set (atomically via `pipe2` on Linux).
        static func makePipe() throws -> (readEnd: FileDescriptor, writeEnd: FileDescriptor) {
            #if canImport(Glibc) || canImport(Musl)
                var fds: [Int32] = [-1, -1]
                guard mcp_test_pipe_cloexec(&fds) == 0 else {
                    throw Errno(rawValue: errno)
                }
                return (FileDescriptor(rawValue: fds[0]), FileDescriptor(rawValue: fds[1]))
            #else
                let (readEnd, writeEnd) = try FileDescriptor.pipe()
                mark(readEnd.rawValue)
                mark(writeEnd.rawValue)
                return (readEnd, writeEnd)
            #endif
        }

        /// Creates an `AF_UNIX` `SOCK_STREAM` socket pair with `FD_CLOEXEC` set (atomically via
        /// `SOCK_CLOEXEC` on Linux).
        static func makeUnixSocketPair() throws -> (Int32, Int32) {
            #if canImport(Glibc)
                let type =
                    Int32(SOCK_STREAM.rawValue) | Int32(bitPattern: Glibc.SOCK_CLOEXEC.rawValue)
            #elseif canImport(Musl)
                let type = SOCK_STREAM | Musl.SOCK_CLOEXEC
            #else
                let type = SOCK_STREAM
            #endif
            var pair: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, type, 0, &pair) == 0 else {
                throw Errno(rawValue: errno)
            }
            #if canImport(Darwin)
                mark(pair[0])
                mark(pair[1])
            #endif
            return (pair[0], pair[1])
        }

        /// Duplicates `fd` atomically with `FD_CLOEXEC` set via `F_DUPFD_CLOEXEC`.
        static func duplicate(_ fd: Int32) throws -> FileDescriptor {
            let duplicated = fcntl(fd, F_DUPFD_CLOEXEC, 0)
            guard duplicated >= 0 else {
                throw Errno(rawValue: errno)
            }
            return FileDescriptor(rawValue: duplicated)
        }
    }
#elseif canImport(ucrt)
    /// Helpers for creating test pipes whose handles child processes don't inherit, the
    /// Windows counterpart of `FD_CLOEXEC`, so a child process started by a concurrent test
    /// cannot hold a write end open and delay EOF.
    enum CloseOnExec {
        /// Creates a pipe whose handles are not inheritable.
        static func makePipe() throws -> (readEnd: FileDescriptor, writeEnd: FileDescriptor) {
            var fds: [Int32] = [-1, -1]
            guard _pipe(&fds, 65536, _O_BINARY | _O_NOINHERIT) == 0 else {
                var code: errno_t = 0
                _ = _get_errno(&code)
                throw Errno(rawValue: code)
            }
            return (FileDescriptor(rawValue: fds[0]), FileDescriptor(rawValue: fds[1]))
        }
    }
#endif
