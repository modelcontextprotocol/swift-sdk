import Foundation

/// An outbound SSE channel whose consumer stream cancels it on drop or cancellation.
protocol CancellableSSEChannel: AnyObject, Sendable {
    func cancel()
}

/// Cancels a channel when the consumer drops its `AsyncThrowingStream` without
/// finishing (either before reading or after breaking out of iteration).
final class SSEConsumerGuard<Channel: CancellableSSEChannel>: Sendable {
    let channel: Channel

    init(_ channel: Channel) {
        self.channel = channel
    }

    deinit {
        channel.cancel()
    }
}

/// An entry stored in ``SSEByteRingBuffer``.
protocol SSEBufferedEntry: Sendable {
    var byteCount: Int { get }
}

/// Head-indexed FIFO buffer that tracks total buffered bytes, releases popped
/// slots immediately, and compacts amortized O(1).
struct SSEByteRingBuffer<Entry: SSEBufferedEntry>: Sendable {
    private var storage: [Entry?] = []
    private var head = 0
    private(set) var bufferedBytes = 0

    var count: Int { storage.count - head }
    var isEmpty: Bool { head == storage.count }

    mutating func append(_ entry: Entry) {
        storage.append(entry)
        bufferedBytes += entry.byteCount
    }

    mutating func popFirst() -> Entry? {
        guard head < storage.count, let entry = storage[head] else { return nil }
        storage[head] = nil
        head += 1
        bufferedBytes -= entry.byteCount
        if head == storage.count {
            storage.removeAll(keepingCapacity: false)
            head = 0
            bufferedBytes = 0
        } else if head >= 64, head * 2 >= storage.count {
            storage.removeFirst(head)
            head = 0
        }
        return entry
    }

    /// Removes and returns the oldest entry matching `predicate` while preserving
    /// the FIFO order of all remaining entries, or `nil` when none matches.
    ///
    /// Runs in O(1) amortized time when the head entry matches (the common case).
    mutating func popFirst(where predicate: (Entry) -> Bool) -> Entry? {
        guard head < storage.count else { return nil }
        if let first = storage[head], predicate(first) {
            return popFirst()
        }
        var index = head + 1
        while index < storage.count {
            if let entry = storage[index], predicate(entry) {
                storage.remove(at: index)
                bufferedBytes -= entry.byteCount
                if head >= 64, head * 2 >= storage.count {
                    storage.removeFirst(head)
                    head = 0
                }
                return entry
            }
            index += 1
        }
        return nil
    }

    /// Empties the buffer and returns its previous backing storage so the caller
    /// can release `Data` buffers outside any lock.
    mutating func clear() -> [Entry?] {
        let dropped = storage
        storage = []
        head = 0
        bufferedBytes = 0
        return dropped
    }
}

/// Generation-counted waiter state shared by consumer-side SSE keep-alive loops.
///
/// Tracks the single suspended consumer continuation and handles the race where
/// the keep-alive timer fires between arming and installing the continuation.
struct KeepAliveWaiterState<Outcome: Sendable>: Sendable {
    private var waiter: CheckedContinuation<Outcome, Never>?
    private var generation: UInt64 = 0
    private var firedKeepAliveGeneration: UInt64?

    /// Whether a consumer continuation is currently suspended waiting for the next event.
    var hasWaiter: Bool { waiter != nil }

    /// Takes the installed waiter (if any), advancing `generation` and clearing any
    /// latched keep-alive wakeup.
    mutating func takeWaiter() -> CheckedContinuation<Outcome, Never>? {
        guard let existing = waiter else { return nil }
        waiter = nil
        generation &+= 1
        firedKeepAliveGeneration = nil
        return existing
    }

    /// Starts a new idle wait generation before arming a keep-alive timer.
    mutating func beginWait() -> UInt64 {
        precondition(waiter == nil, "KeepAliveWaiterState supports at most one suspended waiter")
        generation &+= 1
        firedKeepAliveGeneration = nil
        return generation
    }

    /// Invalidates the current wait generation when an immediate outcome wins before
    /// installing `waiter`.
    mutating func cancelPendingWait() {
        generation &+= 1
        firedKeepAliveGeneration = nil
    }

    /// Installs `continuation` for `generation`, returning `false` (and advancing
    /// `generation`) if the keep-alive timer already fired for `generation` before
    /// the consumer installed its waiter.
    mutating func installWaiter(
        _ continuation: CheckedContinuation<Outcome, Never>,
        for generation: UInt64
    ) -> Bool {
        precondition(waiter == nil, "KeepAliveWaiterState supports at most one suspended waiter")
        if firedKeepAliveGeneration == generation {
            self.generation &+= 1
            firedKeepAliveGeneration = nil
            return false
        }
        waiter = continuation
        return true
    }

    /// Handles a keep-alive timer firing for `generation`. Returns the waiter to
    /// resume with `.keepAlive`, or latches `firedKeepAliveGeneration` if the
    /// consumer has not installed `waiter` yet.
    mutating func fireKeepAlive(generation: UInt64) -> CheckedContinuation<Outcome, Never>? {
        guard self.generation == generation else { return nil }
        if let existing = waiter {
            waiter = nil
            self.generation &+= 1
            firedKeepAliveGeneration = nil
            return existing
        }
        firedKeepAliveGeneration = generation
        return nil
    }

    /// Arms a one-shot keep-alive timer for `generation`, suspends until
    /// `installOrImmediate` returns an immediate outcome or a producer/timer resumes
    /// the continuation, and cancels the timer on completion or task cancellation.
    static func awaitOutcome<Channel: CancellableSSEChannel>(
        channel: Channel,
        interval: Duration?,
        generation: UInt64,
        onFire: @escaping @Sendable (Channel, UInt64) -> Void,
        installOrImmediate: (CheckedContinuation<Outcome, Never>) -> Outcome?
    ) async -> Outcome {
        let timer: Task<Void, Never>? = interval.map { interval in
            Task { [weak channel] in
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard let channel else { return }
                onFire(channel, generation)
            }
        }
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
                if let immediate = installOrImmediate(continuation) {
                    continuation.resume(returning: immediate)
                }
            }
        } onCancel: {
            timer?.cancel()
            channel.cancel()
        }
        timer?.cancel()
        return outcome
    }
}
