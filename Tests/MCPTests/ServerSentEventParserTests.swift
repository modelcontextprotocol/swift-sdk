import Foundation
import Testing

@testable import MCP

// The tests that feed megabytes to the parser byte by byte run their parsing
// through offThreadPool, so they do not hold the cooperative pool's threads.
@Suite("Server-sent event parser", .serialized)
struct ServerSentEventParserTests {
    @Test("Custom parser limits hold for byte and chunk input", arguments: [true, false])
    func customLimits(chunked: Bool) throws {
        #expect(ServerSentEventParser.maxLineLength == 16 << 20)
        #expect(ServerSentEventParser.maxEventLength == 16 << 20)
        var parser = ServerSentEventParser(maximumLineLength: 8, maximumEventLength: 4)
        func feed(_ text: String) throws {
            if chunked {
                try parser.consume(Data(text.utf8)) { _ in }
            } else {
                for byte in text.utf8 { _ = try parser.consume(byte) }
            }
        }
        try feed("data: ab\n")
        #expect(throws: ServerSentEventParser.EventTooLong.self) { try feed("data: cd\n") }
        parser = ServerSentEventParser(maximumLineLength: 8, maximumEventLength: 20)
        #expect(throws: ServerSentEventParser.LineTooLong.self) { try feed("123456789") }
    }

