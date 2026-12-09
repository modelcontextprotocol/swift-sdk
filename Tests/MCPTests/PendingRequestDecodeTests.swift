import Dispatch
import Foundation
import Synchronization
import Testing

@testable import MCP

/// A custom `SerialExecutor` backed by a dedicated serial queue that records
/// which OS thread is actively running an isolated job.
private final class TrackingExecutor: SerialExecutor {
    private let queue = DispatchQueue(label: "test.mcp.pending-request.tracking-executor")
    private let activeThread = Mutex<ObjectIdentifier?>(nil)

    var isRunningOnThisExecutor: Bool {
        let current = ObjectIdentifier(Thread.current)
        return activeThread.withLock { $0 == current }
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        let ref = asUnownedSerialExecutor()
        queue.async { [self] in
            let current = ObjectIdentifier(Thread.current)
            activeThread.withLock { $0 = current }
            defer { activeThread.withLock { $0 = nil } }
            unowned.runSynchronously(on: ref)
        }
    }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor {
        UnownedSerialExecutor(ordinary: self)
    }
}

private actor TrackedActor {
    private let executor: TrackingExecutor

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        executor.asUnownedSerialExecutor()
    }

    init(executor: TrackingExecutor) {
        self.executor = executor
    }

    func resume(_ pending: AnyPendingRequest, decodingResultData data: Data) -> Bool {
        pending.resume(decodingResultData: data)
    }

    func resume(_ pending: AnyPendingRequest, returning value: Value) -> Bool {
        pending.resume(returning: value)
    }

    func awaitValue<T: Sendable>(of slot: ResponseSlot<T>) async throws -> T {
        try await slot.value()
    }

    /// Mirrors `Client.register`'s actor-isolated `Task` + `withTaskCancellationHandler`
    /// shape so the suspended-waiter test exercises the exact production executor hops.
    func spawnWaiter<T: Sendable>(for slot: ResponseSlot<T>) -> Task<T, Error> {
        Task {
            try await withTaskCancellationHandler {
                try await slot.value()
            } onCancel: {
                slot.resolve(.failure(CancellationError()))
            }
        }
    }
}

/// Per-test decode hook keyed by UUID so parallel tests never share state.
private final class DecodeProbe: Sendable {
    private static let registry = Mutex<[String: @Sendable () -> Void]>([:])

    let id = UUID().uuidString

    init(onDecode: @escaping @Sendable () -> Void) {
        Self.registry.withLock { $0[id] = onDecode }
    }

    func unregister() {
        Self.registry.withLock { _ = $0.removeValue(forKey: id) }
    }

    static func record(id: String) {
        let callback = registry.withLock { $0[id] }
        callback?()
    }
}

private enum ProbedMethod: MCP.Method {
    static let name = "test/probed"
    typealias Parameters = Empty
    typealias Result = ProbedPayload
}

private struct ProbedPayload: Codable, Hashable, Sendable {
    let probeID: String
    let padding: String

    private enum CodingKeys: String, CodingKey {
        case probeID, padding
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let probeID = try container.decode(String.self, forKey: .probeID)
        let padding = try container.decode(String.self, forKey: .padding)
        DecodeProbe.record(id: probeID)
        self.probeID = probeID
        self.padding = padding
    }
}

/// Builds a JSON payload for `ProbedPayload` with an exact target byte count.
private func makeProbedJSON(probeID: String, exactByteCount: Int) -> Data {
    let prefix = "{\"probeID\":\"\(probeID)\",\"padding\":\""
    let suffix = "\"}"
    let paddingCount = max(0, exactByteCount - prefix.utf8.count - suffix.utf8.count)
    return Data((prefix + String(repeating: "a", count: paddingCount) + suffix).utf8)
}

