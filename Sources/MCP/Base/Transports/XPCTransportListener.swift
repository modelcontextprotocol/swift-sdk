#if canImport(XPC)
    import Dispatch
    import Foundation
    import Logging
    import Synchronization
    import XPC

    extension XPCTransport {
        /// Accepts incoming XPC client connections and vends one ``XPCTransport`` per peer.
        ///
        /// Use ``init(peerRequirement:maximumMessageLength:maximumPendingPeers:logger:)`` for an
        /// anonymous listener (available wherever the target Apple SDK exports `XPC`: macOS, Mac
        /// Catalyst, iOS, and newer visionOS SDKs; ideal for in-process testing or brokered
        /// endpoints),
        /// `init(machServiceName:peerRequirement:maximumMessageLength:maximumPendingPeers:logger:)`
        /// for a `launchd` Mach service on macOS and Mac Catalyst, or `runService(...)` as the
        /// entry point of a bundled macOS `.xpc` service.
        ///
        /// Each yielded ``XPCTransport`` is unactivated and ready to pass to
        /// ``Server/start(transport:)``—start one ``Server`` instance per accepted connection.
        public actor Listener {
            /// Logger instance for listener events (`mcp.transport.xpc.listener` by default).
            public nonisolated let logger: Logger

            /// An endpoint clients can connect to with
            /// ``XPCTransport/init(endpoint:peerRequirement:maximumMessageLength:logger:)``.
            ///
            /// Anonymous listeners created with
            /// ``init(peerRequirement:maximumMessageLength:maximumPendingPeers:logger:)`` populate
            /// `endpoint` immediately at initialization. For `launchd` Mach service listeners,
            /// `endpoint` is `nil`—clients connect by `machServiceName` instead.
            public nonisolated let endpoint: Endpoint?

            private enum ListenerEvent: Sendable {
                case peer(PendingPeerConnection)
                case callbackDropped
                case peerRejected
                case unexpectedEventType
                case closed(String?)
                case failure(MCPError)
            }

            private struct CallbackPeerQueueState: Sendable {
                var inFlightPeers = 0
                var bufferedPeers = 0
                var activeWaiters = 0
                var callbackDroppedPeers = 0
                var hasPendingDropNotice = false
                var rejectedPeers = 0
                var lastRejectionDetail: String?
                var hasPendingRejectNotice = false
                var unexpectedEvents = 0
                var hasPendingUnexpectedNotice = false
            }

            private final class CallbackPeerQueue: Sendable {
                private let state = Mutex(CallbackPeerQueueState())

                func withLock<R>(
                    _ body: (inout sending CallbackPeerQueueState) -> sending R
                ) -> sending R {
                    state.withLock(body)
                }
            }

            private let connection: any XPCConnectionProtocol
            private let callbackPeerQueue = CallbackPeerQueue()
            private let peerRequirement: PeerRequirement?
            private let maximumMessageLength: Int
            private let maximumPendingPeers: Int
            private let peerLogger: Logger?

            private var isStarted = false
            private var isStopped = false
            private var didLogBacklogDrop = false
            private var suppressedBacklogDropCount = 0

            private var pendingPeers: [XPCTransport] = []
            private var peerWaiters: [CheckedContinuation<XPCTransport?, Swift.Error>] = []
            private var terminalError: Swift.Error?
            private var eventContinuation: AsyncStream<ListenerEvent>.Continuation?
            private var eventLoopTask: Task<Void, Never>?

            /// Creates an anonymous XPC listener.
            ///
            /// Available wherever the target Apple SDK exports `XPC` (macOS, Mac Catalyst, iOS, and
            /// newer visionOS SDKs). Pass ``endpoint`` to
            /// ``XPCTransport/init(endpoint:peerRequirement:maximumMessageLength:logger:)`` or
            /// embed ``XPCTransport/Endpoint/rawValue`` in another XPC message to broker
            /// connections across processes.
            ///
            /// - Parameters:
            ///   - peerRequirement: An optional kernel-enforced code-signing or entitlement
            ///     requirement applied to incoming peers before messages are accepted.
            ///   - maximumMessageLength: The maximum byte length accepted for a single received
            ///     payload on each accepted ``XPCTransport``. Defaults to 16 MiB; must be positive.
            ///   - maximumPendingPeers: The maximum number of accepted peers buffered while no
            ///     consumer is actively awaiting the stream returned by ``start()``. When the
            ///     backlog is full, the newest incoming peer is cancelled immediately without
            ///     evicting already-buffered peers (including any buffered peer whose remote
            ///     process has already exited before the stream is drained). Any peer admitted by
            ///     `peerRequirement`—or any local process if `peerRequirement` is `nil`—can fill
            ///     the backlog. Defaults to `64`; must be positive.
            ///   - logger: An optional logger. Defaults to a no-op logger labeled
            ///     `mcp.transport.xpc.listener`.
            public init(
                peerRequirement: PeerRequirement? = nil,
                maximumMessageLength: Int = 16 << 20,
                maximumPendingPeers: Int = 64,
                logger: Logger? = nil
            ) {
                precondition(maximumMessageLength > 0, "maximumMessageLength must be positive")
                precondition(maximumPendingPeers > 0, "maximumPendingPeers must be positive")
                let queue = DispatchQueue(label: "mcp.transport.xpc.listener")
                let raw = xpc_connection_create(nil, queue)
                let endpoint = Endpoint(xpc_endpoint_create(raw))
                let live = LiveXPCConnection(connection: raw, queue: queue)
                self.init(
                    connection: live,
                    endpoint: endpoint,
                    peerRequirement: peerRequirement,
                    maximumMessageLength: maximumMessageLength,
                    maximumPendingPeers: maximumPendingPeers,
                    logger: logger
                )
            }

            #if os(macOS) || targetEnvironment(macCatalyst)
                /// Creates a listener for a Mach service advertised in a `launchd.plist`.
                ///
                /// Because a `launchd` Mach service is reachable by other local processes in the
                /// same Mach bootstrap namespace, `peerRequirement` is required explicitly (pass a
                /// requirement such as ``XPCTransport/PeerRequirement/sameTeam(signingIdentifier:)``,
                /// or pass `nil` to intentionally accept any local caller).
                ///
                /// - Parameters:
                ///   - machServiceName: The Mach service name declared in the process's
                ///     `launchd.plist`. Must be non-empty and must not contain NUL (`\0`) bytes.
                ///   - peerRequirement: A kernel-enforced code-signing or entitlement requirement
                ///     applied to incoming peers before messages are accepted, or `nil` to accept
                ///     any local peer.
                ///   - maximumMessageLength: The maximum byte length accepted for a single received
                ///     payload on each accepted ``XPCTransport``. Defaults to 16 MiB; must be positive.
                ///   - maximumPendingPeers: The maximum number of accepted peers buffered while no
                ///     consumer is actively awaiting the stream returned by ``start()``. When the
                ///     backlog is full, the newest incoming peer is cancelled immediately without
                ///     evicting already-buffered peers (including any buffered peer whose remote
                ///     process has already exited before the stream is drained). Any peer admitted
                ///     by `peerRequirement`—or any local process if `peerRequirement` is `nil`—can
                ///     fill the backlog. Defaults to `64`; must be positive.
                ///   - logger: An optional logger. Defaults to a no-op logger labeled
                ///     `mcp.transport.xpc.listener`.
                public init(
                    machServiceName: String,
                    peerRequirement: PeerRequirement?,
                    maximumMessageLength: Int = 16 << 20,
                    maximumPendingPeers: Int = 64,
                    logger: Logger? = nil
                ) {
                    precondition(maximumMessageLength > 0, "maximumMessageLength must be positive")
                    precondition(maximumPendingPeers > 0, "maximumPendingPeers must be positive")
                    precondition(!machServiceName.isEmpty, "machServiceName must not be empty")
                    precondition(
                        !machServiceName.utf8.contains(0),
                        "machServiceName must not contain NUL bytes"
                    )
                    let queue = DispatchQueue(label: "mcp.transport.xpc.listener")
                    let raw = machServiceName.withCString {
                        xpc_connection_create_mach_service(
                            $0, queue, UInt64(XPC_CONNECTION_MACH_SERVICE_LISTENER)
                        )
                    }
                    let live = LiveXPCConnection(connection: raw, queue: queue)
                    self.init(
                        connection: live,
                        endpoint: nil,
                        peerRequirement: peerRequirement,
                        maximumMessageLength: maximumMessageLength,
                        maximumPendingPeers: maximumPendingPeers,
                        logger: logger
                    )
                }
            #endif

            /// Internal initializer for unit tests using a mock connection.
            init(
                connection: any XPCConnectionProtocol,
                endpoint: Endpoint?,
                peerRequirement: PeerRequirement? = nil,
                maximumMessageLength: Int = 16 << 20,
                maximumPendingPeers: Int = 64,
                logger: Logger? = nil
            ) {
                precondition(maximumMessageLength > 0, "maximumMessageLength must be positive")
                precondition(maximumPendingPeers > 0, "maximumPendingPeers must be positive")
                self.connection = connection
                self.endpoint = endpoint
                self.peerRequirement = peerRequirement
                self.maximumMessageLength = maximumMessageLength
                self.maximumPendingPeers = maximumPendingPeers
                self.peerLogger = logger
                self.logger =
                    logger
                    ?? Logger(
                        label: "mcp.transport.xpc.listener",
                        factory: { _ in SwiftLogNoOpLogHandler() }
                    )
            }

            deinit {
                eventLoopTask?.cancel()
                eventContinuation?.finish()
                connection.cancel()
                for waiter in peerWaiters {
                    waiter.resume(returning: nil)
                }
            }

            /// Activates the listener and returns the stream of accepted client transports.
            ///
            /// Calling `start()` more than once throws ``MCPError/alreadyConnected``; calling it
            /// after ``stop()`` throws ``MCPError/connectionClosed``. Each yielded ``XPCTransport``
            /// is unactivated, inherits `peerRequirement`, and is ready to pass to
            /// ``Server/start(transport:)``.
            ///
            /// The returned stream retains this listener until ``stop()`` is called, the listener
            /// terminates, the task iterating the stream is cancelled, or the stream is
            /// deallocated. Breaking out of a `for try await` loop while still retaining the stream
            /// does not stop the listener; call ``stop()`` or drop the stream to shut it down.
            ///
            /// - Returns: An asynchronous stream yielding one unactivated ``XPCTransport`` per
            ///   accepted client peer.
            /// - Throws: ``MCPError/alreadyConnected``, ``MCPError/connectionClosed``, or
            ///   ``MCPError/transportError(_:)`` wrapping an ``XPCTransportError`` if configuring
            ///   `peerRequirement` fails.
            public func start() throws -> AsyncThrowingStream<XPCTransport, Swift.Error> {
                if isStopped {
                    throw MCPError.connectionClosed
                }
                if isStarted {
                    throw MCPError.alreadyConnected
                }

                if let peerRequirement {
                    do {
                        try connection.setPeerRequirement(peerRequirement)
                    } catch {
                        isStopped = true
                        connection.cancel()
                        throw error
                    }
                }

                let (events, eventContinuation) = AsyncStream<ListenerEvent>.makeStream()

                self.eventContinuation = eventContinuation
                self.isStarted = true

                let callbackPeerQueue = self.callbackPeerQueue
                let maximumPendingPeers = self.maximumPendingPeers
                connection.setEventHandler { event in
                    let type = xpc_get_type(event)
                    if type == XPC_TYPE_CONNECTION {
                        let decision = callbackPeerQueue.withLock { state -> UInt8 in
                            let (limitSum, limitOverflow) =
                                maximumPendingPeers.addingReportingOverflow(state.activeWaiters)
                            let limit = limitOverflow ? Int.max : limitSum
                            let (queuedSum, queuedOverflow) =
                                state.inFlightPeers.addingReportingOverflow(state.bufferedPeers)
                            let totalQueued = queuedOverflow ? Int.max : queuedSum
                            if totalQueued < limit {
                                state.inFlightPeers += 1
                                return 1
                            }
                            if state.callbackDroppedPeers < Int.max {
                                state.callbackDroppedPeers += 1
                            }
                            if !state.hasPendingDropNotice {
                                state.hasPendingDropNotice = true
                                return 2
                            }
                            return 3
                        }
                        switch decision {
                        case 1:
                            eventContinuation.yield(.peer(PendingPeerConnection(event)))
                        case 2:
                            cancelInactiveXPCConnection(event)
                            eventContinuation.yield(.callbackDropped)
                        default:
                            cancelInactiveXPCConnection(event)
                        }
                    } else if type == XPC_TYPE_ERROR {
                        let description = xpcErrorDescription(event)
                        if xpc_equal(event, XPC_ERROR_TERMINATION_IMMINENT) {
                            eventContinuation.yield(.closed(description))
                        } else if xpc_equal(event, XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT) {
                            // An individual unauthorized peer must not tear down the listener.
                            let shouldYield = callbackPeerQueue.withLock { state -> Bool in
                                if state.rejectedPeers < Int.max {
                                    state.rejectedPeers += 1
                                }
                                state.lastRejectionDetail = description
                                guard !state.hasPendingRejectNotice else { return false }
                                state.hasPendingRejectNotice = true
                                return true
                            }
                            if shouldYield {
                                eventContinuation.yield(.peerRejected)
                            }
                        } else {
                            // Unsolicited XPC_ERROR_CONNECTION_INVALID (e.g. Mach service check-in
                            // failure), XPC_ERROR_CONNECTION_INTERRUPTED, or any other listener
                            // error fails the stream unless stop() already marked isStopped.
                            eventContinuation.yield(
                                .failure(
                                    .transportError(
                                        XPCTransportError(
                                            reason: .connectionFailed,
                                            detail: description
                                        )
                                    )
                                )
                            )
                        }
                    } else {
                        let shouldYield = callbackPeerQueue.withLock { state -> Bool in
                            if state.unexpectedEvents < Int.max {
                                state.unexpectedEvents += 1
                            }
                            guard !state.hasPendingUnexpectedNotice else { return false }
                            state.hasPendingUnexpectedNotice = true
                            return true
                        }
                        if shouldYield {
                            eventContinuation.yield(.unexpectedEventType)
                        }
                    }
                }

                self.eventLoopTask = Task { [weak self] in
                    for await event in events {
                        guard let self else { break }
                        await self.handleEvent(event)
                    }
                }

                connection.activate()
                logger.debug("XPC listener started")

                // Return an unfolding stream that retains `self` without any cycle back from
                // `self`: dropping the stream releases `self` (tearing down the listener in
                // `deinit`), and cancelling the iterating task calls `stop()`.
                return AsyncThrowingStream(unfolding: {
                    try await withTaskCancellationHandler {
                        try await self.nextAcceptedTransport()
                    } onCancel: {
                        Task {
                            await self.stop()
                        }
                    }
                })
            }

            /// Stops accepting new connections and finishes the stream returned by ``start()``.
            ///
            /// Idempotent and safe to call before ``start()``. Already-accepted transports remain
            /// open until their own ``XPCTransport/disconnect()`` or ``Server/stop()``.
            public func stop() {
                let remainingCallbackDrops = callbackPeerQueue.withLock { state -> Int in
                    let dropped = state.callbackDroppedPeers
                    state = CallbackPeerQueueState()
                    return dropped
                }
                if !isStopped, remainingCallbackDrops > 0 {
                    recordBacklogDrop(count: remainingCallbackDrops)
                }
                pendingPeers.removeAll()
                resetBacklogDropHysteresisIfNeeded(force: true)
                terminalError = nil

                let waiters = peerWaiters
                peerWaiters.removeAll()
                for waiter in waiters {
                    waiter.resume(returning: nil)
                }

                guard !isStopped else { return }
                isStopped = true

                connection.cancel()

                eventContinuation?.finish()
                eventContinuation = nil
                eventLoopTask?.cancel()
                eventLoopTask = nil

                logger.debug("XPC listener stopped")
            }

            var peerWaiterCount: Int { peerWaiters.count }
            var pendingPeerCount: Int { pendingPeers.count }

            private func addSuppressedDrops(_ delta: Int) {
                let (sum, overflow) = suppressedBacklogDropCount.addingReportingOverflow(delta)
                suppressedBacklogDropCount = overflow ? Int.max : sum
            }

            private func recordBacklogDrop(count: Int) {
                guard count > 0 else { return }
                if !didLogBacklogDrop {
                    didLogBacklogDrop = true
                    addSuppressedDrops(count - 1)
                    logger.warning(
                        "Dropped incoming XPC peer: pending peer backlog limit reached",
                        metadata: ["maximumPendingPeers": "\(maximumPendingPeers)"]
                    )
                } else {
                    addSuppressedDrops(count)
                }
            }

            private func resetBacklogDropHysteresisIfNeeded(force: Bool = false) {
                guard didLogBacklogDrop else { return }
                let threshold = maximumPendingPeers / 2
                guard force || pendingPeers.count <= threshold else { return }
                let suppressed = suppressedBacklogDropCount
                didLogBacklogDrop = false
                suppressedBacklogDropCount = 0
                if suppressed > 0 {
                    logger.warning(
                        "XPC listener backlog recovered after dropping additional incoming peers",
                        metadata: [
                            "suppressedDrops": "\(suppressed)",
                            "maximumPendingPeers": "\(maximumPendingPeers)",
                        ]
                    )
                }
            }

            func handleCallbackDroppedForTesting(count: Int) {
                handleCallbackDropped(count: count)
            }

            func recordPendingCallbackDropsForTesting(count: Int) {
                callbackPeerQueue.withLock { $0.callbackDroppedPeers += count }
            }

            private func handleCallbackDropped(count: Int) {
                guard !isStopped else { return }
                recordBacklogDrop(count: count)
                resetBacklogDropHysteresisIfNeeded()
            }

            private func popPendingPeer() -> XPCTransport? {
                guard !pendingPeers.isEmpty else { return nil }
                let transport = pendingPeers.removeFirst()
                callbackPeerQueue.withLock { $0.bufferedPeers = pendingPeers.count }
                resetBacklogDropHysteresisIfNeeded()
                return transport
            }

            func nextAcceptedTransport() async throws -> XPCTransport? {
                if Task.isCancelled {
                    stop()
                    return nil
                }
                if let buffered = popPendingPeer() {
                    return buffered
                }
                if isStopped {
                    if let error = terminalError {
                        terminalError = nil
                        throw error
                    }
                    return nil
                }
                let accepted: XPCTransport? = try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<XPCTransport?, Swift.Error>) in
                    if Task.isCancelled {
                        stop()
                        continuation.resume(returning: nil)
                    } else if let buffered = popPendingPeer() {
                        continuation.resume(returning: buffered)
                    } else if isStopped {
                        if let error = terminalError {
                            terminalError = nil
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume(returning: nil)
                        }
                    } else {
                        peerWaiters.append(continuation)
                        callbackPeerQueue.withLock { $0.activeWaiters = peerWaiters.count }
                    }
                }
                if Task.isCancelled {
                    if let accepted {
                        await accepted.disconnect()
                    }
                    stop()
                    return nil
                }
                return accepted
            }

            private func handleEvent(_ event: ListenerEvent) {
                switch event {
                case .peer(let pendingPeer):
                    guard !isStopped else {
                        callbackPeerQueue.withLock {
                            $0.inFlightPeers = max(0, $0.inFlightPeers - 1)
                        }
                        logger.debug("Dropped incoming XPC peer after listener stop")
                        pendingPeer.cancelIfUnclaimed()
                        return
                    }
                    if !peerWaiters.isEmpty {
                        guard let peerConnection = pendingPeer.accept() else {
                            callbackPeerQueue.withLock {
                                $0.inFlightPeers = max(0, $0.inFlightPeers - 1)
                            }
                            return
                        }
                        let transport = XPCTransport(
                            liveConnection: peerConnection,
                            peerRequirement: peerRequirement,
                            maximumMessageLength: maximumMessageLength,
                            logger: peerLogger
                        )
                        logger.debug("Accepted incoming XPC peer connection")
                        let waiter = peerWaiters.removeFirst()
                        callbackPeerQueue.withLock {
                            $0.inFlightPeers = max(0, $0.inFlightPeers - 1)
                            $0.activeWaiters = peerWaiters.count
                        }
                        waiter.resume(returning: transport)
                    } else if pendingPeers.count >= maximumPendingPeers {
                        callbackPeerQueue.withLock {
                            $0.inFlightPeers = max(0, $0.inFlightPeers - 1)
                        }
                        recordBacklogDrop(count: 1)
                        pendingPeer.cancelIfUnclaimed()
                    } else {
                        guard let peerConnection = pendingPeer.accept() else {
                            callbackPeerQueue.withLock {
                                $0.inFlightPeers = max(0, $0.inFlightPeers - 1)
                            }
                            return
                        }
                        let transport = XPCTransport(
                            liveConnection: peerConnection,
                            peerRequirement: peerRequirement,
                            maximumMessageLength: maximumMessageLength,
                            logger: peerLogger
                        )
                        logger.debug("Accepted incoming XPC peer connection")
                        pendingPeers.append(transport)
                        callbackPeerQueue.withLock {
                            $0.inFlightPeers = max(0, $0.inFlightPeers - 1)
                            $0.bufferedPeers = pendingPeers.count
                        }
                    }

                case .callbackDropped:
                    let dropped = callbackPeerQueue.withLock { state -> Int in
                        let count = state.callbackDroppedPeers
                        state.callbackDroppedPeers = 0
                        state.hasPendingDropNotice = false
                        return count
                    }
                    handleCallbackDropped(count: dropped)

                case .peerRejected:
                    let (count, detail) = callbackPeerQueue.withLock { state -> (Int, String?) in
                        let count = state.rejectedPeers
                        let detail = state.lastRejectionDetail
                        state.rejectedPeers = 0
                        state.lastRejectionDetail = nil
                        state.hasPendingRejectNotice = false
                        return (count, detail)
                    }
                    guard !isStopped, count > 0 else { return }
                    var metadata: Logger.Metadata = [:]
                    if let detail {
                        metadata["reason"] = "\(detail)"
                    }
                    if count > 1 {
                        metadata["count"] = "\(count)"
                    }
                    logger.warning(
                        "Rejected incoming XPC peer that failed peer requirement",
                        metadata: metadata
                    )

                case .unexpectedEventType:
                    let count = callbackPeerQueue.withLock { state -> Int in
                        let count = state.unexpectedEvents
                        state.unexpectedEvents = 0
                        state.hasPendingUnexpectedNotice = false
                        return count
                    }
                    guard !isStopped, count > 0 else { return }
                    logger.warning(
                        "Ignored unexpected non-connection event on XPC listener",
                        metadata: count > 1 ? ["count": "\(count)"] : [:]
                    )

                case .closed(let detail):
                    guard !isStopped else { return }
                    logger.debug(
                        "XPC listener closed",
                        metadata: detail.map { ["reason": "\($0)"] } ?? [:]
                    )
                    terminateListener(throwing: nil)

                case .failure(let error):
                    guard !isStopped else { return }
                    logger.error("XPC listener failed", metadata: ["error": "\(error)"])
                    terminateListener(throwing: error)
                }
            }

            private func terminateListener(throwing error: MCPError?) {
                let remainingCallbackDrops = callbackPeerQueue.withLock { state -> Int in
                    let dropped = state.callbackDroppedPeers
                    state = CallbackPeerQueueState()
                    return dropped
                }
                if remainingCallbackDrops > 0 {
                    recordBacklogDrop(count: remainingCallbackDrops)
                }
                resetBacklogDropHysteresisIfNeeded(force: true)

                isStopped = true
                connection.cancel()

                eventContinuation?.finish()
                eventContinuation = nil
                eventLoopTask?.cancel()
                eventLoopTask = nil

                if !peerWaiters.isEmpty {
                    let waiters = peerWaiters
                    peerWaiters.removeAll()
                    for waiter in waiters {
                        if let error {
                            waiter.resume(throwing: error)
                        } else {
                            waiter.resume(returning: nil)
                        }
                    }
                } else if let error {
                    terminalError = error
                }
            }

            // MARK: - Bundled XPC Service (`xpc_main`)

            #if os(macOS) || targetEnvironment(macCatalyst)
                final class ServicePeerLimiter: Sendable {
                    struct State: Sendable {
                        var active = 0
                        var droppedSinceFull = 0
                    }

                    let limit: Int
                    private let state = Mutex(State())

                    init(limit: Int) {
                        precondition(limit > 0, "maximumConcurrentPeers must be positive")
                        self.limit = limit
                    }

                    /// Attempts to claim a peer slot. Returns `(true, 0)` on success, or
                    /// `(false, droppedSinceFull)` when at capacity so callers can log on `1`
                    /// and coalesce repeated rejections during a burst.
                    func tryAcquire() -> (acquired: Bool, dropCount: Int) {
                        state.withLock { state in
                            guard state.active < limit else {
                                state.droppedSinceFull += 1
                                return (false, state.droppedSinceFull)
                            }
                            state.active += 1
                            return (true, 0)
                        }
                    }

                    /// Releases a claimed peer slot and returns the total number of peers dropped
                    /// while full since the previous release (`> 1` indicates `dropped - 1`
                    /// suppressed drops after the initial warning).
                    func release() -> Int {
                        state.withLock { state in
                            precondition(
                                state.active > 0,
                                "ServicePeerLimiter released without matching acquire"
                            )
                            state.active -= 1
                            let dropped = state.droppedSinceFull
                            state.droppedSinceFull = 0
                            return dropped
                        }
                    }

                    var activeCount: Int {
                        state.withLock { $0.active }
                    }
                }

                struct ServiceConfiguration: Sendable {
                    let peerRequirement: PeerRequirement?
                    let maximumMessageLength: Int
                    let peerLimiter: ServicePeerLimiter
                    let logger: Logger?
                    let handler: @Sendable (XPCTransport) async -> Void

                    init(
                        peerRequirement: PeerRequirement?,
                        maximumMessageLength: Int,
                        maximumConcurrentPeers: Int = 64,
                        logger: Logger?,
                        handler: @escaping @Sendable (XPCTransport) async -> Void
                    ) {
                        self.peerRequirement = peerRequirement
                        self.maximumMessageLength = maximumMessageLength
                        self.peerLimiter = ServicePeerLimiter(limit: maximumConcurrentPeers)
                        self.logger = logger
                        self.handler = handler
                    }
                }

                private static let serviceState = Mutex<ServiceConfiguration?>(nil)

                static func currentServiceConfiguration() -> ServiceConfiguration? {
                    serviceState.withLock { $0 }
                }

                /// Entry point for bundled macOS `.xpc` services backed by `xpc_main`.
                ///
                /// Bridges `xpc_main`'s `@convention(c)` peer callback into Swift Concurrency,
                /// wrapping each incoming peer in an ``XPCTransport`` and running `handler` in a
                /// task. Call once from the XPC service's entry point; `xpc_main` never returns.
                ///
                /// Before entering `xpc_main`, `runService` validates `peerRequirement` against
                /// `libxpc` (trapping immediately via `preconditionFailure` on malformed syntax,
                /// invalid LWCR dictionaries, or embedded NUL bytes rather than failing on every
                /// incoming peer's ``XPCTransport/connect()``).
                ///
                /// At most `maximumConcurrentPeers` peer handlers run concurrently; excess incoming
                /// connections are cancelled immediately before allocating a per-peer queue or
                /// claiming an XPC transaction.
                ///
                /// On macOS, `runService` holds an XPC transaction (`xpc_transaction_begin` /
                /// `xpc_transaction_end`) for the lifetime of `handler` so `launchd` does not
                /// idle-exit the service mid-session. Because the transaction ends as soon as
                /// `handler` returns, keep `handler` alive until the peer session completes—for
                /// example by awaiting ``Server/waitUntilFinished()`` and calling ``Server/stop()``
                /// before returning, rather than returning right after ``Server/start(transport:)``.
                ///
                /// - Parameters:
                ///   - peerRequirement: An optional kernel-enforced code-signing or entitlement
                ///     requirement validated at startup and applied to each accepted peer
                ///     connection on ``XPCTransport/connect()``.
                ///   - maximumMessageLength: The maximum byte length accepted for a single received
                ///     payload on each accepted ``XPCTransport``. Defaults to 16 MiB; must be positive.
                ///   - maximumConcurrentPeers: Maximum number of concurrent peer tasks permitted at
                ///     once. Excess incoming connections are cancelled immediately. Defaults to `64`;
                ///     must be positive.
                ///   - logger: An optional logger passed to each accepted ``XPCTransport``.
                ///   - handler: An async closure invoked once per incoming peer connection with an
                ///     unactivated ``XPCTransport``. Must remain running for the lifetime of the
                ///     peer session (e.g., awaiting ``Server/waitUntilFinished()``).
                public static func runService(
                    peerRequirement: PeerRequirement? = nil,
                    maximumMessageLength: Int = 16 << 20,
                    maximumConcurrentPeers: Int = 64,
                    logger: Logger? = nil,
                    handler: @escaping @Sendable (XPCTransport) async -> Void
                ) -> Never {
                    precondition(maximumMessageLength > 0, "maximumMessageLength must be positive")
                    precondition(
                        maximumConcurrentPeers > 0,
                        "maximumConcurrentPeers must be positive"
                    )
                    if let peerRequirement {
                        do {
                            try LiveXPCConnection.validatePeerRequirement(peerRequirement)
                        } catch {
                            preconditionFailure(
                                "Invalid peerRequirement passed to runService: \(error)"
                            )
                        }
                    }
                    let configuration = ServiceConfiguration(
                        peerRequirement: peerRequirement,
                        maximumMessageLength: maximumMessageLength,
                        maximumConcurrentPeers: maximumConcurrentPeers,
                        logger: logger,
                        handler: handler
                    )
                    let installed = serviceState.withLock { state -> Bool in
                        guard state == nil else { return false }
                        state = configuration
                        return true
                    }
                    precondition(
                        installed,
                        "XPCTransport.Listener.runService(peerRequirement:maximumMessageLength:maximumConcurrentPeers:logger:handler:) may only be called once per process"
                    )
                    xpc_main(xpcMainTrampoline)
                }

                @discardableResult
                static func dispatchServiceConnection(
                    _ acceptConnection: () -> (any XPCConnectionProtocol)?,
                    onReject: () -> Void,
                    configuration: ServiceConfiguration,
                    onAcquire: (() -> Void)? = nil,
                    onFinish: (@Sendable () -> Void)? = nil
                ) -> Task<Void, Never>? {
                    let (acquired, dropCount) = configuration.peerLimiter.tryAcquire()
                    guard acquired else {
                        onReject()
                        if dropCount == 1 {
                            configuration.logger?.warning(
                                "XPC service rejected incoming peer: maximumConcurrentPeers (\(configuration.peerLimiter.limit)) reached"
                            )
                        }
                        return nil
                    }
                    guard let connection = acceptConnection() else {
                        let dropped = configuration.peerLimiter.release()
                        if dropped > 1 {
                            configuration.logger?.warning(
                                "XPC service rejected \(dropped - 1) additional incoming peer(s) while at maximumConcurrentPeers (\(configuration.peerLimiter.limit))"
                            )
                        }
                        onReject()
                        return nil
                    }
                    onAcquire?()
                    let transport = XPCTransport(
                        liveConnection: connection,
                        peerRequirement: configuration.peerRequirement,
                        maximumMessageLength: configuration.maximumMessageLength,
                        logger: configuration.logger
                    )
                    return Task {
                        defer {
                            let dropped = configuration.peerLimiter.release()
                            if dropped > 1 {
                                configuration.logger?.warning(
                                    "XPC service rejected \(dropped - 1) additional incoming peer(s) while at maximumConcurrentPeers (\(configuration.peerLimiter.limit))"
                                )
                            }
                            onFinish?()
                        }
                        await configuration.handler(transport)
                        await transport.disconnect()
                    }
                }
            #endif
        }
    }

    /// Owns an unactivated incoming `xpc_connection_t` until the listener either accepts it
    /// (allocating a serial `DispatchQueue` and `LiveXPCConnection`) or drops it (cancelling and
    /// activating it directly with a no-op handler, without allocating a queue).
    ///
    /// `@unchecked Sendable` is sound because `connection` is an immutable `libxpc` handle and
    /// ownership transfer / teardown is synchronized by `claimed: Mutex<Bool>`.
    final class PendingPeerConnection: @unchecked Sendable {
        private let connection: xpc_connection_t
        private let claimed = Mutex(false)

        init(_ connection: xpc_connection_t) {
            self.connection = connection
        }

        deinit {
            cancelIfUnclaimed()
        }

        func accept() -> LiveXPCConnection? {
            let didClaim = claimed.withLock { alreadyClaimed -> Bool in
                guard !alreadyClaimed else { return false }
                alreadyClaimed = true
                return true
            }
            guard didClaim else { return nil }
            let peerQueue = DispatchQueue(label: "mcp.transport.xpc")
            xpc_connection_set_target_queue(connection, peerQueue)
            return LiveXPCConnection(
                connection: connection, queue: peerQueue, hasInitialPeerCredentials: true
            )
        }

        func cancelIfUnclaimed() {
            let didClaim = claimed.withLock { alreadyClaimed -> Bool in
                guard !alreadyClaimed else { return false }
                alreadyClaimed = true
                return true
            }
            guard didClaim else { return }
            cancelInactiveXPCConnection(connection)
        }
    }

    #if os(macOS) || targetEnvironment(macCatalyst)
        private func xpcMainTrampoline(_ peer: xpc_connection_t) {
            let pending = PendingPeerConnection(peer)
            guard let configuration = XPCTransport.Listener.currentServiceConfiguration() else {
                pending.cancelIfUnclaimed()
                return
            }
            #if os(macOS)
                let onAcquire: (() -> Void)? = {
                    // Hold an XPC transaction across the full asynchronous peer lifecycle so launchd
                    // does not idle-exit the bundled .xpc service after one-way message decoding.
                    xpc_transaction_begin()
                }
                let onFinish: (@Sendable () -> Void)? = {
                    xpc_transaction_end()
                }
            #else
                let onAcquire: (() -> Void)? = nil
                let onFinish: (@Sendable () -> Void)? = nil
            #endif
            XPCTransport.Listener.dispatchServiceConnection(
                { pending.accept() },
                onReject: { pending.cancelIfUnclaimed() },
                configuration: configuration,
                onAcquire: onAcquire,
                onFinish: onFinish
            )
        }
    #endif
#endif
