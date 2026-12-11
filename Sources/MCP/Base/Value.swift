import struct Foundation.Data
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder

/// A codable value.
///
/// Frozen: no case is added in 1.x (the cases are the JSON data model).
public enum Value: Hashable, Sendable {
    /// JSON `null`.
    case null
    /// A JSON boolean.
    case bool(Bool)
    /// A JSON number that is an integer.
    case int(Int)
    /// A JSON number that is a floating-point value.
    case double(Double)
    /// A JSON string.
    case string(String)
    /// A JSON array.
    case array([Value])
    /// A JSON object.
    case object([String: Value])

    /// Creates a `Value` from an `Encodable` value.
    ///
    /// A `Value` is returned as is. Any other value is encoded and the JSON
    /// is decoded as ``Value/init(from:)`` describes. Strings stay strings.
    ///
    /// - Parameter value: The encodable value.
    /// - Throws: `EncodingError` if `value` cannot be encoded as JSON, or `DecodingError`
    ///   if the encoded JSON cannot be decoded as a `Value`.
    public init<T: Encodable>(encoding value: T) throws {
        if let valueAsValue = value as? Value {
            self = valueAsValue
        } else {
            let data = try MCPJSON.makeEncoder().encode(value)
            self = try JSONDecoder().decode(Value.self, from: data)
        }
    }

    /// Renamed to ``init(encoding:)``.
    @available(*, unavailable, renamed: "init(encoding:)")
    public init<T: Encodable>(_ value: T) throws { fatalError() }

    /// A Boolean value indicating whether this value is `null`.
    public var isNull: Bool {
        return self == .null
    }

    /// The underlying `Bool` value, or `nil` if this value is not a boolean.
    public var boolValue: Bool? {
        guard case let .bool(value) = self else { return nil }
        return value
    }

    /// The underlying `Int` value, or `nil` if this value is not an integer.
    public var intValue: Int? {
        guard case let .int(value) = self else { return nil }
        return value
    }

    /// The underlying `Double` value, or `nil` if this value is not a floating-point number.
    public var doubleValue: Double? {
        guard case let .double(value) = self else { return nil }
        return value
    }

    /// The underlying number as a `Double`, regardless of whether the value is
    /// an integer or floating-point number, or `nil` for any non-numeric case.
    ///
    /// JSON has a single `number` type with no distinction between
    /// integers and floating-point — but Swift's `JSONEncoder` writes
    /// whole-number `Double`s without a decimal point, and the decoder
    /// in `Value.init(from:)` tries `Int` first. So `Value.double(0)`
    /// round-trips through JSON to `Value.int(0)`, and `doubleValue`
    /// returns `nil`.
    ///
    /// This accessor coerces both `.int(_)` and `.double(_)` to
    /// `Double`, which is what most consumers want when reading
    /// numeric tool arguments (coordinates, dimensions, angles): the
    /// value is a number, regardless of whether the JSON shape was
    /// `0` or `0.0`.
    public var numberValue: Double? {
        switch self {
        case .int(let value):    return Double(value)
        case .double(let value): return value
        default:                 return nil
        }
    }

    /// The underlying `String` value, or `nil` if this value is not a string.
    public var stringValue: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }

    /// Removed in 1.0: ``Value`` keeps JSON strings verbatim; read ``stringValue`` instead.
    @available(*, unavailable, message: "Value.data was removed; read stringValue instead")
    public var dataValue: (mimeType: String?, Data)? { fatalError() }

    /// The underlying `[Value]` array, or `nil` if this value is not an array.
    public var arrayValue: [Value]? {
        guard case let .array(value) = self else { return nil }
        return value
    }

    /// The underlying `[String: Value]` dictionary, or `nil` if this value is not an object.
    public var objectValue: [String: Value]? {
        guard case let .object(value) = self else { return nil }
        return value
    }
}

// MARK: - Codable

