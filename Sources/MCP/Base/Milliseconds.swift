// Durations travel as whole milliseconds: `ttlMs` and `pollIntervalMs`
// (2026-07-28), the task `ttl` and `pollInterval` and `TaskMetadata.ttl`
// (2025-11-25), and the `...Ms` keys of a saved `Client.Configuration`.
// This file converts between those wire milliseconds and `Duration`, and
// reads them leniently. Code that works on the numbers themselves, such as
// a task record's expiry date or the clamp of a configured cache hint, does
// not go through it.

extension Duration {
    /// Creates a duration of `milliseconds` read from the wire.
    init(wireMilliseconds milliseconds: Int) {
        self = .milliseconds(milliseconds)
    }

    /// The duration in whole milliseconds, for the wire: rounded down, at
    /// least 1 for a positive duration (so a short lifetime is not sent as
    /// "stale at once"), 0 for a negative one (the fields have no negative
    /// values), and `Int.max` for one longer than that.
    var wholeMilliseconds: Int {
        let (seconds, attoseconds) = components
        guard seconds >= 0, attoseconds >= 0 else { return 0 }
        let (milliseconds, overflow) = seconds.multipliedReportingOverflow(by: 1000)
        let (total, carry) = milliseconds.addingReportingOverflow(attoseconds / 1_000_000_000_000_000)
        if overflow || carry { return .max }
        if total == 0, seconds > 0 || attoseconds > 0 { return 1 }
        // `Int` is 32 bits on watchOS (arm64_32).
        return Int(clamping: total)
    }

    /// Converts a lenient wire millisecond integer to `T`, returning `nil` for
    /// negative values and clamping values past `T.max`.
    static func wireMilliseconds<T: FixedWidthInteger>(fromInt64 value: Int64, as _: T.Type) -> T? {
        value >= 0 ? T(clamping: value) : nil
    }

    /// Converts a lenient wire millisecond floating-point value to `T`, rounding
    /// down and returning `nil` for negative, non-finite, or `>= Int64.max` values.
    static func wireMilliseconds<T: FixedWidthInteger>(fromDouble value: Double, as _: T.Type) -> T? {
        // `Double(Int64.max)` is 2^63, so a smaller value converts.
        guard value.isFinite, value >= 0, value < Double(Int64.max) else { return nil }
        return T(clamping: Int64(value))
    }

    /// Outcome of decoding a lenient wire millisecond ``Value``.
    enum WireMillisecondsResult: Equatable {
        /// The `Value` resolved unambiguously to the given optional duration.
        case decoded(Duration?)
        /// On 32-bit `Int` platforms, integers in `[Int64.max - 511, Int64.max]` round to
        /// `Double(Int64.max)` (`2^63`) when parsed into `Value`, making them indistinguishable
        /// from `Int64.max + 1`; callers with raw JSON bytes should fall back to `JSONDecoder`
        /// so `decodeMilliseconds` reads `Int64` first and saturates to `Int.max`.
        case needsRawInt64Fallback
    }

    /// Decodes a lenient wire millisecond `Value` using the exact same rules as
    /// `KeyedDecodingContainer.decodeDuration(forKey:)`, returning `.needsRawInt64Fallback`
    /// when a 32-bit `Value` lost `Int64.max` precision.
    static func decodeWireMilliseconds(
        from value: Value?,
        intBitWidth: Int = Int.bitWidth
    ) -> WireMillisecondsResult {
        if intBitWidth < 64, case .double(let d)? = value, d == Double(Int64.max) {
            return .needsRawInt64Fallback
        }
        let milliseconds: Int? = switch value {
        case .int(let n):
            wireMilliseconds(fromInt64: Int64(n), as: Int.self)
        case .double(let d):
            wireMilliseconds(fromDouble: d, as: Int.self)
        default:
            nil
        }
        return .decoded(milliseconds.map(Duration.init(wireMilliseconds:)))
    }
}

extension KeyedDecodingContainer {
    /// Reads a required non-negative finite millisecond configuration duration,
    /// rejecting `null`, negative, non-finite, and non-numeric values.
    func decodeRequiredConfigurationDuration(forKey key: Key) throws -> Duration {
        guard let value = decodeDuration(forKey: key) else {
            throw DecodingError.dataCorruptedError(
                forKey: key, in: self, debugDescription: "Expected non-negative finite milliseconds")
        }
        return value
    }

