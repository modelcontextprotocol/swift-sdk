# Native Apple XPC transport (`xpc_connection_t`)

This note records the design of `XPCTransport`, `XPCTransport.Listener`, and `XPCTransportError` (`Sources/MCP/Base/Transports/XPCTransport*.swift`). All symbols are gated behind `#if canImport(XPC)` inside the single `MCP` library product, adding zero external dependencies and compiling cleanly out on Linux and on Apple SDKs that do not ship an `XPC` module.

## Why C `xpc_connection_t` instead of `XPCSession` or `NSXPCConnection`

- **Platform floor**: `Package.swift` targets macOS 15+, Mac Catalyst 18+, iOS 18+, tvOS 18+, watchOS 11+, and visionOS 2+. All six Apple platform SDKs export `XPC` (`#if canImport(XPC)`). Swift's `XPCSession` / `XPCPeerRequirement` overlay requires macOS 26+ for `Sendable` and modern ergonomics, whereas C `libxpc` (`import XPC`) works across the entire platform floor—including the modern `xpc_connection_set_peer_*_requirement` family (`macOS 14.4+ / iOS 17.4+ / tvOS 17.4+ / watchOS 10.4+`) with no `@available` guards needed.
- **No Objective-C protocol boilerplate**: `NSXPCConnection` requires `@objc` protocols, `NSSecureCoding`, and proxy objects that fight MCP's message-oriented JSON-RPC wire format.
- **Direct zero-framing Mach IPC**: Each JSON-RPC message is already a UTF-8 `Data` payload produced by `MCPJSON`; `xpc_connection_send_message` delivers discrete messages without newline scanning, byte-stream reassembly, or JSON↔XPC tree conversion, and Mach automatically uses out-of-line copy-on-write VM pages for large payloads (such as base64 images or binary resources).

## Wire envelope (`XPCTransport.WireFormat`)

Every message in either direction is a one-way `xpc_dictionary_t` sent via `xpc_connection_send_message`:

| Key | XPC Type | Value |
|---|---|---|
| `"version"` | `XPC_TYPE_UINT64` | Wire envelope version. Current value: `1` (`XPCTransport.wireVersion`). |
| `"payload"` | `XPC_TYPE_DATA` | One complete UTF-8 JSON-RPC message or batch, without framing or trailing newline. |

One-way bidirectional messages naturally carry every MCP interaction pattern—notifications, streaming progress, `subscriptions/listen`, server-initiated requests (`2025-11-25`), batches, multi round-trip requests (`SEP-2322`), and tasks (`SEP-1686` / `SEP-2663`)—without trying to force multi-message exchanges into XPC's single-reply RPC model.

Receive validation checks `xpc_get_type` strictly before reading any field:

1. Non-error events must be `XPC_TYPE_DICTIONARY`; otherwise fail with `XPCTransportError.Reason.malformedFrame` and cancel.
2. `"version"` must exist with type `XPC_TYPE_UINT64` (never relying on `xpc_dictionary_get_uint64`, which returns `0` when a key is missing or has the wrong type) and equal `XPCTransport.wireVersion`; otherwise fail with `.malformedFrame` or `.unsupportedWireVersion` (recording `wireVersion`) and cancel. Unknown top-level keys in version `1` dictionaries are ignored so backward-compatible optional keys can be introduced without bumping the version; versions `!= 1` are reserved for incompatible framing changes.
3. `"payload"` must exist with type `XPC_TYPE_DATA`; otherwise fail with `.malformedFrame` and cancel.
4. `xpc_data_get_length(payload) <= maximumMessageLength` (16 MiB default) is checked **before** allocating or copying bytes into Swift `Data`; oversized frames finish the receive stream with `MCPError.internalError` (matching `StdioTransport` and `NetworkTransport` wording) and cancel.
5. Empty payloads (`length == 0`) avoid dereferencing `NULL` from `xpc_data_get_bytes_ptr`, and encoding delegates directly to `xpc_data_create(buffer.baseAddress, buffer.count)` (whose `bytes` pointer is `_Nullable`).

## Fail-closed interruption semantics

`libxpc` delivers `XPC_ERROR_CONNECTION_INTERRUPTED` when a remote XPC service restarts or exits (leaving the Mach service name rediscoverable on the next send) and `XPC_ERROR_CONNECTION_INVALID` or `XPC_ERROR_TERMINATION_IMMINENT` when the connection is permanently invalid or shutting down.