extension Value: Codable {
    /// Creates a value from a decoder.
    ///
    /// The decoder tries `null`, `Bool`, `Int`, `Double`, `String`, an object
    /// and an array, in this order.
    ///
    /// A string is always ``Value/string(_:)``, as written, including `data:`
    /// URLs. A number is an `Int` when it is a whole number in `Int`'s range,
    /// else a `Double`, so a very large or very precise number can change value,
    /// not only spelling.
    ///
    /// - Parameter decoder: The decoder to read data from.
    /// - Throws: `DecodingError.dataCorrupted` if the decoded value does not
    ///   match any JSON type.
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: Value].self) {
            self = .object(value)
        } else if let value = try? container.decode([Value].self) {
            self = .array(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Value type not found")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()

        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}

extension Value: CustomStringConvertible {
    public var description: String {
        switch self {
        case .null:
            return ""
        case .bool(let value):
            return value.description
        case .int(let value):
            return value.description
        case .double(let value):
            return value.description
        case .string(let value):
            return value.description
        case .array(let value):
            return value.description
        case .object(let value):
            return value.description
        }
    }
}

// MARK: - ExpressibleByNilLiteral

extension Value: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) {
        self = .null
    }
}

// MARK: - ExpressibleByBooleanLiteral

extension Value: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) {
        self = .bool(value)
    }
}

// MARK: - ExpressibleByIntegerLiteral

extension Value: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) {
        self = .int(value)
    }
}

// MARK: - ExpressibleByFloatLiteral

extension Value: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) {
        self = .double(value)
    }
}

// MARK: - ExpressibleByStringLiteral

extension Value: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) {
        self = .string(value)
    }
}

// MARK: - ExpressibleByArrayLiteral

extension Value: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: Value...) {
        self = .array(elements)
    }
}

// MARK: - ExpressibleByDictionaryLiteral

extension Value: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, Value)...) {
        var dictionary: [String: Value] = [:]
        for (key, value) in elements {
            dictionary[key] = value
        }
        self = .object(dictionary)
    }
}

// MARK: - ExpressibleByStringInterpolation

extension Value: ExpressibleByStringInterpolation {
    /// A string interpolation builder for ``Value/string(_:)`` literals.
    public struct StringInterpolation: StringInterpolationProtocol {
        var stringValue: String

        /// Creates an empty interpolation, reserving capacity for the literal.
        ///
        /// - Parameters:
        ///   - literalCapacity: The approximate length of the literal segments.
        ///   - interpolationCount: The number of interpolated segments.
        public init(literalCapacity: Int, interpolationCount: Int) {
            self.stringValue = ""
            self.stringValue.reserveCapacity(literalCapacity + interpolationCount)
        }

        /// Appends a literal segment.
        ///
        /// - Parameter literal: The literal text to append.
        public mutating func appendLiteral(_ literal: String) {
            self.stringValue.append(literal)
        }

        /// Appends the `description` of an interpolated value.
        ///
        /// - Parameter value: The value whose string description is appended.
        public mutating func appendInterpolation<T: CustomStringConvertible>(_ value: T) {
            self.stringValue.append(value.description)
        }
    }

    public init(stringInterpolation: StringInterpolation) {
        self = .string(stringInterpolation.stringValue)
    }
}

// MARK: - Standard Library Type Extensions

extension Bool {
    /// Removed in 1.0: read ``Value/boolValue`` instead.
    @available(*, unavailable, message: "Use value.boolValue")
    public init?(_ value: Value, strict: Bool = true) { fatalError() }
}

extension Int {
    /// Removed in 1.0: read ``Value/intValue`` instead.
    @available(*, unavailable, message: "Use value.intValue")
    public init?(_ value: Value, strict: Bool = true) { fatalError() }
}

extension Double {
    /// Removed in 1.0: read ``Value/numberValue`` instead.
    @available(*, unavailable, message: "Use value.numberValue (or value.doubleValue for floating-point values only)")
    public init?(_ value: Value, strict: Bool = true) { fatalError() }
}

extension String {
    /// Removed in 1.0: read ``Value/stringValue`` instead.
    @available(*, unavailable, message: "Use value.stringValue")
    public init?(_ value: Value, strict: Bool = true) { fatalError() }
}
