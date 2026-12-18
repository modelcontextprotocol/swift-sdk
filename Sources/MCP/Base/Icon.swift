import Foundation

/// An optionally-sized icon that can be displayed in a user interface.
///
/// Icons can be used to provide visual representation of tools, resources, prompts,
/// and other MCP entities.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/schema#icon
public struct Icon: Hashable, Codable, Sendable {
    /// The theme this icon is designed for.
    ///
    /// Open to new themes in minor releases; a `switch` needs a `default`. A theme
    /// the SDK does not know decodes as itself and round-trips losslessly.
    public struct Theme: RawRepresentable, Hashable, Codable, Sendable,
        CustomStringConvertible, ExpressibleByStringLiteral
    {
        /// The wire theme string.
        public let rawValue: String

        /// Creates a theme from its wire string.
        ///
        /// - Parameter rawValue: The wire theme string.
        public init(rawValue: String) {
            self.rawValue = rawValue
        }

        /// Creates a theme from a string literal.
        ///
        /// - Parameter value: The wire theme string.
        public init(stringLiteral value: String) {
            self.rawValue = value
        }

        /// The wire theme string.
        public var description: String { rawValue }

        /// An icon designed for light backgrounds.
        public static let light: Theme = "light"
        /// An icon designed for dark backgrounds.
        public static let dark: Theme = "dark"
    }

    /// A standard URI pointing to an icon resource.
    ///
    /// May be an HTTP/HTTPS URL or a `data:` URI with Base64-encoded image data.
    ///
    /// - Note: Consumers SHOULD take steps to ensure URLs serving icons are from
    ///   the same domain as the client/server or a trusted domain.
    /// - Note: Consumers SHOULD take appropriate precautions when consuming SVGs
    ///   as they can contain executable JavaScript.
    public var src: String

    /// Optional MIME type override if the source MIME type is missing or generic.
    ///
    /// For example: `"image/png"`, `"image/jpeg"`, or `"image/svg+xml"`.
    public var mimeType: String?

    /// Optional array of strings that specify sizes at which the icon can be used.
    ///
    /// Each string should be in WxH format (e.g., `"48x48"`, `"96x96"`) or `"any"`
    /// for scalable formats like SVG.
    ///
    /// If not provided, the client should assume that the icon can be used at any size.
    public var sizes: [String]?

    /// Optional specifier for the theme this icon is designed for.
    ///
    /// - ``Theme/light``: Icon is designed to be used with a light background.
    /// - ``Theme/dark``: Icon is designed to be used with a dark background.
    ///
    /// `nil` means the icon omitted `theme` and is usable with any theme. Unrecognized
    /// string values decode into ``Theme`` with their original ``Theme/rawValue`` and
    /// round-trip losslessly.
    public var theme: Theme?

    /// Creates a new icon.
    ///
    /// - Parameters:
    ///   - src: A standard URI pointing to an icon resource (HTTP/HTTPS URL or `data:` URI).
    ///   - mimeType: Optional MIME type override.
    ///   - sizes: Optional array of size strings (e.g., `["48x48", "96x96"]`).
    ///   - theme: Optional theme specifier.
    public init(
        src: String,
        mimeType: String? = nil,
        sizes: [String]? = nil,
        theme: Theme? = nil
    ) {
        self.src = src
        self.mimeType = mimeType
        self.sizes = sizes
        self.theme = theme
    }

    enum CodingKeys: String, CodingKey {
        case src, mimeType, sizes, theme
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        src = try container.decode(String.self, forKey: .src)
        mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType)
        sizes = try container.decodeIfPresent([String].self, forKey: .sizes)
        theme = try container.decodeIfPresent(Theme.self, forKey: .theme)
    }

    /// Fast-path construction from a `Value` tree matching `init(from:)`.
    /// Returns `nil` when any field has an unexpected type so callers fall back to `JSONDecoder`.
    init?(value: Value) {
        guard case .object(let fields) = value,
            let src = fields[CodingKeys.src.rawValue]?.stringValue
        else { return nil }
        let mimeType: String?
        if let raw = fields[CodingKeys.mimeType.rawValue], raw != .null {
            guard let string = raw.stringValue else { return nil }
            mimeType = string
        } else {
            mimeType = nil
        }
        let sizes: [String]?
        if let raw = fields[CodingKeys.sizes.rawValue], raw != .null {
            guard case .array(let items) = raw else { return nil }
            var parsed: [String] = []
            parsed.reserveCapacity(items.count)
            for item in items {
                guard let string = item.stringValue else { return nil }
                parsed.append(string)
            }
            sizes = parsed
        } else {
            sizes = nil
        }
        let theme: Theme?
        if let raw = fields[CodingKeys.theme.rawValue], raw != .null {
            guard let string = raw.stringValue else { return nil }
            theme = Theme(rawValue: string)
        } else {
            theme = nil
        }
        self.init(src: src, mimeType: mimeType, sizes: sizes, theme: theme)
    }
}
