import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// One event of a `text/event-stream` body.
struct ServerSentEvent: Equatable, Sendable {
    /// The `id` field, when the event has one without a NUL character.
    var id: String?
    /// The `event` field.
    var event: String?
    /// The UTF-8 bytes of the `data` lines, joined with line feeds (ill-formed
    /// input byte sequences are replaced with U+FFFD).
    ///
    /// Storing valid UTF-8 `Data` lets callers such as `HTTPClientTransport` pass the
    /// payload directly to JSON decoding without a `Data -> String -> Data` round-trip.
    var dataBytes: Data
    /// The `retry` field, when it is ASCII digits only; `Int.max` when the
    /// digits are past `Int`'s range.
    var retry: Int?

    /// The `data` lines decoded as UTF-8, joined with line feeds.
    var data: String {
        String(decoding: dataBytes, as: UTF8.self)
    }

    init(id: String? = nil, event: String? = nil, data: String, retry: Int? = nil) {
        self.id = id
        self.event = event
        self.dataBytes = Data(data.utf8)
        self.retry = retry
    }

    init(id: String? = nil, event: String? = nil, dataBytes: Data, retry: Int? = nil) {
        self.id = id
        self.event = event
        self.dataBytes = dataBytes
        self.retry = retry
    }
}

/// Parses a `text/event-stream` body byte by byte or chunk by chunk, as the HTML
/// standard's "Server-sent events" section describes.
///
/// - Lines end with CR, LF or CR LF; a UTF-8 byte order mark at the start of
///   the stream is skipped; lines starting with `:` are comments.
/// - A blank line ends an event. A block of comments only, or of unknown
///   fields only, is no event.
/// - Unlike a browser, an event without `data` is still returned (a priming
///   event carries only an `id`, a reconnection hint only a `retry`).
/// - An event the stream ends before its blank line is incomplete and is
///   discarded: its `id` must not become the resumption point.
struct ServerSentEventParser {
    private var line: [UInt8] = []
    private var afterCR = false
    private var firstLine = true

    private var id: String?
    private var event: String?
    /// The `data` lines so far, joined with line feeds.
    private var data: Data?
    private var retry: Int?
    private var hasField = false

    /// The most bytes one line may hold; a longer line fails the stream
    /// rather than grow without bound.
    static let maxLineLength = 16 << 20

    /// The most bytes the `data` of one event may hold, its line feeds
    /// included; a larger event fails the stream.
    static let maxEventLength = maxLineLength

    let maximumLineLength: Int
    let maximumEventLength: Int

    init(maximumLineLength: Int = Self.maxLineLength, maximumEventLength: Int = Self.maxEventLength) {
        precondition(
            maximumLineLength > 0 && maximumEventLength > 0,
            "maximumLineLength and maximumEventLength must be positive")
        self.maximumLineLength = maximumLineLength
        self.maximumEventLength = maximumEventLength
    }

    struct LineTooLong: Swift.Error {}
    struct EventTooLong: Swift.Error {}

    /// Consumes one byte. Returns the event a blank line completes.
    mutating func consume(_ byte: UInt8) throws -> ServerSentEvent? {
        switch byte {
        case 0x0A:
            if afterCR {
                afterCR = false
                return nil
            }
            return try endLine()
        case 0x0D:
            afterCR = true
            return try endLine()
        default:
            afterCR = false
            guard line.count < maximumLineLength else { throw LineTooLong() }
            line.append(byte)
            return nil
        }
    }

