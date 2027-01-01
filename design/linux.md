# Linux status

The SDK behaves the same on Linux and macOS: every CI job passes on both, against one set of
conformance baselines and one `interop/RESULTS.md`. Measured with `scripts/ci-linux.sh --strict
all` on 2026-10-24 (Swift 6.1.3, conformance `0.2.0-alpha.11`, Go SDK v1.8.0, Python SDK
v2.3.0). Re-checked on 2026-10-27 with conformance `0.2.0-alpha.12` on ubi9 arm64 and macOS:
every job passes, with the same baselines and tier scores.

| Job | ubi9 arm64 | ubi9 amd64 (emulated) | `swift:6.1-noble` arm64 | macOS |
|---|---|---|---|---|
| `build-test` | 949 tests | 949 tests | 949 tests | 965 tests |
| `docs` (DocC, `weave --check`) | pass | pass | pass | pass |
| every conformance leg, both modes | pass | pass | pass | pass |
| tier 2025-11-25 (client / server) | 18/18, 30/30 | 18/18, 30/30 | 18/18, 30/30 | 18/18, 30/30 |
| tier 2026-07-28 (client / server) | 32/32, 37/37 | 32/32, 37/37 | 32/32, 37/37 | 32/32, 37/37 |
| `interop --check` | matches | matches | matches | matches |

ubi9 is Red Hat UBI 9 with Swift 6.1 (`swift:6.1-rhel-ubi9`, libcurl 7.76);
noble is Ubuntu 24.04 (libcurl 8.5). The 16 tests that run only on macOS are the
`NetworkTransport` tests.

## How the HTTP client reads responses

`HTTPClientTransport` has one code path for both platforms. It reads every response body as it
arrives (`ResponseBody`) and parses `text/event-stream` with its own `ServerSentEventParser`:

- Apple platforms: `URLSession.bytes(for:)`.
- swift-corelibs-foundation has no `bytes(for:)` and no per-task delegates. The transport keeps
  a second session (`StreamingSession`) with the same configuration, less its `urlCache`, and a
  `StreamingSessionDelegate`, which hands each data task's response to the caller waiting for it
  and its chunks to that task's body. A second response for one task fails it rather than join
  the two bodies. The body is an `AsyncThrowingStream`, whose iterator returns `nil` when the
  reading task is cancelled; the body throws `CancellationError` then, where `AsyncBytes` throws
  an error of its own, so a cut JSON body is not delivered as a message. `ServerCard.fetch`
  streams through the same session, so on Linux it does not read
  `session.configuration.urlCache`.

A session traps (corelibs) or raises (Apple platforms) when a task is created after it was
invalidated. `disconnect()` invalidates both sessions through `StreamingSession.Lifetime`: a task
being created holds the invalidation until it exists, later ones throw, and so does `connect()`:
a transport serves one connection. On Apple platforms the task exists only once `bytes(for:)`
returns, so `disconnect()` cancels every POST in flight, a notification's too. The parser
discards an event the body ends before its blank line (a server or proxy that cuts the stream),
so its `id` never becomes the `Last-Event-ID`; a line, or the data of one event, over `maximumMessageLength` (16 MiB by default)
fails the request without a resumption, and makes the GET stream reconnect without
`Last-Event-ID`.

Until this change the Linux path used `data(for:)`: it read a response only once the server
ended it, passed an SSE body to the client as one message (which the client dropped), and never
opened the GET stream. That failed 6 client scenarios at 2025-11-25 (`tools_call`,
`elicitation-sep1034-client-defaults`, `sse-retry`, `auth/scope-step-up`,
`auth/scope-retry-limit`, `json-schema-2020-12-preservation`) and the Swift client's HTTP
interop rows, and on noble it hung the 2026-07-28 client in `json-schema-ref-no-deref`. All of
these pass now.

## swift-corelibs-foundation behavior the SDK depends on

Checked on ubi9 and noble:

- `URLRequest.timeoutInterval` is an idle timeout, as on Apple platforms: a stream that keeps
  sending is not cut, and one silent for longer fails with `NSURLErrorTimedOut`. The request's
  value wins over `timeoutIntervalForRequest`, as on Apple platforms. The `listenIdleTimeout`
  floor (one hour) applied to `subscriptions/listen` POSTs and SSE GET streams therefore works on
  both.
