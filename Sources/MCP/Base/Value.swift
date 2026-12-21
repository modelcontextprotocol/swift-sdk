import struct Foundation.Data
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder

/// A codable value.
///
/// Frozen: no case is added in 1.x (the cases are the JSON data model).
public enum Value: Hashable, Sendable {
    /// Maximum container nesting depth accepted when decoding or encoding a ``Value``.
    ///
    /// Keeps recursive `Codable` decoding and encoding well within 512 KiB
    /// secondary and cooperative-pool thread stacks (including Debug and
    /// sanitizer builds) while allowing deeply nested JSON schemas and tool payloads.
    static let maximumCodingDepth = 80

    /// Tracks active ``Value`` container nesting depth during `init(from:)` so
    /// depth enforcement stays O(1) per nested level and still applies to custom
    /// decoders that do not populate `codingPath`.
    private static let decodingDepth = TaskLocal(wrappedValue: 0)

    /// Enclosing container depth supplied by fast-path slice decoders (for example,
    /// sliced `params._meta` or `result` buffers) so their nesting bound matches
    /// full-envelope decoding.
    private static let decodingDepthOffset = TaskLocal(wrappedValue: 0)

    /// Tracks active ``Value`` container nesting depth during `encode(to:)`.
    private static let encodingDepth = TaskLocal(wrappedValue: 0)

    /// Enclosing container depth supplied by fast-path slice encoders (for example,
    /// pre-encoded `tools/list` results wrapped later in `{"id":...,"jsonrpc":"2.0","result":...}`)
    /// so their nesting bound matches full-envelope encoding.
    private static let encodingDepthOffset = TaskLocal(wrappedValue: 0)

    /// Runs `operation` with `offset` enclosing containers counted toward
    /// ``maximumCodingDepth`` when decoding a ``Value`` from a JSON slice.
    static func withDecodingDepthOffset<T>(_ offset: Int, operation: () throws -> T) rethrows -> T {
        try decodingDepthOffset.withValue(offset, operation: operation)
    }

    /// Runs `operation` with `offset` enclosing containers counted toward
    /// ``maximumCodingDepth`` when encoding a ``Value`` for a JSON slice that will be
    /// embedded inside an outer envelope.
    static func withEncodingDepthOffset<T>(_ offset: Int, operation: () throws -> T) rethrows -> T {
        try encodingDepthOffset.withValue(offset, operation: operation)
    }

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
            let data = try Self.encodingDepth.withValue(0) {
                try Self.encodingDepthOffset.withValue(0) {
                    try MCPJSON.makeEncoder().encode(value)
                }
            }
            if let parsed = MCPJSON.parseValue(data) {
                self = parsed
            } else {
                self = try Self.decodingDepth.withValue(0) {
                    try Self.decodingDepthOffset.withValue(0) {
                        try MCPJSON.makeDecoder().decode(Value.self, from: data)
                    }
                }
            }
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

// MARK: - Equatable & Hashable

extension Value {
    public static func == (lhs: Value, rhs: Value) -> Bool {
        equals(lhs, rhs, coerceNumbers: false)
    }