    /// Consumes a contiguous chunk of bytes, invoking `onEvent` for each completed event.
    ///
    /// Uses `memchr` to scan for line terminators and processes complete lines directly
    /// from the chunk buffer without copying into `line`.
    mutating func consume(_ chunk: Data, onEvent: (ServerSentEvent) -> Void) throws {
        try chunk.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count > 0 else {
                return
            }
            let count = raw.count
            var i = 0
            if afterCR {
                afterCR = false
                if base[0] == 0x0A {
                    i = 1
                }
            }
            #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
                // Cache the next LF and CR positions across lines so chunks with only LF or
                // only bare CR scan for the absent terminator at most once (O(N) worst case).
                var nextLF = -1
                var nextCR = -1
            #endif
            while i < count {
                let lineEnd: Int?
                #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
                    if nextLF < i {
                        if let lfPtr = memchr(base.advanced(by: i), 0x0A, count - i) {
                            nextLF = base.distance(to: lfPtr.assumingMemoryBound(to: UInt8.self))
                        } else {
                            nextLF = count
                        }
                    }
                    if nextCR < i {
                        if let crPtr = memchr(base.advanced(by: i), 0x0D, count - i) {
                            nextCR = base.distance(to: crPtr.assumingMemoryBound(to: UInt8.self))
                        } else {
                            nextCR = count
                        }
                    }
                    let earliest = Swift.min(nextLF, nextCR)
                    lineEnd = earliest < count ? earliest : nil
                #else
                    lineEnd = Self.findLineTerminatorFallback(in: base, from: i, count: count)
                #endif
                if let lineEnd {
                    let segLen = lineEnd - i
                    let isCR = (base[lineEnd] == 0x0D)
                    afterCR = isCR
                    if line.isEmpty {
                        guard segLen <= maximumLineLength else { throw LineTooLong() }
                        let slice = UnsafeBufferPointer(start: base.advanced(by: i), count: segLen)
                        if let event = try processLine(slice) {
                            onEvent(event)
                        }
                    } else {
                        guard line.count <= maximumLineLength,
                            segLen <= maximumLineLength - line.count
                        else { throw LineTooLong() }
                        if segLen > 0 {
                            line.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: i), count: segLen))
                        }
                        if let event = try endLine() {
                            onEvent(event)
                        }
                    }
                    i = lineEnd + 1
                    if isCR && i < count && base[i] == 0x0A {
                        afterCR = false
                        i += 1
                    }
                } else {
                    let segLen = count - i
                    guard line.count <= maximumLineLength,
                        segLen <= maximumLineLength - line.count
                    else { throw LineTooLong() }
                    afterCR = false
                    line.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: i), count: segLen))
                    break
                }
            }
        }
    }

    #if !(canImport(Darwin) || canImport(Glibc) || canImport(Musl))
        private static func findLineTerminatorFallback(
            in base: UnsafePointer<UInt8>, from start: Int, count: Int
        ) -> Int? {
            var i = start
            while i < count {
                let b = base[i]
                if b == 0x0A || b == 0x0D { return i }
                i += 1
            }
            return nil
        }
    #endif

    /// Ends the stream. An event it ended before the event's blank line is
    /// discarded, as the HTML standard requires at the end of the stream, so
    /// this returns `nil`.
    mutating func finish() -> ServerSentEvent? {
        line.removeAll()
        _ = dispatch()
        return nil
    }

    /// The capacity the line buffer keeps between lines; a longer line's
    /// buffer is released once the line ends.
    static let retainedLineCapacity = 64 << 10

    private mutating func endLine() throws -> ServerSentEvent? {
        defer {
            if line.capacity > Self.retainedLineCapacity {
                line = []
            } else {
                line.removeAll(keepingCapacity: true)
            }
        }
        return try line.withUnsafeBufferPointer { buffer in
            try processLine(buffer)
        }
    }

    private mutating func processLine(_ rawLine: UnsafeBufferPointer<UInt8>) throws -> ServerSentEvent? {
        var start = 0
        let count = rawLine.count
        if firstLine {
            firstLine = false
            if count >= 3 && rawLine[0] == 0xEF && rawLine[1] == 0xBB && rawLine[2] == 0xBF {
                start = 3
            }
        }
        let len = count - start
        if len == 0 { return dispatch() }
        guard let rawBase = rawLine.baseAddress else { return dispatch() }
        let ptr = rawBase.advanced(by: start)
        if ptr[0] == UInt8(ascii: ":") { return nil }

        let colonOffset: Int
        let valueStart: Int
        let valueLen: Int
        if let found = Self.findByte(UInt8(ascii: ":"), in: ptr, count: len) {
            colonOffset = found
            var vs = found + 1
            if vs < len && ptr[vs] == UInt8(ascii: " ") { vs += 1 }
            valueStart = vs
            valueLen = len - vs
        } else {
            colonOffset = len
            valueStart = len
            valueLen = 0
        }

        // Match known SSE field names directly on ASCII bytes without allocating a String.
        switch colonOffset {
        case 4 where ptr[0] == 0x64 && ptr[1] == 0x61 && ptr[2] == 0x74 && ptr[3] == 0x61: // "data"
            // Appended in place: each line costs its own length.
            let dataCount = data?.count ?? 0
            let separatorLength = data == nil ? 0 : 1
            guard dataCount <= maximumEventLength,
                separatorLength <= maximumEventLength - dataCount
            else { throw EventTooLong() }
            let remaining = maximumEventLength - dataCount - separatorLength
            guard valueLen <= remaining else { throw EventTooLong() }
            if valueLen == 0 {
                if data == nil {
                    data = Data()
                } else {
                    data!.append(0x0A)
                }
            } else {
                let valuePtr = ptr.advanced(by: valueStart)
                if Self.isValidUTF8(valuePtr, count: valueLen) {
                    if data == nil {
                        data = Data(bytes: valuePtr, count: valueLen)
                    } else {
                        data!.append(0x0A)
                        data!.append(valuePtr, count: valueLen)
                    }
                } else {
                    // Replace ill-formed UTF-8 bytes with U+FFFD while enforcing maxEventLength
                    // incrementally so oversized invalid lines fail without a 3x temporary String.
                    let repaired = try Self.repairUTF8(
                        valuePtr, count: valueLen, maxBytes: remaining)
                    if data == nil {
                        data = repaired
                    } else {
                        data!.append(0x0A)
                        data!.append(repaired)
                    }
                }
            }
            hasField = true
            return nil

        case 5 where ptr[0] == 0x65 && ptr[1] == 0x76 && ptr[2] == 0x65 && ptr[3] == 0x6E && ptr[4] == 0x74: // "event"
            event = String(
                decoding: UnsafeBufferPointer(start: ptr.advanced(by: valueStart), count: valueLen),
                as: UTF8.self)
            hasField = true
            return nil

        case 2 where ptr[0] == 0x69 && ptr[1] == 0x64: // "id"
            if valueLen > 0, Self.findByte(0, in: ptr.advanced(by: valueStart), count: valueLen) != nil {
                return nil
            }
            id = String(
                decoding: UnsafeBufferPointer(start: ptr.advanced(by: valueStart), count: valueLen),
                as: UTF8.self)
            hasField = true
            return nil

        case 5 where ptr[0] == 0x72 && ptr[1] == 0x65 && ptr[2] == 0x74 && ptr[3] == 0x72 && ptr[4] == 0x79: // "retry"
            guard valueLen > 0 else { return nil }
            var parsed = 0
            var overflowed = false
            for idx in 0..<valueLen {
                let b = ptr[valueStart + idx]
                guard b >= 0x30 && b <= 0x39 else { return nil }
                if !overflowed {
                    // Digits past `Int`'s range (32 bits on arm64_32) saturate, so a
                    // huge value is clamped the same way on every platform.
                    let (mul, mOv) = parsed.multipliedReportingOverflow(by: 10)
                    let (add, aOv) = mul.addingReportingOverflow(Int(b - 0x30))
                    if mOv || aOv {
                        overflowed = true
                        parsed = .max
                    } else {
                        parsed = add
                    }
                }
            }
            retry = parsed
            hasField = true
            return nil

        default:
            return nil
        }
    }

    /// Returns `true` when `ptr[0..<count]` is valid RFC 3629 UTF-8.
    ///
    /// ASCII runs are verified 8 bytes at a time so valid JSON-RPC `data:` lines skip any
    /// `Data -> String -> Data` round-trip while ill-formed sequences fall back to U+FFFD.
    private static func isValidUTF8(_ ptr: UnsafePointer<UInt8>, count: Int) -> Bool {
        var i = 0
        while i < count {
            while count - i >= 8 {
                var word: UInt64 = 0
                withUnsafeMutableBytes(of: &word) { dest in
                    dest.copyMemory(from: UnsafeRawBufferPointer(start: ptr.advanced(by: i), count: 8))
                }
                if (word & 0x8080_8080_8080_8080) != 0 { break }
                i += 8
            }
            if i >= count { return true }
            let b = ptr[i]
            if b < 0x80 {
                i += 1
            } else if b >= 0xC2 && b <= 0xDF {
                guard i + 1 < count, (ptr[i + 1] & 0xC0) == 0x80 else { return false }
                i += 2
            } else if b >= 0xE0 && b <= 0xEF {
                guard i + 2 < count else { return false }
                let b1 = ptr[i + 1]
                let b2 = ptr[i + 2]
                guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return false }
                if b == 0xE0 && b1 < 0xA0 { return false }  // overlong
                if b == 0xED && b1 >= 0xA0 { return false } // UTF-16 surrogate
                i += 3
            } else if b >= 0xF0 && b <= 0xF4 {
                guard i + 3 < count else { return false }
                let b1 = ptr[i + 1]
                let b2 = ptr[i + 2]
                let b3 = ptr[i + 3]
                guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return false }
                if b == 0xF0 && b1 < 0x90 { return false }  // overlong
                if b == 0xF4 && b1 > 0x8F { return false }  // > U+10FFFF
                i += 4
            } else {
                return false
            }
        }
        return true
    }

    /// Decodes `ptr[0..<count]` into valid UTF-8, replacing ill-formed byte sequences with
    /// U+FFFD (`EF BF BD`) and throwing `EventTooLong()` as soon as output exceeds `maxBytes`.
    ///
    /// Because UTF-8 is self-synchronizing (`< 0x80` bytes cannot appear inside multi-byte
    /// sequences), contiguous ASCII runs are bulk-copied directly while non-ASCII runs use
    /// Swift's `UTF8` decoder for exact maximal-subpart U+FFFD replacement.
    private static func repairUTF8(
        _ ptr: UnsafePointer<UInt8>, count: Int, maxBytes: Int
    ) throws -> Data {
        var out = Data()
        out.reserveCapacity(Swift.min(count, maxBytes))
        var i = 0
        while i < count {
            let asciiStart = i
            while count - i >= 8 {
                var word: UInt64 = 0
                withUnsafeMutableBytes(of: &word) { dest in
                    dest.copyMemory(from: UnsafeRawBufferPointer(start: ptr.advanced(by: i), count: 8))
                }
                if (word & 0x8080_8080_8080_8080) != 0 { break }
                i += 8
            }
            while i < count && ptr[i] < 0x80 { i += 1 }
            if i > asciiStart {
                let runLen = i - asciiStart
                guard out.count <= maxBytes, runLen <= maxBytes - out.count else { throw EventTooLong() }
                out.append(ptr.advanced(by: asciiStart), count: runLen)
            }
            if i >= count { break }

            let nonASCIIStart = i
            while i < count && ptr[i] >= 0x80 { i += 1 }
            var codec = UTF8()
            var iter = UnsafeBufferPointer(
                start: ptr.advanced(by: nonASCIIStart), count: i - nonASCIIStart
            ).makeIterator()
            decodeLoop: while true {
                switch codec.decode(&iter) {
                case .scalarValue(let scalar):
                    let utf8 = scalar.utf8
                    guard out.count <= maxBytes, utf8.count <= maxBytes - out.count else { throw EventTooLong() }
                    for b in utf8 { out.append(b) }
                case .emptyInput:
                    break decodeLoop
                case .error:
                    guard out.count <= maxBytes, 3 <= maxBytes - out.count else { throw EventTooLong() }
                    out.append(0xEF)
                    out.append(0xBF)
                    out.append(0xBD)
                }
            }
        }
        return out
    }

    private static func findByte(_ byte: UInt8, in ptr: UnsafePointer<UInt8>, count: Int) -> Int? {
        guard count > 0 else { return nil }
        #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
            guard let found = memchr(ptr, Int32(byte), count) else { return nil }
            return ptr.distance(to: found.assumingMemoryBound(to: UInt8.self))
        #else
            for i in 0..<count where ptr[i] == byte { return i }
            return nil
        #endif
    }

    private mutating func dispatch() -> ServerSentEvent? {
        defer {
            id = nil
            event = nil
            data = nil
            retry = nil
            hasField = false
        }
        guard hasField else { return nil }
        return ServerSentEvent(id: id, event: event, dataBytes: data ?? Data(), retry: retry)
    }
}

