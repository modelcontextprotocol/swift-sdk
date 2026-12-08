import Foundation
import Synchronization

/// Decodes a wire result and retains the raw value when decoding fails.
func decodeResponseResult<T: Decodable>(_ value: Value, as type: T.Type = T.self) throws -> T {
    do {
        return try T(decoding: value)
    } catch {
        throw ResultDecodingError(
            expectedTypeName: String(reflecting: type), rawResult: value, underlyingError: error)
    }
}

/// Decodes a response's `result` JSON slice directly without materializing an intermediate
/// `Value` tree. Decoding the `result` slice directly keeps `DecodingError.codingPath`
/// relative to `result`. Only decodes `Value` on failure to populate `ResultDecodingError`.
func decodeResponseResult<T: Decodable>(
    fromResultData data: Data, as type: T.Type = T.self, using decoder: JSONDecoder = JSONDecoder()
) throws -> T {
    do {
        return try decoder.decode(T.self, from: data)
    } catch {
        let rawResult = (try? decoder.decode(Value.self, from: data)) ?? .null
        throw ResultDecodingError(
            expectedTypeName: String(reflecting: type), rawResult: rawResult, underlyingError: error)
    }
}

/// A non-wire response had the wrong type.
struct TypeMismatchError: Swift.Error {}

/// A pending request with a continuation for the result
struct PendingRequest<T> {
    let continuation: CheckedContinuation<T, Swift.Error>
}

/// Holds the outcome of a request until its sender awaits it.
///
/// A slot can be registered synchronously, before the request is sent, so a
/// response or a cancellation that arrives first is never lost. The first
/// outcome wins; later ones are ignored.
final class ResponseSlot<T: Sendable>: Sendable {
    private struct State {
        var resolved = false
        var outcome: Result<T, Swift.Error>?
        var waiter: CheckedContinuation<T, Swift.Error>?
    }

    private let state = Mutex(State())

    /// Resolves the slot, unless it already is.
    /// - Returns: Whether this outcome is the one the sender gets.
    @discardableResult
    func resolve(_ result: Result<T, Swift.Error>) -> Bool {
        let (accepted, waiter) = state.withLock { state -> (Bool, CheckedContinuation<T, Swift.Error>?) in
            guard !state.resolved else { return (false, nil) }
            state.resolved = true
            if let waiter = state.waiter {
                state.waiter = nil
                return (true, waiter)
            } else {
                state.outcome = result
                return (true, nil)
            }
        }
        waiter?.resume(with: result)
        return accepted
    }

    /// Whether a caller is currently suspended inside ``value()`` waiting for
    /// this slot to resolve.
    var isWaiting: Bool {
        state.withLock { $0.waiter != nil }
    }

    /// Waits for the outcome. Call at most once.
    func value() async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let outcome = state.withLock { state -> Result<T, Swift.Error>? in
                if let outcome = state.outcome {
                    state.outcome = nil
                    return outcome
                }
                state.waiter = continuation
                return nil
            }
            if let outcome {
                continuation.resume(with: outcome)
            }
        }
    }
}

/// A type-erased pending request.
struct AnyPendingRequest: Sendable {
    private let _resume: @Sendable (Result<Any, Swift.Error>) -> Bool
    private let _resumeRaw: @Sendable (Data, JSONDecoder) -> Bool
    private let _isWaiting: @Sendable () -> Bool

    init<T: Sendable & Decodable>(_ request: PendingRequest<T>) {
        let continuation = request.continuation
        self.init(
            T.self,
            deliver: {
                continuation.resume(with: $0)
                return true
            },
            isWaiting: { true }
        )
    }

    init<T: Sendable & Decodable>(_ slot: ResponseSlot<T>) {
        self.init(
            T.self,
            deliver: { slot.resolve($0) },
            isWaiting: { slot.isWaiting }
        )
    }

    private init<T: Sendable & Decodable>(
        _ type: T.Type,
        deliver: @escaping @Sendable (Result<T, Swift.Error>) -> Bool,
        isWaiting: @escaping @Sendable () -> Bool
    ) {
        _isWaiting = isWaiting
        _resumeRaw = { data, decoder in
            do {
                return deliver(.success(try decodeResponseResult(fromResultData: data, as: T.self, using: decoder)))
            } catch {
                return deliver(.failure(error))
            }
        }
        _resume = { result in
            switch result {
            case .success(let value):
                if let value = value as? Value {
                    do {
                        return deliver(.success(try decodeResponseResult(value, as: T.self)))
                    } catch {
                        return deliver(.failure(error))
                    }
                } else if let typedValue = value as? T {
                    return deliver(.success(typedValue))
                } else {
                    return deliver(.failure(TypeMismatchError()))
                }
            case .failure(let error):
                return deliver(.failure(error))
            }
        }
    }

    /// Whether the request's response task is currently suspended waiting for its outcome.
    var isWaiting: Bool {
        _isWaiting()
    }

    /// Delivers a result decoded directly from the `result` JSON value slice.
    /// - Returns: `false` when the sender already has an outcome, such as a
    ///   cancellation, and this one is dropped.
    @discardableResult
    func resume(decodingResultData data: Data, using decoder: JSONDecoder = JSONDecoder()) -> Bool {
        _resumeRaw(data, decoder)
    }

    /// Delivers a result.
    /// - Returns: `false` when the sender already has an outcome, such as a
    ///   cancellation, and this one is dropped.
    @discardableResult
    func resume(returning value: Any) -> Bool {
        _resume(.success(value))
    }

    /// Delivers an error.
    /// - Returns: `false` when the sender already has an outcome.
    @discardableResult
    func resume(throwing error: Swift.Error) -> Bool {
        _resume(.failure(error))
    }
}
