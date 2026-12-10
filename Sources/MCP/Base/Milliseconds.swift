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
}

extension KeyedDecodingContainer {
    /// Reads a saved configuration duration, rejecting invalid present values.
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
        guard let value = decodeDuration(forKey: key) else {
            throw DecodingError.dataCorruptedError(
                forKey: key, in: self, debugDescription: "Expected non-negative finite milliseconds")
        }
        return value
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
            return value >= 0 ? T(clamping: value) : nil
        }
        // `Double(Int64.max)` is 2^63, so a smaller value converts.
        guard let value = try? decodeIfPresent(Double.self, forKey: key),
            value.isFinite, value >= 0, value < Double(Int64.max)
        else { return nil }
        return T(clamping: Int64(value))
    }

    /// The milliseconds at `key` as a duration; `nil` as
    /// ``decodeMilliseconds(forKey:)`` describes.
    ///
    /// A fractional value is rounded down to whole milliseconds first, so
    /// `0.4` is zero.
    func decodeDuration(forKey key: Key) -> Duration? {
        decodeMilliseconds(forKey: key).map(Duration.init(wireMilliseconds:))
    }

    /// Decodes a required non-negative finite millisecond duration at `key`.
    ///
    /// - Throws: `DecodingError.dataCorruptedError` if the value is `null`,
    ///   negative, non-finite, or non-numeric.
    func decodeStrictDuration(forKey key: Key) throws -> Duration {
        guard let value = decodeDuration(forKey: key) else {
            throw DecodingError.dataCorruptedError(
                forKey: key,
                in: self,
                debugDescription: "Expected a non-negative finite millisecond value for '\(key.stringValue)'"
            )
        }
        return value
    }

    /// Decodes a non-negative finite millisecond duration at `key`, falling back
    /// to `defaultValue` when the key is absent or `null`.
    ///
    /// - Throws: `DecodingError.dataCorruptedError` if the key is present and
    ///   non-`null` but not a valid non-negative finite millisecond count.
    func decodeStrictDuration(forKey key: Key, default defaultValue: Duration) throws -> Duration {
        guard contains(key), !(try decodeNil(forKey: key)) else { return defaultValue }
        return try decodeStrictDuration(forKey: key)
    }

    /// Decodes an optional non-negative finite millisecond duration at `key`,
    /// distinguishing an explicit `null` (which returns `nil`) from an absent
    /// key (which returns `defaultValue`).
    ///
    /// - Throws: `DecodingError.dataCorruptedError` if the key is present and
    ///   non-`null` but not a valid non-negative finite millisecond count.
    func decodeStrictOptionalDuration(
        forKey key: Key,
        default defaultValue: Duration? = nil
    ) throws -> Duration? {
        guard contains(key) else { return defaultValue }
        if try decodeNil(forKey: key) { return nil }
        return try decodeStrictDuration(forKey: key)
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
