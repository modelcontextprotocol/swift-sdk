# Server request admission

Issue [#319](https://github.com/modelcontextprotocol/swift-sdk/issues/319) adds opt-in
resource management in `Server`, independently of the transport. It builds on the
[value-queue prototype](https://github.com/RouteObjects/swift-sdk/tree/routeobjects/pilot)
from Craig Munro / RouteObjects, adapted to the current connection-generation and
request-lifetime architecture. No new wire error code or retry contract is introduced.

## Configuration

`maximumConcurrentRequests: Int? = nil` preserves unlimited default admission. A non-nil
value clamps to at least one; JSON rejects values below one. `maximumQueuedRequests: Int = 0`
clamps to zero or above; JSON rejects negative values. Missing saved keys use their defaults.
Both fields have `Server.Configuration.Option` equivalents. Configuration is immutable for
a `Server` instance.

## Ownership and execution

The receive loop reserves the request ID and execution capacity synchronously, before any
HTTP context lookup. A bounded FIFO holds compact raw frames or already-decoded values without
allocating tasks.
Only admitted work creates a dispatch task and the existing cancellable handler task.
Cancelled running work retains its execution token until the real handler exits, even when
ID correlation is released for cancellation. Tokens and connection generations prevent an
old completion from freeing a replacement request's slot.

A configured limit applies globally to ordinary requests and batch items. Completed batch
items accumulate their replies without occupying execution slots. The final item retains
its slot while delivering the aggregate, so stalled output cannot grow unlimited completed
batches. If cancellation finishes a batch whose other replies are ready, final delivery
reuses the freed queue position. Batch ID ownership is released before delivery begins, while
execution capacity remains held through delivery.
Batch item and response-byte budgets remain deferred; these controls do not bound arbitrary
application allocations, transport receive buffers, or notifications. Non-cooperative handlers
can outlive a stopped connection; the next connection starts fresh accounting.

## Control traffic and streams

Overload uses `MCPError.internalError("Server overloaded")`, the standard -32603 code on both
supported protocol eras. Refusals use the existing `ErrorReplyQueue`, including its 1,024-item and
4-MiB bounds and warning/drop behavior when full. Refusal IDs are released before delivery begins,
allowing immediate reuse after the peer receives a reply. Standalone ping requests and ping-only
batches have a separate four-slot pool while admission is enabled, including response delivery.
Mixed application/ping batches use application capacity. Admitted pings retain normal protocol
classification, admission checks, and custom handlers. Invalid stateless ping remains -32601.
Receiving responses and cancellation never waits for an application or ping slot.

`subscriptions/listen` occupies an application slot during setup, then releases it once the
listener is registered. Its long-lived task and ID remain governed by subscription limits.

On normal input EOF the server discards the FIFO and cancels unfinished handlers. A peer
may still be reading output. Admitted replies already in `Transport.send`, including batch
replies, share the error queue's bounded drain interval. The server tracks these sends by
execution token because the peer may have reused the request ID. Expiry requests cancellation
without waiting again. Explicit stop and fatal receive errors cancel these sends immediately.
Open listeners retain their separate teardown path.

A new connection starts with fresh accounting. A late completion cannot release a new slot.
Cancellation remains cooperative and does not impose a process shutdown deadline.
