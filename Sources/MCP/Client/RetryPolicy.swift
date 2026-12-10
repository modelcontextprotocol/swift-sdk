import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

#if canImport(System)
    import System
#else
    // swift-system does not declare `Sendable` for all types through 1.9.0.
    @preconcurrency import SystemPackage
#endif

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// Retry and backoff settings for client requests.
///
/// Configure automatic retries for ``Client/perform(_:)`` and typed convenience
/// methods via ``Client/Configuration/retryPolicy``, or run an arbitrary async
/// operation with ``Client/withRetry(policy:shouldRetry:operation:)``.
///
/// By default, automatic retries on ``Client`` only retry idempotent read/discovery
/// methods (such as `tools/list`, `resources/read`, and `ping`). Mutating or
/// side-effecting methods such as `tools/call` are not automatically retried unless
/// ``retriesNonIdempotentMethods`` is `true` or you opt in per call with
/// ``Client/withRetry(policy:shouldRetry:operation:)``. Similarly, if a
/// `resources/read` or `prompts/get` request already carries `inputResponses` or
/// `requestState`, or a multi-round-trip exchange enters an input-required round
/// (Round 2+, after elicitation, sampling, or roots), failures are not automatically
/// retried unless ``retriesNonIdempotentMethods`` is `true` (normal Round 1 failures
/// remain auto-retried).
///
/// Its `Codable` form stores ``initialDelay`` and ``maximumDelay`` in whole
/// milliseconds under `initialDelayMs` and `maximumDelayMs`.
public struct RetryPolicy: Hashable, Codable, Sendable {
    /// Total number of attempts including the initial try.
    ///
    /// A value of `1` disables retries (see ``none``). Values less than `1`
    /// are clamped to `1`.
    public var maximumAttempts: Int {
        didSet {
            if maximumAttempts < 1 {
                maximumAttempts = 1
            }
        }
    }

    /// Delay before the first retry attempt (before optional jitter).
    ///
    /// Negative values are clamped to `.zero`.
    public var initialDelay: Duration {
        didSet {
            if initialDelay < .zero {
                initialDelay = .zero
            }
        }
    }

    /// Upper bound for any computed backoff delay or `Retry-After` header wait.
    ///
    /// Negative values are clamped to `.zero`.
    public var maximumDelay: Duration {
        didSet {
            if maximumDelay < .zero {
                maximumDelay = .zero
            }
        }
    }

    /// Exponential growth factor applied to the delay after each failed attempt.
    ///
    /// Values less than `1.0` or non-finite values are clamped to `1.0`.
    public var multiplier: Double {
        didSet {
            if !multiplier.isFinite || multiplier < 1.0 {
                multiplier = 1.0
            }
        }
    }

    /// Whether randomized full jitter is applied to computed exponential backoff
    /// delays to reduce synchronized retry bursts.
    ///
    /// Jitter is not applied to explicit server `Retry-After` waits.
    public var usesJitter: Bool

    /// Whether HTTP `Retry-After` response headers on ``HTTPStatusError``
    /// (`delay-seconds` or any RFC 9110 §5.6.7 `HTTP-date`: `IMF-fixdate`,
    /// `rfc850-date`, or `asctime-date`, per RFC 9110 §10.2.3) override
    /// exponential backoff, capped at ``maximumDelay``.
    public var respectsRetryAfter: Bool

    /// Whether ``Client/perform(_:)`` and typed convenience methods may
    /// automatically retry non-idempotent methods such as `tools/call`,
    /// `tasks/cancel`, and `tasks/update`, as well as `resources/read` and
    /// `prompts/get` requests that already carry `inputResponses` or
    /// `requestState` or have entered an input-required round (Round 2+).
    ///
    /// Defaults to `false`.
    public var retriesNonIdempotentMethods: Bool

    /// A policy that performs a single attempt with no retries.
    public static let none = RetryPolicy(maximumAttempts: 1)