    @Test("UTF-8 repair enforces the repaired boundary", arguments: [2, 3])
    func repairedCustomBoundary(limit: Int) throws {
        var parser = ServerSentEventParser(maximumLineLength: 32, maximumEventLength: limit)
        let bytes = Data([0x64, 0x61, 0x74, 0x61, 0x3A, 0x20, 0xFF, 0x0A, 0x0A])
        if limit == 2 {
            #expect(throws: ServerSentEventParser.EventTooLong.self) {
                try parser.consume(bytes) { _ in }
            }
        } else {
            var events: [ServerSentEvent] = []
            try parser.consume(bytes) { events.append($0) }
            #expect(events.map(\.data) == ["�"])
        }
    }

    @Test("Terminated oversized lines fail in one or two chunks", arguments: [true, false])
    func terminatedCustomLine(split: Bool) throws {
        var parser = ServerSentEventParser(maximumLineLength: 8, maximumEventLength: 32)
        if split {
            try parser.consume(Data("1234".utf8)) { _ in }
        }
        let rest = split ? "56789\n" : "123456789\n"
        #expect(throws: ServerSentEventParser.LineTooLong.self) {
            try parser.consume(Data(rest.utf8)) { _ in }
        }
    }

    /// Parses `text` and returns the events, then checks that `finish()` returns none.
    func events(_ text: String) throws -> [ServerSentEvent] {
        try events(Array(text.utf8))
    }

    func events(_ bytes: [UInt8]) throws -> [ServerSentEvent] {
        var parser = ServerSentEventParser()
        var events: [ServerSentEvent] = []
        for byte in bytes {
            if let event = try parser.consume(byte) { events.append(event) }
        }
        #expect(parser.finish() == nil)
        return events
    }

    @Test("Fields, a leading space and the event type")
    func fields() throws {
        #expect(
            try events("event: message\nid: 7\ndata: {\"a\":1}\nretry: 1500\n\n")
                == [ServerSentEvent(id: "7", event: "message", data: #"{"a":1}"#, retry: 1500)])
        // Only one leading space is dropped; no colon means an empty value.
        #expect(try events("data:  two\n\n") == [ServerSentEvent(data: " two")])
        #expect(try events("data\n\n") == [ServerSentEvent(data: "")])
    }

    @Test("Data lines are joined with line feeds")
    func multilineData() throws {
        #expect(try events("data: a\ndata: b\ndata:\n\n") == [ServerSentEvent(data: "a\nb\n")])
        #expect(try events("data:\ndata:\n\n") == [ServerSentEvent(data: "\n")])
    }

    @Test("CR, LF and CR LF end lines")
    func lineEndings() throws {
        let expected = [ServerSentEvent(data: "x"), ServerSentEvent(data: "y")]
        #expect(try events("data: x\r\n\r\ndata: y\r\n\r\n") == expected)
        #expect(try events("data: x\r\rdata: y\r\r") == expected)
        #expect(try events("data: x\n\ndata: y\n\n") == expected)
        // A CR LF split across reads is one line ending.
        var parser = ServerSentEventParser()
        for byte in Array("data: x\r".utf8) { #expect(try parser.consume(byte) == nil) }
        #expect(try parser.consume(0x0A) == nil)
        #expect(try parser.consume(0x0A) == ServerSentEvent(data: "x"))
    }

    @Test("Comments, unknown fields and blank blocks are no events")
    func ignored() throws {
        #expect(try events(": keep-alive\n\n").isEmpty)
        #expect(try events("foo: bar\n\n").isEmpty)
        #expect(try events("\n\n\n").isEmpty)
        #expect(try events(": c\ndata: x\n: c\n\n") == [ServerSentEvent(data: "x")])
    }

    @Test("A priming event has an id and empty data; a reconnection hint only a retry")
    func eventsWithoutData() throws {
        #expect(try events("id: 0\ndata:\n\n") == [ServerSentEvent(id: "0", data: "")])
        #expect(try events("id: 3\n\n") == [ServerSentEvent(id: "3", data: "")])
        #expect(try events("retry: 250\n\n") == [ServerSentEvent(data: "", retry: 250)])
    }

    @Test("An id with NUL and a retry that is not digits are ignored")
    func invalidValues() throws {
        #expect(try events("id: a\u{0}b\ndata: x\n\n") == [ServerSentEvent(data: "x")])
        for retry in ["-1", "1.5", "+5", "", "10ms", "١٢"] {
            #expect(try events("retry: \(retry)\ndata: x\n\n") == [ServerSentEvent(data: "x")])
        }
    }

    @Test("A retry of more digits than Int holds reads as Int.max")
    func retryPastIntRange() throws {
        // Int64.max is past a 32-bit Int; the others are past a 64-bit one.
        for retry in ["9223372036854775807", "9223372036854775808", "99999999999999999999999"] {
            #expect(try events("retry: \(retry)\n\n") == [ServerSentEvent(data: "", retry: .max)])
        }
    }

    @Test("A byte order mark is skipped at the start of the stream only")
    func byteOrderMark() throws {
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        #expect(try events(bom + Array("data: x\n\n".utf8)) == [ServerSentEvent(data: "x")])
        #expect(
            try events(Array("data: x\n\n".utf8) + bom + Array("data: y\n\n".utf8))
                == [ServerSentEvent(data: "x")])
    }

    @Test("An event the stream ends before its blank line is discarded")
    func unterminated() throws {
        #expect(try events("data: a\n\ndata: b") == [ServerSentEvent(data: "a")])
        #expect(try events("data: a\n").isEmpty)
        // Its id is not the resumption point.
        #expect(try events("id: 1\ndata: a\n\nid: 2\ndata: {\"jsonrpc\"") == [ServerSentEvent(id: "1", data: "a")])
        #expect(try events("id: 2\n").isEmpty)
    }

    func chunkedEvents(_ bytes: [UInt8], chunkSize: Int) throws -> [ServerSentEvent] {
        var parser = ServerSentEventParser()
        var events: [ServerSentEvent] = []
        let data = Data(bytes)
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunkSize, data.count)
            try parser.consume(data[offset..<end]) { events.append($0) }
            offset = end
        }
        #expect(parser.finish() == nil)
        return events
    }

    @Test("Invalid UTF-8 is replaced with U+FFFD in both data and dataBytes")
    func invalidUTF8() throws {
        let invalidInputs: [([UInt8], String)] = [
            // Single invalid lead byte
            (Array("data: ".utf8) + [0xFF] + Array("\n\n".utf8), "\u{FFFD}"),
            // Truncated 2-byte and 3-byte sequences
            (Array("data: a".utf8) + [0xC3] + Array("b\n\n".utf8), "a\u{FFFD}b"),
            (Array("data: ".utf8) + [0xE2, 0x82] + Array("\n\n".utf8), "\u{FFFD}"),
            // Overlong 2-byte encoding of '/' and UTF-16 surrogate ED A0 80
            (Array("data: ".utf8) + [0xC0, 0xAF] + Array("\n\n".utf8), "\u{FFFD}\u{FFFD}"),
            (Array("data: ".utf8) + [0xED, 0xA0, 0x80] + Array("\n\n".utf8), "\u{FFFD}\u{FFFD}\u{FFFD}"),
            // Invalid byte after >= 16 ASCII bytes (exercises 8-byte SWAR fast-path loop)
            (
                Array("data: 0123456789abcdef".utf8) + [0xFF] + Array("tail\n\n".utf8),
                "0123456789abcdef\u{FFFD}tail"
            ),
            // Valid multi-byte UTF-8 stays intact
            (Array("data: café 🚀\n\n".utf8), "café 🚀"),
        ]
        for (bytes, expected) in invalidInputs {
            let expectedData = Data(expected.utf8)
            for parsed in [
                try events(bytes),
                try chunkedEvents(bytes, chunkSize: bytes.count),
                try chunkedEvents(bytes, chunkSize: 3),
            ] {
                #expect(parsed == [ServerSentEvent(data: expected)])
                #expect(parsed.first?.dataBytes == expectedData)
            }
        }
    }

    @Test("Chunked consume(_:onEvent:) matches byte-wise parsing across chunk boundaries")
    func chunkedParsingParity() throws {
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        let sample =
            bom
            + Array(
                """
                event: message\r
                id: 1\r
                data: line1\r
                data: line2\r
                \r
                : comment\r\r
                retry: 250\r\r
                id: 2\n\ndata: final\n\ndata: unterminated
                """.utf8)
        let expected = try events(sample)
        for chunkSize in [1, 2, 3, 7, 16, 64, sample.count] {
            let chunked = try chunkedEvents(sample, chunkSize: chunkSize)
            #expect(chunked == expected, "Mismatch for chunkSize=\(chunkSize)")
        }
    }

    @Test("Chunked consume(_:onEvent:) enforces line and event length limits")
    func chunkedLimits() throws {
        var lineParser = ServerSentEventParser()
        let oversizedLine = Data(repeating: UInt8(ascii: "a"), count: ServerSentEventParser.maxLineLength + 1) + Data("\n".utf8)
        #expect(throws: ServerSentEventParser.LineTooLong.self) {
            try lineParser.consume(oversizedLine) { _ in }
        }

        var eventParser = ServerSentEventParser()
        let half = Data("data:".utf8) + Data(repeating: UInt8(ascii: "b"), count: ServerSentEventParser.maxEventLength / 2) + Data("\n".utf8)
        try eventParser.consume(half) { _ in }
        #expect(throws: ServerSentEventParser.EventTooLong.self) {
            try eventParser.consume(half) { _ in }
        }

        // Ill-formed UTF-8 expands 1 byte -> 3 bytes (U+FFFD); post-repair length must still obey maxEventLength.
        // Line length = 5 + (maxEventLength - 10) + 4 = maxLineLength - 1 (passes line and raw checks),
        // repaired length = (maxEventLength - 10) + 12 = maxEventLength + 2 (must throw EventTooLong).
        var expandedOverflowParser = ServerSentEventParser()
        var overExpandedLine = Data("data:".utf8)
        overExpandedLine.append(Data(repeating: UInt8(ascii: "a"), count: ServerSentEventParser.maxEventLength - 10))
        overExpandedLine.append(Data(repeating: 0xFF, count: 4))
        overExpandedLine.append(0x0A)
        #expect(throws: ServerSentEventParser.EventTooLong.self) {
            try expandedOverflowParser.consume(overExpandedLine) { _ in }
        }

        // Exact post-repair boundary: (maxEventLength - 12) ASCII + 4 invalid bytes -> maxEventLength UTF-8 bytes.
        var exactExpandedParser = ServerSentEventParser()
        var exactExpandedEvent = Data("data:".utf8)
        exactExpandedEvent.append(Data(repeating: UInt8(ascii: "a"), count: ServerSentEventParser.maxEventLength - 12))
        exactExpandedEvent.append(Data(repeating: 0xFF, count: 4))
        exactExpandedEvent.append(contentsOf: [0x0A, 0x0A])
        var emitted: [ServerSentEvent] = []
        try exactExpandedParser.consume(exactExpandedEvent) { emitted.append($0) }
        #expect(emitted.count == 1)
        #expect(emitted.first?.dataBytes.count == ServerSentEventParser.maxEventLength)
    }

    @Test("Chunked consume(_:onEvent:) parses many bare-CR lines in linear time")
    func chunkedBareCRLinear() throws {
        let count = 20_000
        var payload = Data()
        payload.reserveCapacity(count * 8)
        for _ in 0..<count {
            payload.append(contentsOf: "data:x\r\r".utf8)
        }
        var parser = ServerSentEventParser()
        var parsedCount = 0
        try parser.consume(payload) { event in
            if event.dataBytes == Data("x".utf8) { parsedCount += 1 }
        }
        #expect(parsedCount == count)
    }

    @Test("A line longer than the limit fails the stream")
    func lineLimit() async throws {
        let error = try await offThreadPool { () -> (any Error)? in
            var parser = ServerSentEventParser()
            for _ in 0..<ServerSentEventParser.maxLineLength { _ = try parser.consume(UInt8(ascii: "a")) }
            do {
                _ = try parser.consume(UInt8(ascii: "a"))
                return nil
            } catch {
                return error
            }
        }
        #expect(error is ServerSentEventParser.LineTooLong)
    }

    @Test("Data lines are appended in place")
    func manyDataLines() async throws {
        let lines = 1 << 20
        let (event, stoppedAt) = try await offThreadPool { () -> (ServerSentEvent?, Int?) in
            var bytes = [UInt8]()
            bytes.reserveCapacity(lines * 7 + 1)
            for _ in 0..<lines { bytes += Array("data:x\n".utf8) }
            bytes.append(0x0A)
            var parser = ServerSentEventParser()
            let start = ContinuousClock.now
            var event: ServerSentEvent?
            // Copying the data per line took minutes for this event.
            for (index, byte) in bytes.enumerated() {
                if let completed = try parser.consume(byte) { event = completed }
                if index % 65536 == 0, ContinuousClock.now - start > .seconds(20) { return (nil, index) }
            }
            return (event, nil)
        }
        if let stoppedAt {
            Issue.record("\(stoppedAt) of \(lines * 7 + 1) bytes parsed in 20 s")
            return
        }
        let data = try #require(event).data
        #expect(data.utf8.count == lines * 2 - 1)
        #expect(data.hasPrefix("x\nx\n") && data.hasSuffix("x\nx"))
    }

    @Test("An event whose data is longer than the limit fails the stream")
    func eventLimit() async throws {
        let half = Array(repeating: UInt8(ascii: "a"), count: ServerSentEventParser.maxEventLength / 2)
        let line = Array("data:".utf8) + half + [0x0A]
        let (error, emitted) = try await offThreadPool { () -> ((any Error)?, [ServerSentEvent]) in
            var parser = ServerSentEventParser()
            for byte in line { _ = try parser.consume(byte) }
            // The second line's feed takes the data one byte over the limit.
            var error: (any Error)?
            do {
                for byte in line { _ = try parser.consume(byte) }
            } catch let thrown {
                error = thrown
            }
            // Exactly at the limit is accepted.
            var exact = ServerSentEventParser()
            var emitted: [ServerSentEvent] = []
            for byte in line + Array("data:".utf8) + half.dropLast() + [0x0A, 0x0A] {
                if let event = try exact.consume(byte) { emitted.append(event) }
            }
            return (error, emitted)
        }
        #expect(error is ServerSentEventParser.EventTooLong)
        #expect(emitted.count == 1)
        let event = try #require(emitted.first)
        #expect(event.data.utf8.count == ServerSentEventParser.maxEventLength)
    }

    @Test("Events after a long line parse as before")
    func afterLongLine() async throws {
        let long = String(repeating: "a", count: 1 << 20)
        let bytes = Array("data: \(long)\n\ndata: x\n\nid: 2\ndata: y\n\n".utf8)
        let (events, rest) = try await offThreadPool { () -> ([ServerSentEvent], ServerSentEvent?) in
            var parser = ServerSentEventParser()
            var events: [ServerSentEvent] = []
            for byte in bytes {
                if let event = try parser.consume(byte) { events.append(event) }
            }
            return (events, parser.finish())
        }
        #expect(rest == nil)
        #expect(events == [ServerSentEvent(data: long), ServerSentEvent(data: "x"), ServerSentEvent(id: "2", data: "y")])
    }

    @Test("serverSentEvents reads an async byte sequence")
    func asyncSequence() async throws {
        let bytes = Array("id: 1\ndata: one\n\n: comment\ndata: two\n\n".utf8)
        let stream = AsyncStream<UInt8> { continuation in
            for byte in bytes { continuation.yield(byte) }
            continuation.finish()
        }
        var events: [ServerSentEvent] = []
        for try await event in stream.serverSentEvents { events.append(event) }
        #expect(events == [ServerSentEvent(id: "1", data: "one"), ServerSentEvent(data: "two")])
    }
}