/// The server-sent events of a byte sequence.
struct ServerSentEvents<Base: AsyncSequence>: AsyncSequence where Base.Element == UInt8 {
    typealias Element = ServerSentEvent

    let base: Base

    struct AsyncIterator: AsyncIteratorProtocol {
        var base: Base.AsyncIterator
        var parser = ServerSentEventParser()
        var finished = false

        mutating func next() async throws -> ServerSentEvent? {
            guard !finished else { return nil }
            while let byte = try await base.next() {
                if let event = try parser.consume(byte) { return event }
            }
            finished = true
            return parser.finish()
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(base: base.makeAsyncIterator())
    }
}

#if HTTPClient
/// The server-sent events of a chunked `ResponseBody`, fed chunk by chunk into
/// `ServerSentEventParser.consume(_:onEvent:)`.
struct ChunkedServerSentEvents: AsyncSequence {
    typealias Element = ServerSentEvent

    let body: ResponseBody
    var maximumMessageLength: Int = ServerSentEventParser.maxLineLength

    struct AsyncIterator: AsyncIteratorProtocol {
        var base: ResponseBody.AsyncIterator
        var parser = ServerSentEventParser()
        var pending: [ServerSentEvent] = []
        var pendingIndex = 0
        var pendingError: (any Swift.Error)?
        var finished = false