    /// Creates a retry policy.
    ///
    /// - Parameters:
    ///   - maximumAttempts: Total attempts including the initial try; clamped to
    ///     at least `1`. Defaults to `1`.
    ///   - initialDelay: Base delay before the first retry; clamped to `.zero` or
    ///     greater. Defaults to 250 milliseconds.
    ///   - maximumDelay: Upper bound on any retry delay; clamped to `.zero` or
    ///     greater. Defaults to 10 seconds.
    ///   - multiplier: Exponential backoff multiplier; clamped to `1.0` if less
    ///     than `1.0` or non-finite. Defaults to `2.0`.
    ///   - usesJitter: Whether to apply full jitter to exponential backoff delays;
    ///     defaults to `true`.
    ///   - respectsRetryAfter: Whether to honor HTTP `Retry-After` headers;
    ///     defaults to `true`.
    ///   - retriesNonIdempotentMethods: Whether automatic client retries apply to
    ///     non-idempotent methods; defaults to `false`.
    public init(
        maximumAttempts: Int = 1,
        initialDelay: Duration = .milliseconds(250),
        maximumDelay: Duration = .seconds(10),
        multiplier: Double = 2.0,
        usesJitter: Bool = true,
        respectsRetryAfter: Bool = true,
        retriesNonIdempotentMethods: Bool = false
    ) {
        self.maximumAttempts = max(maximumAttempts, 1)
        self.initialDelay = max(initialDelay, .zero)
        self.maximumDelay = max(maximumDelay, .zero)
        self.multiplier = (multiplier.isFinite && multiplier >= 1.0) ? multiplier : 1.0
        self.usesJitter = usesJitter
        self.respectsRetryAfter = respectsRetryAfter
        self.retriesNonIdempotentMethods = retriesNonIdempotentMethods
    }

    /// Creates an exponential backoff retry policy.
    ///
    /// - Parameters:
    ///   - maximumAttempts: Total attempts including the initial try; defaults to `3`.
    ///   - initialDelay: Base delay before the first retry; defaults to 250 milliseconds.
    ///   - maximumDelay: Upper bound on any retry delay; defaults to 10 seconds.
    ///   - multiplier: Exponential backoff multiplier; defaults to `2.0`.
    ///   - usesJitter: Whether to apply full jitter to exponential backoff delays;
    ///     defaults to `true`.
    ///   - respectsRetryAfter: Whether to honor HTTP `Retry-After` headers;
    ///     defaults to `true`.
    ///   - retriesNonIdempotentMethods: Whether automatic client retries apply to
    ///     non-idempotent methods; defaults to `false`.
    /// - Returns: A configured ``RetryPolicy``.
    public static func exponentialBackoff(
        maximumAttempts: Int = 3,
        initialDelay: Duration = .milliseconds(250),
        maximumDelay: Duration = .seconds(10),
        multiplier: Double = 2.0,
        usesJitter: Bool = true,
        respectsRetryAfter: Bool = true,
        retriesNonIdempotentMethods: Bool = false
    ) -> RetryPolicy {
        RetryPolicy(
            maximumAttempts: maximumAttempts,
            initialDelay: initialDelay,
            maximumDelay: maximumDelay,
            multiplier: multiplier,
            usesJitter: usesJitter,
            respectsRetryAfter: respectsRetryAfter,
            retriesNonIdempotentMethods: retriesNonIdempotentMethods
        )
    }

    private enum CodingKeys: String, CodingKey {
        case maximumAttempts
        case initialDelayMs
        case maximumDelayMs
        case multiplier
        case usesJitter
        case respectsRetryAfter
        case retriesNonIdempotentMethods
    }

    /// Decodes a retry policy; missing keys take their default values.
    ///
    /// - Parameter decoder: The decoder to read data from.
    /// - Throws: `DecodingError` if a present field has an incompatible type,
    ///   or if `initialDelayMs` or `maximumDelayMs` is present and neither
    ///   `null` nor a non-negative finite number, if `maximumAttempts` is below
    ///   one, or if `multiplier` is non-finite or below one.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawAttempts = try container.decodeConfigurationCount(forKey: .maximumAttempts, defaultValue: 1)

