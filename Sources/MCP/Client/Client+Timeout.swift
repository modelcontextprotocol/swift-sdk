import Foundation
import Synchronization

/// Thread-safe box tracking whether a timeout watchdog fired for a request.
internal final class TimeoutState: Sendable {
    private let storage = Mutex<Duration?>(nil)

    func record(_ duration: Duration) {
        storage.withLock { $0 = duration }
    }

    var timedOutDuration: Duration? {
        storage.withLock { $0 }
    }
}

/// Thread-safe monotonic attempt counter for retry loops.
internal final class AttemptCounter: Sendable {
    private let count = Mutex(0)

    func next() -> Int {
        count.withLock { value in
            value += 1
            return value
        }
    }
}

/// Internal clock and sleep seam so timeout and retry tests run deterministically
/// without wall-clock sleeps.
internal struct AsyncSleeper: Sendable {
    let now: @Sendable () -> ContinuousClock.Instant
    let sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void
    let sleepFor: @Sendable (Duration) async throws -> Void
    let wallClock: @Sendable () -> Date
    let randomUnit: @Sendable () -> Double

    /// Safe upper bound for sleep durations and `ContinuousClock.Instant` arithmetic
    /// (~31.7 million years), well below `Int64.max` seconds so adding to non-zero
    /// monotonic uptime cannot overflow and trap with `SIGTRAP`.
    static let maxSleepSeconds: Int64 = 1_000_000_000_000_000
    static let maxSleepDuration: Duration = .seconds(maxSleepSeconds)

    /// Clamps `duration` to `[.zero, maxSleepDuration]`.
    static func clamp(_ duration: Duration) -> Duration {
        min(max(duration, .zero), maxSleepDuration)
    }

    /// Saturating addition of two non-negative durations capped at `maxSleepDuration`,
    /// preventing `Int128` overflow when a custom transport returns extreme durations.
    static func clampedAdd(_ lhs: Duration, _ rhs: Duration) -> Duration {
        clamp(clamp(lhs) + clamp(rhs))
    }

    /// Advances `instant` by `duration`, clamping `duration` to
    /// `[.zero, maxSleepDuration]` so extreme sentinel values (such as
    /// `.seconds(.max)`) cannot overflow `ContinuousClock.Instant` arithmetic.
    static func advance(
        _ instant: ContinuousClock.Instant,
        by duration: Duration
    ) -> ContinuousClock.Instant {
        instant + clamp(duration)
    }

    static let live = AsyncSleeper(
        now: { ContinuousClock.now },
        sleepUntil: { deadline in
            let capped = min(deadline, ContinuousClock.now + maxSleepDuration)
            try await Task.sleep(until: capped, clock: .continuous)
        },
        sleepFor: { duration in
            let capped = min(max(duration, .zero), maxSleepDuration)
            try await Task.sleep(for: capped)
        },
        wallClock: { Date() },
        randomUnit: { Double.random(in: 0.0...1.0) }
    )
}

extension Client {
    private enum TimeoutRaceOutcome<T: Sendable>: Sendable {
        case completed(T)
        case timedOut
    }

    /// Runs `operation` with a structured timeout.
    ///
    /// If `operation` does not finish within `timeout`, its child task is
    /// cancelled and ``RequestTimeoutError`` is thrown. If the calling task is
    /// cancelled first, `operation` is cancelled and `CancellationError` is
    /// thrown instead of ``RequestTimeoutError``.
    ///
    /// - Parameters:
    ///   - timeout: The maximum duration to wait for `operation` to complete.
    ///     Negative values are clamped to `.zero`.
    ///   - operation: The asynchronous work to execute.
    /// - Returns: The result produced by `operation`.
    /// - Throws: ``RequestTimeoutError`` if `timeout` expires,
    ///   `CancellationError` if the calling task is cancelled, or any error
    ///   thrown by `operation`.
    public static func withTimeout<Result: Sendable>(
        _ timeout: Duration,
        operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        try await withTimeout(timeout, method: "operation", sleeper: .live, operation: operation)
    }

