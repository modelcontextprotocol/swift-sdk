/// Timeout settings for a client request.
///
/// Configure a default timeout for ``Client/perform(_:)`` and typed convenience
/// methods on ``Client/Configuration/requestTimeout``, or pass a per-call timeout
/// to ``RequestHandle``.
///
/// Time ``HTTPClientTransport`` spends authorizing the request (such as an
/// interactive OAuth sign-in) and time spent running local client input handlers
/// during multi-round-trip exchanges (such as user elicitation or local sampling)
/// do not count against ``duration`` or ``maximumTotalDuration``. Cancelling the
/// calling task still cancels immediately and throws `CancellationError`.
///
/// Negative durations are clamped to `.zero`. A `.zero` timeout expires immediately
/// once any transport authorization step or local input handler completes.
///
/// Its `Codable` form stores durations in whole milliseconds under `durationMs`
/// and `maximumTotalDurationMs` (matching ``Client/Configuration``). A duration is
/// rounded down to whole milliseconds, a positive one shorter than a millisecond is
/// written as `1`, and a negative one as `0`.
public struct RequestTimeout: Hashable, Codable, Sendable {
    /// The inactivity or total timeout duration for a request attempt.
    ///
    /// When ``resetsOnProgress`` is `false`, the request must complete within
    /// this duration. When ``resetsOnProgress`` is `true`, each incoming
    /// `notifications/progress` message for the request resets this deadline,
    /// up to ``maximumTotalDuration``. Negative values are clamped to `.zero`.
    public var duration: Duration {
        didSet {
            if duration < .zero {
                duration = .zero
            }
        }
    }

    /// Whether incoming `notifications/progress` messages for the request reset
    /// the timeout deadline.
    ///
    /// Reading progress notifications to reset the deadline does not consume
    /// ``RequestHandle/progress``.
    ///
    /// - Important: Leaving ``maximumTotalDuration`` as `nil` allows a server
    ///   emitting periodic progress notifications to keep a request open
    ///   indefinitely. Prefer ``resettingOnProgress(_:maximumTotalDuration:)``
    ///   or set ``maximumTotalDuration`` explicitly to bound total wait time.
    ///
    /// - Note: `resetsOnProgress` only takes effect when the request includes a
    ///   ``Metadata/progressToken`` in `_meta`; requests without one (such as
    ///   ``Client/listTools(cursor:)``) do not receive progress notifications.
    public var resetsOnProgress: Bool

    /// An optional hard cap on total elapsed time for the request attempt
    /// (excluding transport authorization time and local client input-handler time).
    ///
    /// Primarily useful when ``resetsOnProgress`` is `true` so progress
    /// notifications cannot extend the deadline indefinitely; when shorter than
    /// ``duration``, it caps the deadline regardless of ``resetsOnProgress``.
    /// Negative values are clamped to `.zero`. When `nil`, no hard total cap
    /// is applied.
    public var maximumTotalDuration: Duration? {
        didSet {
            if let value = maximumTotalDuration, value < .zero {
                maximumTotalDuration = .zero
            }
        }
    }

    /// Creates a request timeout configuration.
    ///
    /// - Parameters:
    ///   - duration: The timeout duration for each request attempt. Negative
    ///     values are clamped to `.zero`.
    ///   - resetsOnProgress: Whether incoming progress notifications reset the
    ///     deadline; defaults to `false`.
    ///   - maximumTotalDuration: Optional hard cap on total elapsed time;
    ///     defaults to `nil`. Negative values are clamped to `.zero`.
    public init(
        _ duration: Duration,
        resetsOnProgress: Bool = false,
        maximumTotalDuration: Duration? = nil
    ) {
        self.duration = max(duration, .zero)
        self.resetsOnProgress = resetsOnProgress
        self.maximumTotalDuration = maximumTotalDuration.map { max($0, .zero) }
    }

    /// Creates a progress-resetting request timeout with a hard cap on total
    /// elapsed time.
    ///
    /// Each incoming `notifications/progress` message for the request resets the
    /// inactivity `duration`, up to `maximumTotalDuration`. Use this factory
    /// instead of ``init(_:resetsOnProgress:maximumTotalDuration:)`` with
    /// `maximumTotalDuration: nil` when you want progress notifications to keep
    /// long-running requests alive without allowing a server emitting periodic
    /// progress to hold a request open indefinitely.
    ///
    /// Progress resets only take effect when the request includes a
    /// ``Metadata/progressToken`` in `_meta`; requests sent without one (such as
    /// ``Client/listTools(cursor:)``) do not receive progress notifications.
    ///
    /// - Parameters:
    ///   - duration: The inactivity timeout reset on each incoming progress
    ///     notification. Negative values are clamped to `.zero`.
    ///   - maximumTotalDuration: The hard cap on total elapsed time (excluding
    ///     transport authorization and local input-handler time); defaults to
    ///     300 seconds. Negative values are clamped to `.zero`.
    /// - Returns: A ``RequestTimeout`` with ``resetsOnProgress`` set to `true`.
    public static func resettingOnProgress(
        _ duration: Duration,
        maximumTotalDuration: Duration = .seconds(300)
    ) -> RequestTimeout {
        RequestTimeout(duration, resetsOnProgress: true, maximumTotalDuration: maximumTotalDuration)
    }

    private enum CodingKeys: String, CodingKey {
        case durationMs
        case resetsOnProgress
        case maximumTotalDurationMs
    }

    /// Decodes a request timeout from its millisecond JSON representation.
    ///
    /// - Parameter decoder: The decoder to read data from.
    /// - Throws: `DecodingError` if `durationMs` is missing or not a non-negative
    ///   finite number, if `maximumTotalDurationMs` is present and neither `null`
    ///   nor a non-negative finite number, or if `resetsOnProgress` has an invalid
    ///   type.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.contains(.durationMs) else {
            throw DecodingError.keyNotFound(
                CodingKeys.durationMs,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Missing required key 'durationMs' for RequestTimeout"
                )
            )
        }
        guard let decodedDuration = container.decodeDuration(forKey: .durationMs) else {
            throw DecodingError.dataCorruptedError(
                forKey: .durationMs,
                in: container,
                debugDescription: "Expected a non-negative finite millisecond value for 'durationMs'"
            )
        }
        self.duration = max(decodedDuration, .zero)
        self.resetsOnProgress = try container.decodeIfPresent(Bool.self, forKey: .resetsOnProgress) ?? false
        if container.contains(.maximumTotalDurationMs), !(try container.decodeNil(forKey: .maximumTotalDurationMs)) {
            guard let decodedMaxTotal = container.decodeDuration(forKey: .maximumTotalDurationMs) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .maximumTotalDurationMs,
                    in: container,
                    debugDescription:
                        "Expected a non-negative finite millisecond value for 'maximumTotalDurationMs'"
                )
            }
            self.maximumTotalDuration = max(decodedMaxTotal, .zero)
        } else {
            self.maximumTotalDuration = nil
        }
    }

    /// Encodes the request timeout with whole-millisecond durations.
    ///
    /// - Parameter encoder: The encoder to write data to.
    /// - Throws: Any encoding error from the underlying container.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(max(duration, .zero).wholeMilliseconds, forKey: .durationMs)
        try container.encode(resetsOnProgress, forKey: .resetsOnProgress)
        try container.encodeMilliseconds(
            maximumTotalDuration.map { max($0, .zero) },
            forKey: .maximumTotalDurationMs
        )
    }
}