        let decodedInitial: Duration
        if container.contains(.initialDelayMs), !(try container.decodeNil(forKey: .initialDelayMs)) {
            guard let value = container.decodeDuration(forKey: .initialDelayMs) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .initialDelayMs,
                    in: container,
                    debugDescription: "Expected a non-negative finite millisecond value for 'initialDelayMs'"
                )
            }
            decodedInitial = value
        } else {
            decodedInitial = .milliseconds(250)
        }

        let decodedMax: Duration
        if container.contains(.maximumDelayMs), !(try container.decodeNil(forKey: .maximumDelayMs)) {
            guard let value = container.decodeDuration(forKey: .maximumDelayMs) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .maximumDelayMs,
                    in: container,
                    debugDescription: "Expected a non-negative finite millisecond value for 'maximumDelayMs'"
                )
            }
            decodedMax = value
        } else {
            decodedMax = .seconds(10)
        }

        let rawMultiplier = try container.decodeIfPresent(Double.self, forKey: .multiplier) ?? 2.0
        guard rawMultiplier.isFinite, rawMultiplier >= 1 else {
            throw DecodingError.dataCorruptedError(
                forKey: .multiplier, in: container,
                debugDescription: "Multiplier must be finite and at least one")
        }
        let decodedJitter = try container.decodeIfPresent(Bool.self, forKey: .usesJitter) ?? true
        let decodedRetryAfter = try container.decodeIfPresent(Bool.self, forKey: .respectsRetryAfter) ?? true
        let decodedNonIdempotent =
            try container.decodeIfPresent(Bool.self, forKey: .retriesNonIdempotentMethods) ?? false

        self.init(
            maximumAttempts: rawAttempts,
            initialDelay: decodedInitial,
            maximumDelay: decodedMax,
            multiplier: rawMultiplier,
            usesJitter: decodedJitter,
            respectsRetryAfter: decodedRetryAfter,
            retriesNonIdempotentMethods: decodedNonIdempotent
        )
    }

    /// Encodes the retry policy with whole-millisecond delays.
    ///
    /// - Parameter encoder: The encoder to write data to.
    /// - Throws: Any encoding error from the underlying container.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(max(maximumAttempts, 1), forKey: .maximumAttempts)
        try container.encode(max(initialDelay, .zero).wholeMilliseconds, forKey: .initialDelayMs)
        try container.encode(max(maximumDelay, .zero).wholeMilliseconds, forKey: .maximumDelayMs)
        let safeMultiplier = (multiplier.isFinite && multiplier >= 1.0) ? multiplier : 1.0
        try container.encode(safeMultiplier, forKey: .multiplier)
        try container.encode(usesJitter, forKey: .usesJitter)
        try container.encode(respectsRetryAfter, forKey: .respectsRetryAfter)
        try container.encode(retriesNonIdempotentMethods, forKey: .retriesNonIdempotentMethods)
    }
}

// MARK: - Error Classification & Idempotency

extension RetryPolicy {
    /// MCP protocol methods considered safe to retry automatically.
    static let idempotentMethods: Set<String> = [
        Ping.name,
        DiscoverServer.name,
        ListTools.name,
        ListResources.name,
        ListResourceTemplates.name,
        ReadResource.name,
        ListPrompts.name,
        GetPrompt.name,
        Complete.name,
        ListSkills.name,
        GetSkill.name,
        ReadResourceDirectory.name,
        GetTask.name,
        ListTasks.name,
    ]

    /// Whether automatic retries on ``Client`` may retry `method`.
    func allowsRetry(forMethod method: String) -> Bool {
        max(maximumAttempts, 1) > 1 && (retriesNonIdempotentMethods || Self.idempotentMethods.contains(method))
    }

