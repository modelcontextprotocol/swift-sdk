import struct Foundation.UUID

/// A unique identifier for a request.
///
/// A JSON-RPC 2.0 id is a JSON string or number (§4), and two ids are the
/// same id when their JSON values are: `.string("1")` and `.number(1)` are
/// different ids, and so are two strings with different Unicode scalars.
/// Equality and hashing compare a string's scalars exactly, unlike Swift
/// `String` equality, which treats canonically equivalent spellings such as
/// `"\u{E9}"` and `"e\u{301}"` as equal. Peers in other languages compare
/// the scalars, and so do the transports' routing keys.
///
/// Frozen: no case is added in 1.x (a JSON-RPC 2.0 ID is a string or a number).
///
/// - SeeAlso: https://www.jsonrpc.org/specification#request_object
public enum ID: Hashable, Sendable {
    /// A string ID.
    case string(String)

    /// A number ID.
    case number(Int)

    /// A random string ID generated from a UUID.
    public static var random: ID {
        return .string(UUID().uuidString)
    }
}

// MARK: - Equatable and Hashable

extension ID {
    /// Returns whether two IDs are the same JSON-RPC id: numbers that are
    /// equal, or strings with the same Unicode scalars.
    ///
    /// - Parameters:
    ///   - lhs: An ID to compare.
    ///   - rhs: Another ID to compare.
    /// - Returns: `true` if both IDs are equal numbers or strings with the
    ///   same Unicode scalars; otherwise, `false`.
    /// - Complexity: O(*n*), where *n* is the length of the strings in UTF-8.
    public static func == (lhs: ID, rhs: ID) -> Bool {
        switch (lhs, rhs) {
        case (.number(let lhs), .number(let rhs)):
            return lhs == rhs
        case (.string(let lhs), .string(let rhs)):
            return lhs.isExactly(rhs)
        case (.number, .string), (.string, .number):
            return false
        }
    }

    /// Hashes the case and the number, or the string's UTF-8 bytes, so IDs
    /// that are equal hash alike.
    ///
    /// - Parameter hasher: The hasher to use when combining the components of this ID.
    public func hash(into hasher: inout Hasher) {
        switch self {
        case .number(let number):
            hasher.combine(0)
            hasher.combine(number)
        case .string(let string):
            hasher.combine(1)
            string.hashExactly(into: &hasher)
        }
    }
}

// MARK: - ExpressibleByStringLiteral

extension ID: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) {
        self = .string(value)
    }
}

// MARK: - ExpressibleByIntegerLiteral

extension ID: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) {
        self = .number(value)
    }
}

// MARK: - CustomStringConvertible

extension ID: CustomStringConvertible {
    public var description: String {
        switch self {
        case .string(let str): return str
        case .number(let num): return String(num)
        }
    }
}

// MARK: - Codable

extension ID: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let number = try? container.decode(Int.self) {
            self = .number(number)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "ID must be string or number")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let str): try container.encode(str)
        case .number(let num): try container.encode(num)
        }
    }
}