    static func equals(_ lhs: Value, _ rhs: Value, coerceNumbers: Bool) -> Bool {
        enum EqualFrame {
            case array([Value], [Value], Int)
            case object([String: Value], [String: Value], Dictionary<String, Value>.Index)
        }

        enum PairResult {
            case equal
            case notEqual
            case descend(EqualFrame)
        }

        @inline(__always)
        func comparePair(_ left: Value, _ right: Value) -> PairResult {
            switch (left, right) {
            case (.null, .null):
                return .equal
            case (.bool(let l), .bool(let r)):
                return l == r ? .equal : .notEqual
            case (.int(let l), .int(let r)):
                return l == r ? .equal : .notEqual
            case (.double(let l), .double(let r)):
                return l == r ? .equal : .notEqual
            case (.int(let l), .double(let r)), (.double(let r), .int(let l)):
                return coerceNumbers && Double(l) == r ? .equal : .notEqual
            case (.string(let l), .string(let r)):
                return l == r ? .equal : .notEqual
            case (.array(let l), .array(let r)):
                guard l.count == r.count else { return .notEqual }
                return l.isEmpty ? .equal : .descend(.array(l, r, 0))
            case (.object(let l), .object(let r)):
                guard l.count == r.count else { return .notEqual }
                return l.isEmpty ? .equal : .descend(.object(l, r, l.startIndex))
            default:
                return .notEqual
            }
        }

        var frame: EqualFrame
        switch comparePair(lhs, rhs) {
        case .equal:
            return true
        case .notEqual:
            return false
        case .descend(let initial):
            frame = initial
        }

        var stack: [EqualFrame] = []
        while true {
            switch frame {
            case .array(let left, let right, var index):
                var descended = false
                while index < left.count {
                    let lItem = left[index]
                    let rItem = right[index]
                    index += 1
                    switch comparePair(lItem, rItem) {
                    case .equal:
                        continue
                    case .notEqual:
                        return false
                    case .descend(let child):
                        if index < left.count {
                            stack.append(.array(left, right, index))
                        }
                        frame = child
                        descended = true
                    }
                    if descended { break }
                }
                if descended { continue }

            case .object(let left, let right, var index):
                var descended = false
                while index < left.endIndex {
                    let (key, lItem) = left[index]
                    left.formIndex(after: &index)
                    guard let rItem = right[key] else { return false }
                    switch comparePair(lItem, rItem) {
                    case .equal:
                        continue
                    case .notEqual:
                        return false
                    case .descend(let child):
                        if index < left.endIndex {
                            stack.append(.object(left, right, index))
                        }
                        frame = child
                        descended = true
                    }
                    if descended { break }
                }
                if descended { continue }
            }

            guard let next = stack.popLast() else {
                return true
            }
            frame = next
        }
    }