    /// Returns whether `error` represents a transient failure that is generally safe
    /// to retry.
    ///
    /// Transient errors include:
    /// - ``RequestTimeoutError``
    /// - ``HTTPStatusError`` with status code `408`, `429`, `502`, `503`, or `504`
    ///   (either directly or wrapped in ``MCPError/transportError(_:)``)
    /// - Transient `URLError` codes (`.timedOut`, `.networkConnectionLost`,
    ///   `.cannotConnectToHost`, `.cannotFindHost`, `.dnsLookupFailed`,
    ///   `.notConnectedToInternet`)
    /// - Transient POSIX / `Errno` codes (`EAGAIN`, `EINTR`, `ETIMEDOUT`)
    ///
    /// Never considered transient:
    /// - `CancellationError`
    /// - JSON-RPC protocol errors, ``MCPError/notConnected``,
    ///   ``MCPError/alreadyConnected``, ``MCPError/requestFinished``, and
    ///   ``MCPError/connectionClosed``
    /// - ``ResultDecodingError`` and ``OAuthAuthorizationError``
    /// - HTTP `4xx` responses other than `408` and `429`
    ///
    /// - Parameter error: The error to classify.
    /// - Returns: `true` if `error` is transient; otherwise, `false`.
    public static func isTransientError(_ error: any Error) -> Bool {
        if error is CancellationError {
            return false
        }
        if error is RequestTimeoutError {
            return true
        }
        if let mcpError = error as? MCPError {
            guard case .transportError(let underlying) = mcpError else {
                return false
            }
            return isTransientUnderlyingError(underlying)
        }
        return isTransientUnderlyingError(error)
    }

    /// Classifies an underlying transport or operation error, unwrapping any nested
    /// ``MCPError/transportError(_:)`` iteratively.
    private static func isTransientUnderlyingError(_ error: any Error) -> Bool {
        var current: any Error = error
        while case .transportError(let inner)? = current as? MCPError {
            current = inner
        }
        if current is CancellationError {
            return false
        }
        if current is RequestTimeoutError {
            return true
        }
        if current is MCPError || current is ResultDecodingError || current is OAuthAuthorizationError {
            return false
        }
        if let httpError = current as? HTTPStatusError {
            return [408, 429, 502, 503, 504].contains(httpError.statusCode)
        }
        if let urlError = current as? URLError {
            switch urlError.code {
            case .timedOut,
                .networkConnectionLost,
                .cannotConnectToHost,
                .cannotFindHost,
                .dnsLookupFailed,
                .notConnectedToInternet:
                return true
            default:
                return false
            }
        }
        if let errno = current as? Errno {
            return errno == .resourceTemporarilyUnavailable
                || errno == .interrupted
                || errno == .timedOut
        }
        #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
            if let posix = current as? POSIXError {
                let raw = Int32(posix.code.rawValue)
                return raw == EAGAIN || raw == EINTR || raw == ETIMEDOUT
            }
        #endif
        return false
    }

    /// Extracts an ``HTTPStatusError`` from `error`, unwrapping ``MCPError/transportError(_:)``.
    static func httpStatusError(from error: any Error) -> HTTPStatusError? {
        var current: any Error = error
        while case .transportError(let inner)? = current as? MCPError {
            current = inner
        }
        return current as? HTTPStatusError
    }
}

// MARK: - Backoff & RFC 9110 Retry-After Calculation

extension RetryPolicy {
    /// Computes the delay before the retry following 1-based failed attempt `attempt`.
    func delay(
        forFailedAttempt attempt: Int,
        error: any Error,
        now: Date = Date(),
        randomUnit: () -> Double = { Double.random(in: 0.0...1.0) }
    ) -> Duration {
        let effectiveMax = max(maximumDelay, .zero)
        guard effectiveMax > .zero else { return .zero }

        // RFC 9110 §10.2.3: honor explicit server Retry-After if enabled and valid.
        if respectsRetryAfter,
            let httpError = Self.httpStatusError(from: error),
            let header = httpError.value(forHeader: "Retry-After"),
            let retryAfter = Self.parseRetryAfter(header, now: now)
        {
            return min(max(retryAfter, .zero), effectiveMax)
        }

        let effectiveInitial = max(initialDelay, .zero)
        let effectiveMultiplier = (multiplier.isFinite && multiplier >= 1.0) ? multiplier : 1.0

        let initialSeconds = Self.seconds(of: effectiveInitial)
        let maxSeconds = Self.seconds(of: effectiveMax)
        guard initialSeconds > 0, maxSeconds > 0 else { return .zero }

        let exponent = Double(max(attempt - 1, 0))
        let factor = pow(effectiveMultiplier, exponent)
        var delaySeconds = initialSeconds * factor
        if !delaySeconds.isFinite || delaySeconds > maxSeconds {
            delaySeconds = maxSeconds
        }
        if delaySeconds <= 0 {
            return .zero
        }

        if usesJitter {
            let unit = min(max(randomUnit(), 0.0), 1.0)
            delaySeconds *= unit
        }

        if !delaySeconds.isFinite || delaySeconds >= maxSeconds {
            return effectiveMax
        }
        if delaySeconds <= 0 {
            return .zero
        }
        // Guard against Duration.seconds(Double) overflow for extreme maximumDelay values.
        if delaySeconds >= 1e15 {
            return effectiveMax
        }
        return min(Duration.seconds(delaySeconds), effectiveMax)
    }