- `URLSessionConfiguration.httpAdditionalHeaders` are added while the request is sent, after a
  `URLProtocol` sees it. The SDK copies them into each request it sends on Linux
  (`URLRequest.addingAdditionalHeaders(of:)`, for the transport's requests and the OAuth
  requests), so a `URLProtocol` sees the same headers as on Apple platforms.
- A `URLProtocol` that calls its client after the task was cancelled traps
  (`TaskRegistry.swift: Trying to access a behaviour for a task that in not in the registry`),
  and so can one that calls it from a thread other than the task's work queue: every client
  method reads the session's task registry, which the work queue changes without a lock. The
  test mocks make each call through `URLProtocolStop.ifLoading(_:_:)`, which runs it on the
  task's work queue (found with `Mirror`, as it is internal), where corelibs makes its own
  protocols' calls and runs `stopLoading()`, unless `stop()` has been called. A recursive lock
  is held across the check and the call, and `stop()`, called from `stopLoading()`, waits for it
  at most a second.
- With a `URLCache`, corelibs looks each request up in it before the request starts, and a task
  cancelled during that lookup can be failed after it has left the session's registry, with the
  same trap. `HTTPClientTransport` holds a `StreamingSession` directly, while `ServerCard.fetch`
  and the OAuth fetches (`URLSession.oauthData` / `oauthResponse` and
  `AuthorizationCodeFlow.perform`) use `StreamingSession` via `URLSession.withStreamedResponse`;
  all copy the caller's configuration without its `urlCache`.
- Cancelling a task that has just finished can complete it a second time in corelibs;
  `ResponseBody.Completion` ensures `task.cancel()` is claimed at most once before completion, and
  `StreamingSessionDelegate.awaitingRegistration` / `completedEarly` track early failures cleanly.
- `URLSessionDataTask.suspend()` / `resume()` does not pause TCP flow control via `curl_easy_pause`
  in corelibs (verified on both `swift:6.2-rhel-ubi9` / libcurl 7.76 and `swift:6.2-noble` /
  libcurl 8.5): `suspend()` tears down the active libcurl transfer (`ECONNRESET`) and `resume()`
  re-sends the entire HTTP request (including non-idempotent POSTs) from byte 0 on a new connection,
  concatenating the second response body onto the first. Linux therefore does not use
  `BackpressureState` (`ResponseBody.Owner` uses `ResponseBody.Completion` via
  `StreamingSessionDelegate` rather than `DarwinStreamingTaskDelegate`) and enforces bounds via
  `StreamingSessionDelegate`'s `maximumBytes` / `maximumBytesForResponse` caps (including MCP POST
  JSON, peer-error, and headers-only responses), immediate `cancel()` in
  `ResponseBody.collect(limit:)`, and immediate task cancellation in `ChunkedServerSentEvents` when
  an SSE line or event exceeds its limit.

## Differences by design

- `NetworkTransport` uses Network.framework and exists on Apple platforms only.
- `StdioTransport` takes `FileDescriptor` from `System` on Apple platforms and from
  `SystemPackage` elsewhere.
- On Linux, `ServerCard.fetch(from:session:)` and the OAuth requests are never answered from the
  session's `URLCache` (see above). `fetch(from:ifNoneMatch:session:)` revalidates a card the
  caller kept, on both platforms.
- On glibc Linux, `FoundationNetworking` dynamically links `libcurl.so.4` even under
  `--static-swift-stdlib`. The `HTTPClient` package trait (enabled by default) gates all
  `FoundationNetworking` / `URLSession`-backed APIs (`HTTPClientTransport`, OAuth client flows, and
  `ServerCard.fetch`), so server-only or stdio-only packages can pass `traits: []` to build without
  a `libcurl` runtime dependency. The Static Linux SDK (musl) links `libcurl` statically, so it
  works without a system `libcurl` even with `HTTPClient` enabled.

## Reproduce

```sh
scripts/ci-linux.sh --strict all                                  # RHEL UBI 9, this Mac's architecture
scripts/ci-linux.sh --image swift:6.1-noble --strict all          # Ubuntu 24.04
scripts/ci-linux.sh --platform linux/amd64 --job-timeout 90 --strict all   # x86_64, emulated
```
