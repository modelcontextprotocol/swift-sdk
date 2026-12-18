#if canImport(XPC)
    import Darwin
    import Dispatch
    import Foundation
    import Synchronization
    import XPC

    // MARK: - XPCTransportError

    /// An error reported by ``XPCTransport`` or ``XPCTransport/Listener``.
    ///
    /// Transports throw this error wrapped in ``MCPError/transportError(_:)``:
    ///
    /// ```swift
    /// do {
    ///     try await client.connect(transport: transport)
    /// } catch XPCTransportError.Reason.peerRequirementRejected {
    ///     // The remote process did not satisfy the configured PeerRequirement.
    /// }
    /// ```
    public struct XPCTransportError: LocalizedError, CustomStringConvertible, Hashable, Sendable {
        /// Why the XPC transport operation failed.
        ///
        /// Open to new reasons in minor releases; a `switch` needs a `default`.
        public struct Reason: RawRepresentable, Hashable, Sendable, CustomStringConvertible,
            ExpressibleByStringLiteral
        {
            /// The reason's string identifier.
            public let rawValue: String

            /// Creates a reason from its string identifier.
            ///
            /// - Parameter rawValue: The reason's string identifier.
            public init(rawValue: String) {
                self.rawValue = rawValue
            }

            /// Creates a reason from a string literal.
            ///
            /// - Parameter value: The reason's string identifier.
            public init(stringLiteral value: String) {
                self.rawValue = value
            }

            public var description: String { rawValue }

            /// Returns whether `error` is an ``XPCTransportError``—directly or wrapped in
            /// ``MCPError/transportError(_:)``—whose ``XPCTransportError/reason`` equals `reason`.
            ///
            /// - Parameters:
            ///   - reason: The reason to match.
            ///   - error: The error to check.
            /// - Returns: `true` if `error` (or its wrapped transport error) is an
            ///   ``XPCTransportError`` with `reason`; otherwise, `false`.
            public static func ~= (reason: Self, error: any Swift.Error) -> Bool {
                if let xpcError = error as? XPCTransportError {
                    return xpcError.reason == reason
                }
                if case .transportError(let underlying as XPCTransportError) = error as? MCPError {
                    return underlying.reason == reason
                }
                return false
            }

            /// Configuring a ``XPCTransport/PeerRequirement`` failed (`libxpc` returned a non-zero
            /// status or lightweight code requirement conversion failed).
            public static let invalidPeerRequirement: Reason = "invalidPeerRequirement"

            /// The peer failed the configured ``XPCTransport/PeerRequirement``
            /// (`XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT`).
            public static let peerRequirementRejected: Reason = "peerRequirementRejected"

            /// The peer sent an XPC wire envelope whose `"version"` does not match
            /// ``XPCTransport/wireVersion``.
            public static let unsupportedWireVersion: Reason = "unsupportedWireVersion"

            /// The peer sent an XPC event that is not a well-formed versioned envelope dictionary.
            public static let malformedFrame: Reason = "malformedFrame"

            /// The underlying `xpc_connection_t` delivered an unexpected XPC error dictionary.
            public static let connectionFailed: Reason = "connectionFailed"
        }

        /// The category of failure.
        public let reason: Reason

        /// Additional diagnostic context, when available.
        public let detail: String?

        /// The POSIX `errno` status returned by `libxpc`, when applicable.
        public let status: Int32?

        /// The wire envelope version sent by the peer when ``reason`` is
        /// ``Reason/unsupportedWireVersion``.
        public let wireVersion: UInt64?

        /// Creates an XPC transport error.
        ///
        /// - Parameters:
        ///   - reason: See ``reason``.
        ///   - detail: See ``detail``.
        ///   - status: See ``status``.
        ///   - wireVersion: See ``wireVersion``.
        public init(
            reason: Reason,
            detail: String? = nil,
            status: Int32? = nil,
            wireVersion: UInt64? = nil
        ) {
            self.reason = reason
            self.detail = detail
            self.status = status
            self.wireVersion = wireVersion
        }

        public var description: String {
            var parts: [String] = []
            switch reason {
            case .invalidPeerRequirement:
                parts.append("Invalid XPC peer requirement")
            case .peerRequirementRejected:
                parts.append("XPC peer failed code-signing requirement")
            case .unsupportedWireVersion:
                if let wireVersion {
                    parts.append(
                        "Unsupported XPC wire version \(wireVersion) (expected \(XPCTransport.wireVersion))"
                    )
                } else {
                    parts.append(
                        "Unsupported XPC wire version (expected \(XPCTransport.wireVersion))"
                    )
                }
            case .malformedFrame:
                parts.append("Malformed XPC message frame")
            case .connectionFailed:
                parts.append("XPC connection failed")
            default:
                parts.append("XPC transport error (\(reason.rawValue))")
            }
            if let detail, !detail.isEmpty {
                parts.append(detail)
            }
            if let status {
                parts.append("errno=\(status)")
            }
            return parts.joined(separator: ": ")
        }

        public var errorDescription: String? { description }
    }

    // MARK: - Supporting Value Types

    extension XPCTransport {
        /// A `Sendable` wrapper around an `xpc_endpoint_t` handle.
        ///
        /// Pass an endpoint from ``XPCTransport/Listener/endpoint``—or one brokered over another
        /// XPC message—to ``XPCTransport/init(endpoint:peerRequirement:maximumMessageLength:logger:)``
        /// to open a peer connection to that listener.
        ///
        /// `@unchecked Sendable` is sound because `xpc_endpoint_t` is an immutable, thread-safe
        /// Mach send-right handle managed by `libxpc`.
        public struct Endpoint: @unchecked Sendable {
            /// The underlying `xpc_endpoint_t` handle, suitable for embedding in other XPC
            /// messages when brokering endpoints across processes.
            public let rawValue: xpc_endpoint_t

            /// Creates an endpoint handle from a raw `xpc_endpoint_t`.
            ///
            /// Returns `nil` if `endpoint` does not have runtime XPC type `XPC_TYPE_ENDPOINT`—for
            /// example when validating a value extracted from a brokered XPC dictionary.
            ///
            /// - Parameter endpoint: The `xpc_endpoint_t` handle to wrap.
            public init?(_ endpoint: xpc_endpoint_t) {
                guard xpc_get_type(endpoint) == XPC_TYPE_ENDPOINT else {
                    return nil
                }
                self.rawValue = endpoint
            }
        }

        /// Kernel-verified identity of the remote XPC peer.
        ///
        /// Inspect ``XPCTransport/peerIdentity`` to enforce caller policy in
        /// ``Server/AdmissionCheck`` or bind per-caller state via ``PrincipalResolver``.
        ///
        /// On macOS, ``processIdentifier`` and ``auditSessionIdentifier`` come from
        /// `xpc_connection_get_pid` and `xpc_connection_get_asid`. On iOS, iPadOS, and Mac Catalyst
        /// (and any other non-macOS platform where `XPC` can be imported)—where those C functions
        /// are unavailable—both fields are `nil` while ``effectiveUserIdentifier`` and
        /// ``effectiveGroupIdentifier`` are populated from `xpc_connection_get_euid` and
        /// `xpc_connection_get_egid`.
        ///
        /// - Important: Process identifiers are recycled by Darwin after a process exits. Use
        ///   ``processIdentifier`` for logging and diagnostics only—never for code-signing,
        ///   binary-path, or privilege checks (use ``XPCTransport/PeerRequirement``, which
        ///   evaluates the immutable Mach `audit_token_t` in the kernel).
        public struct PeerIdentity: Hashable, Sendable {
            /// The peer's process identifier (`pid_t`), or `nil` on platforms where
            /// `xpc_connection_get_pid` is unavailable.
            public let processIdentifier: pid_t?

            /// The peer's effective user identifier (`uid_t`).
            public let effectiveUserIdentifier: uid_t

            /// The peer's effective group identifier (`gid_t`).
            public let effectiveGroupIdentifier: gid_t

            /// The peer's audit session identifier (`au_asid_t`), or `nil` on platforms where
            /// `xpc_connection_get_asid` is unavailable.
            public let auditSessionIdentifier: au_asid_t?

            /// Creates a peer identity snapshot with effective user and group identifiers only
            /// (leaving ``processIdentifier`` and ``auditSessionIdentifier`` `nil`, matching
            /// non-macOS Apple platforms).
            ///
            /// - Parameters:
            ///   - effectiveUserIdentifier: See ``effectiveUserIdentifier``.
            ///   - effectiveGroupIdentifier: See ``effectiveGroupIdentifier``.
            public init(
                effectiveUserIdentifier: uid_t,
                effectiveGroupIdentifier: gid_t
            ) {
                self.effectiveUserIdentifier = effectiveUserIdentifier
                self.effectiveGroupIdentifier = effectiveGroupIdentifier
                self.processIdentifier = nil
                self.auditSessionIdentifier = nil
            }

            /// Creates a peer identity snapshot including process and audit-session identifiers
            /// (matching macOS).
            ///
            /// - Parameters:
            ///   - effectiveUserIdentifier: See ``effectiveUserIdentifier``.
            ///   - effectiveGroupIdentifier: See ``effectiveGroupIdentifier``.
            ///   - processIdentifier: See ``processIdentifier``.
            ///   - auditSessionIdentifier: See ``auditSessionIdentifier``.
            public init(
                effectiveUserIdentifier: uid_t,
                effectiveGroupIdentifier: gid_t,
                processIdentifier: pid_t,
                auditSessionIdentifier: au_asid_t
            ) {
                self.effectiveUserIdentifier = effectiveUserIdentifier
                self.effectiveGroupIdentifier = effectiveGroupIdentifier
                self.processIdentifier = processIdentifier
                self.auditSessionIdentifier = auditSessionIdentifier
            }
        }

        /// A kernel-enforced code-signing or entitlement requirement applied to an XPC peer before
        /// messages are accepted.
        ///
        /// On ``XPCTransport/Listener``, `libxpc` verifies incoming peers during connection
        /// check-in and drops unauthorized connections before any message reaches ``Server``. On
        /// outbound client ``XPCTransport`` connections, `libxpc` verifies the remote server's
        /// audit token upon receiving a message back—so clients should avoid placing secrets in
        /// their first outgoing message before receiving a verified reply.
        ///
        /// Bundled `.xpc` services (`Contents/XPCServices/`) are scoped by `launchd` to their host
        /// application's bootstrap namespace, and App Sandbox restricts lookups of App Group–prefixed
        /// Mach service names (`<app-group-id>.<service>`) to members of that group. Combine OS
        /// scoping with a `PeerRequirement`—such as ``sameTeam(signingIdentifier:)``,
        /// ``hasEntitlement(_:)``, or ``lightweightCodeRequirement(_:)`` (including array
        /// entitlements like `com.apple.security.application-groups`)—to enforce kernel-verified
        /// caller authorization.
        ///
        /// - Note: iOS Simulator runtimes lack the embedded AMFI/LWCR subsystem and may return
        ///   `ENOTSUP` (`invalidPeerRequirement`) when configuring a `PeerRequirement`; real Apple
        ///   devices and macOS enforce requirements in the kernel.
        ///
        /// Open type: new static factories can appear in minor releases without breaking source
        /// compatibility.
        public struct PeerRequirement: Hashable, Sendable {
            enum Storage: Hashable, Sendable {
                case sameTeam(signingIdentifier: String?)
                case platformCode(signingIdentifier: String?)
                case hasEntitlement(String)
                case entitlementBool(name: String, value: Bool)
                case entitlementString(name: String, value: String)
                case entitlementInt64(name: String, value: Int64)
                case lightweightCodeRequirement([String: Value])
                #if os(macOS) || targetEnvironment(macCatalyst)
                    case codeSigningRequirement(String)
                #endif
            }

            let storage: Storage

            private init(_ storage: Storage) {
                self.storage = storage
            }

            /// Requires the peer to be signed by the same Apple development team as the current
            /// process, optionally matching a specific signing identifier.
            ///
            /// Backed by `xpc_connection_set_peer_team_identity_requirement`.
            ///
            /// - Parameter signingIdentifier: An optional code-signing identifier the peer must
            ///   match, or `nil` to accept any signing identifier from the same team.
            /// - Returns: A peer requirement enforcing same-team code signing.
            public static func sameTeam(signingIdentifier: String? = nil) -> Self {
                Self(.sameTeam(signingIdentifier: signingIdentifier))
            }

            /// Requires the peer to be Apple-signed platform code, optionally matching a specific
            /// signing identifier.
            ///
            /// Backed by `xpc_connection_set_peer_platform_identity_requirement`.
            ///
            /// - Parameter signingIdentifier: An optional code-signing identifier the peer must
            ///   match, or `nil` to accept any Apple-signed platform binary.
            /// - Returns: A peer requirement enforcing Apple platform code signing.
            public static func platformCode(signingIdentifier: String? = nil) -> Self {
                Self(.platformCode(signingIdentifier: signingIdentifier))
            }

            /// Requires the peer to possess the named entitlement, regardless of value.
            ///
            /// Backed by `xpc_connection_set_peer_entitlement_exists_requirement`.
            ///
            /// - Parameter name: The entitlement key the peer must hold.
            /// - Returns: A peer requirement checking entitlement presence.
            public static func hasEntitlement(_ name: String) -> Self {
                Self(.hasEntitlement(name))
            }

            /// Requires the peer to hold the named entitlement with a matching Boolean value.
            ///
            /// Backed by `xpc_connection_set_peer_entitlement_matches_value_requirement`.
            ///
            /// - Parameters:
            ///   - name: The entitlement key to inspect.
            ///   - value: The Boolean value the entitlement must equal.
            /// - Returns: A peer requirement matching a Boolean entitlement value.
            public static func entitlement(_ name: String, matches value: Bool) -> Self {
                Self(.entitlementBool(name: name, value: value))
            }

            /// Requires the peer to hold the named entitlement with a matching string value.
            ///
            /// Backed by `xpc_connection_set_peer_entitlement_matches_value_requirement`.
            ///
            /// - Parameters:
            ///   - name: The entitlement key to inspect.
            ///   - value: The string value the entitlement must equal.
            /// - Returns: A peer requirement matching a string entitlement value.
            public static func entitlement(_ name: String, matches value: String) -> Self {
                Self(.entitlementString(name: name, value: value))
            }

            /// Requires the peer to hold the named entitlement with a matching 64-bit integer value.
            ///
            /// Backed by `xpc_connection_set_peer_entitlement_matches_value_requirement`.
            ///
            /// - Parameters:
            ///   - name: The entitlement key to inspect.
            ///   - value: The 64-bit integer value the entitlement must equal.
            /// - Returns: A peer requirement matching an integer entitlement value.
            public static func entitlement(_ name: String, matches value: Int64) -> Self {
                Self(.entitlementInt64(name: name, value: value))
            }

            /// Requires the peer to satisfy a lightweight code requirement (LWCR) constraint
            /// dictionary.
            ///
            /// Backed by `xpc_connection_set_peer_lightweight_code_requirement`. Only dictionary,
            /// array, string, integer, and Boolean ``Value`` nodes are representable in LWCR
            /// constraints; passing `.null` or `.double` values fails when applied with
            /// ``XPCTransportError/Reason/invalidPeerRequirement``.
            ///
            /// Use LWCR constraints to express compound code-signing rules or match array-valued
            /// entitlements such as App Groups (`com.apple.security.application-groups`), which
            /// scalar `entitlement(_:matches:)` checks do not match:
            ///
            /// ```swift
            /// let requirement = XPCTransport.PeerRequirement.lightweightCodeRequirement([
            ///     "team-identifier": "ABCDE12345",
            ///     "entitlements": [
            ///         "com.apple.security.application-groups": [
            ///             "$in": ["group.com.example.mcp"]
            ///         ]
            ///     ],
            /// ])
            /// ```
            ///
            /// - Parameter constraints: The LWCR constraint dictionary.
            /// - Returns: A peer requirement enforcing the lightweight code requirement.
            public static func lightweightCodeRequirement(_ constraints: [String: Value]) -> Self {
                Self(.lightweightCodeRequirement(constraints))
            }

            #if os(macOS) || targetEnvironment(macCatalyst)
                /// Requires the peer to satisfy a macOS code-signing requirement string.
                ///
                /// Backed by `xpc_connection_set_peer_code_signing_requirement`.
                ///
                /// - Parameter requirement: A code-signing requirement expression such as
                ///   `"anchor apple generic and identifier \"com.example.client\""`.
                /// - Returns: A peer requirement enforcing the code-signing requirement string.
                public static func codeSigningRequirement(_ requirement: String) -> Self {
                    Self(.codeSigningRequirement(requirement))
                }
            #endif
        }
    }

    // MARK: - Internal Wire Format & LWCR Conversion

    extension XPCTransport {
        /// Versioned XPC dictionary wire format carrying raw UTF-8 JSON-RPC payloads.
        enum WireFormat {
            static let versionKey = "version"
            static let payloadKey = "payload"

            enum DecodeError: Swift.Error, Equatable {
                case malformedFrame(String)
                case unsupportedWireVersion(UInt64)
                case messageTooLong(limit: Int)
            }

            static func encode(_ data: Data) -> xpc_object_t {
                let dictionary = xpc_dictionary_create_empty()
                xpc_dictionary_set_uint64(dictionary, versionKey, XPCTransport.wireVersion)
                let xpcData: xpc_object_t
                if data.isEmpty {
                    var zero: UInt8 = 0
                    xpcData = withUnsafeBytes(of: &zero) { buffer in
                        xpc_data_create(buffer.baseAddress!, 0)
                    }
                } else {
                    xpcData = data.withUnsafeBytes { buffer in
                        if let baseAddress = buffer.baseAddress {
                            return xpc_data_create(baseAddress, buffer.count)
                        }
                        var zero: UInt8 = 0
                        return withUnsafeBytes(of: &zero) { empty in
                            xpc_data_create(empty.baseAddress!, 0)
                        }
                    }
                }
                xpc_dictionary_set_value(dictionary, payloadKey, xpcData)
                return dictionary
            }

            static func decode(
                _ object: xpc_object_t,
                maximumMessageLength: Int
            ) throws(DecodeError) -> Data {
                guard xpc_get_type(object) == XPC_TYPE_DICTIONARY else {
                    throw .malformedFrame("Expected XPC dictionary event")
                }
                guard let versionObject = xpc_dictionary_get_value(object, versionKey) else {
                    throw .malformedFrame("Missing required \"version\" key")
                }
                guard xpc_get_type(versionObject) == XPC_TYPE_UINT64 else {
                    throw .malformedFrame("Key \"version\" must have type uint64")
                }
                let version = xpc_uint64_get_value(versionObject)
                guard version == XPCTransport.wireVersion else {
                    throw .unsupportedWireVersion(version)
                }
                guard let payloadObject = xpc_dictionary_get_value(object, payloadKey) else {
                    throw .malformedFrame("Missing required \"payload\" key")
                }
                guard xpc_get_type(payloadObject) == XPC_TYPE_DATA else {
                    throw .malformedFrame("Key \"payload\" must have type data")
                }
                let length = xpc_data_get_length(payloadObject)
                guard length <= maximumMessageLength else {
                    throw .messageTooLong(limit: maximumMessageLength)
                }
                if length == 0 {
                    return Data()
                }
                guard let bytes = xpc_data_get_bytes_ptr(payloadObject) else {
                    throw .malformedFrame("XPC payload data has no backing bytes")
                }
                return Data(bytes: bytes, count: length)
            }
        }

        /// Converts a Swift LWCR constraint dictionary (`[String: Value]`) into an `xpc_dictionary_t`.
        enum LWCRConverter {
            static let maximumDepth = 64

            static func makeDictionary(from constraints: [String: Value]) throws -> xpc_object_t {
                try convertObject(constraints, depth: 0)
            }

            private static func convertObject(
                _ object: [String: Value],
                depth: Int
            ) throws -> xpc_object_t {
                guard depth < maximumDepth else {
                    throw MCPError.transportError(
                        XPCTransportError(
                            reason: .invalidPeerRequirement,
                            detail: "Lightweight code requirement exceeds maximum nesting depth"
                        )
                    )
                }
                let dictionary = xpc_dictionary_create_empty()
                for (key, value) in object {
                    try validateCString(key, context: "LWCR key")
                    let xpcValue = try convertValue(value, depth: depth + 1)
                    xpc_dictionary_set_value(dictionary, key, xpcValue)
                }
                return dictionary
            }

            private static func convertValue(
                _ value: Value,
                depth: Int
            ) throws -> xpc_object_t {
                guard depth <= maximumDepth else {
                    throw MCPError.transportError(
                        XPCTransportError(
                            reason: .invalidPeerRequirement,
                            detail: "Lightweight code requirement exceeds maximum nesting depth"
                        )
                    )
                }
                switch value {
                case .bool(let flag):
                    return xpc_bool_create(flag)
                case .int(let number):
                    return xpc_int64_create(Int64(number))
                case .string(let string):
                    try validateCString(string, context: "LWCR string value")
                    return xpc_string_create(string)
                case .array(let elements):
                    let array = xpc_array_create_empty()
                    for element in elements {
                        xpc_array_append_value(array, try convertValue(element, depth: depth + 1))
                    }
                    return array
                case .object(let dictionary):
                    return try convertObject(dictionary, depth: depth)
                case .null:
                    throw MCPError.transportError(
                        XPCTransportError(
                            reason: .invalidPeerRequirement,
                            detail: "Lightweight code requirement does not support null values"
                        )
                    )
                case .double:
                    throw MCPError.transportError(
                        XPCTransportError(
                            reason: .invalidPeerRequirement,
                            detail: "Lightweight code requirement does not support floating-point values"
                        )
                    )
                }
            }

            static func validateCString(_ string: String, context: String) throws {
                if string.utf8.contains(0) {
                    throw MCPError.transportError(
                        XPCTransportError(
                            reason: .invalidPeerRequirement,
                            detail: "\(context) must not contain embedded NUL bytes"
                        )
                    )
                }
            }
        }
    }

    // MARK: - Internal Connection Seam

    /// The subset of `xpc_connection_t` operations that ``XPCTransport`` and
    /// ``XPCTransport/Listener`` use, so unit tests can substitute a deterministic mock.
    protocol XPCConnectionProtocol: AnyObject, Sendable {
        var peerIdentity: XPCTransport.PeerIdentity? { get }

        func setPeerRequirement(_ requirement: XPCTransport.PeerRequirement) throws
        func setEventHandler(_ handler: @escaping @Sendable (xpc_object_t) -> Void)
        func activate()
        func cancel()
        func send(_ message: xpc_object_t)
        func sendBarrier(_ handler: @escaping @Sendable (_ delivered: Bool) -> Void)
    }

    /// Safely tears down an unactivated `xpc_connection_t` without triggering `libxpc`'s abort on
    /// releasing an inactive connection.
    ///
    /// Installs a no-op event handler, cancels the connection, and activates it so `libxpc` unwinds
    /// cleanly without delivering peer traffic.
    func cancelInactiveXPCConnection(_ connection: xpc_connection_t) {
        xpc_connection_set_event_handler(connection) { _ in }
        xpc_connection_cancel(connection)
        xpc_connection_activate(connection)
    }

    /// Wraps a real `xpc_connection_t` and guards its `libxpc` lifecycle transitions so an
    /// inactive connection is never released without first being cancelled and activated.
    ///
    /// `@unchecked Sendable` is sound because `connection` is an immutable `libxpc` handle,
    /// `queue` is an immutable serial `DispatchQueue`, and every lifecycle transition is
    /// serialized by `state: Mutex<State>`.
    final class LiveXPCConnection: XPCConnectionProtocol, @unchecked Sendable {
        private enum LifecycleState {
            case inactive
            case active
            case cancelled
        }

        private struct State {
            var lifecycle: LifecycleState = .inactive
            /// Whether `libxpc` has populated peer credentials on `connection`. Server-side
            /// accepted connections have credentials from check-in; outbound client connections
            /// acquire them only once the remote peer sends a message.
            var hasPeerCredentials: Bool
        }

        private let connection: xpc_connection_t
        private let queue: DispatchQueue
        private let state: Mutex<State>

        init(
            connection: xpc_connection_t,
            queue: DispatchQueue,
            hasInitialPeerCredentials: Bool = false
        ) {
            self.connection = connection
            self.queue = queue
            self.state = Mutex(State(hasPeerCredentials: hasInitialPeerCredentials))
        }

        deinit {
            cancel()
        }

        var peerIdentity: XPCTransport.PeerIdentity? {
            let snapshot = state.withLock { $0 }
            guard snapshot.lifecycle == .active else { return nil }
            let euid = xpc_connection_get_euid(connection)
            let egid = xpc_connection_get_egid(connection)
            // libxpc clears unpopulated named/Mach tokens to -1 (uid_t.max / gid_t.max).
            guard euid != uid_t.max, egid != gid_t.max else { return nil }
            #if os(macOS)
                let pid = xpc_connection_get_pid(connection)
                guard pid > 0 else { return nil }
                return XPCTransport.PeerIdentity(
                    effectiveUserIdentifier: euid,
                    effectiveGroupIdentifier: egid,
                    processIdentifier: pid,
                    auditSessionIdentifier: xpc_connection_get_asid(connection)
                )
            #else
                // On platforms without xpc_connection_get_pid, outbound connections start with
                // zero-initialized tokens (euid == 0). Wait until credentials are populated.
                guard snapshot.hasPeerCredentials else { return nil }
                return XPCTransport.PeerIdentity(
                    effectiveUserIdentifier: euid,
                    effectiveGroupIdentifier: egid
                )
            #endif
        }

        /// Validates C-string inputs (rejecting embedded NUL bytes) and converts any LWCR
        /// dictionary up front, before calling into `libxpc`.
        @discardableResult
        static func validateAndBuildLWCR(
            for requirement: XPCTransport.PeerRequirement
        ) throws -> xpc_object_t? {
            switch requirement.storage {
            case .sameTeam(let signingIdentifier):
                if let signingIdentifier {
                    try XPCTransport.LWCRConverter.validateCString(
                        signingIdentifier, context: "signingIdentifier"
                    )
                }
                return nil
            case .platformCode(let signingIdentifier):
                if let signingIdentifier {
                    try XPCTransport.LWCRConverter.validateCString(
                        signingIdentifier, context: "signingIdentifier"
                    )
                }
                return nil
            case .hasEntitlement(let name):
                try XPCTransport.LWCRConverter.validateCString(name, context: "entitlement name")
                return nil
            case .entitlementBool(let name, _):
                try XPCTransport.LWCRConverter.validateCString(name, context: "entitlement name")
                return nil
            case .entitlementString(let name, let value):
                try XPCTransport.LWCRConverter.validateCString(name, context: "entitlement name")
                try XPCTransport.LWCRConverter.validateCString(value, context: "entitlement value")
                return nil
            case .entitlementInt64(let name, _):
                try XPCTransport.LWCRConverter.validateCString(name, context: "entitlement name")
                return nil
            case .lightweightCodeRequirement(let constraints):
                return try XPCTransport.LWCRConverter.makeDictionary(from: constraints)
            #if os(macOS) || targetEnvironment(macCatalyst)
                case .codeSigningRequirement(let requirementString):
                    try XPCTransport.LWCRConverter.validateCString(
                        requirementString, context: "codeSigningRequirement"
                    )
                    return nil
            #endif
            }
        }

        /// Validates `requirement` end-to-end against both Swift input checks (C-string NUL bytes,
        /// LWCR dictionary encoding/depth) and `libxpc` itself (code-signing requirement syntax and
        /// LWCR schema) using a throwaway inactive anonymous connection.
        static func validatePeerRequirement(_ requirement: XPCTransport.PeerRequirement) throws {
            let probeQueue = DispatchQueue(label: "mcp.transport.xpc.probe")
            let probeConnection = xpc_connection_create(nil, probeQueue)
            let probe = LiveXPCConnection(
                connection: probeConnection, queue: probeQueue, hasInitialPeerCredentials: false
            )
            defer { probe.cancel() }
            try probe.setPeerRequirement(requirement)
        }

        func setPeerRequirement(_ requirement: XPCTransport.PeerRequirement) throws {
            let lwcrObject = try Self.validateAndBuildLWCR(for: requirement)

            let status: Int32 = try state.withLock { current in
                guard current.lifecycle == .inactive else {
                    throw MCPError.transportError(
                        XPCTransportError(
                            reason: .invalidPeerRequirement,
                            detail: "Peer requirement must be configured before connection activation"
                        )
                    )
                }
                switch requirement.storage {
                case .sameTeam(let signingIdentifier):
                    if let signingIdentifier {
                        return signingIdentifier.withCString {
                            xpc_connection_set_peer_team_identity_requirement(connection, $0)
                        }
                    } else {
                        return xpc_connection_set_peer_team_identity_requirement(connection, nil)
                    }
                case .platformCode(let signingIdentifier):
                    if let signingIdentifier {
                        return signingIdentifier.withCString {
                            xpc_connection_set_peer_platform_identity_requirement(connection, $0)
                        }
                    } else {
                        return xpc_connection_set_peer_platform_identity_requirement(connection, nil)
                    }
                case .hasEntitlement(let name):
                    return name.withCString {
                        xpc_connection_set_peer_entitlement_exists_requirement(connection, $0)
                    }
                case .entitlementBool(let name, let value):
                    let xpcValue = xpc_bool_create(value)
                    return name.withCString {
                        xpc_connection_set_peer_entitlement_matches_value_requirement(
                            connection, $0, xpcValue
                        )
                    }
                case .entitlementString(let name, let value):
                    let xpcValue = xpc_string_create(value)
                    return name.withCString {
                        xpc_connection_set_peer_entitlement_matches_value_requirement(
                            connection, $0, xpcValue
                        )
                    }
                case .entitlementInt64(let name, let value):
                    let xpcValue = xpc_int64_create(value)
                    return name.withCString {
                        xpc_connection_set_peer_entitlement_matches_value_requirement(
                            connection, $0, xpcValue
                        )
                    }
                case .lightweightCodeRequirement:
                    return xpc_connection_set_peer_lightweight_code_requirement(
                        connection, lwcrObject!
                    )
                #if os(macOS) || targetEnvironment(macCatalyst)
                    case .codeSigningRequirement(let requirementString):
                        return requirementString.withCString {
                            xpc_connection_set_peer_code_signing_requirement(connection, $0)
                        }
                #endif
                }
            }

            guard status == 0 else {
                let errorMessage = Self.posixErrorMessage(for: status)
                throw MCPError.transportError(
                    XPCTransportError(
                        reason: .invalidPeerRequirement,
                        detail: errorMessage,
                        status: status
                    )
                )
            }
        }

        func setEventHandler(_ handler: @escaping @Sendable (xpc_object_t) -> Void) {
            state.withLock { current in
                guard current.lifecycle == .inactive else { return }
                xpc_connection_set_event_handler(connection) { [weak self] event in
                    if let self {
                        let type = xpc_get_type(event)
                        if type == XPC_TYPE_DICTIONARY {
                            self.state.withLock { $0.hasPeerCredentials = true }
                        } else if type == XPC_TYPE_ERROR {
                            self.state.withLock { $0.hasPeerCredentials = false }
                        }
                    }
                    handler(event)
                }
            }
        }

        func activate() {
            state.withLock { current in
                guard current.lifecycle == .inactive else { return }
                current.lifecycle = .active
                xpc_connection_activate(connection)
            }
        }

        func cancel() {
            state.withLock { current in
                current.hasPeerCredentials = false
                switch current.lifecycle {
                case .inactive:
                    current.lifecycle = .cancelled
                    cancelInactiveXPCConnection(connection)
                case .active:
                    current.lifecycle = .cancelled
                    xpc_connection_cancel(connection)
                case .cancelled:
                    return
                }
            }
        }

        func send(_ message: xpc_object_t) {
            let canSend = state.withLock { $0.lifecycle == .active }
            guard canSend else { return }
            xpc_connection_send_message(connection, message)
        }

        func sendBarrier(_ handler: @escaping @Sendable (_ delivered: Bool) -> Void) {
            let canSend = state.withLock { $0.lifecycle == .active }
            guard canSend else {
                handler(false)
                return
            }
            xpc_connection_send_barrier(connection) { [weak self] in
                let stillActive = self?.state.withLock { $0.lifecycle == .active } ?? false
                handler(stillActive)
            }
        }

        /// Thread-safe formatting of a POSIX `errno` value via `strerror_r`.
        private static func posixErrorMessage(for status: Int32) -> String? {
            var buffer = [CChar](repeating: 0, count: 256)
            let result = strerror_r(status, &buffer, buffer.count)
            guard result == 0 || result == EINVAL else {
                return nil
            }
            buffer[buffer.count - 1] = 0
            return buffer.withUnsafeBufferPointer { pointer in
                pointer.baseAddress.map { String(cString: $0) }
            }
        }
    }

    // MARK: - Helpers

    /// Classified `XPC_TYPE_ERROR` dictionary shared by ``XPCTransport`` and
    /// ``XPCTransport/Listener``.
    enum XPCErrorClassification: Sendable {
        case closed(description: String?)
        case peerRequirementRejected(description: String?)
        case connectionFailed(description: String?)
    }

    /// Classifies an `XPC_TYPE_ERROR` event dictionary.
    func classifyXPCError(_ event: xpc_object_t) -> XPCErrorClassification {
        let description = xpcErrorDescription(event)
        if xpc_equal(event, XPC_ERROR_CONNECTION_INTERRUPTED)
            || xpc_equal(event, XPC_ERROR_CONNECTION_INVALID)
            || xpc_equal(event, XPC_ERROR_TERMINATION_IMMINENT)
        {
            return .closed(description: description)
        }
        if xpc_equal(event, XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT) {
            return .peerRequirementRejected(description: description)
        }
        return .connectionFailed(description: description)
    }

    /// Extracts the human-readable description from an `XPC_TYPE_ERROR` dictionary, if present.
    func xpcErrorDescription(_ event: xpc_object_t) -> String? {
        guard let cString = xpc_dictionary_get_string(event, XPC_ERROR_KEY_DESCRIPTION) else {
            return nil
        }
        return String(cString: cString)
    }

    /// Resumes a continuation at most once, from any thread.
    final class XPCResumeOnce: Sendable {
        private let resumed = Mutex(false)

        func claim() -> Bool {
            resumed.withLock { resumed in
                defer { resumed = true }
                return !resumed
            }
        }
    }

    /// Synchronization box holding the first terminal `MCPError` observed on an XPC connection's
    /// serial dispatch queue, so synchronous barrier unwinding preserves the exact error (such as
    /// `peerRequirementRejected`) even before the actor event loop drains.
    final class XPCTerminalErrorBox: Sendable {
        private let storage = Mutex<MCPError?>(nil)

        /// Records `error` if no terminal error has been recorded yet. Returns `true` for the
        /// first terminal event and `false` for subsequent trailing events.
        func recordFirst(_ error: MCPError) -> Bool {
            storage.withLock { current in
                guard current == nil else { return false }
                current = error
                return true
            }
        }

        var error: MCPError? {
            storage.withLock { $0 }
        }
    }
#endif