    private static func seconds(of duration: Duration) -> Double {
        let (sec, atto) = duration.components
        return Double(sec) + Double(atto) / 1e18
    }

    /// Parses an HTTP `Retry-After` header value per RFC 9110 §10.2.3 and §5.6.7.
    ///
    /// Supports non-negative integer `delay-seconds` and all three RFC 9110 §5.6.7
    /// `HTTP-date` formats (`IMF-fixdate`, `rfc850-date`, and `asctime-date`) using
    /// pure-Swift UTC calendar math without `DateFormatter`.
    /// Past HTTP dates clamp to `.zero`; malformed values return `nil`.
    static func parseRetryAfter(_ rawValue: String, now: Date = Date()) -> Duration? {
        let trimmed = rawValue.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        guard !trimmed.isEmpty else { return nil }

        let bytes = Array(trimmed.utf8)

        // Form 1: delay-seconds = 1*DIGIT (RFC 9110 §10.2.3)
        if bytes.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) {
            var total: Int64 = 0
            for byte in bytes {
                let digit = Int64(byte - 0x30)
                let (multiplied, mulOverflow) = total.multipliedReportingOverflow(by: 10)
                if mulOverflow || multiplied > AsyncSleeper.maxSleepSeconds {
                    return AsyncSleeper.maxSleepDuration
                }
                let (added, addOverflow) = multiplied.addingReportingOverflow(digit)
                if addOverflow || added > AsyncSleeper.maxSleepSeconds {
                    return AsyncSleeper.maxSleepDuration
                }
                total = added
            }
            return .seconds(total)
        }

