import Foundation
import Testing

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@Suite("URLProtocolStop", .serialized, .timeLimit(.minutes(2)))
struct URLProtocolStopTests {
    /// Every event, in order.
    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        func append(_ name: String) { lock.withLock { names.append(name) } }
        var all: [String] { lock.withLock { names } }
    }

    @Test("stop() returns only after a client call in progress, and no call runs after it")
    func stopWaitsForCallInProgress() async {
        let stop = URLProtocolStop()
        let events = Events()
        let (calling, callingContinuation) = AsyncStream<Void>.makeStream()
        let stopping = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            stop.ifLoading {
                callingContinuation.yield()
                stopping.wait()
                // The call holds on once the other thread is about to call
                // stop(), so stop() reaches the lock while the call has it.
                Thread.sleep(forTimeInterval: 0.2)
                events.append(stop.isStopped ? "call after stop" : "call")
            }
        }
        for await _ in calling { break }
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                stopping.signal()
                stop.stop()
                events.append("stopped")
                stop.ifLoading { events.append("late call") }
                continuation.resume()
            }
        }
        #expect(events.all == ["call", "stopped"])
        #expect(stop.isStopped)
    }

    @Test("stop() from inside a client call does not wait for it")
    func stopInsideCall() {
        let stop = URLProtocolStop()
        let start = ContinuousClock.now
        stop.ifLoading { stop.stop() }
        #expect(ContinuousClock.now - start < .milliseconds(500))
        #expect(stop.isStopped)
    }

    #if canImport(FoundationNetworking)
        /// Answers every request from a thread of its own, through
        /// ``URLProtocolStop/ifLoading(_:_:)``.
        final class ThreadedAnswerProtocol: URLProtocol {
            private let stop = URLProtocolStop()

            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

            override func startLoading() {
                let loader = SendableURLProtocol(self)
                Thread.detachNewThread { loader.value.answer() }
            }

            private func answer() {
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
                stop.ifLoading(self) { [self] in
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                }
                stop.ifLoading(self) { [self] in client?.urlProtocol(self, didLoad: Data("ok".utf8)) }
                stop.ifLoading(self) { [self] in client?.urlProtocolDidFinishLoading(self) }
            }

            override func stopLoading() { stop.stop() }
        }

        // corelibs reads the session's task registry in each client call and
        // changes it on the session's work queue: a call from another thread,
        // while the session adds and removes other tasks, crashed the process.
        @Test("Client calls made from other threads, for many tasks of one session, do not crash")
        func manyTasksOfOneSession() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ThreadedAnswerProtocol.self]
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            let url = URL(string: "http://127.0.0.1:9/answer")!
            for _ in 0..<20 {
                try await withThrowingTaskGroup(of: Data.self) { group in
                    for _ in 0..<50 {
                        group.addTask { try await session.data(from: url).0 }
                    }
                    for try await data in group { #expect(data == Data("ok".utf8)) }
                }
            }
        }
    #endif
}