    /// Testable overload of ``withTimeout(_:operation:)`` accepting an injected
    /// ``AsyncSleeper``.
    static func withTimeout<Result: Sendable>(
        _ timeout: Duration,
        method: String = "operation",
        sleeper: AsyncSleeper,
        operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        try Task.checkCancellation()
        let effectiveTimeout = max(timeout, .zero)

        return try await withThrowingTaskGroup(of: TimeoutRaceOutcome<Result>.self) { group in
            group.addTask {
                .completed(try await operation())
            }
            group.addTask {
                try await sleeper.sleepFor(effectiveTimeout)
                return .timedOut
            }

            do {
                guard let first = try await group.next() else {
                    group.cancelAll()
                    throw CancellationError()
                }
                group.cancelAll()
                switch first {
                case .completed(let result):
                    return result
                case .timedOut:
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    throw RequestTimeoutError(method: method, timeout: effectiveTimeout)
                }
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    /// Computes the next deadline and the timeout duration that would be reported
    /// if that deadline is exceeded.
    static func clampedDeadline(
        hardAnchor: ContinuousClock.Instant,
        inactivityAnchor: ContinuousClock.Instant,
        inactivity: Duration,
        maximumTotal: Duration?
    ) -> (deadline: ContinuousClock.Instant, reportedTimeout: Duration) {
        let inactivityDeadline = AsyncSleeper.advance(inactivityAnchor, by: inactivity)
        if let maximumTotal {
            let hardDeadline = AsyncSleeper.advance(hardAnchor, by: maximumTotal)
            if hardDeadline < inactivityDeadline {
                return (hardDeadline, maximumTotal)
            }
        }
        return (inactivityDeadline, inactivity)
    }

    /// Computes the total time `transport` spent authorizing `dispatches` at or
    /// after `floor`, waiting for any in-flight authorization work to finish.
    ///
    /// Prefers ``Transport/authorizationDuration(of:since:)`` when the transport
    /// tracks exact authorization durations, and falls back to
    /// ``Transport/authorizationEnd(of:)`` (`max(.zero, ended - max(dispatchedAt, floor))`)
    /// for custom transports that only implement `authorizationEnd(of:)`.
    ///
    /// Retains a per-dispatch high-water mark in `observed` so FIFO eviction from
    /// a transport's bounded completed-authorization cache (such as
    /// ``HTTPClientTransport``'s 64-entry cache) can never move a deadline backwards.
    private static func authorizationDuration(
        for dispatches: [(id: ID, dispatchedAt: ContinuousClock.Instant)],
        since floor: ContinuousClock.Instant,
        on transport: any Transport,
        observed: inout [ID: Duration]
    ) async -> Duration {
        for dispatch in dispatches {
            let measured: Duration
            if let duration = await transport.authorizationDuration(of: dispatch.id, since: floor) {
                measured = AsyncSleeper.clamp(duration)
            } else if let ended = await transport.authorizationEnd(of: dispatch.id) {
                let intervalStart = max(dispatch.dispatchedAt, floor)
                measured = ended > intervalStart ? AsyncSleeper.clamp(ended - intervalStart) : .zero
            } else {
                measured = .zero
            }
            if measured > (observed[dispatch.id] ?? .zero) {
                observed[dispatch.id] = measured
            }
            guard !Task.isCancelled else { break }
        }
        return observed.values.reduce(.zero, AsyncSleeper.clampedAdd)
    }

    /// Awaits a `server/discover` result under ``Configuration/discoveryTimeout``.
    ///
    /// Preserves `discoveryTimeout`'s restart-on-auth-end contract: if the
    /// transport reports an authorization end instant via
    /// ``Transport/authorizationEnd(of:)``, the full `timeout` window restarts
    /// from that instant so slow pre-401 latency does not eat into the post-auth
    /// discovery window.
    func awaitDiscoveryResult(
        _ handle: RequestHandle<DiscoverServer.Result>,
        timeout: Duration
    ) async throws -> DiscoverServer.Result {
        if Task.isCancelled {
            return try await handle.value
        }
        guard let (expectedGeneration, expectedToken) = handle.registrationIdentity,
            isRequestActive(id: handle.id, expectedGeneration: expectedGeneration, expectedToken: expectedToken)
        else {
            return try await handle.value
        }

        let effectiveTimeout = max(timeout, .zero)
        let sleeper = self.sleeper
        let didTimeout = TimeoutState()
        let requestID = handle.id

        let timer = Task { [weak self] in
            var deadline = AsyncSleeper.advance(sleeper.now(), by: effectiveTimeout)

            while true {
                do {
                    try await sleeper.sleepUntil(deadline)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                guard
                    await self.isRequestActive(
                        id: requestID, expectedGeneration: expectedGeneration, expectedToken: expectedToken)
                else { return }

                // An interactive sign-in can outlast the timeout: cancelling
                // it would sign in again for `initialize`. When authorization
                // ran, restart the full discovery timeout from when it ended.
                if let connection = await self.currentConnection(),
                    let ended = await connection.authorizationEnd(of: requestID)
                {
                    guard !Task.isCancelled else { return }
                    let restartedDeadline = AsyncSleeper.advance(ended, by: effectiveTimeout)
                    if restartedDeadline > sleeper.now() {
                        deadline = restartedDeadline
                        continue
                    }
                }
                guard !Task.isCancelled else { return }
                guard
                    await self.isRequestActive(
                        id: requestID, expectedGeneration: expectedGeneration, expectedToken: expectedToken)
                else { return }
                break
            }

            guard !Task.isCancelled, let self else { return }
            await self.expirePendingRequest(
                id: requestID,
                method: DiscoverServer.name,
                timeout: effectiveTimeout,
                cancelsOnTimeout: false,
                didTimeout: didTimeout,
                expectedGeneration: expectedGeneration,
                expectedToken: expectedToken
            )
        }
        defer { timer.cancel() }

        do {
            return try await handle.value
        } catch let error as RequestTimeoutError {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw error
        } catch is CancellationError {
            if !Task.isCancelled, let timedOutDuration = didTimeout.timedOutDuration {
                throw RequestTimeoutError(method: DiscoverServer.name, requestID: requestID, timeout: timedOutDuration)
            }
            throw CancellationError()
        }
    }

    /// Shared OAuth-aware, local-input-aware, and progress-aware deadline engine
    /// for request handles.
    ///
    /// Used by ``RequestHandle`` timeout waits (`cancelsOnTimeout: true`) and
    /// ``perform(_:)`` (`cancelsOnTimeout: true`).
    func awaitResult<Output: Sendable & Decodable>(
        _ handle: RequestHandle<Output>,
        method: String,
        timeout: RequestTimeout,
        cancelsOnTimeout: Bool
    ) async throws -> Output {
        if Task.isCancelled {
            return try await handle.value
        }
        guard let (expectedGeneration, expectedToken) = handle.registrationIdentity,
            isRequestActive(id: handle.id, expectedGeneration: expectedGeneration, expectedToken: expectedToken)
        else {
            return try await handle.value
        }

        let effectiveDuration = max(timeout.duration, .zero)
        let effectiveMaxTotal = timeout.maximumTotalDuration.map { max($0, .zero) }
        let resetsOnProgress = timeout.resetsOnProgress
        let sleeper = self.sleeper
        let didTimeout = TimeoutState()
        let requestID = handle.id

        let timer = Task { [weak self] in
            let initialAnchor = sleeper.now()
            var observedHardAuth: [ID: Duration] = [:]
            var observedHardLocalInput: Duration = .zero
            var observedProgressFloor: ContinuousClock.Instant?
            var observedProgressAuth: [ID: Duration] = [:]
            var observedProgressLocalInput: Duration = .zero
            var (deadline, reportedTimeout) = Self.clampedDeadline(
                hardAnchor: initialAnchor,
                inactivityAnchor: initialAnchor,
                inactivity: effectiveDuration,
                maximumTotal: effectiveMaxTotal
            )

            while true {
                do {
                    try await sleeper.sleepUntil(deadline)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                guard
                    await self.isRequestActive(
                        id: requestID, expectedGeneration: expectedGeneration, expectedToken: expectedToken)
                else { return }

                var computed: (deadline: ContinuousClock.Instant, reportedTimeout: Duration)
                var now: ContinuousClock.Instant
                while true {
                    guard !Task.isCancelled else { return }
                    guard
                        await self.isRequestActive(
                            id: requestID, expectedGeneration: expectedGeneration, expectedToken: expectedToken)
                    else { return }

                    // Exclude time spent running local client input handlers
                    // (such as user elicitation or local sampling during MRTR).
                    let hardLocalInput = await self.localInputDuration(for: requestID, since: initialAnchor)
                    guard !Task.isCancelled else { return }
                    if hardLocalInput > observedHardLocalInput {
                        observedHardLocalInput = hardLocalInput
                    }

                    // Exclude time the transport spends authorizing the request
                    // (for example, an interactive OAuth sign-in), measured at or
                    // after `initialAnchor` for the overall cap and at or after
                    // `lastProgress` for the post-progress inactivity window.
                    var hardAuth: Duration = .zero
                    let connection = await self.currentConnection()
                    if let connection {
                        let dispatches = await self.requestDispatches(for: requestID, defaultDispatchedAt: initialAnchor)
                        hardAuth = await Self.authorizationDuration(
                            for: dispatches,
                            since: initialAnchor,
                            on: connection,
                            observed: &observedHardAuth
                        )
                        guard !Task.isCancelled else { return }
                    }

                    var hardAnchor = AsyncSleeper.advance(
                        initialAnchor, by: AsyncSleeper.clampedAdd(hardAuth, observedHardLocalInput)
                    )
                    var inactivityAnchor = hardAnchor
                    var needsRecompute = false

                    if resetsOnProgress,
                        let lastProgress = await self.lastProgress(for: requestID),
                        lastProgress > initialAnchor
                    {
                        if observedProgressFloor != lastProgress {
                            observedProgressFloor = lastProgress
                            observedProgressAuth.removeAll(keepingCapacity: true)
                            observedProgressLocalInput = .zero
                        }
                        let localInputSinceProgress = await self.localInputDuration(for: requestID, since: lastProgress)
                        guard !Task.isCancelled else { return }
                        if localInputSinceProgress > observedProgressLocalInput {
                            observedProgressLocalInput = localInputSinceProgress
                        }

                        var authSinceProgress: Duration = .zero
                        if let connection {
                            let dispatches = await self.requestDispatches(
                                for: requestID, defaultDispatchedAt: initialAnchor
                            )
                            authSinceProgress = await Self.authorizationDuration(
                                for: dispatches,
                                since: lastProgress,
                                on: connection,
                                observed: &observedProgressAuth
                            )
                            guard !Task.isCancelled else { return }
                        }

                        // If local input or authorization ran while awaiting post-progress
                        // checks above, refresh the hard-cap anchor so it cannot lag behind
                        // the inactivity anchor when clamping against `maximumTotalDuration`.
                        if effectiveMaxTotal != nil {
                            let prevHardLocalInput = observedHardLocalInput
                            let prevHardAuth = hardAuth

                            let refreshedHardLocalInput = await self.localInputDuration(
                                for: requestID, since: initialAnchor
                            )
                            guard !Task.isCancelled else { return }
                            if refreshedHardLocalInput > observedHardLocalInput {
                                observedHardLocalInput = refreshedHardLocalInput
                            }

                            if let connection {
                                let refreshedDispatches = await self.requestDispatches(
                                    for: requestID, defaultDispatchedAt: initialAnchor
                                )
                                hardAuth = await Self.authorizationDuration(
                                    for: refreshedDispatches,
                                    since: initialAnchor,
                                    on: connection,
                                    observed: &observedHardAuth
                                )
                                guard !Task.isCancelled else { return }
                            }
                            hardAnchor = AsyncSleeper.advance(
                                initialAnchor, by: AsyncSleeper.clampedAdd(hardAuth, observedHardLocalInput)
                            )

                            // If new local input or OAuth ran during the hard-cap refresh
                            // awaits above, recompute post-progress figures before expiring
                            // so `max(hardAnchor, lastProgress + ...)` cannot drop the
                            // post-progress offset.
                            if observedHardLocalInput > prevHardLocalInput || hardAuth > prevHardAuth {
                                needsRecompute = true
                            }
                        }

                        inactivityAnchor = max(
                            hardAnchor,
                            AsyncSleeper.advance(
                                lastProgress, by: AsyncSleeper.clampedAdd(authSinceProgress, observedProgressLocalInput)
                            )
                        )
                    }

                    guard !Task.isCancelled else { return }
                    guard
                        await self.isRequestActive(
                            id: requestID, expectedGeneration: expectedGeneration, expectedToken: expectedToken)
                    else { return }

                    computed = Self.clampedDeadline(
                        hardAnchor: hardAnchor,
                        inactivityAnchor: inactivityAnchor,
                        inactivity: effectiveDuration,
                        maximumTotal: effectiveMaxTotal
                    )
                    now = sleeper.now()
                    if let effectiveMaxTotal {
                        let hardDeadline = AsyncSleeper.advance(hardAnchor, by: effectiveMaxTotal)
                        if hardDeadline <= now {
                            computed = (hardDeadline, effectiveMaxTotal)
                            break
                        }
                    }
                    if needsRecompute {
                        continue
                    }
                    if computed.deadline > now {
                        break
                    }

                    // Before expiring, re-check whether a progress notification arrived
                    // while suspended in the awaits above (hard cap has not elapsed).
                    if resetsOnProgress, effectiveDuration > .zero,
                        let latestProgress = await self.lastProgress(for: requestID),
                        latestProgress > initialAnchor,
                        latestProgress != observedProgressFloor
                    {
                        continue
                    }
                    break
                }

                reportedTimeout = computed.reportedTimeout

                if computed.deadline > now {
                    deadline = computed.deadline
                    continue
                }
                break
            }

            guard !Task.isCancelled, let self else { return }
            await self.expirePendingRequest(
                id: requestID,
                method: method,
                timeout: reportedTimeout,
                cancelsOnTimeout: cancelsOnTimeout,
                didTimeout: didTimeout,
                expectedGeneration: expectedGeneration,
                expectedToken: expectedToken
            )
        }
        defer { timer.cancel() }

        do {
            return try await handle.value
        } catch let error as RequestTimeoutError {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw error
        } catch is CancellationError {
            if !Task.isCancelled, let timedOutDuration = didTimeout.timedOutDuration {
                throw RequestTimeoutError(method: method, requestID: requestID, timeout: timedOutDuration)
            }
            throw CancellationError()
        }
    }

    /// Runs `openConnection` under ``Configuration/connectTimeout``, excluding
    /// transport authorization time for the active discovery or initialize request.
    func runWithConnectTimeout(
        _ timeout: Duration,
        transport: any Transport,
        operation: @escaping @Sendable () async throws -> ConnectionInfo
    ) async throws -> ConnectionInfo {
        try Task.checkCancellation()
        let effectiveTimeout = max(timeout, .zero)
        let sleeper = self.sleeper
        let slot = ResponseSlot<ConnectionInfo>()

        let workTask = Task {
            do {
                let info = try await operation()
                slot.resolve(.success(info))
            } catch {
                slot.resolve(.failure(error))
            }
        }

        let timerTask = Task { [weak self] in
            let initialAnchor = sleeper.now()
            var observedAuth: [ID: Duration] = [:]
            var deadline = AsyncSleeper.advance(initialAnchor, by: effectiveTimeout)

            while true {
                do {
                    try await sleeper.sleepUntil(deadline)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }

                let dispatches = await self.currentConnectRequestDispatches()
                let totalAuthDuration = await Self.authorizationDuration(
                    for: dispatches,
                    since: initialAnchor,
                    on: transport,
                    observed: &observedAuth
                )
                guard !Task.isCancelled else { return }
                let anchor = AsyncSleeper.advance(initialAnchor, by: totalAuthDuration)

                let nextDeadline = AsyncSleeper.advance(anchor, by: effectiveTimeout)
                if nextDeadline > sleeper.now() {
                    deadline = nextDeadline
                    continue
                }
                guard !Task.isCancelled else { return }
                break
            }

            if slot.resolve(.failure(RequestTimeoutError(method: "connect", timeout: effectiveTimeout))) {
                transport.logger.debug(
                    "Client connect timed out",
                    metadata: ["timeout": "\(effectiveTimeout)"]
                )
                workTask.cancel()
            }
        }

        defer {
            timerTask.cancel()
            workTask.cancel()
        }

        do {
            return try await withTaskCancellationHandler {
                try await slot.value()
            } onCancel: {
                timerTask.cancel()
                workTask.cancel()
                slot.resolve(.failure(CancellationError()))
            }
        } catch is RequestTimeoutError where Task.isCancelled {
            throw CancellationError()
        }
    }
}