        // Form 2: HTTP-date (RFC 9110 §5.6.7): IMF-fixdate / rfc850-date / asctime-date
        let epochSeconds =
            parseIMFFixdateEpochSeconds(bytes)
            ?? parseRFC850DateEpochSeconds(bytes, now: now)
            ?? parseAsctimeDateEpochSeconds(bytes)
        guard let epochSeconds else {
            return nil
        }
        let delta = Double(epochSeconds) - now.timeIntervalSince1970
        guard delta.isFinite else { return nil }
        if delta <= 0 {
            return .zero
        }
        if delta >= Double(AsyncSleeper.maxSleepSeconds) {
            return AsyncSleeper.maxSleepDuration
        }
        return .seconds(delta)
    }

    /// Parses an IMF-fixdate byte array into UTC Unix epoch seconds without `DateFormatter`.
    ///
    /// RFC 9110 §5.6.7: `day-name "," SP date1 SP time-of-day SP GMT`
    /// Example: `Sun, 06 Nov 1994 08:49:37 GMT`
    private static func parseIMFFixdateEpochSeconds(_ bytes: [UInt8]) -> Int64? {
        guard bytes.count == 29 else { return nil }
        // Fixed separators: ", " at 3..4, " " at 7, 11, 16, 25, ":" at 19, 22, "GMT" at 26..28
        guard bytes[3] == 0x2C,  // ','
            bytes[4] == 0x20,    // ' '
            bytes[7] == 0x20,    // ' '
            bytes[11] == 0x20,   // ' '
            bytes[16] == 0x20,   // ' '
            bytes[19] == 0x3A,   // ':'
            bytes[22] == 0x3A,   // ':'
            bytes[25] == 0x20,   // ' '
            bytes[26] == 0x47,   // 'G'
            bytes[27] == 0x4D,   // 'M'
            bytes[28] == 0x54    // 'T'
        else { return nil }

        let dayName = String(decoding: bytes[0..<3], as: UTF8.self)
        guard Self.validDayNames.contains(dayName) else { return nil }

        guard let day = parseTwoDigits(bytes[5], bytes[6]),
            let month = Self.monthNumber(for: String(decoding: bytes[8..<11], as: UTF8.self)),
            let year = parseFourDigits(bytes[12], bytes[13], bytes[14], bytes[15]),
            let hour = parseTwoDigits(bytes[17], bytes[18]),
            let minute = parseTwoDigits(bytes[20], bytes[21]),
            let second = parseTwoDigits(bytes[23], bytes[24])
        else { return nil }

        return civilEpochSeconds(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
    }

    /// Parses an `rfc850-date` byte array into UTC Unix epoch seconds without `DateFormatter`.
    ///
    /// RFC 9110 §5.6.7: `day-name-l "," SP date2 SP time-of-day SP GMT`
    /// Example: `Sunday, 06-Nov-94 08:49:37 GMT`
    ///
    /// Two-digit years are resolved relative to `now` per RFC 9110 §5.6.7: a year
    /// appearing more than 50 years in the future is shifted back by 100 years.
    private static func parseRFC850DateEpochSeconds(_ bytes: [UInt8], now: Date) -> Int64? {
        guard let commaIndex = bytes.firstIndex(of: 0x2C) else { return nil }
        let dayName = String(decoding: bytes[0..<commaIndex], as: UTF8.self)
        guard Self.validLongDayNames.contains(dayName) else { return nil }

        // Remainder starting at ',' must be exactly 24 bytes: ", DD-Mon-YY HH:MM:SS GMT"
        guard bytes.count - commaIndex == 24 else { return nil }
        let base = commaIndex
        guard bytes[base + 1] == 0x20,   // ' '
            bytes[base + 4] == 0x2D,     // '-'
            bytes[base + 8] == 0x2D,     // '-'
            bytes[base + 11] == 0x20,    // ' '
            bytes[base + 14] == 0x3A,    // ':'
            bytes[base + 17] == 0x3A,    // ':'
            bytes[base + 20] == 0x20,    // ' '
            bytes[base + 21] == 0x47,    // 'G'
            bytes[base + 22] == 0x4D,    // 'M'
            bytes[base + 23] == 0x54     // 'T'
        else { return nil }

        guard let day = parseTwoDigits(bytes[base + 2], bytes[base + 3]),
            let month = Self.monthNumber(for: String(decoding: bytes[(base + 5)..<(base + 8)], as: UTF8.self)),
            let twoDigitYear = parseTwoDigits(bytes[base + 9], bytes[base + 10]),
            let hour = parseTwoDigits(bytes[base + 12], bytes[base + 13]),
            let minute = parseTwoDigits(bytes[base + 15], bytes[base + 16]),
            let second = parseTwoDigits(bytes[base + 18], bytes[base + 19]),
            let currentYear = utcYear(for: now)
        else { return nil }

        var year = (currentYear / 100) * 100 + twoDigitYear
        if year > currentYear + 50 {
            year -= 100
        } else if year <= currentYear - 50 {
            year += 100
        }

        return civilEpochSeconds(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
    }

    /// Parses an `asctime-date` byte array into UTC Unix epoch seconds without `DateFormatter`.
    ///
    /// RFC 9110 §5.6.7: `day-name SP date3 SP time-of-day SP year`
    /// Examples: `Sun Nov  6 08:49:37 1994`, `Sun Nov 16 08:49:37 1994`
    private static func parseAsctimeDateEpochSeconds(_ bytes: [UInt8]) -> Int64? {
        guard bytes.count == 24 else { return nil }
        // Fixed separators: " " at 3, 7, 10, 19; ":" at 13, 16
        guard bytes[3] == 0x20,   // ' '
            bytes[7] == 0x20,     // ' '
            bytes[10] == 0x20,    // ' '
            bytes[13] == 0x3A,    // ':'
            bytes[16] == 0x3A,    // ':'
            bytes[19] == 0x20     // ' '
        else { return nil }

        let dayName = String(decoding: bytes[0..<3], as: UTF8.self)
        guard Self.validDayNames.contains(dayName) else { return nil }

        let day: Int?
        if bytes[8] == 0x20 {
            day = (bytes[9] >= 0x30 && bytes[9] <= 0x39) ? Int(bytes[9] - 0x30) : nil
        } else {
            day = parseTwoDigits(bytes[8], bytes[9])
        }

        guard let day,
            let month = Self.monthNumber(for: String(decoding: bytes[4..<7], as: UTF8.self)),
            let hour = parseTwoDigits(bytes[11], bytes[12]),
            let minute = parseTwoDigits(bytes[14], bytes[15]),
            let second = parseTwoDigits(bytes[17], bytes[18]),
            let year = parseFourDigits(bytes[20], bytes[21], bytes[22], bytes[23])
        else { return nil }

        return civilEpochSeconds(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
    }

    /// Validates a Gregorian UTC civil timestamp and converts it to Unix epoch seconds
    /// using Howard Hinnant's civil-to-days algorithm.
    private static func civilEpochSeconds(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        second: Int
    ) -> Int64? {
        guard hour <= 23, minute <= 59, second <= 60 else { return nil }
        guard day >= 1, day <= daysInMonth(month, year: year) else { return nil }

        let adjustedYear = month <= 2 ? year - 1 : year
        let era = (adjustedYear >= 0 ? adjustedYear : adjustedYear - 399) / 400
        let yearOfEra = adjustedYear - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let daysSinceEpoch = Int64(era) * 146_097 + Int64(dayOfEra) - 719_468

        return daysSinceEpoch * 86_400 + Int64(hour) * 3_600 + Int64(minute) * 60 + Int64(second)
    }

    /// Computes the UTC Gregorian year for `date` using Howard Hinnant's days-to-civil algorithm.
    private static func utcYear(for date: Date) -> Int? {
        let interval = date.timeIntervalSince1970
        guard interval.isFinite, interval > -1e15, interval < 1e15 else { return nil }
        let epochSeconds = Int64(floor(interval))
        let daysSinceEpoch = epochSeconds >= 0 ? epochSeconds / 86_400 : (epochSeconds - 86_399) / 86_400
        let z = daysSinceEpoch + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let m = mp < 10 ? mp + 3 : mp - 9
        return Int(y + (m <= 2 ? 1 : 0))
    }

    private static let validDayNames: Set<String> = [
        "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun",
    ]

    private static let validLongDayNames: Set<String> = [
        "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday",
    ]

    private static func monthNumber(for abbreviation: String) -> Int? {
        switch abbreviation {
        case "Jan": 1
        case "Feb": 2
        case "Mar": 3
        case "Apr": 4
        case "May": 5
        case "Jun": 6
        case "Jul": 7
        case "Aug": 8
        case "Sep": 9
        case "Oct": 10
        case "Nov": 11
        case "Dec": 12
        default: nil
        }
    }

    private static func daysInMonth(_ month: Int, year: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let isLeap = (year % 4 == 0) && ((year % 100 != 0) || (year % 400 == 0))
            return isLeap ? 29 : 28
        default: return 0
        }
    }

    private static func parseTwoDigits(_ a: UInt8, _ b: UInt8) -> Int? {
        guard a >= 0x30, a <= 0x39, b >= 0x30, b <= 0x39 else { return nil }
        return Int(a - 0x30) * 10 + Int(b - 0x30)
    }

    private static func parseFourDigits(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Int? {
        guard let high = parseTwoDigits(a, b), let low = parseTwoDigits(c, d) else { return nil }
        return high * 100 + low
    }
}
