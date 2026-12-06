extension KeyedDecodingContainer {
    /// A flag the specification treats as `false` when absent: `true` only
    /// when present and `true`; `null` reads as `false`, any other type throws.
    func decodeFlag(forKey key: Key) throws -> Bool {
        try decodeIfPresent(Bool.self, forKey: key) ?? false
    }
}

extension KeyedEncodingContainer {
    /// Encodes a flag only when it is `true`.
    mutating func encodeFlag(_ flag: Bool, forKey key: Key) throws {
        if flag { try encode(true, forKey: key) }
    }
}