        mutating func next() async throws -> ServerSentEvent? {
            while true {
                if pendingIndex < pending.count {
                    let event = pending[pendingIndex]
                    pendingIndex += 1
                    if pendingIndex == pending.count {
                        pending.removeAll(keepingCapacity: true)
                        pendingIndex = 0
                    }
                    return event
                }
                if let error = pendingError {
                    pendingError = nil
                    finished = true
                    throw error
                }
                guard !finished else { return nil }
                guard let chunk = try await base.nextChunk() else {
                    finished = true
                    return parser.finish()
                }
                do {
                    try parser.consume(chunk) { event in
                        pending.append(event)
                    }
                } catch {
                    // Stop downloading immediately on oversized/malformed SSE frames so
                    // platforms without `URLSessionDataTask.suspend()` do not buffer the rest.
                    base.owner.cancel()
                    if pendingIndex < pending.count {
                        pendingError = error
                    } else {
                        finished = true
                        throw error
                    }
                }
            }
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(base: body.makeAsyncIterator(), parser: ServerSentEventParser(
            maximumLineLength: maximumMessageLength, maximumEventLength: maximumMessageLength))
    }
}

extension ResponseBody {
    /// The server-sent events of this response body, parsed directly from its `Data` chunks.
    var serverSentEvents: ChunkedServerSentEvents { ChunkedServerSentEvents(body: self) }
}
#endif

extension AsyncSequence where Element == UInt8 {
    /// The server-sent events of a `text/event-stream` body.
    var serverSentEvents: ServerSentEvents<Self> { ServerSentEvents(base: self) }
}