    public func hash(into hasher: inout Hasher) {
        enum HashFrame {
            case array([Value], Int)
            case object(
                parentHasher: Hasher,
                dict: [String: Value],
                nextIndex: Dictionary<String, Value>.Index,
                commutativeHash: Int
            )
        }

        enum HashStep {
            case done
            case descendArray([Value])
            case descendObject([String: Value])
        }

        @inline(__always)
        func hashShallow(_ value: Value, into target: inout Hasher) -> HashStep {
            switch value {
            case .null:
                target.combine(0 as UInt8)
                return .done
            case .bool(let v):
                target.combine(1 as UInt8)
                target.combine(v)
                return .done
            case .int(let v):
                target.combine(2 as UInt8)
                target.combine(v)
                return .done
            case .double(let v):
                target.combine(3 as UInt8)
                target.combine(v)
                return .done
            case .string(let v):
                target.combine(4 as UInt8)
                target.combine(v)
                return .done
            case .array(let items):
                target.combine(5 as UInt8)
                target.combine(items.count)
                return items.isEmpty ? .done : .descendArray(items)
            case .object(let dict):
                target.combine(6 as UInt8)
                target.combine(dict.count)
                return dict.isEmpty ? .done : .descendObject(dict)
            }
        }

        // Fast path for scalars and empty containers avoids allocating a work stack.
        var frame: HashFrame
        switch hashShallow(self, into: &hasher) {
        case .done:
            return
        case .descendArray(let items):
            frame = .array(items, 0)
        case .descendObject(let dict):
            frame = .object(
                parentHasher: hasher,
                dict: dict,
                nextIndex: dict.startIndex,
                commutativeHash: 0)
        }

        var currentHasher = hasher
        var stack: [HashFrame] = []
        while true {
            switch frame {
            case .array(let items, var index):
                var descended = false
                while index < items.count {
                    let item = items[index]
                    index += 1
                    switch hashShallow(item, into: &currentHasher) {
                    case .done:
                        continue
                    case .descendArray(let child):
                        if index < items.count {
                            stack.append(.array(items, index))
                        }
                        frame = .array(child, 0)
                        descended = true
                    case .descendObject(let child):
                        if index < items.count {
                            stack.append(.array(items, index))
                        }
                        frame = .object(
                            parentHasher: currentHasher,
                            dict: child,
                            nextIndex: child.startIndex,
                            commutativeHash: 0)
                        descended = true
                    }
                    if descended { break }
                }
                if descended { continue }

            case .object(let parentHasher, let dict, var index, var commutativeHash):
                var descended = false
                while index < dict.endIndex {
                    let (key, item) = dict[index]
                    dict.formIndex(after: &index)
                    var entryHasher = Hasher()
                    entryHasher.combine(key)
                    switch hashShallow(item, into: &entryHasher) {
                    case .done:
                        commutativeHash ^= entryHasher.finalize()
                    case .descendArray(let child):
                        stack.append(
                            .object(
                                parentHasher: parentHasher,
                                dict: dict,
                                nextIndex: index,
                                commutativeHash: commutativeHash))
                        currentHasher = entryHasher
                        frame = .array(child, 0)
                        descended = true
                    case .descendObject(let child):
                        stack.append(
                            .object(
                                parentHasher: parentHasher,
                                dict: dict,
                                nextIndex: index,
                                commutativeHash: commutativeHash))
                        frame = .object(
                            parentHasher: entryHasher,
                            dict: child,
                            nextIndex: child.startIndex,
                            commutativeHash: 0)
                        descended = true
                    }
                    if descended { break }
                }
                if descended { continue }
                currentHasher = parentHasher
                currentHasher.combine(commutativeHash)
            }

            guard let popped = stack.popLast() else {
                hasher = currentHasher
                return
            }
            if case .object(let parentHasher, let dict, let nextIndex, var commutativeHash) = popped {
                commutativeHash ^= currentHasher.finalize()
                frame = .object(
                    parentHasher: parentHasher,
                    dict: dict,
                    nextIndex: nextIndex,
                    commutativeHash: commutativeHash)
            } else {
                frame = popped
            }
        }
    }
}

// MARK: - Codable

extension Value: Codable {
    /// Creates a value from a decoder.
    ///
    /// Decoders try `null`, `Bool`, `Int`, `Double`, `String`, an object and an
    /// array, in this order (internal strict-JSON paths may reorder scalar probes
    /// while preserving identical results for RFC 8259 JSON tokens).
    ///
    /// A string is always ``Value/string(_:)``, as written, including `data:`
    /// URLs. A number is an `Int` when it is a whole number in `Int`'s range,
    /// else a `Double`, so a very large or very precise number can change value,
    /// not only spelling.
    ///
    /// Container nesting is bounded to 80 levels (including any enclosing
    /// containers on `decoder.codingPath`).
    ///
    /// - Parameter decoder: The decoder to read data from.
    /// - Throws: `DecodingError.dataCorrupted` if the decoded value does not
    ///   match any JSON type or exceeds the maximum nesting depth.
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if container.decodeNil() {
            self = .null
            return
        }

        if !decoder.userInfo.isEmpty, decoder.userInfo[MCPJSON.strictJSONKey] as? Bool == true {
            // Strict JSON never coerces Bool/Int/Double into String or 0/1 into Bool, so
            // probe String then Bool before numeric types to minimize speculative throws.
            if let value = try? container.decode(String.self) {
                self = .string(value)
                return
            } else if let value = try? container.decode(Bool.self) {
                self = .bool(value)
                return
            } else if let value = try? container.decode(Int.self) {
                self = .int(value)
                return
            } else if let value = try? container.decode(Double.self) {
                self = .double(value)
                return
            }
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
            return
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
            return
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
            return
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
            return
        }