@Suite("PendingRequest Off-Actor Decoding Tests", .timeLimit(.minutes(2)))
struct PendingRequestDecodeTests {
    @Test("Large JSON payloads decode off the resolving actor when a waiter is suspended")
    func largePayloadDecodesOffActorWithWaitingCaller() async throws {
        let executor = TrackingExecutor()
        let actor = TrackedActor(executor: executor)
        let ranOnActor = Mutex<Bool?>(nil)
        let decodeCount = Mutex(0)
        let probe = DecodeProbe {
            ranOnActor.withLock { $0 = executor.isRunningOnThisExecutor }
            decodeCount.withLock { $0 += 1 }
        }
        defer { probe.unregister() }

        let data = makeProbedJSON(
            probeID: probe.id, exactByteCount: AnyPendingRequest.offActorDecodeThreshold)
        #expect(data.count == AnyPendingRequest.offActorDecodeThreshold)

        let slot = ResponseSlot<ProbedPayload>()
        let pending = AnyPendingRequest(slot)

        let waiter = await actor.spawnWaiter(for: slot)
        #expect(await eventually { slot.isWaiting })

        let accepted = await actor.resume(pending, decodingResultData: data)
        #expect(accepted)

        let result = try await waiter.value
        #expect(result.probeID == probe.id)
        #expect(decodeCount.withLock { $0 } == 1)
        #expect(ranOnActor.withLock { $0 } == false)
    }

    @Test("Pre-resolved large payload decodes off the actor even when awaited from that actor")
    func preResolvedLargePayloadDecodesOffActor() async throws {
        let executor = TrackingExecutor()
        let actor = TrackedActor(executor: executor)
        let ranOnActor = Mutex<Bool?>(nil)
        let decodeCount = Mutex(0)
        let probe = DecodeProbe {
            ranOnActor.withLock { $0 = executor.isRunningOnThisExecutor }
            decodeCount.withLock { $0 += 1 }
        }
        defer { probe.unregister() }

        let data = makeProbedJSON(
            probeID: probe.id, exactByteCount: AnyPendingRequest.offActorDecodeThreshold + 1024)
        let slot = ResponseSlot<ProbedPayload>()
        let pending = AnyPendingRequest(slot)

        // Resolve before anyone awaits value(): decode must not run yet.
        let accepted = await actor.resume(pending, decodingResultData: data)
        #expect(accepted)
        #expect(decodeCount.withLock { $0 } == 0)

        // Even when the actor itself awaits slot.value(), nonisolated async value()
        // hops off the actor before running the deferred decode closure.
        let result = try await actor.awaitValue(of: slot)
        #expect(result.probeID == probe.id)
        #expect(decodeCount.withLock { $0 } == 1)
        #expect(ranOnActor.withLock { $0 } == false)
    }

    @Test("Small JSON payloads below the threshold decode inline on the resolving actor")
    func smallPayloadDecodesInline() async throws {
        let executor = TrackingExecutor()
        let actor = TrackedActor(executor: executor)
        let ranOnActor = Mutex<Bool?>(nil)
        let decodeCount = Mutex(0)
        let probe = DecodeProbe {
            ranOnActor.withLock { $0 = executor.isRunningOnThisExecutor }
            decodeCount.withLock { $0 += 1 }
        }
        defer { probe.unregister() }

        let data = makeProbedJSON(
            probeID: probe.id, exactByteCount: AnyPendingRequest.offActorDecodeThreshold - 1)
        #expect(data.count == AnyPendingRequest.offActorDecodeThreshold - 1)

        let slot = ResponseSlot<ProbedPayload>()
        let pending = AnyPendingRequest(slot)

        let accepted = await actor.resume(pending, decodingResultData: data)
        #expect(accepted)
        // Small payloads decode synchronously inside resume() using the caller's decoder.
        #expect(decodeCount.withLock { $0 } == 1)
        #expect(ranOnActor.withLock { $0 } == true)

        let result = try await slot.value()
        #expect(result.probeID == probe.id)
        #expect(decodeCount.withLock { $0 } == 1)
    }

    @Test("Value payloads decode off the resolving actor via ResponseSlot")
    func valuePayloadDecodesOffActor() async throws {
        let executor = TrackingExecutor()
        let actor = TrackedActor(executor: executor)
        let ranOnActor = Mutex<Bool?>(nil)
        let decodeCount = Mutex(0)
        let probe = DecodeProbe {
            ranOnActor.withLock { $0 = executor.isRunningOnThisExecutor }
            decodeCount.withLock { $0 += 1 }
        }
        defer { probe.unregister() }

        let slot = ResponseSlot<ProbedPayload>()
        let pending = AnyPendingRequest(slot)
        let wireValue: Value = .object([
            "probeID": .string(probe.id),
            "padding": .string("hello"),
        ])

        let accepted = await actor.resume(pending, returning: wireValue)
        #expect(accepted)
        #expect(decodeCount.withLock { $0 } == 0)

        let result = try await actor.awaitValue(of: slot)
        #expect(result.probeID == probe.id)
        #expect(result.padding == "hello")
        #expect(decodeCount.withLock { $0 } == 1)
        #expect(ranOnActor.withLock { $0 } == false)
    }