    /// Reads a saved configuration duration, rejecting invalid present values.
    /// Returns `nil` when `key` (and `legacyKey`, if supplied) is absent or `null`.
    func decodeConfigurationDuration(forKey key: Key, legacyKey: Key? = nil) throws -> Duration? {
        if !contains(key), let legacyKey {
            let value = try decodeIfPresent(Duration.self, forKey: legacyKey)
            if let value, value < .zero {
                throw DecodingError.dataCorruptedError(
                    forKey: legacyKey, in: self, debugDescription: "Duration must be non-negative")
            }
            return value
        }
        guard contains(key), !(try decodeNil(forKey: key)) else { return nil }
        return try decodeRequiredConfigurationDuration(forKey: key)
    }

    /// Reads a saved optional configuration duration, returning `defaultValue`
    /// when `key` is absent and `nil` when `key` is explicitly `null`.
    func decodeConfigurationDuration(
        forKey key: Key,
        defaultWhenAbsent defaultValue: Duration?
    ) throws -> Duration? {
        guard contains(key) else { return defaultValue }
        return try decodeConfigurationDuration(forKey: key)
    }

    /// Reads a saved configuration count, enforcing its smallest meaningful value.
    func decodeConfigurationCount(forKey key: Key, defaultValue: Int, minimumValue: Int = 1) throws -> Int {
        let value = try decodeIfPresent(Int.self, forKey: key) ?? defaultValue
        guard value >= minimumValue else {
            throw DecodingError.dataCorruptedError(
                forKey: key, in: self, debugDescription: "Count must be at least \(minimumValue)")
        }
        return value
    }

    /// The milliseconds at `key`, read leniently: a fractional value is
    /// rounded down, and on 32-bit platforms a value past `Int.max` is
    /// `Int.max`, as encoding clamps; a negative, non-numeric or non-finite
    /// value, one past `Int64.max`, `null` and an absent key are `nil`, so a
    /// hint from a peer never fails its result.
    func decodeMilliseconds(forKey key: Key) -> Int? {
        decodeMilliseconds(Int.self, forKey: key)
    }

    /// The milliseconds at `key` as `T`, read as
    /// ``decodeMilliseconds(forKey:)`` describes, with a value past `T.max`
    /// clamped to `T.max`.
    ///
    /// The value is read in 64 bits on every platform, so `Int32` gives on a
    /// 64-bit platform what `Int` gives on watchOS (arm64_32).
    func decodeMilliseconds<T: FixedWidthInteger>(_ type: T.Type, forKey key: Key) -> T? {
        if let value = try? decodeIfPresent(Int64.self, forKey: key) {
            return Duration.wireMilliseconds(fromInt64: value, as: type)
        }
        guard let value = try? decodeIfPresent(Double.self, forKey: key) else { return nil }
        return Duration.wireMilliseconds(fromDouble: value, as: type)
    }

    /// The milliseconds at `key` as a duration; `nil` as
    /// ``decodeMilliseconds(forKey:)`` describes.
    ///
    /// A fractional value is rounded down to whole milliseconds first, so
    /// `0.4` is zero.
    func decodeDuration(forKey key: Key) -> Duration? {
        decodeMilliseconds(forKey: key).map(Duration.init(wireMilliseconds:))
    }
}

extension KeyedEncodingContainer {
    /// Encodes `duration` in whole milliseconds (see
    /// `Duration.wholeMilliseconds`); nothing when it is `nil`.
    mutating func encodeMilliseconds(_ duration: Duration?, forKey key: Key) throws {
        try encodeIfPresent(duration?.wholeMilliseconds, forKey: key)
    }

    /// Encodes `duration` in whole milliseconds, or `null` when it is `nil`
    /// (no limit, such as a task's unlimited lifetime).
    mutating func encodeMillisecondsOrNull(_ duration: Duration?, forKey key: Key) throws {
        if let duration {
            try encode(duration.wholeMilliseconds, forKey: key)
        } else {
            try encodeNil(forKey: key)
        }
    }
}