        let current = Self.decodingDepth.get()
        let nextDepth = (current > 0 ? current : (decoder.codingPath.count + Self.decodingDepthOffset.get())) + 1
        guard nextDepth <= Self.maximumCodingDepth else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription:
                        "Maximum JSON nesting depth of \(Self.maximumCodingDepth) exceeded"
                ))
        }
        self = try Self.decodingDepth.withValue(nextDepth) {
            do {
                return .object(try container.decode([String: Value].self))
            } catch DecodingError.typeMismatch(_, let context)
                where context.codingPath.count <= decoder.codingPath.count
            {
                // Not a JSON object at this level; fall through to try an array.
            }
            do {
                return .array(try container.decode([Value].self))
            } catch DecodingError.typeMismatch(_, let context)
                where context.codingPath.count <= decoder.codingPath.count
            {
                // Neither an object nor an array.
            }
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Value type not found")
        }
    }

    /// Encodes this value into the given encoder.
    ///
    /// Container nesting is bounded to 80 levels (including any enclosing
    /// containers on `encoder.codingPath`).
    ///
    /// - Parameter encoder: The encoder to write data to.
    /// - Throws: `EncodingError.invalidValue` if the value exceeds the maximum
    ///   nesting depth or contains a value the encoder cannot represent.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()

        func encodeContainer<C: Collection & Encodable>(_ value: C) throws {
            let current = Self.encodingDepth.get()
            let nextDepth = (current > 0 ? current : (encoder.codingPath.count + Self.encodingDepthOffset.get())) + 1
            guard nextDepth <= Self.maximumCodingDepth else {
                throw EncodingError.invalidValue(
                    self,
                    EncodingError.Context(
                        codingPath: encoder.codingPath,
                        debugDescription:
                            "Maximum JSON nesting depth of \(Self.maximumCodingDepth) exceeded"
                    ))
            }
            if value.isEmpty {
                try container.encode(value)
            } else {
                try Self.encodingDepth.withValue(nextDepth) {
                    try container.encode(value)
                }
            }
        }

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
            try encodeContainer(value)
        case .object(let value):
            try encodeContainer(value)
        }
    }
}

extension Value: CustomStringConvertible {
    public var description: String {
        enum DescriptionFrame {
            case array([Value], Int)
            case object([String: Value], Dictionary<String, Value>.Index, Bool)
        }

        @inline(__always)
        func appendShallow(_ value: Value, to output: inout String) -> DescriptionFrame? {
            switch value {
            case .null:
                return nil
            case .bool(let v):
                output.append(v.description)
                return nil
            case .int(let v):
                output.append(v.description)
                return nil
            case .double(let v):
                output.append(v.description)
                return nil
            case .string(let v):
                output.append(v.description)
                return nil
            case .array(let items):
                if items.isEmpty {
                    output.append("[]")
                    return nil
                }
                output.append("[")
                return .array(items, 0)
            case .object(let dict):
                if dict.isEmpty {
                    output.append("[:]")
                    return nil
                }
                output.append("[")
                return .object(dict, dict.startIndex, true)
            }
        }

        // Fast path for scalars and empty containers avoids allocating a work stack.
        var output = ""
        guard var frame = appendShallow(self, to: &output) else {
            return output
        }

        var stack: [DescriptionFrame] = []
        while true {
            switch frame {
            case .array(let items, var index):
                var descended = false
                while index < items.count {
                    if index > 0 { output.append(", ") }
                    let item = items[index]
                    index += 1
                    if let child = appendShallow(item, to: &output) {
                        stack.append(.array(items, index))
                        frame = child
                        descended = true
                        break
                    }
                }
                if descended { continue }
                output.append("]")

            case .object(let dict, var index, var isFirst):
                var descended = false
                while index < dict.endIndex {
                    if !isFirst { output.append(", ") }
                    isFirst = false
                    let (key, item) = dict[index]
                    dict.formIndex(after: &index)
                    output.append(key.debugDescription)
                    output.append(": ")
                    if let child = appendShallow(item, to: &output) {
                        stack.append(.object(dict, index, false))
                        frame = child
                        descended = true
                        break
                    }
                }
                if descended { continue }
                output.append("]")
            }

            guard let next = stack.popLast() else {
                return output
            }
            frame = next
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