    @Test("Value delivery to Value target short-circuits without a JSON round-trip")
    func valueDeliveryToValueTargetShortCircuits() async throws {
        // Whole-number `.double(0.0)` / `.double(1.0)` would coerce to `.int` on a JSON
        // round-trip through `decodeResponseResult`, so exact equality verifies the
        // short-circuit bypassed JSON re-encoding and decoding.
        let samples: [Value] = [
            .null,
            .bool(true),
            .int(42),
            .double(3.5),
            .double(0.0),
            .string("hello"),
            .array([.null, .int(1), .double(0.0)]),
            .object(["k": .string("v"), "wholeDouble": .double(1.0), "empty": .null]),
        ]

        for sample in samples {
            // ResponseSlot-backed AnyPendingRequest.init(_ slot:)
            let slot = ResponseSlot<Value>()
            let slotPending = AnyPendingRequest(slot)
            #expect(slotPending.resume(returning: sample) == true)
            let slotResult = try await slot.value()
            #expect(slotResult == sample)

            // PendingRequest-backed AnyPendingRequest.init(_ request:)
            let requestResult: Value = try await withCheckedThrowingContinuation { continuation in
                let requestPending = AnyPendingRequest(PendingRequest<Value>(continuation: continuation))
                #expect(requestPending.resume(returning: sample) == true)
            }
            #expect(requestResult == sample)
        }
    }

    @Test("Value.null delivered to Optional<Value> target still decodes as nil")
    func valueNullDeliveryToOptionalValueTargetDecodesAsNil() async throws {
        // ResponseSlot<Value?> via AnyPendingRequest.init(_ slot:)
        let nullSlot = ResponseSlot<Value?>()
        #expect(AnyPendingRequest(nullSlot).resume(returning: Value.null) == true)
        let nullSlotResult = try await nullSlot.value()
        #expect(nullSlotResult == nil)

        // PendingRequest<Value?> via AnyPendingRequest.init(_ request:)
        let nullRequestResult: Value? = try await withCheckedThrowingContinuation { continuation in
            let pending = AnyPendingRequest(PendingRequest<Value?>(continuation: continuation))
            #expect(pending.resume(returning: Value.null) == true)
        }
        #expect(nullRequestResult == nil)

        // Non-null Value still decodes to .some(value) for Optional<Value>.
        let nonNullValue: Value = .object(["a": .int(1)])
        let someSlot = ResponseSlot<Value?>()
        #expect(AnyPendingRequest(someSlot).resume(returning: nonNullValue) == true)
        #expect(try await someSlot.value() == nonNullValue)

        let someRequestResult: Value? = try await withCheckedThrowingContinuation { continuation in
            let pending = AnyPendingRequest(PendingRequest<Value?>(continuation: continuation))
            #expect(pending.resume(returning: nonNullValue) == true)
        }
        #expect(someRequestResult == nonNullValue)
    }

    @Test("Cancelled ResponseSlot skips deferred decoding for large Data and Value payloads")
    func cancelledSlotSkipsDeferredDecode() async throws {
        let decodeCount = Mutex(0)
        let probe = DecodeProbe {
            decodeCount.withLock { $0 += 1 }
        }
        defer { probe.unregister() }

        // Large Data payload arriving after cancellation.
        let dataSlot = ResponseSlot<ProbedPayload>()
        let dataPending = AnyPendingRequest(dataSlot)
        #expect(dataSlot.resolve(.failure(CancellationError())))

        let largeData = makeProbedJSON(
            probeID: probe.id, exactByteCount: AnyPendingRequest.offActorDecodeThreshold + 512)
        #expect(dataPending.resume(decodingResultData: largeData) == false)
        #expect(decodeCount.withLock { $0 } == 0)

        await #expect(throws: CancellationError.self) {
            _ = try await dataSlot.value()
        }
        #expect(decodeCount.withLock { $0 } == 0)

