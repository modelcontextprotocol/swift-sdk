import Synchronization

/// Reference wrapper around `Mutex` so Swift 6.1 escaping `@Sendable` closures
/// can share synchronized state without capturing a noncopyable local `Mutex`.
final class Locked<Value>: Sendable {
    private let storage: Mutex<Value>

    init(_ value: sending Value) {
        self.storage = Mutex(value)
    }

    func withLock<Result>(_ body: (inout Value) throws -> sending Result) rethrows -> sending Result {
        try storage.withLock(body)
    }
}
