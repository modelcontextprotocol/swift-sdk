import Foundation

// MARK: - Unavailable 0.12.1 Data helpers

extension Data {
    /// Removed in 1.0: the SDK no longer provides RFC 2397 `data:` URL parsing.
    @available(*, unavailable, message: "data: URL helpers were removed; parse RFC 2397 strings in application code if needed")
    public static func isDataURL(string: String) -> Bool {
        fatalError()
    }

    /// Removed in 1.0: the SDK no longer provides RFC 2397 `data:` URL parsing.
    @available(*, unavailable, message: "data: URL helpers were removed; parse RFC 2397 strings in application code if needed")
    public static func parseDataURL(_ string: String) -> (mimeType: String, data: Data)? {
        fatalError()
    }

    /// Removed in 1.0: the SDK no longer provides RFC 2397 `data:` URL formatting.
    @available(*, unavailable, message: "data: URL helpers were removed; encode with base64EncodedString() or use typed Data content blocks")
    public func dataURLEncoded(mimeType: String? = nil) -> String {
        fatalError()
    }
}
