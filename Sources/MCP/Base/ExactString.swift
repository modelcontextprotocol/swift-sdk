// Matching of strings a peer chose: ids, tokens, method names, keys.
//
// Swift `String` equality is Unicode canonical equivalence: "\u{E9}" equals
// "e\u{301}", and U+212A KELVIN SIGN equals "K". JSON-RPC peers in other
// languages compare a string's code points, so a string that selects a
// request, a task or a handler matches only the same code points here too.

extension StringProtocol {
    /// Whether the two strings have the same Unicode scalars.
    ///
    /// Unlike `==`, a canonically equivalent but different spelling does not
    /// match. A valid string has one UTF-8 encoding per scalar sequence,
    /// which a native string stores, so the bytes are compared without
    /// decoding.
    ///
    /// - Complexity: O(*n*), where *n* is the length of the strings in UTF-8.
    func isExactly(_ other: some StringProtocol) -> Bool {
        utf8.count == other.utf8.count && utf8.elementsEqual(other.utf8)
    }
}

extension String {
    /// Hashes the string's UTF-8 bytes, which agrees with `isExactly(_:)`.
    ///
    /// The bytes are the same for every representation of the string,
    /// including one bridged from Objective-C.
    func hashExactly(into hasher: inout Hasher) {
        var string = self
        string.withUTF8 { bytes in
            hasher.combine(bytes.count)
            hasher.combine(bytes: UnsafeRawBufferPointer(bytes))
        }
    }
}

/// A string that matches only the same Unicode scalars, as the key of a
/// table that a peer's string selects from.
struct ExactString: Hashable, Sendable, CustomStringConvertible {
    /// The string.
    let value: String

    init(_ value: String) {
        self.value = value
    }

    var description: String { value }

    static func == (lhs: ExactString, rhs: ExactString) -> Bool {
        lhs.value.isExactly(rhs.value)
    }

    func hash(into hasher: inout Hasher) {
        value.hashExactly(into: &hasher)
    }
}

extension Dictionary where Key == String {
    /// The value for `key` when the stored key has the same Unicode scalars;
    /// `nil` for a key that is only canonically equivalent.
    func exactValue(forKey key: String) -> Value? {
        guard let index = index(forKey: key), self[index].key.isExactly(key) else { return nil }
        return self[index].value
    }
}
