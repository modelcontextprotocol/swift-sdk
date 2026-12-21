#if canImport(XPC)
    import Darwin
    import Dispatch
    import Foundation
    import Logging
    #if os(macOS)
        import Security
    #endif
    import Synchronization
    import Testing
    import XPC

    @testable import MCP

    // MARK: - MockXPCConnection

    /// Deterministic mock implementation of `XPCConnectionProtocol` for unit testing and
    /// `TransportContractTests`.
    ///
    /// `@unchecked Sendable` is sound because all mutable state is guarded by `state: Mutex<State>`.
    final class MockXPCConnection: XPCConnectionProtocol, @unchecked Sendable {
        struct BoxedXPCObject: @unchecked Sendable {
            let value: xpc_object_t
        }

        struct State {
            var isActivated = false
            var isCancelled = false
            var peerIdentity: XPCTransport.PeerIdentity?
            var configuredRequirements: [XPCTransport.PeerRequirement] = []
            var peerRequirementError: Swift.Error?
            var eventHandler: (@Sendable (xpc_object_t) -> Void)?
            var sentMessages: [BoxedXPCObject] = []
            var deferBarriers = false
            var pendingBarriers: [@Sendable (Bool) -> Void] = []
        }

        private let state = Mutex(State())

        var isActivated: Bool { state.withLock { $0.isActivated } }
        var isCancelled: Bool { state.withLock { $0.isCancelled } }
        var configuredRequirements: [XPCTransport.PeerRequirement] {
            state.withLock { $0.configuredRequirements }
        }
        var sentMessageCount: Int { state.withLock { $0.sentMessages.count } }

        var peerIdentity: XPCTransport.PeerIdentity? {
            get { state.withLock { $0.peerIdentity } }
            set { state.withLock { $0.peerIdentity = newValue } }
        }

        static func makeSyntheticEndpoint() -> XPCTransport.Endpoint {
            let anchor = xpc_connection_create(nil, nil)
            let endpoint = XPCTransport.Endpoint(xpc_endpoint_create(anchor))!
            cancelInactiveXPCConnection(anchor)
            return endpoint
        }

        func setPeerRequirementError(_ error: Swift.Error?) {
            state.withLock { $0.peerRequirementError = error }
        }

        func setDeferBarriers(_ deferBarriers: Bool) {
            state.withLock { $0.deferBarriers = deferBarriers }
        }

        func flushPendingBarriers(delivered: Bool = true) {
            let barriers = state.withLock { current -> [@Sendable (Bool) -> Void] in
                let result = current.pendingBarriers
                current.pendingBarriers.removeAll()
                return result
            }
            for barrier in barriers {
                barrier(delivered)
            }
        }

        func pendingBarrierCount() -> Int {
            state.withLock { $0.pendingBarriers.count }
        }

        func inspectSentMessage(at index: Int, _ body: (xpc_object_t) -> Void) {
            let boxed = state.withLock { $0.sentMessages[index] }
            body(boxed.value)
        }

        func deliver(_ event: xpc_object_t) {
            let handler = state.withLock { $0.eventHandler }
            handler?(event)
        }

        func setPeerRequirement(_ requirement: XPCTransport.PeerRequirement) throws {
            let errorToThrow = state.withLock { current -> Swift.Error? in
                current.configuredRequirements.append(requirement)
                return current.peerRequirementError
            }
            if let errorToThrow {
                throw errorToThrow
            }
        }

        func setEventHandler(_ handler: @escaping @Sendable (xpc_object_t) -> Void) {
            state.withLock { $0.eventHandler = handler }
        }

        func activate() {
            state.withLock { $0.isActivated = true }
        }

        func cancel() {
            state.withLock { $0.isCancelled = true }
        }

        func send(_ message: xpc_object_t) {
            let boxed = BoxedXPCObject(value: message)
            state.withLock { $0.sentMessages.append(boxed) }
        }

        func sendBarrier(_ handler: @escaping @Sendable (_ delivered: Bool) -> Void) {
            let outcome = state.withLock { current -> Bool? in
                if current.isCancelled {
                    return false
                }
                if current.deferBarriers {
                    current.pendingBarriers.append(handler)
                    return nil
                }
                return true
            }
            if let delivered = outcome {
                handler(delivered)
            }
        }
    }

    // MARK: - Helpers

    /// Runs an anonymous `XPCTransport.Listener`, accepts one connection, starts `server` on it,
    /// connects `client`, executes `body`, and tears everything down cleanly.
    private func withAnonymousXPCPair(
        server: Server,
        client: Client,
        listenerMaximumMessageLength: Int = 16 << 20,
        clientMaximumMessageLength: Int = 16 << 20,
        serverTransportSetup: (@Sendable (XPCTransport) async throws -> Void)? = nil,
        _ body: (Client, Server, XPCTransport, XPCTransport) async throws -> Void
    ) async throws {
        let listener = XPCTransport.Listener(maximumMessageLength: listenerMaximumMessageLength)
        let incoming = try await listener.start()

        let acceptReady = Flag()

        let acceptTask = Task<XPCTransport?, Swift.Error> {
            for try await serverTransport in incoming {
                if let serverTransportSetup {
                    try await serverTransportSetup(serverTransport)
                }
                try await server.start(transport: serverTransport)
                await acceptReady.set()
                return serverTransport
            }
            return nil
        }

        let endpoint = try #require(listener.endpoint)
        let clientTransport = XPCTransport(
            endpoint: endpoint,
            maximumMessageLength: clientMaximumMessageLength
        )

        do {
            _ = try await client.connect(transport: clientTransport)
            let didAccept = await eventually { await acceptReady.isSet }
            try #require(didAccept)
            let serverTransport = try #require(try await acceptTask.value)

            try await body(client, server, clientTransport, serverTransport)

            await client.disconnect()
            await server.stop()
            await listener.stop()
        } catch {
            acceptTask.cancel()
            await listener.stop()
            _ = try? await acceptTask.value
            await client.disconnect()
            await server.stop()
            throw error
        }
    }

    #if os(macOS)
        /// Returns the current process's audit session identifier from its Mach `TASK_AUDIT_TOKEN`.
        private func currentProcessAuditSessionIdentifier() -> au_asid_t? {
            var token = audit_token_t()
            var count = mach_msg_type_number_t(
                MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size
            )
            let result = withUnsafeMutablePointer(to: &token) { tokenPtr in
                tokenPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                    task_info(
                        mach_task_self_,
                        task_flavor_t(TASK_AUDIT_TOKEN),
                        intPtr,
                        &count
                    )
                }
            }
            guard result == KERN_SUCCESS else { return nil }
            // Per Darwin <bsm/libbsm.h>, audit_token_to_asid reads token.val[6] as au_asid_t.
            return au_asid_t(bitPattern: token.val.6)
        }
    #endif

    /// Thread-safe log handler capturing `(level, message, metadata)` entries for unit assertions.
    private struct XPCLogCollector: LogHandler {
        struct Entry: Sendable {
            let level: Logger.Level
            let message: String
            let metadata: Logger.Metadata
        }

        private let storage = Locked<[Entry]>([])
        var metadata: Logger.Metadata = [:]
        var logLevel: Logger.Level = .trace

        subscript(metadataKey key: String) -> Logger.Metadata.Value? {
            get { metadata[key] }
            set { metadata[key] = newValue }
        }

        func log(event: LogEvent) {
            let merged = metadata.merging(event.metadata ?? [:]) { _, new in new }
            storage.withLock {
                $0.append(
                    Entry(
                        level: event.level,
                        message: event.message.description,
                        metadata: merged
                    )
                )
            }
        }

        func entries() -> [Entry] {
            storage.withLock { $0 }
        }
    }

    // MARK: - Unit Tests (MockXPCConnection)

    @Suite("XPC Transport Unit Tests", .timeLimit(.minutes(2)))
    struct XPCTransportUnitTests {
        @Test("Outgoing envelope contains uint64 version 1 and data payload")
        func outgoingEnvelopeFormat() async throws {
            let mock = MockXPCConnection()
            let transport = XPCTransport(liveConnection: mock)
            try await transport.connect()

            let payload = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
            try await transport.send(payload)
            try await transport.send(Data())

            #expect(mock.sentMessageCount == 2)
            mock.inspectSentMessage(at: 0) { message in
                #expect(xpc_get_type(message) == XPC_TYPE_DICTIONARY)
                let versionObj = xpc_dictionary_get_value(message, "version")
                #expect(versionObj != nil)
                #expect(versionObj.map { xpc_get_type($0) == XPC_TYPE_UINT64 } == true)
                #expect(versionObj.map { xpc_uint64_get_value($0) } == XPCTransport.wireVersion)

                let payloadObj = xpc_dictionary_get_value(message, "payload")
                #expect(payloadObj != nil)
                #expect(payloadObj.map { xpc_get_type($0) == XPC_TYPE_DATA } == true)
                if let payloadObj {
                    let length = xpc_data_get_length(payloadObj)
                    #expect(length == payload.count)
                    let bytes = xpc_data_get_bytes_ptr(payloadObj).map {
                        Data(bytes: $0, count: length)
                    }
                    #expect(bytes == payload)
                }
                let decoded = try? XPCTransport.WireFormat.decode(message, maximumMessageLength: 1024)
                #expect(decoded == payload)
            }

            // Empty payload round-trips safely without NULL pointer dereference.
            mock.inspectSentMessage(at: 1) { message in
                let payloadObj = xpc_dictionary_get_value(message, "payload")
                #expect(payloadObj.map { xpc_get_type($0) == XPC_TYPE_DATA } == true)
                #expect(payloadObj.map { xpc_data_get_length($0) } == 0)
                let decoded = try? XPCTransport.WireFormat.decode(message, maximumMessageLength: 1024)
                #expect(decoded == Data())
            }

            // Unknown top-level keys in a version-1 envelope are ignored for forward compatibility.
            let extended = XPCTransport.WireFormat.encode(payload)
            xpc_dictionary_set_string(extended, "futureExtension", "ignored-by-v1")
            xpc_dictionary_set_uint64(extended, "traceId", 42)
            let decodedExtended = try XPCTransport.WireFormat.decode(
                extended, maximumMessageLength: 1024
            )
            #expect(decodedExtended == payload)

            await transport.disconnect()
        }

        @Test("Rejects malformed frames: non-dictionary, missing/wrong-type version or payload")
        func rejectsMalformedFrames() async throws {
            let cases: [(String, @Sendable () -> xpc_object_t)] = [
                ("non-dictionary array", { xpc_array_create_empty() }),
                (
                    "missing version",
                    {
                        let dict = xpc_dictionary_create_empty()
                        let data = Data("{}".utf8)
                        data.withUnsafeBytes { buf in
                            xpc_dictionary_set_data(dict, "payload", buf.baseAddress!, buf.count)
                        }
                        return dict
                    }
                ),
                (
                    "string version instead of uint64",
                    {
                        let dict = xpc_dictionary_create_empty()
                        xpc_dictionary_set_string(dict, "version", "1")
                        let data = Data("{}".utf8)
                        data.withUnsafeBytes { buf in
                            xpc_dictionary_set_data(dict, "payload", buf.baseAddress!, buf.count)
                        }
                        return dict
                    }
                ),
                (
                    "int64 version instead of uint64",
                    {
                        let dict = xpc_dictionary_create_empty()
                        xpc_dictionary_set_int64(dict, "version", 1)
                        let data = Data("{}".utf8)
                        data.withUnsafeBytes { buf in
                            xpc_dictionary_set_data(dict, "payload", buf.baseAddress!, buf.count)
                        }
                        return dict
                    }
                ),
                (
                    "missing payload",
                    {
                        let dict = xpc_dictionary_create_empty()
                        xpc_dictionary_set_uint64(dict, "version", 1)
                        return dict
                    }
                ),
                (
                    "string payload instead of data",
                    {
                        let dict = xpc_dictionary_create_empty()
                        xpc_dictionary_set_uint64(dict, "version", 1)
                        xpc_dictionary_set_string(dict, "payload", "{}")
                        return dict
                    }
                ),
            ]

            for (label, makeFrame) in cases {
                let mock = MockXPCConnection()
                let transport = XPCTransport(liveConnection: mock)
                let stream = await transport.receive()
                try await transport.connect()

                mock.deliver(makeFrame())

                var caught: XPCTransportError?
                do {
                    for try await _ in stream {}
                } catch MCPError.transportError(let error as XPCTransportError) {
                    caught = error
                }
                #expect(caught?.reason == .malformedFrame, "Failed for case: \(label)")
                #expect(mock.isCancelled, "Connection should cancel for case: \(label)")
            }
        }

        @Test("Rejects unsupported wire versions", arguments: [UInt64(0), 2, 99])
        func rejectsUnsupportedWireVersions(observedVersion: UInt64) async throws {
            let mock = MockXPCConnection()
            let transport = XPCTransport(liveConnection: mock)
            let stream = await transport.receive()
            try await transport.connect()

            let dict = xpc_dictionary_create_empty()
            xpc_dictionary_set_uint64(dict, "version", observedVersion)
            let data = Data("{}".utf8)
            data.withUnsafeBytes { buf in
                xpc_dictionary_set_data(dict, "payload", buf.baseAddress!, buf.count)
            }
            mock.deliver(dict)

            var caught: XPCTransportError?
            do {
                for try await _ in stream {}
            } catch MCPError.transportError(let error as XPCTransportError) {
                caught = error
            }
            #expect(caught?.reason == .unsupportedWireVersion)
            #expect(caught?.wireVersion == observedVersion)
            #expect(mock.isCancelled)
        }

        @Test("Enforces maximumMessageLength for custom and default 16 MiB limits")
        func enforcesMaximumMessageLength() async throws {
            // Custom limit
            let mock = MockXPCConnection()
            let transport = XPCTransport(liveConnection: mock, maximumMessageLength: 16)
            let stream = await transport.receive()
            try await transport.connect()

            // Exactly 16 bytes succeeds
            let okPayload = Data(repeating: 0x61, count: 16)
            mock.deliver(XPCTransport.WireFormat.encode(okPayload))

            // 17 bytes fails
            let oversized = Data(repeating: 0x62, count: 17)
            mock.deliver(XPCTransport.WireFormat.encode(oversized))

            var received: [Data] = []
            var caught: MCPError?
            do {
                for try await chunk in stream {
                    received.append(chunk)
                }
            } catch let error as MCPError {
                caught = error
            }

            #expect(received == [okPayload])
            #expect(caught == .internalError("Message longer than 16 bytes"))
            #expect(mock.isCancelled)

            // Default 16 MiB wording matches StdioTransport and NetworkTransport
            #expect(XPCTransport.messageTooLong(limit: 16 << 20) == "Message longer than 16 MiB")
            #expect(XPCTransport.messageTooLong(limit: 1024) == "Message longer than 1024 bytes")
        }

        @Test("Fails closed on XPC_ERROR_CONNECTION_INTERRUPTED, INVALID, and TERMINATION_IMMINENT")
        func failsClosedOnConnectionErrors() async throws {
            let errors: [(String, @Sendable () -> xpc_object_t)] = [
                ("INTERRUPTED", { XPC_ERROR_CONNECTION_INTERRUPTED }),
                ("INVALID", { XPC_ERROR_CONNECTION_INVALID }),
                ("TERMINATION_IMMINENT", { XPC_ERROR_TERMINATION_IMMINENT }),
            ]

            for (label, makeError) in errors {
                let mock = MockXPCConnection()
                let transport = XPCTransport(liveConnection: mock)
                let stream = await transport.receive()
                try await transport.connect()

                mock.deliver(makeError())

                var caught: MCPError?
                do {
                    for try await _ in stream {}
                } catch let error as MCPError {
                    caught = error
                }
                #expect(caught == .connectionClosed, "Expected connectionClosed for \(label)")
                #expect(mock.isCancelled, "Expected cancellation for \(label)")
                await #expect(throws: MCPError.connectionClosed) {
                    try await transport.send(Data("{}".utf8))
                }
            }
        }

        @Test("Maps XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT to peerRequirementRejected")
        func mapsPeerCodeSigningRequirementError() async throws {
            let mock = MockXPCConnection()
            let transport = XPCTransport(liveConnection: mock)
            let stream = await transport.receive()
            try await transport.connect()

            mock.deliver(XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT)

            var caught: XPCTransportError?
            do {
                for try await _ in stream {}
            } catch MCPError.transportError(let error as XPCTransportError) {
                caught = error
            }
            #expect(caught?.reason == .peerRequirementRejected)
            #expect(mock.isCancelled)
        }

        @Test("PeerRequirement error during connect() and Listener.start() fails and cancels")
        func peerRequirementApplicationFailure() async throws {
            let expected = MCPError.transportError(
                XPCTransportError(reason: .invalidPeerRequirement, detail: "bad requirement", status: EINVAL)
            )

            // XPCTransport.connect()
            let clientMock = MockXPCConnection()
            clientMock.setPeerRequirementError(expected)
            let transport = XPCTransport(
                liveConnection: clientMock,
                peerRequirement: .sameTeam(signingIdentifier: "com.example.peer")
            )
            await #expect(throws: expected) {
                try await transport.connect()
            }
            #expect(clientMock.isCancelled)
            #expect(!clientMock.isActivated)
            // After failed connect, transport is closed
            await #expect(throws: MCPError.connectionClosed) {
                try await transport.connect()
            }

            // XPCTransport.Listener.start()
            let listenerMock = MockXPCConnection()
            listenerMock.setPeerRequirementError(expected)
            let anchor = XPCTransport.Listener()
            let listener = XPCTransport.Listener(
                connection: listenerMock,
                endpoint: anchor.endpoint,
                peerRequirement: .hasEntitlement("com.example.entitlement")
            )
            await #expect(throws: expected) {
                _ = try await listener.start()
            }
            #expect(listenerMock.isCancelled)
            #expect(!listenerMock.isActivated)
            await #expect(throws: MCPError.connectionClosed) {
                _ = try await listener.start()
            }
            await anchor.stop()
        }

        @Test("Lightweight code requirement Value conversion supports valid types and rejects null/double/NUL")
        func lwcrValueConversion() throws {
            let valid: [String: Value] = [
                "$or": .object([
                    "team-identifier": .string("8XCUU22SN2"),
                    "validation-category": .int(1),
                    "is-init-proc": .bool(false),
                    "tags": .array([.string("a"), .int(2), .bool(true)]),
                ])
            ]
            let xpcDict = try XPCTransport.LWCRConverter.makeDictionary(from: valid)
            #expect(xpc_get_type(xpcDict) == XPC_TYPE_DICTIONARY)
            let orObj = try #require(xpc_dictionary_get_value(xpcDict, "$or"))
            #expect(xpc_get_type(orObj) == XPC_TYPE_DICTIONARY)
            #expect(xpc_dictionary_get_int64(orObj, "validation-category") == 1)
            #expect(xpc_dictionary_get_bool(orObj, "is-init-proc") == false)
            let teamCStr = try #require(xpc_dictionary_get_string(orObj, "team-identifier"))
            #expect(String(cString: teamCStr) == "8XCUU22SN2")
            let tagsObj = try #require(xpc_dictionary_get_value(orObj, "tags"))
            #expect(xpc_get_type(tagsObj) == XPC_TYPE_ARRAY)
            #expect(xpc_array_get_count(tagsObj) == 3)

            // Rejects .null
            do {
                _ = try XPCTransport.LWCRConverter.makeDictionary(from: ["k": .null])
                Issue.record("Expected .null to fail LWCR conversion")
            } catch MCPError.transportError(let error as XPCTransportError) {
                #expect(error.reason == .invalidPeerRequirement)
            }

            // Rejects .double
            do {
                _ = try XPCTransport.LWCRConverter.makeDictionary(from: ["k": .double(3.14)])
                Issue.record("Expected .double to fail LWCR conversion")
            } catch MCPError.transportError(let error as XPCTransportError) {
                #expect(error.reason == .invalidPeerRequirement)
            }

            // Rejects embedded NUL byte in key or string value
            do {
                _ = try XPCTransport.LWCRConverter.makeDictionary(from: ["bad\0key": .string("v")])
                Issue.record("Expected NUL byte in key to fail LWCR conversion")
            } catch MCPError.transportError(let error as XPCTransportError) {
                #expect(error.reason == .invalidPeerRequirement)
            }
            do {
                _ = try XPCTransport.LWCRConverter.makeDictionary(from: ["k": .string("bad\0val")])
                Issue.record("Expected NUL byte in string value to fail LWCR conversion")
            } catch MCPError.transportError(let error as XPCTransportError) {
                #expect(error.reason == .invalidPeerRequirement)
            }
        }

        @Test("Dropping unactivated XPCTransport(connection:) and XPCTransport.Listener unwinds safely")
        func droppingUnactivatedConnectionsDoesNotAbort() async throws {
            // Unactivated raw xpc_connection_t wrapped in XPCTransport and dropped without connect()
            do {
                let raw = xpc_connection_create(nil, nil)
                _ = XPCTransport(connection: raw)
            }

            // Unactivated raw xpc_connection_t disconnected before connect()
            do {
                let raw = xpc_connection_create(nil, nil)
                let transport = XPCTransport(connection: raw)
                await transport.disconnect()
            }

            // Unactivated XPCTransport.Listener dropped without start()
            do {
                _ = XPCTransport.Listener()
            }

            // Listener stopped before start()
            let stoppedListener = XPCTransport.Listener()
            await stoppedListener.stop()
            await stoppedListener.stop()  // idempotent
            await #expect(throws: MCPError.connectionClosed) {
                _ = try await stoppedListener.start()
            }

            // Double start() throws alreadyConnected while the first accept stream is alive.
            let activeListener = XPCTransport.Listener()
            let activeStream = try await activeListener.start()
            await #expect(throws: MCPError.alreadyConnected) {
                _ = try await activeListener.start()
            }
            await activeListener.stop()
            _ = activeStream
        }

        @Test("disconnect() during in-flight send barrier resumes with connectionClosed")
        func disconnectDuringInFlightSendBarrier() async throws {
            let mock = MockXPCConnection()
            mock.setDeferBarriers(true)
            let transport = XPCTransport(liveConnection: mock)
            try await transport.connect()

            let sendTask = Task {
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8))
            }

            let barrierQueued = await eventually { mock.pendingBarrierCount() == 1 }
            #expect(barrierQueued)

            await transport.disconnect()

            await #expect(throws: MCPError.connectionClosed) {
                try await sendTask.value
            }

            // Firing the late barrier after disconnect must not crash or double-resume.
            mock.flushPendingBarriers()
        }

        @Test("Peer invalidation during in-flight send barrier resumes with connectionClosed")
        func peerInvalidationDuringInFlightSendBarrier() async throws {
            let mock = MockXPCConnection()
            mock.setDeferBarriers(true)
            let transport = XPCTransport(liveConnection: mock)
            let stream = await transport.receive()
            try await transport.connect()

            let sendTask = Task {
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8))
            }

            let barrierQueued = await eventually { mock.pendingBarrierCount() == 1 }
            #expect(barrierQueued)

            mock.deliver(XPC_ERROR_CONNECTION_INVALID)

            await #expect(throws: MCPError.connectionClosed) {
                try await sendTask.value
            }
            await #expect(throws: MCPError.connectionClosed) {
                for try await _ in stream {}
            }

            mock.flushPendingBarriers()
        }

        @Test("Task cancellation during backpressured send barrier throws CancellationError")
        func taskCancellationDuringSendBarrier() async throws {
            let mock = MockXPCConnection()
            mock.setDeferBarriers(true)
            let transport = XPCTransport(liveConnection: mock)
            try await transport.connect()

            let sendTask = Task {
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8))
            }

            let barrierQueued = await eventually { mock.pendingBarrierCount() == 1 }
            #expect(barrierQueued)

            sendTask.cancel()

            await #expect(throws: CancellationError.self) {
                try await sendTask.value
            }

            mock.flushPendingBarriers()
            await transport.disconnect()
        }

        @Test("In-flight send preserves peerRequirementRejected error when barrier unwinds")
        func inFlightSendPreservesPeerRequirementRejected() async throws {
            let mock = MockXPCConnection()
            mock.setDeferBarriers(true)
            let transport = XPCTransport(liveConnection: mock)
            let stream = await transport.receive()
            try await transport.connect()

            let sendTask = Task {
                try await transport.send(Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8))
            }

            let barrierQueued = await eventually { mock.pendingBarrierCount() == 1 }
            #expect(barrierQueued)

            mock.deliver(XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT)
            mock.flushPendingBarriers(delivered: false)

            do {
                try await sendTask.value
                Issue.record("Expected peerRequirementRejected")
            } catch XPCTransportError.Reason.peerRequirementRejected {
                // Expected: matches via Reason.~= through MCPError.transportError
            }

            do {
                for try await _ in stream {}
                Issue.record("Expected stream to throw peerRequirementRejected")
            } catch XPCTransportError.Reason.peerRequirementRejected {
                // Expected
            }
        }

        @Test("XPCTransportError.Reason.~= matches both direct and wrapped errors and formats descriptions")
        func errorReasonMatchingAndDescriptions() {
            let direct = XPCTransportError(
                reason: .unsupportedWireVersion, detail: "bad", status: EINVAL, wireVersion: 9
            )
            let wrapped: any Swift.Error = MCPError.transportError(direct)

            #expect(XPCTransportError.Reason.unsupportedWireVersion ~= direct)
            #expect(XPCTransportError.Reason.unsupportedWireVersion ~= wrapped)
            #expect(!(XPCTransportError.Reason.malformedFrame ~= wrapped))
            #expect(direct.description.contains("9"))
            #expect(direct.description.contains("bad"))
            #expect(direct.description.contains("errno=\(EINVAL)"))

            let failed = XPCTransportError(reason: .connectionFailed, detail: "boom")
            #expect(XPCTransportError.Reason.connectionFailed ~= MCPError.transportError(failed))
            #expect(failed.description.contains("boom"))
        }

        @Test("Message-before-close FIFO ordering delivers buffered messages before connectionClosed")
        func messageBeforeCloseFIFO() async throws {
            let mock = MockXPCConnection()
            let transport = XPCTransport(liveConnection: mock)
            let stream = await transport.receive()
            try await transport.connect()

            let first = Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8)
            let second = Data(#"{"jsonrpc":"2.0","id":2,"result":{}}"#.utf8)
            let trailing = Data(#"{"jsonrpc":"2.0","id":3,"result":{}}"#.utf8)

            mock.deliver(XPCTransport.WireFormat.encode(first))
            mock.deliver(XPCTransport.WireFormat.encode(second))
            mock.deliver(XPC_ERROR_CONNECTION_INVALID)
            mock.deliver(XPCTransport.WireFormat.encode(trailing))

            var received: [Data] = []
            var caught: MCPError?
            do {
                for try await chunk in stream {
                    received.append(chunk)
                }
            } catch let error as MCPError {
                caught = error
            }
            #expect(received == [first, second])
            #expect(caught == .connectionClosed)
        }

        @Test("LWCRConverter rejects nesting deeper than maximumDepth")
        func lwcrMaxNestingDepthRejected() {
            var nested: [String: Value] = ["leaf": .string("ok")]
            for _ in 0...(XPCTransport.LWCRConverter.maximumDepth + 2) {
                nested = ["wrap": .object(nested)]
            }
            do {
                _ = try XPCTransport.LWCRConverter.makeDictionary(from: nested)
                Issue.record("Expected deep LWCR nesting to fail")
            } catch XPCTransportError.Reason.invalidPeerRequirement {
                // Expected
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
        }

        @Test("Listener survives peerRequirementRejected, fails on invalidation, and closes cleanly on termination imminent")
        func listenerErrorAndCloseHandling() async throws {
            let mock = MockXPCConnection()
            let listener = XPCTransport.Listener(
                connection: mock, endpoint: MockXPCConnection.makeSyntheticEndpoint()
            )
            let stream = try await listener.start()

            // A single unauthorized peer error must NOT kill the listener: deliver a peer
            // connection immediately afterward and verify the listener yields it cleanly.
            mock.deliver(XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT)
            let peerConn = xpc_connection_create(nil, nil)
            mock.deliver(peerConn)

            var iterator = stream.makeAsyncIterator()
            let accepted = try await iterator.next()
            try #require(accepted != nil)
            #expect(!mock.isCancelled)
            await accepted?.disconnect()

            // Unsolicited XPC_ERROR_CONNECTION_INVALID (e.g. Mach check-in failure) must throw.
            mock.deliver(XPC_ERROR_CONNECTION_INVALID)
            do {
                _ = try await iterator.next()
                Issue.record("Expected unsolicited XPC_ERROR_CONNECTION_INVALID to throw")
            } catch MCPError.transportError(let error as XPCTransportError) {
                #expect(error.reason == .connectionFailed)
            }
            #expect(mock.isCancelled)

            // XPC_ERROR_TERMINATION_IMMINENT finishes the listener stream cleanly without error.
            let termMock = MockXPCConnection()
            let termListener = XPCTransport.Listener(
                connection: termMock, endpoint: MockXPCConnection.makeSyntheticEndpoint()
            )
            let termStream = try await termListener.start()
            termMock.deliver(XPC_ERROR_TERMINATION_IMMINENT)
            var count = 0
            for try await _ in termStream {
                count += 1
            }
            #expect(count == 0)
            #expect(termMock.isCancelled)
        }

        @Test("Listener wakes parked waiters on termination and drains buffered peers FIFO before terminalError")
        func listenerParkedWaiterTerminationAndFIFODrainBeforeError() async throws {
            // 1. Parked waiter wakes with connectionFailed on XPC_ERROR_CONNECTION_INVALID.
            for terminalEvent in [XPC_ERROR_CONNECTION_INVALID, XPC_ERROR_CONNECTION_INTERRUPTED] {
                let mock = MockXPCConnection()
                let listener = XPCTransport.Listener(connection: mock, endpoint: nil)
                let stream = try await listener.start()
                let waiterTask = Task {
                    var iterator = stream.makeAsyncIterator()
                    return try await iterator.next()
                }
                let parked = await eventually { await listener.peerWaiterCount == 1 }
                #expect(parked)
                mock.deliver(terminalEvent)
                do {
                    _ = try await waiterTask.value
                    Issue.record("Expected parked waiter to throw connectionFailed")
                } catch MCPError.transportError(let error as XPCTransportError) {
                    #expect(error.reason == .connectionFailed)
                }
                #expect(mock.isCancelled)
            }

            // 2. Parked waiter wakes with nil on XPC_ERROR_TERMINATION_IMMINENT.
            let termMock = MockXPCConnection()
            let termListener = XPCTransport.Listener(connection: termMock, endpoint: nil)
            let termStream = try await termListener.start()
            let termWaiter = Task {
                var iterator = termStream.makeAsyncIterator()
                return try await iterator.next()
            }
            let termParked = await eventually { await termListener.peerWaiterCount == 1 }
            #expect(termParked)
            termMock.deliver(XPC_ERROR_TERMINATION_IMMINENT)
            let result = try await termWaiter.value
            #expect(result == nil)
            #expect(termMock.isCancelled)

            // 3. Buffered peer drains FIFO before terminalError is thrown.
            let fifoMock = MockXPCConnection()
            let fifoListener = XPCTransport.Listener(connection: fifoMock, endpoint: nil)
            let fifoStream = try await fifoListener.start()
            fifoMock.deliver(xpc_connection_create(nil, nil))
            let buffered = await eventually { await fifoListener.pendingPeerCount == 1 }
            #expect(buffered)
            fifoMock.deliver(XPC_ERROR_CONNECTION_INVALID)
            let cancelled = await eventually { fifoMock.isCancelled }
            #expect(cancelled)

            var fifoIterator = fifoStream.makeAsyncIterator()
            let drainedPeer = try #require(try await fifoIterator.next())
            await drainedPeer.disconnect()
            do {
                _ = try await fifoIterator.next()
                Issue.record("Expected terminalError after draining buffered peer")
            } catch MCPError.transportError(let error as XPCTransportError) {
                #expect(error.reason == .connectionFailed)
            }
        }

        @Test("Listener termination flushes pending and suppressed backlog drops, ignores peer rejection errors, and coalesces unexpected floods")
        func listenerTerminateFlushesDropsAndCoalescesWarnings() async throws {
            // 1. terminateListener(throwing:) flushes queued callback drops and suppressed counts
            //    on both XPC_ERROR_TERMINATION_IMMINENT and XPC_ERROR_CONNECTION_INVALID.
            for event in [XPC_ERROR_TERMINATION_IMMINENT, XPC_ERROR_CONNECTION_INVALID] {
                let collector = XPCLogCollector()
                let logger = Logger(label: "mcp.test.xpc.term-flush") { _ in collector }
                let mock = MockXPCConnection()
                let listener = XPCTransport.Listener(
                    connection: mock, endpoint: nil, maximumPendingPeers: 1, logger: logger
                )
                _ = try await listener.start()
                await listener.recordPendingCallbackDropsForTesting(count: 3)
                mock.deliver(event)
                let cancelled = await eventually { mock.isCancelled }
                #expect(cancelled)
                // Subsequent stop() must be idempotent and not double-log.
                await listener.stop()

                let dropWarnings = collector.entries().filter {
                    $0.level == .warning && $0.message.contains("pending peer backlog limit reached")
                }
                let recoveryWarnings = collector.entries().filter {
                    $0.level == .warning && $0.message.contains("backlog recovered")
                }
                #expect(dropWarnings.count == 1)
                #expect(recoveryWarnings.count == 1)
                #expect(recoveryWarnings.first?.metadata["suppressedDrops"] == "2")
            }

            // 2. XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT is ignored without tearing down the
            //    listener, and unexpectedEventType floods are coalesced cleanly.
            let floodCollector = XPCLogCollector()
            let floodLogger = Logger(label: "mcp.test.xpc.coalesce") { _ in floodCollector }
            let floodMock = MockXPCConnection()
            let floodListener = XPCTransport.Listener(
                connection: floodMock, endpoint: nil, logger: floodLogger
            )
            let floodStream = try await floodListener.start()

            for _ in 0..<5 {
                floodMock.deliver(XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT)
                floodMock.deliver(xpc_dictionary_create_empty())
            }
            floodMock.deliver(xpc_connection_create(nil, nil))

            let coalescedLogged = await eventually {
                let entries = floodCollector.entries()
                let unexpectedTotal = entries
                    .filter { $0.message.contains("Ignored unexpected non-connection event") }
                    .reduce(0) { $0 + (Int($1.metadata["count"]?.description ?? "1") ?? 0) }
                return unexpectedTotal == 5
            }
            #expect(coalescedLogged)

            var iterator = floodStream.makeAsyncIterator()
            let peerAfterFlood = try #require(try await iterator.next())
            await peerAfterFlood.disconnect()
            await floodListener.stop()
        }

        @Test("Listener enforces peerRequirement on itself and does not re-apply it on accepted peers")
        func listenerDoesNotReapplyPeerRequirementOnAcceptedPeers() async throws {
            let mock = MockXPCConnection()
            // Use an LWCR that fails Swift-side validation if applied on a real LiveXPCConnection.
            // Mock listener records the requirement on itself, then delivers an accepted peer:
            // accepted.connect() must succeed without redundantly calling setPeerRequirement again
            // (libxpc documents repeated set_peer_*_requirement calls per connection as a
            // programming error, and the listener already enforces the requirement at check-in).
            let requirement = XPCTransport.PeerRequirement.lightweightCodeRequirement([
                "bad": .null
            ])
            let listener = XPCTransport.Listener(
                connection: mock,
                endpoint: MockXPCConnection.makeSyntheticEndpoint(),
                peerRequirement: requirement
            )
            let stream = try await listener.start()
            #expect(mock.configuredRequirements == [requirement])

            let peerConn = xpc_connection_create(nil, nil)
            mock.deliver(peerConn)

            var iterator = stream.makeAsyncIterator()
            let accepted = try #require(try await iterator.next())
            try await accepted.connect()
            await accepted.disconnect()
            await listener.stop()
        }

        @Test("Listener handles concurrent stream iteration with FIFO waiters and no continuation leak")
        func listenerConcurrentWaitersFIFO() async throws {
            let mock = MockXPCConnection()
            let listener = XPCTransport.Listener(
                connection: mock, endpoint: MockXPCConnection.makeSyntheticEndpoint()
            )
            let stream = try await listener.start()

            // Start waiter 1 and wait deterministically until it is registered in peerWaiters.
            let task1 = Task<XPCTransport?, Swift.Error> {
                var iter = stream.makeAsyncIterator()
                return try await iter.next()
            }
            let firstWaiting = await eventually { await listener.peerWaiterCount == 1 }
            #expect(firstWaiting)

            // Start waiter 2 and wait until both waiters are queued concurrently.
            let task2 = Task<XPCTransport?, Swift.Error> {
                var iter = stream.makeAsyncIterator()
                return try await iter.next()
            }
            let bothWaiting = await eventually { await listener.peerWaiterCount == 2 }
            #expect(bothWaiting)

            // Deliver first peer: must wake task1 first (FIFO), leaving task2 still waiting.
            mock.deliver(xpc_connection_create(nil, nil))
            let accepted1 = try await task1.value
            try #require(accepted1 != nil)
            #expect(await listener.peerWaiterCount == 1)

            // Deliver second peer: wakes task2.
            mock.deliver(xpc_connection_create(nil, nil))
            let accepted2 = try await task2.value
            try #require(accepted2 != nil)
            #expect(await listener.peerWaiterCount == 0)

            await accepted1?.disconnect()
            await accepted2?.disconnect()
            await listener.stop()
        }

        @Test("Cancelled consumer task on Listener.start() stops listener and does not yield buffered peers")
        func listenerCancelledConsumerStopsWithoutYieldingBufferedPeers() async throws {
            // 1. Direct nextAcceptedTransport() cancellation with a buffered peer stops the
            //    listener without yielding the peer and without any manual stop() call.
            let mock = MockXPCConnection()
            let listener = XPCTransport.Listener(
                connection: mock, endpoint: MockXPCConnection.makeSyntheticEndpoint()
            )
            _ = try await listener.start()

            mock.deliver(xpc_connection_create(nil, nil))
            let buffered = await eventually { await listener.pendingPeerCount == 1 }
            #expect(buffered)

            let cancelledConsumer = Task<XPCTransport?, Swift.Error> {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await listener.nextAcceptedTransport()
            }
            let yielded = try await cancelledConsumer.value
            #expect(yielded == nil)
            #expect(mock.isCancelled)
            #expect(await listener.pendingPeerCount == 0)

            // 2. Cancelling a task actively awaiting a peer on the returned stream stops the
            //    listener via onCancel without yielding any peer.
            let waitingMock = MockXPCConnection()
            let waitingListener = XPCTransport.Listener(
                connection: waitingMock, endpoint: MockXPCConnection.makeSyntheticEndpoint()
            )
            let waitingStream = try await waitingListener.start()
            let waitingTask = Task<Int, Swift.Error> {
                var received = 0
                for try await transport in waitingStream {
                    received += 1
                    await transport.disconnect()
                }
                return received
            }
            let isWaiting = await eventually { await waitingListener.peerWaiterCount == 1 }
            #expect(isWaiting)

            waitingTask.cancel()
            let waitingCount = try await waitingTask.value
            #expect(waitingCount == 0)
            let cancelled = await eventually { waitingMock.isCancelled }
            #expect(cancelled)
        }

        @Test("Listener.stop() clears buffered peers and terminalError after listener failure")
        func listenerStopClearsPendingPeersAfterTermination() async throws {
            let mock = MockXPCConnection()
            let listener = XPCTransport.Listener(
                connection: mock, endpoint: MockXPCConnection.makeSyntheticEndpoint()
            )
            let stream = try await listener.start()

            mock.deliver(xpc_connection_create(nil, nil))
            mock.deliver(XPC_ERROR_CONNECTION_INVALID)
            let cancelled = await eventually { mock.isCancelled }
            #expect(cancelled)

            // Explicit stop() after terminateListener(throwing:) discards buffered peers and terminalError.
            await listener.stop()
            var count = 0
            for try await _ in stream {
                count += 1
            }
            #expect(count == 0)
        }

        @Test("Listener enforces maximumPendingPeers backlog cap and resumes accepting after drain")
        func listenerMaximumPendingPeersCap() async throws {
            // 1. Deterministic mock check: deliver 4 peers + TERMINATION_IMMINENT while no
            //    consumer is awaiting; once the listener finishes processing the FIFO event queue,
            //    draining the stream must yield exactly 2 buffered peers (peers 3 and 4 dropped).
            let mock = MockXPCConnection()
            let listener = XPCTransport.Listener(
                connection: mock,
                endpoint: MockXPCConnection.makeSyntheticEndpoint(),
                maximumPendingPeers: 2
            )
            let stream = try await listener.start()

            mock.deliver(xpc_connection_create(nil, nil))
            mock.deliver(xpc_connection_create(nil, nil))
            mock.deliver(xpc_connection_create(nil, nil))
            mock.deliver(xpc_connection_create(nil, nil))
            mock.deliver(XPC_ERROR_TERMINATION_IMMINENT)

            let terminated = await eventually { mock.isCancelled }
            #expect(terminated)
            #expect(await listener.pendingPeerCount == 2)

            var drained = 0
            for try await transport in stream {
                drained += 1
                await transport.disconnect()
            }
            #expect(drained == 2)

            // 2. Real-kernel check: with maximumPendingPeers = 1, a second client connecting
            //    while the backlog is full is rejected (connectionClosed); after draining the
            //    first peer, a third client is accepted cleanly.
            let liveListener = XPCTransport.Listener(maximumPendingPeers: 1)
            let incoming = try await liveListener.start()
            let endpoint = try #require(liveListener.endpoint)

            let client1 = XPCTransport(endpoint: endpoint)
            try await client1.connect()
            try await client1.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8))
            let firstBuffered = await eventually { await liveListener.pendingPeerCount == 1 }
            #expect(firstBuffered)

            let client2 = XPCTransport(endpoint: endpoint)
            let client2Stream = await client2.receive()
            try await client2.connect()
            _ = try? await client2.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8))
            let client2Outcome = Locked<Result<Void, Swift.Error>?>(nil)
            let client2Drain = Task {
                do {
                    for try await _ in client2Stream {}
                    client2Outcome.withLock { $0 = .success(()) }
                } catch {
                    client2Outcome.withLock { $0 = .failure(error) }
                }
            }
            defer { client2Drain.cancel() }
            let client2Closed = await eventually { client2Outcome.withLock { $0 != nil } }
            #expect(client2Closed)
            if case .failure(let error) = client2Outcome.withLock({ $0 }) {
                #expect(error as? MCPError == .connectionClosed)
            } else {
                Issue.record("Expected client2Stream to fail with MCPError.connectionClosed")
            }
            await client2.disconnect()

            var iterator = incoming.makeAsyncIterator()
            let accepted1 = try #require(try await iterator.next())
            await accepted1.disconnect()
            await client1.disconnect()

            let client3 = XPCTransport(endpoint: endpoint)
            try await client3.connect()
            try await client3.send(Data(#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#.utf8))
            let accepted3 = try #require(try await iterator.next())
            await accepted3.disconnect()
            await client3.disconnect()
            await liveListener.stop()
        }

        @Test("Listener backlog drop uses half-capacity hysteresis and logs suppressed drop count")
        func listenerBacklogDropWarningHysteresis() async throws {
            let collector = XPCLogCollector()
            let logger = Logger(label: "mcp.test.xpc.backlog") { _ in collector }
            let mock = MockXPCConnection()
            let listener = XPCTransport.Listener(
                connection: mock, endpoint: nil, maximumPendingPeers: 4, logger: logger
            )
            let stream = try await listener.start()

            // First saturation episode: 4 peers fill the cap; 3 more overflow (exercising the
            // callback-level pre-actor cap as well as the actor backlog cap).
            for _ in 0..<7 {
                mock.deliver(xpc_connection_create(nil, nil))
            }
            // FIFO sentinel processed strictly after the 7 peers in the listener's event loop.
            mock.deliver(xpc_dictionary_create_empty())

            let firstSentinelLogged = await eventually {
                collector.entries().filter {
                    $0.message.contains("Ignored unexpected non-connection event")
                }.count == 1
            }
            #expect(firstSentinelLogged)

            let dropWarningsAfterEpisode1 = collector.entries().filter {
                $0.level == .warning && $0.message.contains("pending peer backlog limit reached")
            }
            #expect(dropWarningsAfterEpisode1.count == 1)
            #expect(await listener.pendingPeerCount == 4)

            // Pop 1 peer (4 -> 3): still above maximumPendingPeers / 2 (2), so hysteresis must NOT
            // re-arm and no recovery summary should be logged yet.
            var iterator = stream.makeAsyncIterator()
            let accepted1 = try #require(try await iterator.next())
            await accepted1.disconnect()
            #expect(await listener.pendingPeerCount == 3)

            // Refill to 4 and drop 1 more peer via handleEvent; still suppressed by hysteresis.
            mock.deliver(xpc_connection_create(nil, nil))
            mock.deliver(xpc_connection_create(nil, nil))
            mock.deliver(xpc_dictionary_create_empty())

            let secondSentinelLogged = await eventually {
                collector.entries().filter {
                    $0.message.contains("Ignored unexpected non-connection event")
                }.count == 2
            }
            #expect(secondSentinelLogged)

            let dropWarningsBeforeHalfDrain = collector.entries().filter {
                $0.level == .warning && $0.message.contains("pending peer backlog limit reached")
            }
            let recoveryWarningsBeforeHalfDrain = collector.entries().filter {
                $0.level == .warning && $0.message.contains("backlog recovered")
            }
            #expect(dropWarningsBeforeHalfDrain.count == 1)
            #expect(recoveryWarningsBeforeHalfDrain.isEmpty)

            // Pop 2 peers (4 -> 3 -> 2 == maximumPendingPeers / 2): hysteresis re-arms and logs
            // the 3 suppressed drops (2 from the first burst + 1 from the second burst).
            let accepted2 = try #require(try await iterator.next())
            await accepted2.disconnect()
            let accepted3 = try #require(try await iterator.next())
            await accepted3.disconnect()
            #expect(await listener.pendingPeerCount == 2)

            let recoveryWarningsAfterHalfDrain = collector.entries().filter {
                $0.level == .warning && $0.message.contains("backlog recovered")
            }
            #expect(recoveryWarningsAfterHalfDrain.count == 1)
            #expect(recoveryWarningsAfterHalfDrain.first?.metadata["suppressedDrops"] == "3")

            // Second saturation episode after re-arm: 2 refill (2 -> 4), 1 overflows -> 2nd warning.
            mock.deliver(xpc_connection_create(nil, nil))
            mock.deliver(xpc_connection_create(nil, nil))
            mock.deliver(xpc_connection_create(nil, nil))
            mock.deliver(xpc_dictionary_create_empty())

            let thirdSentinelLogged = await eventually {
                collector.entries().filter {
                    $0.message.contains("Ignored unexpected non-connection event")
                }.count == 3
            }
            #expect(thirdSentinelLogged)

            let dropWarningsAfterEpisode2 = collector.entries().filter {
                $0.level == .warning && $0.message.contains("pending peer backlog limit reached")
            }
            #expect(dropWarningsAfterEpisode2.count == 2)

            await listener.stop()
        }

        @Test("Listener with maximumPendingPeers == Int.max accepts peers with active waiter without overflow")
        func listenerMaximumPendingPeersIntMaxDoesNotOverflow() async throws {
            let mock = MockXPCConnection()
            let listener = XPCTransport.Listener(
                connection: mock, endpoint: nil, maximumPendingPeers: .max
            )
            let stream = try await listener.start()

            let consumer = Task {
                var iterator = stream.makeAsyncIterator()
                return try await iterator.next()
            }
            let waiterParked = await eventually { await listener.peerWaiterCount == 1 }
            #expect(waiterParked)

            // Previously trapped on Int.max + 1 in CallbackPeerQueue.
            mock.deliver(xpc_connection_create(nil, nil))

            let accepted = try #require(try await consumer.value)
            await accepted.disconnect()
            await listener.stop()
        }

        @Test("Callback drops re-arm hysteresis when admitted peers drain before .callbackDropped and flush on stop")
        func listenerCallbackDropReArmsWhenDrainedAndFlushesOnStop() async throws {
            // 1. Deterministic check: when .callbackDropped runs after pendingPeers has already
            //    drained below half capacity, hysteresis logs suppressed drops and re-arms instead
            //    of staying latched for subsequent episodes.
            let collector = XPCLogCollector()
            let logger = Logger(label: "mcp.test.xpc.callback-hysteresis") { _ in collector }
            let mock = MockXPCConnection()
            let listener = XPCTransport.Listener(
                connection: mock, endpoint: nil, maximumPendingPeers: 4, logger: logger
            )
            _ = try await listener.start()

            await listener.handleCallbackDroppedForTesting(count: 3)
            let dropWarnings1 = collector.entries().filter {
                $0.level == .warning && $0.message.contains("pending peer backlog limit reached")
            }
            let recoveryWarnings1 = collector.entries().filter {
                $0.level == .warning && $0.message.contains("backlog recovered")
            }
            #expect(dropWarnings1.count == 1)
            #expect(recoveryWarnings1.count == 1)
            #expect(recoveryWarnings1.first?.metadata["suppressedDrops"] == "2")

            await listener.handleCallbackDroppedForTesting(count: 2)
            let dropWarnings2 = collector.entries().filter {
                $0.level == .warning && $0.message.contains("pending peer backlog limit reached")
            }
            let recoveryWarnings2 = collector.entries().filter {
                $0.level == .warning && $0.message.contains("backlog recovered")
            }
            #expect(dropWarnings2.count == 2)
            #expect(recoveryWarnings2.count == 2)
            #expect(recoveryWarnings2.last?.metadata["suppressedDrops"] == "1")
            await listener.stop()

            // 2. Deterministic stop() flush: seed pending callback drops directly so eventLoopTask
            //    cannot race ahead, then verify stop() records and flushes the drop summary once.
            let stopCollector = XPCLogCollector()
            let stopLogger = Logger(label: "mcp.test.xpc.stop-flush") { _ in stopCollector }
            let stopMock = MockXPCConnection()
            let stopListener = XPCTransport.Listener(
                connection: stopMock, endpoint: nil, maximumPendingPeers: 1, logger: stopLogger
            )
            _ = try await stopListener.start()
            await stopListener.recordPendingCallbackDropsForTesting(count: 3)
            await stopListener.stop()
            await stopListener.stop()  // idempotent: does not double-log

            let stopDropWarnings = stopCollector.entries().filter {
                $0.level == .warning && $0.message.contains("pending peer backlog limit reached")
            }
            let stopRecoveryWarnings = stopCollector.entries().filter {
                $0.level == .warning && $0.message.contains("backlog recovered")
            }
            #expect(stopDropWarnings.count == 1)
            #expect(stopRecoveryWarnings.count == 1)
            #expect(stopRecoveryWarnings.first?.metadata["suppressedDrops"] == "2")
        }

        @Test("Incoming peer delivered after stop() and unclaimed PendingPeerConnection deinit unwind safely")
        func listenerPeerAfterStopAndPendingPeerDeinit() async throws {
            // Unclaimed PendingPeerConnection tears down its inactive xpc_connection_t in deinit.
            do {
                _ = PendingPeerConnection(xpc_connection_create(nil, nil))
            }

            // Deliver a peer into a listener right as/after stop() runs, covering both the
            // isStopped guard and unclaimed PendingPeerConnection deinit on finished stream.
            let mock = MockXPCConnection()
            let listener = XPCTransport.Listener(connection: mock, endpoint: nil)
            _ = try await listener.start()
            await listener.stop()
            mock.deliver(xpc_connection_create(nil, nil))
            #expect(await listener.pendingPeerCount == 0)
        }

        @Test("Public XPC initializers and all PeerRequirement cases wire cleanly")
        func publicInitializersAndPeerRequirementCoverage() async throws {
            var requirements: [XPCTransport.PeerRequirement] = [
                .sameTeam(),
                .sameTeam(signingIdentifier: "com.example.mcp.client"),
                .platformCode(),
                .platformCode(signingIdentifier: "com.apple.mcp.tool"),
                .hasEntitlement("com.example.mcp.allowed"),
                .entitlement("com.example.mcp.flag", matches: true),
                .entitlement("com.example.mcp.mode", matches: "read-only"),
                .entitlement("com.example.mcp.level", matches: 3),
                .lightweightCodeRequirement(["validation-category": .int(1)]),
            ]
            #if os(macOS) || targetEnvironment(macCatalyst)
                requirements.append(.codeSigningRequirement("anchor apple generic"))
            #endif

            for requirement in requirements {
                let transportMock = MockXPCConnection()
                let transport = XPCTransport(
                    liveConnection: transportMock,
                    peerRequirement: requirement
                )
                try await transport.connect()
                #expect(transportMock.configuredRequirements == [requirement])
                await transport.disconnect()

                let listenerMock = MockXPCConnection()
                let listener = XPCTransport.Listener(
                    connection: listenerMock,
                    endpoint: nil,
                    peerRequirement: requirement
                )
                _ = try await listener.start()
                #expect(listenerMock.configuredRequirements == [requirement])
                await listener.stop()
            }

            #if os(macOS) || targetEnvironment(macCatalyst)
                // Deferred named/Mach client initializers and Mach listener construct and tear down
                // cleanly without activating or requiring a live launchd plist.
                let bundled = XPCTransport(
                    serviceName: "com.example.mcp.test-service",
                    peerRequirement: .sameTeam()
                )
                await bundled.disconnect()

                let machUser = XPCTransport(
                    machServiceName: "com.example.mcp.test-agent",
                    isPrivileged: false,
                    peerRequirement: .sameTeam()
                )
                await machUser.disconnect()

                let machPrivileged = XPCTransport(
                    machServiceName: "com.example.mcp.test-daemon",
                    isPrivileged: true,
                    peerRequirement: nil
                )
                await machPrivileged.disconnect()

                let machListener = XPCTransport.Listener(
                    machServiceName: "com.example.mcp.test-listener",
                    peerRequirement: .sameTeam()
                )
                #expect(machListener.endpoint == nil)
                await machListener.stop()
            #endif
        }

        @Test("PeerIdentity exposes separate UID/GID-only and full macOS initializers")
        func peerIdentityInitializers() {
            let base = XPCTransport.PeerIdentity(
                effectiveUserIdentifier: 501,
                effectiveGroupIdentifier: 20
            )
            #expect(base.effectiveUserIdentifier == 501)
            #expect(base.effectiveGroupIdentifier == 20)
            #expect(base.processIdentifier == nil)
            #expect(base.auditSessionIdentifier == nil)

            let full = XPCTransport.PeerIdentity(
                effectiveUserIdentifier: 501,
                effectiveGroupIdentifier: 20,
                processIdentifier: 4242,
                auditSessionIdentifier: 100_005
            )
            #expect(full.effectiveUserIdentifier == 501)
            #expect(full.effectiveGroupIdentifier == 20)
            #expect(full.processIdentifier == 4242)
            #expect(full.auditSessionIdentifier == 100_005)
            #expect(base != full)
        }

        @Test("Listener without initial endpoint keeps endpoint nil before and after start()")
        func listenerWithoutInitialEndpointKeepsEndpointNilAcrossStart() async throws {
            let mock = MockXPCConnection()
            let listener = XPCTransport.Listener(connection: mock, endpoint: nil)
            #expect(listener.endpoint == nil)

            _ = try await listener.start()
            #expect(listener.endpoint == nil)

            await listener.stop()
        }

        @Test("XPCTransport.accepted(connection:) and Endpoint.init?(_:) accept non-sending handles under Swift 6")
        func swift6NonSendingConnectionAndEndpointWrapping() async throws {
            // 1. Wrapping a non-sending xpc_connection_t parameter (matching xpc_main / custom
            //    listener callbacks) via XPCTransport.accepted(connection:) compiles under Swift 6.
            func wrapIncomingPeer(_ peer: xpc_connection_t) -> XPCTransport {
                XPCTransport.accepted(connection: peer)
            }
            let eventHandlerShape: @Sendable (xpc_object_t) -> XPCTransport? = { event in
                guard xpc_get_type(event) == XPC_TYPE_CONNECTION else { return nil }
                return XPCTransport.accepted(connection: event)
            }
            let rawPeer = xpc_connection_create(nil, nil)
            let wrappedPeer = wrapIncomingPeer(rawPeer)
            await wrappedPeer.disconnect()

            let rawEventPeer = xpc_connection_create(nil, nil)
            let wrappedEventPeer = try #require(eventHandlerShape(rawEventPeer))
            await wrappedEventPeer.disconnect()

            // 2. Wrapping a freshly created xpc_endpoint_t leaves the listener usable afterward,
            //    and wrapping a brokered endpoint extracted from an xpc_dictionary_t compiles.
            let rawListener = xpc_connection_create(nil, nil)
            let createdEndpoint = try #require(
                XPCTransport.Endpoint(xpc_endpoint_create(rawListener))
            )
            cancelInactiveXPCConnection(rawListener)

            let brokered = xpc_dictionary_create_empty()
            xpc_dictionary_set_value(brokered, "endpoint", createdEndpoint.rawValue)
            let extracted: (@Sendable (xpc_object_t) -> XPCTransport.Endpoint?) = { event in
                guard let value = xpc_dictionary_get_value(event, "endpoint") else { return nil }
                return XPCTransport.Endpoint(value)
            }
            let extractedEndpoint = try #require(extracted(brokered))
            #expect(xpc_get_type(extractedEndpoint.rawValue) == XPC_TYPE_ENDPOINT)
        }

        @Test("LiveXPCConnection.setPeerRequirement validates NUL bytes, non-nil signingIdentifier, and activation state")
        func liveXPCConnectionPeerRequirementValidation() throws {
            // 1. Embedded NUL bytes are rejected across every non-LWCR PeerRequirement factory.
            var nulCases: [XPCTransport.PeerRequirement] = [
                .sameTeam(signingIdentifier: "com.example\0bad"),
                .platformCode(signingIdentifier: "com.apple\0bad"),
                .hasEntitlement("com.example\0entitlement"),
                .entitlement("com.example\0bool", matches: true),
                .entitlement("com.example\0str", matches: "ok"),
                .entitlement("com.example.str", matches: "bad\0value"),
                .entitlement("com.example\0int", matches: 7),
            ]
            #if os(macOS) || targetEnvironment(macCatalyst)
                nulCases.append(.codeSigningRequirement("anchor apple\0generic"))
            #endif

            for requirement in nulCases {
                let queue = DispatchQueue(label: "mcp.test.xpc.nul")
                let live = LiveXPCConnection(
                    connection: xpc_connection_create(nil, queue)
                )
                defer { live.cancel() }
                do {
                    try live.setPeerRequirement(requirement)
                    Issue.record("Expected NUL byte in \(requirement) to fail validation")
                } catch XPCTransportError.Reason.invalidPeerRequirement {
                    // Expected
                }
            }

            // 2. Non-nil signingIdentifier on .sameTeam and .platformCode configures cleanly
            //    (or returns ENOTSUP on simulator runtimes without AMFI/LWCR).
            for requirement: XPCTransport.PeerRequirement in [
                .sameTeam(signingIdentifier: "com.example.mcp.client"),
                .platformCode(signingIdentifier: "com.apple.mcp.tool"),
            ] {
                let queue = DispatchQueue(label: "mcp.test.xpc.signing-id")
                let live = LiveXPCConnection(
                    connection: xpc_connection_create(nil, queue)
                )
                defer { live.cancel() }
                #if targetEnvironment(simulator)
                    do {
                        try live.setPeerRequirement(requirement)
                    } catch MCPError.transportError(let error as XPCTransportError) {
                        #expect(error.reason == .invalidPeerRequirement)
                        #expect(error.status == ENOTSUP)
                    }
                #else
                    try live.setPeerRequirement(requirement)
                #endif
            }

            // 3. Post-activation setPeerRequirement fails with invalidPeerRequirement.
            let activeQueue = DispatchQueue(label: "mcp.test.xpc.post-activate")
            let activeLive = LiveXPCConnection(
                connection: xpc_connection_create(nil, activeQueue)
            )
            defer { activeLive.cancel() }
            activeLive.setEventHandler { _ in }
            activeLive.activate()
            do {
                try activeLive.setPeerRequirement(.sameTeam())
                Issue.record("Expected post-activation setPeerRequirement to throw")
            } catch XPCTransportError.Reason.invalidPeerRequirement {
                // Expected
            }
        }

        @Test("Endpoint.init?(_:) accepts XPC_TYPE_ENDPOINT and rejects non-endpoint objects")
        func endpointFailableInitializerValidatesType() throws {
            let listener = XPCTransport.Listener()
            let rawEndpoint = try #require(listener.endpoint).rawValue
            #expect(XPCTransport.Endpoint(rawEndpoint) != nil)

            let nonEndpoint = xpc_dictionary_create_empty()
            #expect(XPCTransport.Endpoint(nonEndpoint) == nil)
        }

        @Test("Post-barrier close does not fail already-delivered send(), and cancellation after encode does not enqueue")
        func postBarrierCloseAndCancellationAfterEncode() async throws {
            // 1. Cancellation arriving after WireFormat.encode() (past the initial checkCancellation)
            //    must still prevent connection.send(envelope) from enqueuing the frame.
            let cancelMock = MockXPCConnection()
            let cancelTransport = XPCTransport(liveConnection: cancelMock)
            try await cancelTransport.connect()
            let cancelledAfterEncode = Task {
                try await cancelTransport.sendForTesting(
                    Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8),
                    afterEncode: {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                )
            }
            do {
                try await cancelledAfterEncode.value
                Issue.record("Expected CancellationError")
            } catch is CancellationError {
                // Expected
            }
            #expect(cancelMock.sentMessageCount == 0)
            await cancelTransport.disconnect()

            // 2. Concurrent deferred sends complete cleanly when flushed, and closing the transport
            //    in the exact actor turn after barrier delivery resumes the continuations (so
            //    isClosed == true when the resumed sends re-enter the actor) must NOT fail them.
            let mock = MockXPCConnection()
            mock.setDeferBarriers(true)
            let transport = XPCTransport(liveConnection: mock)
            try await transport.connect()

            let send1 = Task {
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8))
            }
            let send2 = Task {
                try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8))
            }

            let bothQueued = await eventually { mock.pendingBarrierCount() == 2 }
            #expect(bothQueued)

            // Flush both barriers and mark isClosed = true in one actor turn so both resumed
            // sends deterministically observe isClosed == true upon re-entering XPCTransport.
            await transport.disconnectAfterForTesting {
                mock.flushPendingBarriers(delivered: true)
            }

            try await send1.value
            try await send2.value
        }

        #if os(macOS) || targetEnvironment(macCatalyst)
            @Test("runService dispatch helper wires peerRequirement, maximumMessageLength, transaction cleanup, and handler")
            func runServiceDispatchHelper() async throws {
                let mock = MockXPCConnection()
                let handled = Flag()
                let finished = Mutex(false)
                let requirement = XPCTransport.PeerRequirement.sameTeam(
                    signingIdentifier: "com.example.client"
                )
                let connectErrors = Locked<[Swift.Error]>([])
                let config = XPCTransport.Listener.ServiceConfiguration(
                    peerRequirement: requirement,
                    maximumMessageLength: 4096,
                    logger: nil
                ) { transport in
                    #expect(await transport.maximumMessageLength == 4096)
                    do {
                        try await transport.connect()
                    } catch {
                        connectErrors.withLock { $0.append(error) }
                    }
                    // Transaction cleanup must NOT have fired while the async peer handler is active.
                    #expect(!finished.withLock { $0 })
                    await handled.set()
                    await transport.disconnect()
                    #expect(!finished.withLock { $0 })
                }

                let dispatchedTask = XPCTransport.Listener.dispatchServiceConnection(
                    { mock },
                    onReject: { mock.cancel() },
                    configuration: config,
                    onFinish: {
                        finished.withLock { $0 = true }
                    }
                )
                let task = try #require(dispatchedTask)
                await task.value

                #expect(connectErrors.withLock { $0 }.isEmpty)
                #expect(await handled.isSet)
                #expect(finished.withLock { $0 })
                #expect(mock.configuredRequirements == [requirement])
                #expect(mock.isActivated)
                #expect(mock.isCancelled)
                #expect(config.peerLimiter.activeCount == 0)

                // Even if handler returns without disconnecting the transport, dispatchServiceConnection
                // disconnects it before invoking onFinish (which ends the macOS XPC transaction).
                let unclosedMock = MockXPCConnection()
                let unclosedConnectErrors = Locked<[Swift.Error]>([])
                let cancelledBeforeOnFinish = Locked(false)
                let unclosedConfig = XPCTransport.Listener.ServiceConfiguration(
                    peerRequirement: nil,
                    maximumMessageLength: 4096,
                    logger: nil
                ) { transport in
                    do {
                        try await transport.connect()
                    } catch {
                        unclosedConnectErrors.withLock { $0.append(error) }
                    }
                }
                let dispatchedUnclosed = XPCTransport.Listener.dispatchServiceConnection(
                    { unclosedMock },
                    onReject: { unclosedMock.cancel() },
                    configuration: unclosedConfig,
                    onFinish: {
                        cancelledBeforeOnFinish.withLock { $0 = unclosedMock.isCancelled }
                    }
                )
                let unclosedTask = try #require(dispatchedUnclosed)
                await unclosedTask.value
                #expect(unclosedConnectErrors.withLock { $0 }.isEmpty)
                #expect(unclosedMock.isActivated)
                #expect(cancelledBeforeOnFinish.withLock { $0 })
                #expect(unclosedMock.isCancelled)
                #expect(unclosedConfig.peerLimiter.activeCount == 0)
            }

            @Test("runService dispatch enforces maximumConcurrentPeers, coalesces rejection logs, and releases slots")
            func runServiceConcurrencyLimitAndCoalescing() async throws {
                let collector = XPCLogCollector()
                let logger = Logger(label: "mcp.test.xpc.runservice-cap") { _ in collector }
                let releaseHandlers = Flag()
                let startedCount = Locked(0)
                let acquiredCount = Locked(0)
                let finishedCount = Locked(0)

                let config = XPCTransport.Listener.ServiceConfiguration(
                    peerRequirement: nil,
                    maximumMessageLength: 4096,
                    maximumConcurrentPeers: 2,
                    logger: logger
                ) { transport in
                    startedCount.withLock { $0 += 1 }
                    _ = await eventually { await releaseHandlers.isSet }
                    await transport.disconnect()
                }

                let peer1 = MockXPCConnection()
                let peer2 = MockXPCConnection()
                let dispatched1 = XPCTransport.Listener.dispatchServiceConnection(
                    { peer1 },
                    onReject: { peer1.cancel() },
                    configuration: config,
                    onAcquire: { acquiredCount.withLock { $0 += 1 } },
                    onFinish: { finishedCount.withLock { $0 += 1 } }
                )
                let task1 = try #require(dispatched1)
                let dispatched2 = XPCTransport.Listener.dispatchServiceConnection(
                    { peer2 },
                    onReject: { peer2.cancel() },
                    configuration: config,
                    onAcquire: { acquiredCount.withLock { $0 += 1 } },
                    onFinish: { finishedCount.withLock { $0 += 1 } }
                )
                let task2 = try #require(dispatched2)
                #expect(config.peerLimiter.activeCount == 2)
                #expect(acquiredCount.withLock { $0 } == 2)

                // Peers 3 and 4 arrive while at capacity: neither calls acceptConnection nor onAcquire,
                // both invoke onReject immediately, and only the first logs a warning.
                let rejectedAcceptCalls = Locked(0)
                let rejectedCallbacks = Locked(0)
                for _ in 0..<2 {
                    let dropped = XPCTransport.Listener.dispatchServiceConnection(
                        {
                            rejectedAcceptCalls.withLock { $0 += 1 }
                            return MockXPCConnection()
                        },
                        onReject: { rejectedCallbacks.withLock { $0 += 1 } },
                        configuration: config,
                        onAcquire: { acquiredCount.withLock { $0 += 1 } },
                        onFinish: { finishedCount.withLock { $0 += 1 } }
                    )
                    #expect(dropped == nil)
                }
                #expect(rejectedAcceptCalls.withLock { $0 } == 0)
                #expect(rejectedCallbacks.withLock { $0 } == 2)
                #expect(acquiredCount.withLock { $0 } == 2)
                let warningsWhileFull = collector.entries().filter { $0.level == .warning }
                #expect(warningsWhileFull.count == 1)
                #expect(warningsWhileFull[0].message.contains("maximumConcurrentPeers (2)"))

                // Release active handlers so slots free up and recovery summary warning is logged.
                await releaseHandlers.set()
                await task1.value
                await task2.value
                #expect(config.peerLimiter.activeCount == 0)
                #expect(finishedCount.withLock { $0 } == 2)
                #expect(startedCount.withLock { $0 } == 2)

                // Recovery warning summarizes the 1 additional suppressed peer rejected while full.
                let warningsAfterRelease = collector.entries().filter { $0.level == .warning }
                #expect(warningsAfterRelease.count == 2)
                #expect(warningsAfterRelease[1].message.contains("1 additional incoming peer"))

                // Nil acceptConnection cleans up cleanly without leaking a slot or firing onAcquire.
                let nilRejected = Locked(false)
                let nilTask = XPCTransport.Listener.dispatchServiceConnection(
                    { nil },
                    onReject: { nilRejected.withLock { $0 = true } },
                    configuration: config,
                    onAcquire: { acquiredCount.withLock { $0 += 1 } },
                    onFinish: { finishedCount.withLock { $0 += 1 } }
                )
                #expect(nilTask == nil)
                #expect(nilRejected.withLock { $0 })
                #expect(config.peerLimiter.activeCount == 0)
                #expect(acquiredCount.withLock { $0 } == 2)

                // A new peer succeeds once slots are freed.
                let peer5 = MockXPCConnection()
                let dispatched5 = XPCTransport.Listener.dispatchServiceConnection(
                    { peer5 },
                    onReject: { peer5.cancel() },
                    configuration: config,
                    onAcquire: { acquiredCount.withLock { $0 += 1 } },
                    onFinish: { finishedCount.withLock { $0 += 1 } }
                )
                let task5 = try #require(dispatched5)
                await task5.value
                #expect(config.peerLimiter.activeCount == 0)
                #expect(acquiredCount.withLock { $0 } == 3)
                #expect(finishedCount.withLock { $0 } == 3)
            }

            @Test("LiveXPCConnection.validatePeerRequirement validates Swift inputs and libxpc syntax eagerly")
            func validatePeerRequirementEndToEnd() throws {
                let validRequirements: [XPCTransport.PeerRequirement] = [
                    .sameTeam(),
                    .platformCode(),
                    .hasEntitlement("com.example.mcp.test"),
                    .entitlement("com.example.mcp.bool", matches: true),
                    .entitlement("com.example.mcp.str", matches: "v1"),
                    .entitlement("com.example.mcp.int", matches: 42),
                    .lightweightCodeRequirement(["validation-category": .int(1)]),
                    .codeSigningRequirement("anchor apple generic"),
                ]
                for requirement in validRequirements {
                    try LiveXPCConnection.validatePeerRequirement(requirement)
                }

                // Embedded NUL byte is rejected before reaching libxpc.
                do {
                    try LiveXPCConnection.validatePeerRequirement(
                        .hasEntitlement("com.example.mcp\0bad")
                    )
                    Issue.record("Expected invalidPeerRequirement for embedded NUL byte")
                } catch MCPError.transportError(let error as XPCTransportError) {
                    #expect(error.reason == .invalidPeerRequirement)
                }

                // Malformed code-signing requirement syntax is rejected by libxpc itself.
                do {
                    try LiveXPCConnection.validatePeerRequirement(
                        .codeSigningRequirement("this is not valid csreq syntax !!!")
                    )
                    Issue.record("Expected invalidPeerRequirement for malformed csreq syntax")
                } catch MCPError.transportError(let error as XPCTransportError) {
                    #expect(error.reason == .invalidPeerRequirement)
                    #expect(error.status != nil && error.status != 0)
                }
            }
        #endif
    }

    // MARK: - Real Kernel IPC Integration Tests (macOS & iOS Simulator)

    @Suite("XPC Transport Integration Tests", .timeLimit(.minutes(2)))
    struct XPCTransportIntegrationTests {
        @Test(
            "Client and Server round-trip tools, resources, prompts, progress, cancellation, MRTR, tasks, and batches in both eras",
            arguments: [Client.ProtocolMode.handshake, Client.ProtocolMode.automatic]
        )
        func fullProtocolRoundTripBothEras(mode: Client.ProtocolMode) async throws {
            let server = Server(
                name: "xpc-test-server",
                version: "1.0.0",
                capabilities: [
                    .tools(listChanged: true),
                    .resources(subscribe: true, listChanged: true),
                    .prompts(listChanged: true),
                ]
            )

            let cancelledOnServer = Flag()
            let slowEnteredServer = Flag()

            await server.setHandler(for: ListTools.self) { _, _ in
                ListTools.Result(tools: [
                    Tool(
                        name: "echo",
                        description: "Echoes text with progress",
                        inputSchema: [
                            "type": "object",
                            "properties": ["message": ["type": "string"]],
                            "required": ["message"],
                        ]
                    ),
                    Tool(
                        name: "slow",
                        description: "Waits until cancelled",
                        inputSchema: ["type": "object"]
                    ),
                    Tool(
                        name: "ask_user",
                        description: "Uses multi round-trip elicitation",
                        inputSchema: ["type": "object"]
                    ),
                    Tool(
                        name: "background_job",
                        description: "Runs as an MCP task",
                        inputSchema: ["type": "object"],
                        execution: .init(taskSupport: .required)
                    ),
                ])
            }

            await server.setHandler(for: CallTool.self) { params, context in
                switch params.name {
                case "echo":
                    let message = params.arguments?["message"]?.stringValue ?? ""
                    try? await context.reportProgress(1, total: 2, message: "halfway")
                    try? await context.reportProgress(2, total: 2, message: "done")
                    return .text("echo: \(message)")

                case "slow":
                    await slowEnteredServer.set()
                    do {
                        try await Task.sleep(for: .seconds(30))
                        return .text("finished")
                    } catch is CancellationError {
                        await cancelledOnServer.set()
                        throw CancellationError()
                    }

                case "ask_user":
                    if let answer = params.inputResponses?["ask"]?.elicitation,
                        answer.action == .accept,
                        let name = answer.content?["name"]?.stringValue
                    {
                        return .text("confirmed by \(name)")
                    }
                    let schema = Elicitation.RequestedSchema(
                        properties: ["name": ["type": "string"]],
                        requiredProperties: ["name"]
                    )
                    return .inputRequired(
                        .requests(
                            [
                                "ask": .elicitation(
                                    message: "Enter your name",
                                    requestedSchema: schema
                                )
                            ],
                            requestState: "round-1"
                        )
                    )

                case "background_job":
                    return try await context.runAsTask { task in
                        await task.setStatusMessage("working")
                        return .text("task-complete")
                    }

                default:
                    throw MCPError.invalidParams("Unknown tool: \(params.name)")
                }
            }

            await server.setHandler(for: ListResources.self) { _, _ in
                ListResources.Result(resources: [
                    Resource(name: "greeting", uri: "xpc://greeting", mimeType: "text/plain")
                ])
            }
            await server.setHandler(for: ReadResource.self) { params, _ in
                ReadResource.Result(contents: [
                    .text("hello from xpc resource", uri: params.uri, mimeType: "text/plain")
                ])
            }

            await server.setHandler(for: ListPrompts.self) { _, _ in
                ListPrompts.Result(prompts: [Prompt(name: "welcome", description: "Welcome prompt")])
            }
            await server.setHandler(for: GetPrompt.self) { _, _ in
                GetPrompt.Result(
                    messages: [.user("Welcome over XPC")],
                    description: "Welcome"
                )
            }

            await server.serveTasks()

            let client = Client(
                name: "xpc-test-client",
                version: "1.0.0",
                capabilities: [.elicitation()],
                configuration: Client.Configuration(
                    protocolMode: mode,
                    tasks: .init()
                )
            )

            await client.setElicitationHandler { _, _ in
                CreateElicitation.Result(action: .accept, content: ["name": .string("Alice")])
            }

            try await withAnonymousXPCPair(server: server, client: client) { client, server, _, _ in
                let info = try #require(await client.connectionInfo)
                if case .handshake = mode {
                    #expect(!info.isStateless)
                    #expect(info.protocolVersion == Version.latestHandshake)
                } else {
                    #expect(info.isStateless)
                    #expect(info.protocolVersion == Version.v2026_07_28)
                }

                // 1. Tools + progress notifications
                let tools = try await client.listTools().tools
                #expect(tools.map(\.name).contains("echo"))

                let progressMessages = Locked<[String]>([])
                let progressReg = await client.addNotificationHandler(for: ProgressNotification.self) {
                    notification in
                    if let message = notification.params.message {
                        progressMessages.withLock { $0.append(message) }
                    }
                }
                var echoMeta = Metadata()
                echoMeta.progressToken = .string("xpc-prog-1")
                let echoResult = try await client.callTool(
                    name: "echo",
                    arguments: ["message": "mach-ipc"],
                    meta: echoMeta
                )
                #expect(echoResult.content == [.text("echo: mach-ipc")])
                #expect(progressMessages.withLock { $0 } == ["halfway", "done"])
                await progressReg.remove()

                // 2. Resources & Prompts
                let resources = try await client.listResources().resources
                #expect(resources.first?.uri == "xpc://greeting")
                let readResult = try await client.readResource(uri: "xpc://greeting")
                #expect(readResult.contents.first?.body == .text("hello from xpc resource"))

                let prompts = try await client.listPrompts().prompts
                #expect(prompts.first?.name == "welcome")
                let promptResult = try await client.getPrompt(name: "welcome")
                #expect(promptResult.messages.count == 1)

                // 3. Cancellation
                let slowHandle = try await client.startToolCall(name: "slow")
                let cancelTask = Task {
                    try await slowHandle.value
                }
                let entered = await eventually { await slowEnteredServer.isSet }
                #expect(entered)
                await slowHandle.cancel()
                _ = try? await cancelTask.value
                let serverCancelled = await eventually { await cancelledOnServer.isSet }
                #expect(serverCancelled)

                // 4. Multi round-trip elicitation (SEP-2322)
                let mrtrResult = try await client.callTool(name: "ask_user")
                #expect(mrtrResult.content == [.text("confirmed by Alice")])

                // 5. Tasks (SEP-1686 / SEP-2663)
                let taskResult = try await client.callTool(name: "background_job")
                #expect(taskResult.content == [.text("task-complete")])

                // 6. Batches
                let (toolsHandle, promptsHandle) = try await client.withBatch { batch in
                    let t = try await batch.add(ListTools.request())
                    let p = try await batch.add(ListPrompts.request())
                    return (t, p)
                }
                let batchTools = try await toolsHandle.value
                let batchPrompts = try await promptsHandle.value
                #expect(batchTools.tools.count == 4)
                #expect(batchPrompts.prompts.count == 1)

                // 7. subscriptions/listen (2026-07-28)
                if info.isStateless {
                    let receivedChange = Flag()
                    let changeReg = await client.addNotificationHandler(
                        for: ToolListChangedNotification.self
                    ) { _ in
                        await receivedChange.set()
                    }
                    let subscription = try await client.listen(for: [.toolsListChanged])
                    #expect(subscription.notifications == [.toolsListChanged])
                    try await server.notify(ToolListChangedNotification.message())
                    let gotEvent = await eventually { await receivedChange.isSet }
                    #expect(gotEvent)
                    await subscription.cancel()
                    await changeReg.remove()
                }
            }
        }

        @Test("Multiple concurrent clients connect to one Listener with independent Servers")
        func multipleConcurrentClients() async throws {
            let listener = XPCTransport.Listener()
            let incoming = try await listener.start()

            let acceptedServers = Locked<[Server]>([])
            let stoppedCount = Counter()
            let serverErrors = Locked<[Swift.Error]>([])

            let acceptTask = Task {
                for try await transport in incoming {
                    let server = Server(name: "multi-xpc", version: "1.0.0", capabilities: [.tools])
                    await server.addTool(
                        Tool(
                            name: "square",
                            description: "Squares an integer",
                            inputSchema: [
                                "type": "object",
                                "properties": ["n": ["type": "integer"]],
                                "required": ["n"],
                            ]
                        )
                    ) { arguments, _ in
                        let n = arguments["n"]?.intValue ?? 0
                        return .text("\(n * n)")
                    }
                    acceptedServers.withLock { $0.append(server) }
                    try await server.start(transport: transport)
                    Task {
                        do {
                            try await server.waitUntilFinished()
                        } catch MCPError.connectionClosed {
                            // Expected when client disconnects cleanly.
                        } catch {
                            serverErrors.withLock { $0.append(error) }
                        }
                        await stoppedCount.increment()
                    }
                }
            }

            let clientCount = 5
            let endpoint = try #require(listener.endpoint)
            do {
                let results = try await withThrowingTaskGroup(of: (Int, String).self) { group in
                    for index in 1...clientCount {
                        group.addTask {
                            let client = Client(name: "client-\(index)", version: "1.0.0")
                            let transport = XPCTransport(endpoint: endpoint)
                            _ = try await client.connect(transport: transport)
                            let result = try await client.callTool(
                                name: "square", arguments: ["n": .int(index)]
                            )
                            let text = result.content.compactMap(\.textValue).joined()
                            await client.disconnect()
                            return (index, text)
                        }
                    }
                    var collected: [Int: String] = [:]
                    for try await (index, text) in group {
                        collected[index] = text
                    }
                    return collected
                }

                for index in 1...clientCount {
                    #expect(results[index] == "\(index * index)")
                }

                // Every per-connection Server should observe peer close and finish cleanly.
                let allStopped = await eventually { await stoppedCount.value == clientCount }
                #expect(allStopped)
                #expect(serverErrors.withLock { $0 }.isEmpty)
            } catch {
                acceptTask.cancel()
                await listener.stop()
                _ = try? await acceptTask.value
                for server in acceptedServers.withLock({ $0 }) {
                    await server.stop()
                }
                throw error
            }

            await listener.stop()
            try await acceptTask.value
            for server in acceptedServers.withLock({ $0 }) {
                await server.stop()
            }
        }

        @Test("Large 4 MiB payload transfers cleanly and oversized payload is rejected over real XPC")
        func largeAndOversizedPayloadsOverRealXPC() async throws {
            let rawBlob = Data((0..<(4 << 20)).map { UInt8($0 & 0xFF) })

            let server = Server(name: "blob-server", version: "1.0.0", capabilities: [.tools])
            await server.addTool(
                Tool(
                    name: "get_image",
                    description: "Returns a 4 MiB image payload",
                    inputSchema: ["type": "object"]
                )
            ) { _, _ in
                CallTool.Result(content: [.image(rawBlob, mimeType: "image/png")])
            }

            let client = Client(name: "blob-client", version: "1.0.0")
            try await withAnonymousXPCPair(server: server, client: client) { client, _, _, _ in
                let result = try await client.callTool(name: "get_image")
                guard case .image(let receivedData, let mimeType, _, _) = result.content.first else {
                    Issue.record("Expected image content block")
                    return
                }
                #expect(mimeType == "image/png")
                #expect(receivedData == rawBlob)
            }

            // Oversized payload rejection: client sends > 1 KiB payload to listener with 1 KiB cap.
            let listener = XPCTransport.Listener(maximumMessageLength: 1024)
            let incoming = try await listener.start()
            let receiveError = Locked<MCPError?>(nil)
            let done = Flag()

            let serverTask = Task {
                for try await serverTransport in incoming {
                    let stream = await serverTransport.receive()
                    try await serverTransport.connect()
                    do {
                        for try await _ in stream {}
                    } catch let error as MCPError {
                        receiveError.withLock { $0 = error }
                    }
                    await done.set()
                    await serverTransport.disconnect()
                    break
                }
            }

            let clientTransport = XPCTransport(endpoint: try #require(listener.endpoint))
            do {
                try await clientTransport.connect()
                do {
                    try await clientTransport.send(Data(repeating: 0x41, count: 2048))
                } catch MCPError.connectionClosed {
                    // Expected if the server cancels on the oversized frame before our barrier finishes.
                }

                let didFinish = await eventually { await done.isSet }
                #expect(didFinish)
                #expect(receiveError.withLock { $0 } == .internalError("Message longer than 1024 bytes"))
            } catch {
                await clientTransport.disconnect()
                await listener.stop()
                serverTask.cancel()
                _ = try? await serverTask.value
                throw error
            }

            await clientTransport.disconnect()
            await listener.stop()
            try await serverTask.value
        }

        @Test("Real PeerIdentity integrates with Server.AdmissionCheck and PrincipalResolver")
        func realPeerIdentityWithAdmissionCheckAndPrincipalResolver() async throws {
            let expectedEUID = geteuid()
            let expectedEGID = getegid()
            #if os(macOS)
                let expectedPID = getpid()
            #endif

            let listener = XPCTransport.Listener()
            let incoming = try await listener.start()

            let observedIdentity = Locked<XPCTransport.PeerIdentity?>(nil)
            let resolvedPrincipal = Locked<String?>(nil)
            let serverBox = Locked<Server?>(nil)

            let acceptTask = Task {
                for try await serverTransport in incoming {
                    let principalResolver = PrincipalResolver { _ in
                        guard let identity = await serverTransport.peerIdentity else { return nil }
                        return "uid:\(identity.effectiveUserIdentifier)"
                    }

                    let server = Server(
                        name: "identity-server",
                        version: "1.0.0",
                        capabilities: [.tools],
                        admissionCheck: { _ in
                            guard let identity = await serverTransport.peerIdentity else {
                                throw MCPError.invalidRequest("Missing XPC peer identity")
                            }
                            observedIdentity.withLock { $0 = identity }
                            guard identity.effectiveUserIdentifier == expectedEUID else {
                                throw MCPError.invalidRequest("Unauthorized caller EUID")
                            }
                        }
                    )

                    await server.addTool(
                        Tool(
                            name: "whoami",
                            description: "Reports resolved principal",
                            inputSchema: ["type": "object"]
                        )
                    ) { _, context in
                        let principal = await principalResolver.principal(for: context)
                        resolvedPrincipal.withLock { $0 = principal }
                        return .text(principal ?? "none")
                    }

                    serverBox.withLock { $0 = server }
                    try await server.start(transport: serverTransport)
                    break
                }
            }

            let client = Client(name: "identity-client", version: "1.0.0")
            do {
                let clientTransport = XPCTransport(endpoint: try #require(listener.endpoint))
                #expect(await clientTransport.peerIdentity == nil)
                _ = try await client.connect(transport: clientTransport)

                let result = try await client.callTool(name: "whoami")
                #expect(result.content == [.text("uid:\(expectedEUID)")])

                let identity = try #require(observedIdentity.withLock { $0 })
                #expect(identity.effectiveUserIdentifier == expectedEUID)
                #expect(identity.effectiveGroupIdentifier == expectedEGID)
                #if os(macOS)
                    let expectedASID = try #require(currentProcessAuditSessionIdentifier())
                    #expect(identity.processIdentifier == expectedPID)
                    #expect(identity.auditSessionIdentifier == expectedASID)
                    #expect(expectedASID > 0)
                #else
                    #expect(identity.processIdentifier == nil)
                    #expect(identity.auditSessionIdentifier == nil)
                #endif
                #expect(resolvedPrincipal.withLock { $0 } == "uid:\(expectedEUID)")

                // After disconnect, peerIdentity becomes nil.
                await client.disconnect()
                #expect(await clientTransport.peerIdentity == nil)
            } catch {
                acceptTask.cancel()
                await client.disconnect()
                await listener.stop()
                _ = try? await acceptTask.value
                if let server = serverBox.withLock({ $0 }) {
                    await server.stop()
                }
                throw error
            }

            await listener.stop()
            try await acceptTask.value
            if let server = serverBox.withLock({ $0 }) {
                await server.stop()
            }
        }

        @Test("Outbound XPCTransport.peerIdentity transitions from nil to populated after first server message")
        func outboundPeerIdentityTransitionsAfterFirstPeerMessage() async throws {
            let listener = XPCTransport.Listener()
            let incoming = try await listener.start()
            let serverReceived = Flag()
            let allowReply = Flag()
            let clientInspected = Flag()

            let acceptTask = Task {
                for try await serverTransport in incoming {
                    let serverStream = await serverTransport.receive()
                    try await serverTransport.connect()
                    for try await _ in serverStream {
                        await serverReceived.set()
                        let ready = await eventually { await allowReply.isSet }
                        if ready {
                            try await serverTransport.send(Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8))
                        }
                        // Keep the peer connection open until the client finishes inspecting
                        // peerIdentity, so server teardown cannot race ahead and invalidate it.
                        _ = await eventually { await clientInspected.isSet }
                        break
                    }
                    await serverTransport.disconnect()
                    break
                }
            }

            let clientTransport = XPCTransport(endpoint: try #require(listener.endpoint))
            let clientStream = await clientTransport.receive()
            do {
                #expect(await clientTransport.peerIdentity == nil)
                try await clientTransport.connect()
                // Before any message arrives from the server, peerIdentity must stay nil.
                #expect(await clientTransport.peerIdentity == nil)

                try await clientTransport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8))
                let didReachServer = await eventually { await serverReceived.isSet }
                #expect(didReachServer)
                // Still nil until the server actually replies with a message.
                #expect(await clientTransport.peerIdentity == nil)

                await allowReply.set()
                var clientIterator = clientStream.makeAsyncIterator()
                let reply = try await clientIterator.next()
                try #require(reply != nil)

                // After receiving the server's message, outbound peerIdentity must be populated.
                let identity = try #require(await clientTransport.peerIdentity)
                #expect(identity.effectiveUserIdentifier == geteuid())
                #expect(identity.effectiveGroupIdentifier == getegid())
                #if os(macOS)
                    let expectedASID = try #require(currentProcessAuditSessionIdentifier())
                    #expect(identity.processIdentifier == getpid())
                    #expect(identity.auditSessionIdentifier == expectedASID)
                    #expect(expectedASID > 0)
                #else
                    #expect(identity.processIdentifier == nil)
                    #expect(identity.auditSessionIdentifier == nil)
                #endif
            } catch {
                await allowReply.set()
                await clientInspected.set()
                await clientTransport.disconnect()
                await listener.stop()
                _ = try? await acceptTask.value
                throw error
            }

            await clientInspected.set()
            await clientTransport.disconnect()
            await listener.stop()
            try await acceptTask.value
        }

        @Test("AdmissionCheck using PeerIdentity rejects unauthorized callers")
        func admissionCheckRejectsUnauthorizedPeer() async throws {
            let listener = XPCTransport.Listener()
            let incoming = try await listener.start()
            let serverBox = Locked<Server?>(nil)

            let acceptTask = Task {
                for try await serverTransport in incoming {
                    let server = Server(
                        name: "strict-server",
                        version: "1.0.0",
                        capabilities: [.tools],
                        admissionCheck: { _ in
                            let identity = await serverTransport.peerIdentity
                            guard identity?.effectiveUserIdentifier != geteuid() else {
                                throw MCPError.invalidRequest("Caller EUID not allowed")
                            }
                        }
                    )
                    serverBox.withLock { $0 = server }
                    try await server.start(transport: serverTransport)
                    break
                }
            }

            let client = Client(
                name: "rejected-client",
                version: "1.0.0",
                configuration: Client.Configuration(protocolMode: .stateless(version: Version.v2026_07_28))
            )
            do {
                let clientTransport = XPCTransport(endpoint: try #require(listener.endpoint))
                do {
                    _ = try await client.connect(transport: clientTransport)
                    Issue.record("Expected admissionCheck rejection")
                } catch let error as MCPError {
                    #expect(error == .invalidRequest("Caller EUID not allowed"))
                }
            } catch {
                acceptTask.cancel()
                await client.disconnect()
                await listener.stop()
                _ = try? await acceptTask.value
                if let server = serverBox.withLock({ $0 }) {
                    await server.stop()
                }
                throw error
            }

            await client.disconnect()
            await listener.stop()
            try await acceptTask.value
            if let server = serverBox.withLock({ $0 }) {
                await server.stop()
            }
        }

        @Test("Connecting to stopped listener endpoint fails send and receive with connectionClosed")
        func stoppedListenerEndpointFailsClosedOnSendAndReceive() async throws {
            let listener = XPCTransport.Listener()
            let endpoint = try #require(listener.endpoint)
            _ = try await listener.start()
            await listener.stop()

            let clientTransport = XPCTransport(endpoint: endpoint)
            let stream = await clientTransport.receive()
            try await clientTransport.connect()

            // First send triggers Mach send to the cancelled listener; libxpc delivers
            // CONNECTION_INVALID and unwinds the barrier so send fails closed instead of silently succeeding.
            do {
                try await clientTransport.send(Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8))
                // If the kernel hadn't delivered INVALID yet before the first barrier completed,
                // wait for the stream to close and verify a subsequent send throws connectionClosed.
            } catch let error as MCPError {
                #expect(error == .connectionClosed)
            }

            await #expect(throws: MCPError.connectionClosed) {
                for try await _ in stream {}
            }
            await #expect(throws: MCPError.connectionClosed) {
                try await clientTransport.send(Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8))
            }
        }

        @Test("Listener.start() retains listener for stream lifetime and tears down on stream deallocation")
        func listenerRetainedByReturnedStreamAndStopsOnDeallocation() async throws {
            final class WeakBox: Sendable {
                private struct Ref: Sendable {
                    weak var value: XPCTransport.Listener?
                }
                private let storage = Mutex(Ref(value: nil))
                func set(_ value: XPCTransport.Listener) {
                    storage.withLock { $0.value = value }
                }
                var isNil: Bool {
                    storage.withLock { $0.value == nil }
                }
            }
            let weakBox = WeakBox()
            do {
                let endpoint: XPCTransport.Endpoint
                let incoming: AsyncThrowingStream<XPCTransport, Swift.Error>

                do {
                    let listener = XPCTransport.Listener()
                    weakBox.set(listener)
                    endpoint = try #require(listener.endpoint)
                    incoming = try await listener.start()
                }

                // Listener is still alive solely through `incoming` and accepts a real client connection.
                #expect(!weakBox.isNil)
                let clientTransport = XPCTransport(endpoint: endpoint)
                try await clientTransport.connect()
                try await clientTransport.send(Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8))

                var accepted: XPCTransport?
                for try await transport in incoming {
                    accepted = transport
                    break
                }
                try #require(accepted != nil)
                await accepted?.disconnect()
                await clientTransport.disconnect()
            }

            // Once `incoming` leaves scope, Listener has no remaining strong references and deallocates.
            let released = await eventually { weakBox.isNil }
            #expect(released)
        }

        @Test("Dropping a connected XPCTransport without disconnect() tears down cleanly")
        func droppingConnectedTransportTearsDownCleanly() async throws {
            let listener = XPCTransport.Listener()
            let incoming = try await listener.start()
            let serverSawClose = Flag()

            let serverTask = Task {
                for try await serverTransport in incoming {
                    let stream = await serverTransport.receive()
                    try await serverTransport.connect()
                    do {
                        for try await _ in stream {}
                    } catch MCPError.connectionClosed {
                        await serverSawClose.set()
                    }
                    await serverTransport.disconnect()
                    break
                }
            }

            do {
                do {
                    let clientTransport = XPCTransport(endpoint: try #require(listener.endpoint))
                    try await clientTransport.connect()
                    try await clientTransport.send(Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8))
                    // Drop clientTransport without calling disconnect().
                }

                let closed = await eventually { await serverSawClose.isSet }
                #expect(closed)
                if !closed {
                    serverTask.cancel()
                }
            } catch {
                serverTask.cancel()
                await listener.stop()
                _ = try? await serverTask.value
                throw error
            }
            await listener.stop()
            try await serverTask.value
        }

        @Test("XPCTransport(connection:) exchanges messages and populates peerIdentity over real XPC")
        func rawConnectionInitializerExchangesMessagesAndPopulatesPeerIdentity() async throws {
            let listener = XPCTransport.Listener()
            let incoming = try await listener.start()
            let clientDone = Flag()

            let acceptTask = Task {
                for try await serverTransport in incoming {
                    let serverStream = await serverTransport.receive()
                    try await serverTransport.connect()
                    for try await data in serverStream {
                        try await serverTransport.send(data)
                        _ = await eventually { await clientDone.isSet }
                        break
                    }
                    await serverTransport.disconnect()
                    break
                }
            }

            let rawClient: xpc_connection_t
            do {
                let endpoint = try #require(listener.endpoint)
                rawClient = xpc_connection_create_from_endpoint(endpoint.rawValue)
            } catch {
                acceptTask.cancel()
                await listener.stop()
                _ = try? await acceptTask.value
                throw error
            }

            let clientTransport = XPCTransport(connection: rawClient)
            let clientStream = await clientTransport.receive()
            do {
                try await clientTransport.connect()
                let payload = Data(#"{"jsonrpc":"2.0","id":7,"method":"ping"}"#.utf8)
                try await clientTransport.send(payload)

                var iterator = clientStream.makeAsyncIterator()
                let echoed = try #require(try await iterator.next())
                #expect(echoed == payload)

                let identity = try #require(await clientTransport.peerIdentity)
                #expect(identity.effectiveUserIdentifier == geteuid())
                #expect(identity.effectiveGroupIdentifier == getegid())
                #if os(macOS)
                    let expectedASID = try #require(currentProcessAuditSessionIdentifier())
                    #expect(identity.processIdentifier == getpid())
                    #expect(identity.auditSessionIdentifier == expectedASID)
                #else
                    #expect(identity.processIdentifier == nil)
                    #expect(identity.auditSessionIdentifier == nil)
                #endif
            } catch {
                await clientDone.set()
                acceptTask.cancel()
                await clientTransport.disconnect()
                await listener.stop()
                _ = try? await acceptTask.value
                throw error
            }

            await clientDone.set()
            await clientTransport.disconnect()
            await listener.stop()
            try await acceptTask.value

            // Also verify XPCTransport.accepted(connection:) from a raw listener event handler
            // populates peerIdentity immediately after connect() across all Apple platforms.
            let rawQueue = DispatchQueue(label: "mcp.test.xpc.raw-listener")
            let rawListener = xpc_connection_create(nil, rawQueue)
            let rawEndpoint = try #require(XPCTransport.Endpoint(xpc_endpoint_create(rawListener)))
            let acceptedPeerBox = Locked<XPCTransport?>(nil)
            xpc_connection_set_event_handler(rawListener) { event in
                guard xpc_get_type(event) == XPC_TYPE_CONNECTION else { return }
                let wrapped = XPCTransport.accepted(connection: event)
                acceptedPeerBox.withLock { current in
                    if current == nil {
                        current = wrapped
                    }
                }
            }
            xpc_connection_activate(rawListener)
            defer { xpc_connection_cancel(rawListener) }

            let probeClient = XPCTransport(endpoint: rawEndpoint)
            try await probeClient.connect()
            try await probeClient.send(Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8))
            let gotPeer = await eventually { acceptedPeerBox.withLock { $0 != nil } }
            #expect(gotPeer)
            if let acceptedPeer = acceptedPeerBox.withLock({ $0 }) {
                try await acceptedPeer.connect()
                let peerID = try #require(await acceptedPeer.peerIdentity)
                #expect(peerID.effectiveUserIdentifier == geteuid())
                #expect(peerID.effectiveGroupIdentifier == getegid())
                await acceptedPeer.disconnect()
            }
            await probeClient.disconnect()
        }

        #if os(macOS)
            /// Returns the running test process's own designated code-signing requirement string
            /// (e.g. `cdhash H"..."` for ad-hoc signed test hosts), guaranteed to be satisfied by
            /// this process in real Mach IPC.
            private static func currentProcessCodeSigningRequirement() throws -> String {
                var selfCode: SecCode?
                let copySelfStatus = SecCodeCopySelf([], &selfCode)
                try #require(
                    copySelfStatus == errSecSuccess, "SecCodeCopySelf failed: \(copySelfStatus)"
                )
                let code = try #require(selfCode)

                var staticCode: SecStaticCode?
                let staticStatus = SecCodeCopyStaticCode(code, [], &staticCode)
                try #require(
                    staticStatus == errSecSuccess, "SecCodeCopyStaticCode failed: \(staticStatus)"
                )

                var designated: SecRequirement?
                let reqStatus = SecCodeCopyDesignatedRequirement(
                    try #require(staticCode), [], &designated
                )
                try #require(
                    reqStatus == errSecSuccess,
                    "SecCodeCopyDesignatedRequirement failed: \(reqStatus)"
                )

                var reqString: CFString?
                let strStatus = SecRequirementCopyString(try #require(designated), [], &reqString)
                try #require(
                    strStatus == errSecSuccess, "SecRequirementCopyString failed: \(strStatus)"
                )
                return try #require(reqString) as String
            }

            @Test("PeerRequirement admits matching peer on both listener and outbound client over real XPC")
            func realPeerRequirementAdmitsMatchingPeerEndToEnd() async throws {
                let requirementString = try Self.currentProcessCodeSigningRequirement()
                let requirement = XPCTransport.PeerRequirement.codeSigningRequirement(
                    requirementString
                )

                let server = Server(
                    name: "admitted-xpc-server",
                    version: "1.0.0",
                    capabilities: [.tools]
                )
                await server.addTool(
                    Tool(
                        name: "whoami",
                        description: "Returns ok for admitted peers",
                        inputSchema: ["type": "object"]
                    )
                ) { _, _ in .text("admitted") }

                let listener = XPCTransport.Listener(peerRequirement: requirement)
                let incoming = try await listener.start()
                let acceptedTask = Task<XPCTransport, Swift.Error> {
                    for try await transport in incoming {
                        return transport
                    }
                    throw MCPError.connectionClosed
                }

                let endpoint = try #require(listener.endpoint)
                let clientTransport = XPCTransport(
                    endpoint: endpoint,
                    peerRequirement: requirement
                )
                let client = Client(name: "admitted-xpc-client", version: "1.0.0")
                var serverTransport: XPCTransport?

                do {
                    async let connectClient = client.connect(transport: clientTransport)
                    let accepted = try await acceptedTask.value
                    serverTransport = accepted
                    try await server.start(transport: accepted)
                    _ = try await connectClient

                    let result = try await client.callTool(name: "whoami")
                    #expect(result.content.compactMap(\.textValue) == ["admitted"])
                    #expect(await accepted.peerIdentity?.effectiveUserIdentifier == geteuid())
                    #expect(await clientTransport.peerIdentity?.effectiveUserIdentifier == geteuid())
                } catch {
                    acceptedTask.cancel()
                    await client.disconnect()
                    await server.stop()
                    if let serverTransport {
                        await serverTransport.disconnect()
                    }
                    await listener.stop()
                    _ = try? await acceptedTask.value
                    throw error
                }

                await client.disconnect()
                await server.stop()
                if let serverTransport {
                    await serverTransport.disconnect()
                }
                await listener.stop()
            }
        #endif

        @Test("Real PeerRequirement factories apply cleanly and reject unentitled peers via libxpc")
        func realPeerRequirementFactoriesAndKernelRejection() async throws {
            let factories: [XPCTransport.PeerRequirement] = [
                .sameTeam(),
                .platformCode(),
                .hasEntitlement("com.example.mcp.test"),
                .entitlement("com.example.mcp.bool", matches: true),
                .entitlement("com.example.mcp.str", matches: "v1"),
                .entitlement("com.example.mcp.int", matches: 42),
                .lightweightCodeRequirement(["validation-category": .int(1)]),
            ]
            #if targetEnvironment(simulator)
                // Simulator runtimes lack the embedded AMFI/LWCR subsystem and may return ENOTSUP
                // from xpc_connection_set_peer_*_requirement; verify clean error propagation and
                // safe inactive-connection teardown.
                for requirement in factories {
                    let listener = XPCTransport.Listener(peerRequirement: requirement)
                    do {
                        let stream = try await listener.start()
                        await listener.stop()
                        _ = stream
                    } catch MCPError.transportError(let error as XPCTransportError) {
                        #expect(error.reason == .invalidPeerRequirement)
                        #expect(error.status == ENOTSUP)
                    }
                }
            #else
                // Verify each cross-Apple-platform PeerRequirement factory configures cleanly on LiveXPCConnection.
                for requirement in factories {
                    let listener = XPCTransport.Listener(peerRequirement: requirement)
                    let stream = try await listener.start()
                    await listener.stop()
                    _ = stream
                }

                // 1. Listener-side kernel rejection: strict listener drops an unentitled client
                //    during check-in before any connection reaches Server.
                let strictListener = XPCTransport.Listener(
                    peerRequirement: .hasEntitlement("com.example.mcp.nonexistent.entitlement.9f8e7d")
                )
                let strictStream = try await strictListener.start()
                let acceptedAny = Flag()
                let acceptTask = Task {
                    for try await transport in strictStream {
                        await acceptedAny.set()
                        await transport.disconnect()
                    }
                }

                let clientTransport: XPCTransport
                do {
                    clientTransport = XPCTransport(endpoint: try #require(strictListener.endpoint))
                } catch {
                    acceptTask.cancel()
                    await strictListener.stop()
                    _ = try? await acceptTask.value
                    throw error
                }

                do {
                    let receiveStream = await clientTransport.receive()
                    try await clientTransport.connect()
                    _ = try? await clientTransport.send(Data(#"{"jsonrpc":"2.0","method":"ping"}"#.utf8))

                    var caughtError: Swift.Error?
                    do {
                        for try await _ in receiveStream {}
                    } catch {
                        caughtError = error
                    }
                    let error = try #require(caughtError)
                    let isExpectedRejection: Bool =
                        if case MCPError.connectionClosed = error {
                            true
                        } else if XPCTransportError.Reason.peerRequirementRejected ~= error {
                            true
                        } else {
                            false
                        }
                    #expect(isExpectedRejection, "Unexpected error: \(error)")
                } catch {
                    acceptTask.cancel()
                    await clientTransport.disconnect()
                    await strictListener.stop()
                    _ = try? await acceptTask.value
                    throw error
                }

                await clientTransport.disconnect()
                await strictListener.stop()
                try await acceptTask.value
                #expect(!(await acceptedAny.isSet))

                // 2. Outbound client-side kernel rejection: unrestricted listener replies, so
                //    libxpc evaluates the client's PeerRequirement on the incoming reply and
                //    delivers XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT (peerRequirementRejected).
                let openListener = XPCTransport.Listener()
                let openStream = try await openListener.start()
                let clientObserved = Flag()
                let replyTask = Task {
                    for try await serverTransport in openStream {
                        let serverStream = await serverTransport.receive()
                        try await serverTransport.connect()
                        do {
                            for try await data in serverStream {
                                _ = try? await serverTransport.send(data)
                                break
                            }
                            // Wait for strictClient to observe peerRequirementRejected before
                            // cancelling serverTransport so MACH_NOTIFY_DEAD_NAME cannot race
                            // ahead of the reply rejection on a loaded runner.
                            _ = await eventually { await clientObserved.isSet }
                            await serverTransport.disconnect()
                        } catch {
                            await serverTransport.disconnect()
                            throw error
                        }
                        break
                    }
                }

                let strictClient: XPCTransport
                do {
                    strictClient = XPCTransport(
                        endpoint: try #require(openListener.endpoint),
                        peerRequirement: .hasEntitlement("com.example.mcp.nonexistent.entitlement.9f8e7d")
                    )
                } catch {
                    await clientObserved.set()
                    replyTask.cancel()
                    await openListener.stop()
                    _ = try? await replyTask.value
                    throw error
                }

                do {
                    let strictReceive = await strictClient.receive()
                    try await strictClient.connect()
                    _ = try? await strictClient.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8))

                    var clientError: Swift.Error?
                    do {
                        for try await _ in strictReceive {}
                    } catch {
                        clientError = error
                    }
                    await clientObserved.set()
                    let error = try #require(clientError)
                    #expect(
                        XPCTransportError.Reason.peerRequirementRejected ~= error,
                        "Expected peerRequirementRejected on outbound reply, got: \(error)"
                    )
                } catch {
                    await clientObserved.set()
                    replyTask.cancel()
                    await strictClient.disconnect()
                    await openListener.stop()
                    _ = try? await replyTask.value
                    throw error
                }

                await strictClient.disconnect()
                await openListener.stop()
                try await replyTask.value
            #endif
        }

        #if os(macOS) || targetEnvironment(macCatalyst)
            @Test("Unregistered Mach listener keeps endpoint nil and fails stream cleanly, and nonexistent serviceName/machServiceName clients fail closed")
            func unregisteredMachListenerAndNonexistentNamedClientsFailCleanly() async throws {
                // 1. Mach listener for an unregistered name must NOT crash in start() and
                //    must keep endpoint == nil while failing the stream with connectionFailed.
                let missingMachName = "com.example.mcp.nonexistent.listener.\(UUID().uuidString)"
                let machListener = XPCTransport.Listener(
                    machServiceName: missingMachName,
                    peerRequirement: nil
                )
                #expect(machListener.endpoint == nil)
                let machStream = try await machListener.start()
                #expect(machListener.endpoint == nil)

                let listenerOutcome = Locked<Result<Void, Swift.Error>?>(nil)
                let drainTask = Task {
                    do {
                        for try await transport in machStream {
                            await transport.disconnect()
                        }
                        listenerOutcome.withLock { $0 = .success(()) }
                    } catch {
                        listenerOutcome.withLock { $0 = .failure(error) }
                    }
                }
                defer { drainTask.cancel() }
                let listenerFinished = await eventually { listenerOutcome.withLock { $0 != nil } }
                #expect(listenerFinished)
                if case .failure(let error) = listenerOutcome.withLock({ $0 }) {
                    #expect(XPCTransportError.Reason.connectionFailed ~= error)
                } else {
                    Issue.record("Expected unregistered Mach listener stream to throw connectionFailed")
                }
                await machListener.stop()

                // 2. Nonexistent bundled serviceName and Mach serviceName execute their deferred
                //    .factory closures on connect() and fail closed with connectionClosed.
                let clients: [XPCTransport] = [
                    XPCTransport(serviceName: "com.example.mcp.nonexistent.xpc.\(UUID().uuidString)"),
                    XPCTransport(
                        machServiceName: "com.example.mcp.nonexistent.mach.\(UUID().uuidString)",
                        peerRequirement: nil
                    ),
                ]
                for client in clients {
                    let stream = await client.receive()
                    try await client.connect()
                    _ = try? await client.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8))
                    let outcome = Locked<Result<Void, Swift.Error>?>(nil)
                    let readTask = Task {
                        do {
                            for try await _ in stream {}
                            outcome.withLock { $0 = .success(()) }
                        } catch {
                            outcome.withLock { $0 = .failure(error) }
                        }
                    }
                    defer { readTask.cancel() }
                    let closed = await eventually { outcome.withLock { $0 != nil } }
                    #expect(closed)
                    if case .failure(let error) = outcome.withLock({ $0 }) {
                        #expect(error as? MCPError == .connectionClosed)
                    } else {
                        Issue.record("Expected nonexistent XPC service transport to fail with connectionClosed")
                    }
                    await client.disconnect()
                }
            }
            @Test("Invalid macOS code-signing requirement throws invalidPeerRequirement with status")
            func invalidCodeSigningRequirementThrows() async throws {
                let invalidRequirement = XPCTransport.PeerRequirement.codeSigningRequirement(
                    "this is not valid csreq syntax !!!"
                )

                // Listener.start()
                let listener = XPCTransport.Listener(peerRequirement: invalidRequirement)
                do {
                    _ = try await listener.start()
                    Issue.record("Expected invalidPeerRequirement from Listener.start()")
                } catch MCPError.transportError(let error as XPCTransportError) {
                    #expect(error.reason == .invalidPeerRequirement)
                    #expect(error.status != nil && error.status != 0)
                }

                // XPCTransport.connect()
                let anchor = XPCTransport.Listener()
                let transport = XPCTransport(
                    endpoint: try #require(anchor.endpoint),
                    peerRequirement: invalidRequirement
                )
                do {
                    try await transport.connect()
                    Issue.record("Expected invalidPeerRequirement from XPCTransport.connect()")
                } catch MCPError.transportError(let error as XPCTransportError) {
                    #expect(error.reason == .invalidPeerRequirement)
                    #expect(error.status != nil && error.status != 0)
                }
                await anchor.stop()
            }
        #endif
    }
#endif