`XPCTransport` fails closed on all three: it marks the transport closed, fails in-flight `send` continuations with `MCPError.connectionClosed`, cancels the connection, and finishes `receive()` with `MCPError.connectionClosed`. Automatically continuing across `XPC_ERROR_CONNECTION_INTERRUPTED` would silently discard handshake session state (`initialize`, subscriptions, in-flight requests) when a remote XPC service restarts; callers reconnect by creating a new transport and client. There is a narrow race window on named services where a `send` passing the closed/error check right before the interruption handler cancels the connection may still hand its frame to `libxpc` and reach a relaunched service instance; handshake state still cannot diverge because the relaunched instance has no `initialize` state.

`XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT` maps to `MCPError.transportError(XPCTransportError(reason: .peerRequirementRejected, ...))`, and any other `XPC_TYPE_ERROR` dictionary maps to `XPCTransportError(reason: .connectionFailed, ...)`.

## Preventing `libxpc` inactive-connection release aborts

`xpc/connection.h` specifies that releasing the last reference to an inactive `xpc_connection_t` created by `xpc_connection_create*()` is undefined behavior (in practice `libxpc` aborts with `BUG IN CLIENT OF LIBXPC: Release of an inactive connection`).

- Client initializers (`serviceName:`, `machServiceName:`, `endpoint:`) defer `xpc_connection_create*()` until `connect()`. Dropping or disconnecting an unused transport never creates an `xpc_connection_t`.
- Connections that exist before activation (`XPCTransport(connection:)` and `XPCTransport.Listener`) are wrapped in `LiveXPCConnection`, which tracks `.inactive` → `.active` → `.cancelled` behind `Synchronization.Mutex`. On `cancel()` or `deinit` while `.inactive`, `LiveXPCConnection` installs a no-op event handler, calls `xpc_connection_cancel`, and then calls `xpc_connection_activate` so `libxpc` unwinds cleanly without delivering traffic or aborting.

## Concurrency, backpressure, and per-connection topology

- **FIFO event delivery**: Each connection uses a dedicated serial `DispatchQueue`. Its event handler classifies/decodes incoming `xpc_object_t` events synchronously on that queue into a `Sendable` `IncomingEvent` enum and yields into an `AsyncStream`, consumed by one `Task` calling `await self.handleEvent(event)` without spawning per-message unstructured tasks.
- **Backpressure**: `send(_:options:)` enqueues via `xpc_connection_send_message` and awaits `xpc_connection_send_barrier` through `withCheckedThrowingContinuation` guarded by `XPCResumeOnce`. Active continuations are tracked on the actor so `disconnect()` or peer invalidation promptly resumes them with `MCPError.connectionClosed`. Task cancellation before enqueueing prevents transmission; cancellation during the barrier wait throws `CancellationError` promptly even though the frame has already been passed to `xpc_connection_send_message` and may still be delivered.
- **Per-connection `Server` topology**: `XPCTransport.Listener` configures `peerRequirement` on the listener connection itself (where `libxpc` drops unauthorized peers silently before any accepted connection is delivered), yields one unactivated `XPCTransport` per accepted client peer without redundantly re-applying `peerRequirement` on the accepted peer, and bounds buffered unaccepted peers to `maximumPendingPeers` (64 by default), cancelling excess incoming connections immediately. Applications start one `Server` per accepted transport, matching `StdioTransport` and `StatefulHTTPServerTransport`. For bundled macOS `.xpc` services, `XPCTransport.Listener.runService` must be called from synchronous top-level code (not an `async` `main`); it validates `peerRequirement` against `libxpc` up front, bridges `xpc_main`'s `@convention(c)` callback into Swift Concurrency using a `Mutex`-guarded process-wide configuration, applies `peerRequirement` to each accepted peer (since `xpc_main` exposes no listener connection handle), caps concurrent peer handlers at `maximumConcurrentPeers` (64 by default, cancelling excess peers before allocating a queue or XPC transaction), and on macOS holds an XPC transaction (`xpc_transaction_begin()` / `xpc_transaction_end()`, unavailable on Mac Catalyst) across each active peer handler (so handlers must await `server.waitUntilFinished()` rather than returning after `server.start(transport:)`).
- **Peer authentication & identity**: `XPCTransport.PeerRequirement` (an open struct) configures `libxpc`-enforced code-signing or entitlement checks evaluated in user space against the peer's immutable, kernel-supplied Mach audit token before activation, and is required explicitly on both `XPCTransport(machServiceName:peerRequirement:)` and `XPCTransport.Listener(machServiceName:peerRequirement:)`. `XPCTransport.peerIdentity` surfaces kernel-supplied credentials (`euid`, `egid`, and optional `processIdentifier`/`auditSessionIdentifier` populated on macOS and `nil` elsewhere) for `Server.AdmissionCheck` and `PrincipalResolver`.
