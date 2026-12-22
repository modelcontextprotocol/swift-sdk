import Foundation
import Synchronization

/// Types that can decode themselves directly from a raw UTF-8 JSON value slice without
/// `JSONDecoder` overhead, returning `nil` to fall back to `JSONDecoder` on unusual or
/// malformed inputs so `DecodingError` diagnostics stay identical.
protocol RawJSONDecodable: Decodable {
    static func decodeFromRawJSON(_ data: Data, using decoder: JSONDecoder) -> Self?
}

extension Value: RawJSONDecodable {
    static func decodeFromRawJSON(_ data: Data, using decoder: JSONDecoder) -> Value? {
        MCPJSON.parseValue(data, enclosingDepth: 1)
    }
}

/// Decodes a wire result and retains the raw value when decoding fails.
func decodeResponseResult<T: Decodable>(_ value: Value, as type: T.Type = T.self) throws -> T {
    if T.self == ListTools.Result.self, let result = ListTools.Result(value: value) as? T {
        return result
    }
    do {
        return try T(decoding: value)
    } catch {
        throw ResultDecodingError(
            expectedTypeName: String(reflecting: type), rawResult: value, underlyingError: error)
    }
}

/// Decodes a response's `result` JSON slice directly.
///
/// `RawJSONDecodable` types (`Value`, `CallTool.Result`) and `ListTools.Result` use the
/// zero-throw `MCPJSON.parseValue(_:enclosingDepth:)` fast path (falling back to `decoder`
/// on edge cases); all other types decode directly via `decoder` without materializing an
/// intermediate `Value` tree unless decoding fails, keeping `DecodingError.codingPath`
/// relative to `result` and populating `ResultDecodingError.rawResult` only on error.
func decodeResponseResult<T: Decodable>(
    fromResultData data: Data, as type: T.Type = T.self, using decoder: JSONDecoder = MCPJSON.makeDecoder()
) throws -> T {
    // Account for the enclosing JSON-RPC response root object so sliced `result`
    // payloads enforce the same nesting limit as full-envelope decoding.
    if let fastType = T.self as? any RawJSONDecodable.Type,
        let decoded = fastType.decodeFromRawJSON(data, using: decoder) as? T
    {
        return decoded
    }
    var predecodedValue: Value?
    var fastValueParseFailed = T.self == Value.self
    if T.self == ListTools.Result.self {
        if let predecoded = MCPJSON.parseValue(data, enclosingDepth: 1) {
            if let result = ListTools.Result(value: predecoded) as? T {
                return result
            }
            predecodedValue = predecoded
        } else {
            fastValueParseFailed = true
        }
    }
    do {
        return try Value.withDecodingDepthOffset(1) {
            try decoder.decode(T.self, from: data)
        }
    } catch {
        let rawResult =
            predecodedValue
            ?? (fastValueParseFailed ? nil : MCPJSON.parseValue(data, enclosingDepth: 1))
            ?? (try? Value.withDecodingDepthOffset(1) {
                try decoder.decode(Value.self, from: data)
            })
            ?? .null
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
    private enum Delivery: Sendable {
        case resolved(Result<T, Swift.Error>)
        case deferred(@Sendable () throws -> T)
    }

    private struct State {
        var resolved = false
        var outcome: Delivery?
        var waiter: CheckedContinuation<Delivery, Never>?
    }

    private let state = Mutex(State())

    /// Resolves the slot, unless it already is.
    /// - Returns: Whether this outcome is the one the sender gets.
    @discardableResult
    func resolve(_ result: Result<T, Swift.Error>) -> Bool {
        deliver(.resolved(result))
    }

    /// Resolves the slot with a decoding closure evaluated off the resolving actor
    /// when the sender awaits ``value()``.
    ///
    /// If the slot is already resolved (for example by cancellation), returns `false`
    /// without storing or invoking `decode`.
    /// - Returns: Whether this outcome is the one the sender gets.
    @discardableResult
    func resolveDeferred(_ decode: @escaping @Sendable () throws -> T) -> Bool {
        deliver(.deferred(decode))
    }

    private func deliver(_ delivery: Delivery) -> Bool {
        let (accepted, waiter) = state.withLock { state -> (Bool, CheckedContinuation<Delivery, Never>?) in
            guard !state.resolved else { return (false, nil) }
            state.resolved = true
            if let waiter = state.waiter {
                state.waiter = nil
                return (true, waiter)
            } else {
                state.outcome = delivery
                return (true, nil)
            }
        }
        waiter?.resume(returning: delivery)
        return accepted
    }

    /// Whether a caller is currently suspended inside ``value()`` waiting for
    /// this slot to resolve.
    var isWaiting: Bool {
        state.withLock { $0.waiter != nil }
    }

    /// Waits for the outcome. Call at most once.
    ///
    /// Relies on SE-0338 nonisolated `async` execution on the global concurrent
    /// executor so `.deferred` decoders run off the resolving/awaiting actor
    /// (annotate `@concurrent` if `NonisolatedNonsendingByDefault` is enabled).
    func value() async throws -> T {
        let delivery = await withCheckedContinuation { continuation in
            let outcome = state.withLock { state -> Delivery? in
                if let outcome = state.outcome {
                    state.outcome = nil
                    return outcome
                }
                state.waiter = continuation
                return nil
            }
            if let outcome {
                continuation.resume(returning: outcome)
            }
        }
        switch delivery {
        case .resolved(let result):
            return try result.get()
        case .deferred(let decode):
            return try decode()
        }
    }
}

/// A type-erased pending request.
struct AnyPendingRequest: Sendable {
    /// Result slices at or above this size decode off the resolving actor inside
    /// ``ResponseSlot/value()`` so large payloads do not stall the receive loop.
    /// Smaller slices decode inline using the caller's decoder to avoid allocating
    /// a fresh `JSONDecoder` on small RPCs.
    static let offActorDecodeThreshold = 4096

    private let _resume: @Sendable (Result<Any, Swift.Error>) -> Bool
    private let _resumeRaw: @Sendable (Data, JSONDecoder) -> Bool
    private let _isWaiting: @Sendable () -> Bool

    init<T: Sendable & Decodable>(_ request: PendingRequest<T>) {
        let continuation = request.continuation
        _isWaiting = { true }
        _resumeRaw = { data, decoder in
            do {
                continuation.resume(
                    returning: try decodeResponseResult(
                        fromResultData: data, as: T.self, using: decoder))
            } catch {
                continuation.resume(throwing: error)
            }
            return true
        }
        _resume = { result in
            switch result {
            case .success(let value):
                if let value = value as? Value {
                    if T.self == Value.self, let typedValue = value as? T {
                        continuation.resume(returning: typedValue)
                    } else {
                        do {
                            continuation.resume(returning: try decodeResponseResult(value, as: T.self))
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                } else if let typedValue = value as? T {
                    continuation.resume(returning: typedValue)
                } else {
                    continuation.resume(throwing: TypeMismatchError())
                }
            case .failure(let error):
                continuation.resume(throwing: error)
            }
            return true
        }
    }

    init<T: Sendable & Decodable>(_ slot: ResponseSlot<T>) {
        _isWaiting = { slot.isWaiting }
        _resumeRaw = { data, decoder in
            if data.count >= Self.offActorDecodeThreshold {
                return slot.resolveDeferred {
                    try decodeResponseResult(fromResultData: data, as: T.self)
                }
            }
            do {
                return slot.resolve(
                    .success(
                        try decodeResponseResult(
                            fromResultData: data, as: T.self, using: decoder)))
            } catch {
                return slot.resolve(.failure(error))
            }
        }
        _resume = { result in
            switch result {
            case .success(let value):
                if let value = value as? Value {
                    if T.self == Value.self, let typedValue = value as? T {
                        return slot.resolve(.success(typedValue))
                    }
                    return slot.resolveDeferred {
                        try decodeResponseResult(value, as: T.self)
                    }
                } else if let typedValue = value as? T {
                    return slot.resolve(.success(typedValue))
                } else {
                    return slot.resolve(.failure(TypeMismatchError()))
                }
            case .failure(let error):
                return slot.resolve(.failure(error))
            }
        }
    }

    /// Whether the request's response task is currently suspended waiting for its outcome.
    var isWaiting: Bool {
        _isWaiting()
    }

    /// Delivers a result decoded directly from the `result` JSON value slice.
    ///
    /// For ``ResponseSlot``-backed requests, `decoder` is only used for inline
    /// decoding below ``offActorDecodeThreshold`` and should be configured via
    /// `MCPJSON.makeDecoder()` (default settings plus `MCPJSON.strictJSONKey`);
    /// larger slices decode off-actor with a fresh `MCPJSON.makeDecoder()`.
    /// - Returns: `false` when the sender already has an outcome, such as a
    ///   cancellation, and this one is dropped.
    @discardableResult
    func resume(decodingResultData data: Data, using decoder: JSONDecoder = MCPJSON.makeDecoder()) -> Bool {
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