        // Value payload arriving after cancellation.
        let valueSlot = ResponseSlot<ProbedPayload>()
        let valuePending = AnyPendingRequest(valueSlot)
        #expect(valueSlot.resolve(.failure(CancellationError())))

        let wireValue: Value = .object([
            "probeID": .string(probe.id),
            "padding": .string("ignored"),
        ])
        #expect(valuePending.resume(returning: wireValue) == false)
        #expect(decodeCount.withLock { $0 } == 0)

        await #expect(throws: CancellationError.self) {
            _ = try await valueSlot.value()
        }
        #expect(decodeCount.withLock { $0 } == 0)
    }

    @Test("First outcome wins when resolveDeferred races with cancellation")
    func resolveDeferredBeforeCancellationWins() async throws {
        let decodeCount = Mutex(0)
        let probe = DecodeProbe {
            decodeCount.withLock { $0 += 1 }
        }
        defer { probe.unregister() }

        let slot = ResponseSlot<ProbedPayload>()
        let pending = AnyPendingRequest(slot)
        let largeData = makeProbedJSON(
            probeID: probe.id, exactByteCount: AnyPendingRequest.offActorDecodeThreshold + 64)

        #expect(pending.resume(decodingResultData: largeData) == true)
        #expect(slot.resolve(.failure(CancellationError())) == false)

        let result = try await slot.value()
        #expect(result.probeID == probe.id)
        #expect(decodeCount.withLock { $0 } == 1)
    }

    @Test("ResponseSlot.resolveDeferred propagates errors, tracks isWaiting, and ignores subsequent resolutions")
    func responseSlotResolveDeferredDirect() async throws {
        struct SampleError: Error, Equatable {}

        // Error propagation through deferred closure + isWaiting transitions.
        let errorSlot = ResponseSlot<Int>()
        #expect(errorSlot.isWaiting == false)
        let waiter = Task { try await errorSlot.value() }
        #expect(await eventually { errorSlot.isWaiting })

        #expect(errorSlot.resolveDeferred { throw SampleError() } == true)
        #expect(errorSlot.isWaiting == false)

        let secondClosureRan = Mutex(false)
        #expect(
            errorSlot.resolveDeferred {
                secondClosureRan.withLock { $0 = true }
                return 42
            } == false)

        await #expect(throws: SampleError.self) {
            _ = try await waiter.value
        }
        #expect(secondClosureRan.withLock { $0 } == false)
    }

    @Test("ResultDecodingError matches identically for small, large, and Value invalid payloads")
    func resultDecodingErrorParity() async throws {
        // Invalid CallTool.Result: content[0].text is a number instead of a String.
        let smallJSON = Data(#"{"content":[{"type":"text","text":123}]}"#.utf8)
        #expect(smallJSON.count < AnyPendingRequest.offActorDecodeThreshold)

        let pad = String(repeating: "x", count: AnyPendingRequest.offActorDecodeThreshold)
        let largeJSON = Data(
            #"{"content":[{"type":"text","text":123}],"extra":"\#(pad)"}"#.utf8)
        #expect(largeJSON.count >= AnyPendingRequest.offActorDecodeThreshold)

        let invalidValue: Value = .object([
            "content": .array([.object(["type": .string("text"), "text": .int(123)])])
        ])

        let smallSlot = ResponseSlot<CallTool.Result>()
        #expect(AnyPendingRequest(smallSlot).resume(decodingResultData: smallJSON))

        let largeSlot = ResponseSlot<CallTool.Result>()
        #expect(AnyPendingRequest(largeSlot).resume(decodingResultData: largeJSON))

        let valueSlot = ResponseSlot<CallTool.Result>()
        #expect(AnyPendingRequest(valueSlot).resume(returning: invalidValue))

        func extractError(_ slot: ResponseSlot<CallTool.Result>) async throws -> ResultDecodingError {
            do {
                _ = try await slot.value()
                Issue.record("Expected ResultDecodingError")
                throw CancellationError()
            } catch let error as ResultDecodingError {
                return error
            }
        }

        let smallErr = try await extractError(smallSlot)
        let largeErr = try await extractError(largeSlot)
        let valueErr = try await extractError(valueSlot)

        #expect(smallErr.expectedTypeName == largeErr.expectedTypeName)
        #expect(smallErr.expectedTypeName == valueErr.expectedTypeName)
        #expect(smallErr.rawResult == invalidValue)
        #expect(valueErr.rawResult == invalidValue)
        #expect(largeErr.rawResult.objectValue?["content"] == invalidValue.objectValue?["content"])
        #expect(largeErr.rawResult.objectValue?["extra"] == .string(pad))

        // Coding path must remain relative to `result` in all three paths.
        func codingPathDescription(_ error: ResultDecodingError) -> String? {
            guard let decodingError = error.underlyingError as? DecodingError else { return nil }
            let context: DecodingError.Context
            switch decodingError {
            case .typeMismatch(_, let c), .valueNotFound(_, let c), .keyNotFound(_, let c), .dataCorrupted(let c):
                context = c
            @unknown default:
                return nil
            }
            return context.codingPath.map { key in
                key.intValue.map { "[\($0)]" } ?? key.stringValue
            }.joined(separator: ".")
        }

        let expectedPath = "content.[0].text"
        #expect(codingPathDescription(smallErr) == expectedPath)
        #expect(codingPathDescription(largeErr) == expectedPath)
        #expect(codingPathDescription(valueErr) == expectedPath)

        // Completely malformed (non-JSON) large payload falls back to rawResult == .null.
        let corruptLarge = Data(("{" + String(repeating: " ", count: AnyPendingRequest.offActorDecodeThreshold)).utf8)
        let corruptSlot = ResponseSlot<CallTool.Result>()
        #expect(AnyPendingRequest(corruptSlot).resume(decodingResultData: corruptLarge))
        let corruptErr = try await extractError(corruptSlot)
        #expect(corruptErr.expectedTypeName == smallErr.expectedTypeName)
        #expect(corruptErr.rawResult == .null)
    }

    @Test("PendingRequest continuation decodes small, large, Value, typed, and error outcomes")
    func pendingRequestContinuationDecoding() async throws {
        // Small JSON slice.
        let smallResult: CallTool.Result = try await withCheckedThrowingContinuation { continuation in
            let pending = AnyPendingRequest(PendingRequest<CallTool.Result>(continuation: continuation))
            let data = Data(#"{"content":[{"type":"text","text":"small"}]}"#.utf8)
            #expect(pending.resume(decodingResultData: data))
        }
        #expect(smallResult.content == [.text("small")])

        // Large JSON slice (>= threshold).
        let largeText = String(repeating: "z", count: AnyPendingRequest.offActorDecodeThreshold + 128)
        let largeResult: CallTool.Result = try await withCheckedThrowingContinuation { continuation in
            let pending = AnyPendingRequest(PendingRequest<CallTool.Result>(continuation: continuation))
            let data = Data(#"{"content":[{"type":"text","text":"\#(largeText)"}]}"#.utf8)
            #expect(data.count >= AnyPendingRequest.offActorDecodeThreshold)
            #expect(pending.resume(decodingResultData: data))
        }
        #expect(largeResult.content == [.text(largeText)])

        // Value decoding.
        let valueResult: CallTool.Result = try await withCheckedThrowingContinuation { continuation in
            let pending = AnyPendingRequest(PendingRequest<CallTool.Result>(continuation: continuation))
            let wire: Value = .object([
                "content": .array([.object(["type": .string("text"), "text": .string("from-value")])])
            ])
            #expect(pending.resume(returning: wire))
        }
        #expect(valueResult.content == [.text("from-value")])

        // Invalid JSON slice produces ResultDecodingError.
        do {
            let _: CallTool.Result = try await withCheckedThrowingContinuation { continuation in
                let pending = AnyPendingRequest(PendingRequest<CallTool.Result>(continuation: continuation))
                pending.resume(decodingResultData: Data(#"{"content":"not-an-array"}"#.utf8))
            }
            Issue.record("Expected ResultDecodingError")
        } catch let error as ResultDecodingError {
            #expect(error.rawResult == .object(["content": .string("not-an-array")]))
        }

        // Direct typed value and type mismatch.
        let typed: CallTool.Result = try await withCheckedThrowingContinuation { continuation in
            let pending = AnyPendingRequest(PendingRequest<CallTool.Result>(continuation: continuation))
            #expect(pending.resume(returning: CallTool.Result(content: [.text("direct")])))
        }
        #expect(typed.content == [.text("direct")])

        await #expect(throws: TypeMismatchError.self) {
            let _: CallTool.Result = try await withCheckedThrowingContinuation { continuation in
                let pending = AnyPendingRequest(PendingRequest<CallTool.Result>(continuation: continuation))
                pending.resume(returning: "wrong-type")
            }
        }
    }

    @Test("Client handles concurrent large CallTool responses alongside ping RPCs")
    func endToEndConcurrentLargeToolCallsAndPings() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let largeText = String(repeating: "A", count: 256 * 1024)

        let server = Server(
            info: .init(name: "test-server", version: "1.0"),
            capabilities: .init(tools: .init())
        )
        await server.setHandler(for: CallTool.self) { params, _ in
            guard params.name == "large" else {
                return CallTool.Result(content: [.text("unknown")], isError: true)
            }
            return CallTool.Result(content: [.text(largeText)])
        }
        try await server.start(transport: serverTransport)

        let client = Client(info: .init(name: "test-client", version: "1.0"))
        _ = try await client.connect(transport: clientTransport)

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<4 {
                    group.addTask {
                        let result = try await client.callTool(name: "large")
                        #expect(result.content == [.text(largeText)])
                    }
                }
                for _ in 0..<8 {
                    group.addTask {
                        try await client.ping()
                    }
                }
                try await group.waitForAll()
            }
        } catch {
            await client.disconnect()
            await server.stop()
            throw error
        }

        await client.disconnect()
        await server.stop()
    }

    @Test("Client end-to-end delivers large custom responses and preserves ResultDecodingError")
    func clientEndToEndLargeResponseAndDecodingError() async throws {
        let transport = MockTransport()
        let client = Client(info: .init(name: "test-client", version: "1.0"), configuration: .handshake)

        let connectTask = Task { try await client.connect(transport: transport) }
        #expect(await eventually { await !transport.sentMessages.isEmpty })
        let initRaw = try #require(await transport.sentMessages.first)
        let initJSON = try JSONSerialization.jsonObject(with: Data(initRaw.utf8)) as? [String: Any]
        let initID = try #require(initJSON?["id"])
        let initIDJSON = (initID as? String).map { "\"\($0)\"" } ?? "\(initID)"
        await transport.queue(
            data: Data(#"{"jsonrpc":"2.0","id":\#(initIDJSON),"result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"mock","version":"1.0"}}}"#.utf8)
        )
        _ = try await connectTask.value

        let decodeCount = Mutex(0)
        let probe = DecodeProbe {
            decodeCount.withLock { $0 += 1 }
        }
        defer { probe.unregister() }

        do {
            // 1. Large valid response (>= offActorDecodeThreshold) decodes cleanly via Client's fast path.
            let handle1 = try await client.send(ProbedMethod.request(id: .number(9001)))
            let largeResult = String(
                decoding: makeProbedJSON(
                    probeID: probe.id,
                    exactByteCount: AnyPendingRequest.offActorDecodeThreshold + 2048
                ),
                as: UTF8.self
            )
            await transport.queue(
                data: Data(#"{"jsonrpc":"2.0","id":9001,"result":\#(largeResult)}"#.utf8)
            )
            let payload = try await handle1.value
            #expect(payload.probeID == probe.id)
            #expect(decodeCount.withLock { $0 } == 1)

            // 2. Large schema-mismatched response preserves ResultDecodingError and rawResult off-actor.
            let handle2 = try await client.send(ProbedMethod.request(id: .number(9002)))
            let badPadding = String(repeating: "x", count: AnyPendingRequest.offActorDecodeThreshold + 1024)
            await transport.queue(
                data: Data(#"{"jsonrpc":"2.0","id":9002,"result":{"unexpected":"\#(badPadding)"}}"#.utf8)
            )
            let decodingError = await #expect(throws: ResultDecodingError.self) {
                _ = try await handle2.value
            }
            #expect(decodingError?.rawResult == .object(["unexpected": .string(badPadding)]))
        } catch {
            await client.disconnect()
            throw error
        }

        await client.disconnect()
    }
}
