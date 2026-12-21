#if canImport(XPC)
    import Dispatch
    import Foundation
    import Logging
    import XPC

    /// A transport that carries JSON-RPC messages over a native Apple XPC connection
    /// (`xpc_connection_t`).
    ///
    /// Each message in either direction is sent as a one-way `xpc_dictionary_t` containing:
    /// - `"version"` (`XPC_TYPE_UINT64`): envelope wire version (currently ``wireVersion``, `1`).
    /// - `"payload"` (`XPC_TYPE_DATA`): one complete UTF-8 JSON-RPC message or batch, without
    ///   newline framing.
    ///
    /// Receivers ignore unknown top-level dictionary keys within version `1`, so backward-compatible
    /// optional keys can be added without breaking older peers. Any version other than
    /// ``wireVersion`` (including `0` or future incompatible versions) is rejected with
    /// ``XPCTransportError/Reason/unsupportedWireVersion``.
    ///
    /// Because XPC is message-oriented and kernel-mediated, large payloads such as base64 images
    /// and binary resources automatically benefit from Mach out-of-line memory, and peers can be
    /// authenticated by `libxpc` against kernel-supplied audit tokens with ``PeerRequirement``
    /// before any JSON-RPC bytes reach ``Server``. Each incoming payload is bounded by
    /// `maximumMessageLength` (16 MiB by default) before copying bytes into Swift `Data`; valid
    /// complete messages are queued on the ``receive()`` stream without a count limit (matching
    /// ``StdioTransport`` and `NetworkTransport`).
    ///
    /// ## Fail-Closed Interruption Semantics
    ///
    /// XPC delivers `XPC_ERROR_CONNECTION_INTERRUPTED` when a remote XPC service restarts or
    /// exits, and `XPC_ERROR_CONNECTION_INVALID` or `XPC_ERROR_TERMINATION_IMMINENT` when the
    /// connection can no longer be used. `XPCTransport` fails closed on all three—cancelling the
    /// underlying connection, failing any in-flight sends with ``MCPError/connectionClosed``, and
    /// finishing the ``receive()`` stream with ``MCPError/connectionClosed``—so handshake session
    /// state never silently diverges across a service restart. There is a narrow race window on
    /// named services where a ``send(_:options:)`` call that passes the closed check just before
    /// the interruption handler cancels the connection may still hand its frame to `libxpc` and
    /// reach a relaunched service instance; handshake state still cannot diverge because the
    /// relaunched instance has no `initialize` session. Create a new transport (and client) to
    /// reconnect.
    ///
    /// ## Platform Availability
    ///
    /// Available whenever the target Apple SDK exports the `XPC` module (`#if canImport(XPC)`):
    /// `macOS 15+`, `Mac Catalyst 18+`, `iOS 18+` (including iPadOS), `tvOS 18+`, `watchOS 11+`,
    /// and `visionOS 2+` (on SDKs exporting `XPC`). Named service initializers (`serviceName:` and
    /// `machServiceName:`) are available on macOS and Mac Catalyst; anonymous endpoints
    /// (``init(endpoint:peerRequirement:maximumMessageLength:logger:)``) and pre-existing
    /// connections (``init(connection:peerRequirement:maximumMessageLength:logger:)``) work
    /// wherever `XPC` can be imported. On Linux, Windows, and Apple SDKs without an `XPC` module,
    /// `XPCTransport` compiles out cleanly.
    ///
    /// - SeeAlso: ``XPCTransport/Listener``
    public actor XPCTransport: Transport {
        /// The XPC wire envelope version sent and accepted by this transport (`1`).
        ///
        /// Decoders require `"version" == 1` (`XPC_TYPE_UINT64`) and `"payload"` (`XPC_TYPE_DATA`)
        /// and ignore unknown top-level dictionary keys so backward-compatible extensions stay on
        /// version `1`. Versions other than `1` are reserved for breaking wire changes and fail
        /// with ``XPCTransportError/Reason/unsupportedWireVersion``.
        public static let wireVersion: UInt64 = 1

        /// The default maximum length of a received JSON-RPC message: 16 MiB.
        static let defaultMaximumMessageLength = 16 << 20

        /// Logger instance for transport events (`mcp.transport.xpc` by default).
        public nonisolated let logger: Logger

        /// Maximum permitted byte length of an incoming message payload.
        let maximumMessageLength: Int

        private enum ConnectionSource {
            case existing(any XPCConnectionProtocol)
            case factory(@Sendable () -> any XPCConnectionProtocol)
        }

        private enum IncomingEvent: Sendable {
            case message(Data)
            case closed(String?)
            case failure(MCPError)
        }

        private struct PendingSend {
            let continuation: CheckedContinuation<Void, Swift.Error>
            let resumed: XPCResumeOnce
        }

        private var connectionSource: ConnectionSource?
        private var connection: (any XPCConnectionProtocol)?
        private let peerRequirement: PeerRequirement?
        private let terminalErrorBox = XPCTerminalErrorBox()

        private var isConnected = false
        private var isClosed = false
        private var isStopping = false
        private var terminalError: MCPError?

        private let messageStream: AsyncThrowingStream<Data, Swift.Error>
        private let messageContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
        private var eventContinuation: AsyncStream<IncomingEvent>.Continuation?
        private var eventLoopTask: Task<Void, Never>?

        private var pendingSends: [UInt64: PendingSend] = [:]
        private var nextSendID: UInt64 = 0

        /// Formats the message-too-long error text, matching ``StdioTransport`` and
        /// `NetworkTransport`.
        static func messageTooLong(limit: Int) -> String {
            limit == defaultMaximumMessageLength
                ? "Message longer than 16 MiB"
                : "Message longer than \(limit) bytes"
        }

        #if os(macOS) || targetEnvironment(macCatalyst)
            /// Creates a transport that connects to a bundled XPC service by name.
            ///
            /// Connection creation is deferred until ``connect()`` runs, so dropping or
            /// disconnecting an unused transport never allocates an inactive `xpc_connection_t`.
            ///
            /// - Parameters:
            ///   - serviceName: The bundle identifier of the `.xpc` service embedded in the app.
            ///     Must be non-empty and must not contain NUL (`\0`) bytes.
            ///   - peerRequirement: An optional `libxpc`-enforced code-signing or entitlement
            ///     requirement the remote service must satisfy (evaluated against the peer's
            ///     kernel-supplied audit token when receiving a reply).
            ///   - maximumMessageLength: The maximum byte length accepted for a single received
            ///     payload. Defaults to 16 MiB; must be positive.
            ///   - logger: An optional logger. Defaults to a no-op logger labeled `mcp.transport.xpc`.
            public init(
                serviceName: String,
                peerRequirement: PeerRequirement? = nil,
                maximumMessageLength: Int = 16 << 20,
                logger: Logger? = nil
            ) {
                precondition(maximumMessageLength > 0, "maximumMessageLength must be positive")
                precondition(!serviceName.isEmpty, "serviceName must not be empty")
                precondition(
                    !serviceName.utf8.contains(0), "serviceName must not contain NUL bytes"
                )
                self.init(
                    source: .factory {
                        let queue = DispatchQueue(label: "mcp.transport.xpc")
                        let raw = serviceName.withCString { xpc_connection_create($0, queue) }
                        return LiveXPCConnection(
                            connection: raw, hasInitialPeerCredentials: false
                        )
                    },
                    peerRequirement: peerRequirement,
                    maximumMessageLength: maximumMessageLength,
                    logger: logger
                )
            }

            /// Creates a transport that connects to a named Mach service advertised in a
            /// `launchd.plist`.
            ///
            /// Because any local process with permission to register the Mach service name can
            /// answer lookups in the bootstrap namespace, `peerRequirement` is required explicitly
            /// (pass a requirement such as ``PeerRequirement/sameTeam(signingIdentifier:)``, or
            /// pass `nil` to intentionally connect without verifying the service's code signature).
            /// Note that `libxpc` evaluates outbound client peer requirements when a reply arrives,
            /// so the first outgoing message (such as `initialize` or `server/discover`) still
            /// reaches whichever process holds the name—avoid placing secrets in an initial
            /// request before receiving a verified reply.
            ///
            /// Connection creation is deferred until ``connect()`` runs, so dropping or
            /// disconnecting an unused transport never allocates an inactive `xpc_connection_t`.
            ///
            /// - Parameters:
            ///   - machServiceName: The Mach service name registered with `launchd`. Must be
            ///     non-empty and must not contain NUL (`\0`) bytes.
            ///   - isPrivileged: Pass `true` to connect to a privileged Mach service (such as a
            ///     `LaunchDaemon` in `/Library/LaunchDaemons`); `false` (the default) connects to
            ///     a per-user `LaunchAgent`.
            ///   - peerRequirement: A `libxpc`-enforced code-signing or entitlement requirement the
            ///     remote service must satisfy (evaluated against the peer's kernel-supplied audit
            ///     token when receiving a reply), or `nil` to intentionally skip peer verification.
            ///   - maximumMessageLength: The maximum byte length accepted for a single received
            ///     payload. Defaults to 16 MiB; must be positive.
            ///   - logger: An optional logger. Defaults to a no-op logger labeled `mcp.transport.xpc`.
            public init(
                machServiceName: String,
                isPrivileged: Bool = false,
                peerRequirement: PeerRequirement?,
                maximumMessageLength: Int = 16 << 20,
                logger: Logger? = nil
            ) {
                precondition(maximumMessageLength > 0, "maximumMessageLength must be positive")
                precondition(!machServiceName.isEmpty, "machServiceName must not be empty")
                precondition(
                    !machServiceName.utf8.contains(0),
                    "machServiceName must not contain NUL bytes"
                )
                let flags: UInt64 = isPrivileged ? UInt64(XPC_CONNECTION_MACH_SERVICE_PRIVILEGED) : 0
                self.init(
                    source: .factory {
                        let queue = DispatchQueue(label: "mcp.transport.xpc")
                        let raw = machServiceName.withCString {
                            xpc_connection_create_mach_service($0, queue, flags)
                        }
                        return LiveXPCConnection(
                            connection: raw, hasInitialPeerCredentials: false
                        )
                    },
                    peerRequirement: peerRequirement,
                    maximumMessageLength: maximumMessageLength,
                    logger: logger
                )
            }
        #endif

        /// Creates a transport that connects to a listener identified by `endpoint`.
        ///
        /// Connection creation is deferred until ``connect()`` runs, so dropping or disconnecting
        /// an unused transport never allocates an inactive `xpc_connection_t`.
        ///
        /// - Parameters:
        ///   - endpoint: An endpoint obtained from ``XPCTransport/Listener/endpoint`` or brokered
        ///     over another XPC channel.
        ///   - peerRequirement: An optional `libxpc`-enforced code-signing or entitlement
        ///     requirement the remote listener must satisfy (evaluated against the peer's
        ///     kernel-supplied audit token when receiving a reply).
        ///   - maximumMessageLength: The maximum byte length accepted for a single received
        ///     payload. Defaults to 16 MiB; must be positive.
        ///   - logger: An optional logger. Defaults to a no-op logger labeled `mcp.transport.xpc`.
        public init(
            endpoint: Endpoint,
            peerRequirement: PeerRequirement? = nil,
            maximumMessageLength: Int = 16 << 20,
            logger: Logger? = nil
        ) {
            precondition(maximumMessageLength > 0, "maximumMessageLength must be positive")
            self.init(
                source: .factory {
                    let queue = DispatchQueue(label: "mcp.transport.xpc")
                    let raw = xpc_connection_create_from_endpoint(endpoint.rawValue)
                    xpc_connection_set_target_queue(raw, queue)
                    return LiveXPCConnection(
                        connection: raw, hasInitialPeerCredentials: false
                    )
                },
                peerRequirement: peerRequirement,
                maximumMessageLength: maximumMessageLength,
                logger: logger
            )
        }

        /// Creates a transport over a freshly created, unactivated `xpc_connection_t` (for example,
        /// one returned by `xpc_connection_create_from_endpoint`).
        ///
        /// The transport takes exclusive ownership of `connection`, assigns it a dedicated serial
        /// dispatch queue, and safely cancels and activates it if the transport is disconnected or
        /// deallocated before ``connect()`` is called. Do not mutate or activate `connection`
        /// directly after passing it to this initializer.
        ///
        /// - Precondition: `connection` must have runtime type `XPC_TYPE_CONNECTION` and **must be
        ///   unactivated** (neither `xpc_connection_activate` nor `xpc_connection_resume` may have
        ///   been called on it). Runtime validation can only check the XPC object type; passing an
        ///   already-activated connection causes `libxpc` to abort when the transport configures
        ///   the target queue, event handler, or peer requirement.
        ///
        /// On platforms where `xpc_connection_get_pid` is unavailable (iOS, iPadOS, Mac Catalyst,
        /// tvOS, watchOS, and visionOS), `XPCTransport(connection:)` treats `connection` as
        /// outbound or of unknown origin and defers ``peerIdentity`` until the first incoming
        /// message arrives (preventing unpopulated outbound tokens from reporting `euid == 0`).
        /// Both this initializer and
        /// ``accepted(connection:peerRequirement:maximumMessageLength:logger:)`` accept a
        /// non-`sending` `xpc_connection_t` directly in Swift 6; when wrapping an incoming peer
        /// connection received from `xpc_main` or `xpc_connection_set_event_handler`, prefer
        /// ``accepted(connection:peerRequirement:maximumMessageLength:logger:)`` so ``peerIdentity``
        /// is reported immediately after ``connect()`` on all Apple platforms.
        ///
        /// - Parameters:
        ///   - connection: A freshly created, unactivated `xpc_connection_t` handle transferred to
        ///     this actor. Must have runtime XPC type `XPC_TYPE_CONNECTION`.
        ///   - peerRequirement: An optional `libxpc`-enforced code-signing or entitlement
        ///     requirement the peer must satisfy.
        ///   - maximumMessageLength: The maximum byte length accepted for a single received
        ///     payload. Defaults to 16 MiB; must be positive.
        ///   - logger: An optional logger. Defaults to a no-op logger labeled `mcp.transport.xpc`.
        public init(
            connection: xpc_connection_t,
            peerRequirement: PeerRequirement? = nil,
            maximumMessageLength: Int = 16 << 20,
            logger: Logger? = nil
        ) {
            precondition(maximumMessageLength > 0, "maximumMessageLength must be positive")
            precondition(
                xpc_get_type(connection) == XPC_TYPE_CONNECTION,
                "connection must have XPC_TYPE_CONNECTION"
            )
            let queue = DispatchQueue(label: "mcp.transport.xpc")
            xpc_connection_set_target_queue(connection, queue)
            let live = LiveXPCConnection(
                connection: connection, hasInitialPeerCredentials: false
            )
            self.init(
                source: .existing(live),
                peerRequirement: peerRequirement,
                maximumMessageLength: maximumMessageLength,
                logger: logger
            )
        }

        /// Wraps an unactivated incoming peer `xpc_connection_t` accepted by `xpc_main` or a custom
        /// XPC listener's event handler.
        ///
        /// Both ``init(connection:peerRequirement:maximumMessageLength:logger:)`` and this factory
        /// accept a non-`sending` `xpc_connection_t` directly in Swift 6; the difference is initial
        /// peer-credential availability. Because `connection` was accepted by a listener, `libxpc`
        /// has already populated its peer credentials, so this factory marks them available and
        /// reports ``peerIdentity`` immediately after ``connect()`` on all Apple platforms (whereas
        /// ``init(connection:peerRequirement:maximumMessageLength:logger:)`` defers ``peerIdentity``
        /// until the first incoming message on platforms without `xpc_connection_get_pid`).
        ///
        /// The returned transport takes exclusive ownership of `connection`, assigns it a dedicated
        /// serial dispatch queue, and safely cancels and activates it if disconnected or
        /// deallocated before ``connect()``. Do not mutate or activate `connection` directly after
        /// calling this method, and pass only listener-accepted peer connections (not outbound
        /// client connections).
        ///
        /// - Precondition: `connection` must have runtime type `XPC_TYPE_CONNECTION` and **must be
        ///   unactivated** (neither `xpc_connection_activate` nor `xpc_connection_resume` may have
        ///   been called on it). Runtime validation can only check the XPC object type; passing an
        ///   already-activated connection causes `libxpc` to abort when the transport configures
        ///   the target queue, event handler, or peer requirement.
        ///
        /// - Parameters:
        ///   - connection: An unactivated peer `xpc_connection_t` accepted by a listener or
        ///     `xpc_main`. Must have runtime XPC type `XPC_TYPE_CONNECTION`.
        ///   - peerRequirement: An optional `libxpc`-enforced code-signing or entitlement
        ///     requirement the peer must satisfy.
        ///   - maximumMessageLength: The maximum byte length accepted for a single received
        ///     payload. Defaults to 16 MiB; must be positive.
        ///   - logger: An optional logger. Defaults to a no-op logger labeled `mcp.transport.xpc`.
        /// - Returns: An unactivated ``XPCTransport`` owning `connection`.
        public static func accepted(
            connection: xpc_connection_t,
            peerRequirement: PeerRequirement? = nil,
            maximumMessageLength: Int = 16 << 20,
            logger: Logger? = nil
        ) -> XPCTransport {
            precondition(maximumMessageLength > 0, "maximumMessageLength must be positive")
            precondition(
                xpc_get_type(connection) == XPC_TYPE_CONNECTION,
                "connection must have XPC_TYPE_CONNECTION"
            )
            let queue = DispatchQueue(label: "mcp.transport.xpc")
            xpc_connection_set_target_queue(connection, queue)
            let live = LiveXPCConnection(
                connection: connection, hasInitialPeerCredentials: true
            )
            return XPCTransport(
                liveConnection: live,
                peerRequirement: peerRequirement,
                maximumMessageLength: maximumMessageLength,
                logger: logger
            )
        }

        /// Internal initializer for ``XPCTransport/Listener`` and deterministic unit tests.
        init(
            liveConnection: any XPCConnectionProtocol,
            peerRequirement: PeerRequirement? = nil,
            maximumMessageLength: Int = 16 << 20,
            logger: Logger? = nil
        ) {
            precondition(maximumMessageLength > 0, "maximumMessageLength must be positive")
            self.init(
                source: .existing(liveConnection),
                peerRequirement: peerRequirement,
                maximumMessageLength: maximumMessageLength,
                logger: logger
            )
        }

        private init(
            source: ConnectionSource,
            peerRequirement: PeerRequirement?,
            maximumMessageLength: Int,
            logger: Logger?
        ) {
            self.connectionSource = source
            self.peerRequirement = peerRequirement
            self.maximumMessageLength = maximumMessageLength
            self.logger =
                logger
                ?? Logger(
                    label: "mcp.transport.xpc",
                    factory: { _ in SwiftLogNoOpLogHandler() }
                )
            (self.messageStream, self.messageContinuation) = AsyncThrowingStream.makeStream()
        }

        deinit {
            eventLoopTask?.cancel()
            eventContinuation?.finish()
            for entry in pendingSends.values {
                if entry.resumed.claim() {
                    entry.continuation.resume(throwing: MCPError.connectionClosed)
                }
            }
            connection?.cancel()
            if case .existing(let existing) = connectionSource {
                existing.cancel()
            }
            messageContinuation.finish()
        }

        /// The connected peer's kernel-verified process identity, when available.
        ///
        /// Available after ``connect()`` on server-side connections accepted by
        /// ``XPCTransport/Listener``, `runService`, or
        /// ``accepted(connection:peerRequirement:maximumMessageLength:logger:)``, and once a
        /// message has been received from the remote peer on outbound client connections (or on
        /// connections wrapped with ``init(connection:peerRequirement:maximumMessageLength:logger:)``
        /// on platforms without `xpc_connection_get_pid`); `nil` before ``connect()``, after
        /// ``disconnect()``, or before peer credentials have been populated by `libxpc`.
        public var peerIdentity: PeerIdentity? {
            guard isConnected, !isClosed else { return nil }
            return connection?.peerIdentity
        }

        // MARK: - Transport

        /// Activates the underlying XPC connection and begins receiving messages.
        ///
        /// - Throws: ``MCPError/alreadyConnected`` when already connected,
        ///   ``MCPError/connectionClosed`` after ``disconnect()``, or
        ///   ``MCPError/transportError(_:)`` wrapping an ``XPCTransportError`` with
        ///   ``XPCTransportError/Reason/invalidPeerRequirement`` if applying `peerRequirement`
        ///   fails.
        public func connect() async throws {
            if isClosed {
                throw MCPError.connectionClosed
            }
            if isConnected {
                throw MCPError.alreadyConnected
            }

            guard let source = connectionSource else {
                throw MCPError.connectionClosed
            }
            connectionSource = nil

            let liveConnection: any XPCConnectionProtocol
            switch source {
            case .existing(let existing):
                liveConnection = existing
            case .factory(let make):
                liveConnection = make()
            }
            self.connection = liveConnection

            if let peerRequirement {
                do {
                    try liveConnection.setPeerRequirement(peerRequirement)
                } catch {
                    isClosed = true
                    liveConnection.cancel()
                    messageContinuation.finish()
                    throw error
                }
            }

            let (events, eventContinuation) = AsyncStream<IncomingEvent>.makeStream()
            self.eventContinuation = eventContinuation

            let maxLength = self.maximumMessageLength
            let errorBox = self.terminalErrorBox
            liveConnection.setEventHandler { [weak liveConnection] event in
                guard errorBox.error == nil else { return }
                let parsed = Self.classifyIncomingEvent(event, maximumMessageLength: maxLength)
                switch parsed {
                case .message:
                    eventContinuation.yield(parsed)
                case .closed:
                    guard errorBox.recordFirst(.connectionClosed) else { return }
                    liveConnection?.cancel()
                    eventContinuation.yield(parsed)
                    eventContinuation.finish()
                case .failure(let error):
                    guard errorBox.recordFirst(error) else { return }
                    liveConnection?.cancel()
                    eventContinuation.yield(parsed)
                    eventContinuation.finish()
                }
            }

            self.eventLoopTask = Task { [weak self] in
                for await event in events {
                    guard let self else { break }
                    await self.handleEvent(event)
                }
            }

            isConnected = true
            liveConnection.activate()
            logger.debug("XPC transport connected")
        }

        /// Cancels the underlying XPC connection, fails any in-flight sends with
        /// ``MCPError/connectionClosed``, and finishes the stream returned by ``receive()``.
        ///
        /// Idempotent and safe to call before ``connect()``.
        public func disconnect() async {
            disconnectSynchronously()
        }

        private func disconnectSynchronously() {
            let shouldLog = !isStopping
            isStopping = true
            isClosed = true
            isConnected = false
            _ = terminalErrorBox.recordFirst(.connectionClosed)

            failPendingSends(with: .connectionClosed)

            if case .existing(let existing) = connectionSource {
                connectionSource = nil
                existing.cancel()
            } else {
                connectionSource = nil
            }

            connection?.cancel()

            eventContinuation?.finish()
            eventContinuation = nil
            eventLoopTask?.cancel()
            eventLoopTask = nil

            messageContinuation.finish()
            if shouldLog {
                logger.debug("XPC transport disconnected")
            }
        }

        /// Test seam: runs `beforeDisconnect` synchronously on the actor (for example to complete
        /// a pending send barrier while holding the actor) and immediately closes the transport in
        /// the same actor turn before any resumed `send` task can re-enter the actor.
        func disconnectAfterForTesting(_ beforeDisconnect: () -> Void) {
            beforeDisconnect()
            disconnectSynchronously()
        }

        /// Sends one JSON-RPC message or batch over the XPC connection and waits for the
        /// connection's send barrier so backpressure propagates to the caller.
        ///
        /// If the calling task is cancelled before the envelope is enqueued, `send` throws
        /// `CancellationError` without submitting the frame to `libxpc`. If cancellation arrives
        /// while awaiting `xpc_connection_send_barrier`, `send` stops waiting and throws
        /// `CancellationError` promptly, even though the envelope has already been handed to
        /// `xpc_connection_send_message` and may still be delivered to the peer.
        ///
        /// - Parameters:
        ///   - data: The encoded UTF-8 JSON-RPC message or batch, without newline framing.
        ///   - options: Ignored by XPC (XPC carries neither HTTP headers nor per-request streams).
        /// - Throws: ``MCPError/notConnected`` before ``connect()``,
        ///   ``MCPError/connectionClosed`` or the terminal transport error after ``disconnect()``
        ///   or peer invalidation, or `CancellationError` if the calling task is cancelled.
        public func send(_ data: Data, options: TransportSendOptions) async throws {
            try await performSend(data, afterEncode: nil)
        }

        func sendForTesting(_ data: Data, afterEncode: (() -> Void)? = nil) async throws {
            try await performSend(data, afterEncode: afterEncode)
        }

        private func performSend(_ data: Data, afterEncode: (() -> Void)?) async throws {
            guard !isClosed else {
                throw terminalError ?? terminalErrorBox.error ?? MCPError.connectionClosed
            }
            guard isConnected, let connection else {
                throw MCPError.notConnected
            }
            if let recordedError = terminalErrorBox.error {
                throw recordedError
            }
            try Task.checkCancellation()

            let envelope = WireFormat.encode(data)
            afterEncode?()
            let sendID = nextSendID
            nextSendID &+= 1
            let resumed = XPCResumeOnce()
            let errorBox = self.terminalErrorBox

            defer {
                pendingSends.removeValue(forKey: sendID)
            }

            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<Void, Swift.Error>) in
                    if Task.isCancelled {
                        guard resumed.claim() else { return }
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    pendingSends[sendID] = PendingSend(continuation: continuation, resumed: resumed)
                    connection.send(envelope)
                    connection.sendBarrier { delivered in
                        guard resumed.claim() else { return }
                        if delivered, errorBox.error == nil {
                            continuation.resume()
                        } else {
                            continuation.resume(
                                throwing: errorBox.error ?? MCPError.connectionClosed
                            )
                        }
                    }
                }
            } onCancel: {
                Task { [weak self] in
                    await self?.cancelPendingSend(sendID)
                }
            }
        }

        /// Returns the stream of raw JSON-RPC message payloads received from the peer.
        ///
        /// Every call returns the same stream. Iterate it from one task only.
        public func receive() -> AsyncThrowingStream<Data, Swift.Error> {
            messageStream
        }

        // MARK: - Event Processing

        private nonisolated static func classifyIncomingEvent(
            _ event: xpc_object_t,
            maximumMessageLength: Int
        ) -> IncomingEvent {
            if xpc_get_type(event) == XPC_TYPE_ERROR {
                switch classifyXPCError(event) {
                case .closed(let description):
                    return .closed(description)
                case .peerRequirementRejected(let description):
                    return .failure(
                        .transportError(
                            XPCTransportError(
                                reason: .peerRequirementRejected,
                                detail: description
                            )
                        )
                    )
                case .connectionFailed(let description):
                    return .failure(
                        .transportError(
                            XPCTransportError(
                                reason: .connectionFailed,
                                detail: description
                            )
                        )
                    )
                }
            }

            do {
                let payload = try WireFormat.decode(
                    event, maximumMessageLength: maximumMessageLength
                )
                return .message(payload)
            } catch {
                switch error {
                case .malformedFrame(let detail):
                    return .failure(
                        .transportError(
                            XPCTransportError(
                                reason: .malformedFrame,
                                detail: detail
                            )
                        )
                    )
                case .unsupportedWireVersion(let observed):
                    return .failure(
                        .transportError(
                            XPCTransportError(
                                reason: .unsupportedWireVersion,
                                wireVersion: observed
                            )
                        )
                    )
                case .messageTooLong(let limit):
                    return .failure(.internalError(Self.messageTooLong(limit: limit)))
                }
            }
        }

        private func handleEvent(_ event: IncomingEvent) {
            guard !isStopping, !isClosed else { return }

            switch event {
            case .message(let data):
                logger.debug("Message received", metadata: ["size": "\(data.count)"])
                messageContinuation.yield(data)

            case .closed(let detail):
                if let detail, !detail.isEmpty {
                    logger.debug(
                        "XPC connection closed by peer",
                        metadata: ["reason": "\(detail)"]
                    )
                } else {
                    logger.debug("XPC connection closed by peer")
                }
                terminateConnection(with: .connectionClosed)

            case .failure(let error):
                logger.error(
                    "XPC transport failed",
                    metadata: ["error": "\(error)"]
                )
                terminateConnection(with: error)
            }
        }

        private func terminateConnection(with error: MCPError) {
            isClosed = true
            isConnected = false
            terminalError = error
            _ = terminalErrorBox.recordFirst(error)

            failPendingSends(with: error)

            connection?.cancel()

            eventContinuation?.finish()
            eventContinuation = nil
            eventLoopTask?.cancel()
            eventLoopTask = nil

            messageContinuation.finish(throwing: error)
        }

        private func failPendingSends(with error: MCPError) {
            guard !pendingSends.isEmpty else { return }
            let entries = Array(pendingSends.values)
            pendingSends.removeAll()
            for entry in entries {
                if entry.resumed.claim() {
                    entry.continuation.resume(throwing: error)
                }
            }
        }

        private func cancelPendingSend(_ sendID: UInt64) {
            guard let entry = pendingSends.removeValue(forKey: sendID) else { return }
            if entry.resumed.claim() {
                entry.continuation.resume(throwing: CancellationError())
            }
        }
    }
#endif
