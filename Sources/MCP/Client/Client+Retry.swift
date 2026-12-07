extension Client {
    /// Runs `operation` according to `policy`, retrying failed attempts with
    /// exponential backoff and optional jitter or `Retry-After` waits.
    ///
    /// `CancellationError` is never retried, and cancelling the calling task
    /// during execution or backoff sleep exits immediately with
    /// `CancellationError`.
    ///
    /// - Parameters:
    ///   - policy: The retry policy controlling maximum attempts, backoff delays,
    ///     jitter, and `Retry-After` handling.
    ///   - shouldRetry: Optional predicate receiving the thrown error and the
    ///     1-based failed attempt number (`1` after the initial attempt). When
    ///     `nil`, ``RetryPolicy/isTransientError(_:)`` is used.
    ///   - operation: The asynchronous operation to attempt.
    /// - Returns: The result of the first successful attempt.
    /// - Throws: `CancellationError` if the calling task is cancelled or
    ///   `operation` throws `CancellationError`, or the final error from
    ///   `operation` once retries are exhausted or declined.
    public static func withRetry<Result: Sendable>(
        policy: RetryPolicy,
        shouldRetry: (@Sendable (any Error, Int) -> Bool)? = nil,
        operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        try await withRetry(
            policy: policy,
            sleeper: .live,
            shouldRetry: shouldRetry,
            operation: operation
        )
    }

    /// Testable overload of ``withRetry(policy:shouldRetry:operation:)`` accepting
    /// an injected ``AsyncSleeper`` and optional retry observer.
    static func withRetry<Result: Sendable>(
        policy: RetryPolicy,
        sleeper: AsyncSleeper,
        shouldRetry: (@Sendable (any Error, Int) -> Bool)? = nil,
        onRetry: (@Sendable (Int, Duration, any Error) -> Void)? = nil,
        operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        let maxAttempts = max(policy.maximumAttempts, 1)

        for attempt in 1...maxAttempts {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch {
                if error is CancellationError {
                    throw error
                }
                if attempt >= maxAttempts {
                    throw error
                }
                try Task.checkCancellation()
                let canRetry = shouldRetry?(error, attempt) ?? RetryPolicy.isTransientError(error)
                guard canRetry else {
                    throw error
                }
                let delay = policy.delay(
                    forFailedAttempt: attempt,
                    error: error,
                    now: sleeper.wallClock(),
                    randomUnit: sleeper.randomUnit
                )
                onRetry?(attempt, delay, error)
                if delay > .zero {
                    try await sleeper.sleepFor(delay)
                } else {
                    try Task.checkCancellation()
                }
            }
        }

        // Loop executes at least once because `maxAttempts >= 1` and every
        // iteration returns or throws on `attempt == maxAttempts`.
        preconditionFailure("Retry loop exited unexpectedly")
    }
}
