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
    /// Frozen in 1.x: no case is added in a 1.x release, so switches over
    /// `Theme` stay exhaustive (the 2025-11-25 schema defines `"light"` and
    /// `"dark"`, matching CSS `prefers-color-scheme`). If a peer sends another
    /// string, ``Icon/init(from:)`` decodes ``Icon/theme`` as `nil` instead of
    /// failing the enclosing listing; the icon then reads as usable with any
    /// theme, compares equal to one with no theme, and omits `theme` if encoded
    /// again.
    public enum Theme: String, Hashable, Codable, Sendable {
        /// An icon designed for light backgrounds.
        case light
        /// An icon designed for dark backgrounds.
        case dark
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
    /// - `light`: Icon is designed to be used with a light background
    /// - `dark`: Icon is designed to be used with a dark background
    ///
    /// `nil` means either that the icon omitted `theme` or that the peer sent a
    /// string outside ``Theme`` (for example from a newer protocol revision or
    /// a custom value). Either way, treat the icon as usable with any theme, as
    /// the specification says for an icon without a theme. Because unrecognized
    /// strings decode to `nil`, such an icon compares equal to one with no
    /// theme and omits `theme` if encoded again.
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

    private enum CodingKeys: String, CodingKey {
        case src, mimeType, sizes, theme
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        src = try container.decode(String.self, forKey: .src)
        mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType)
        sizes = try container.decodeIfPresent([String].self, forKey: .sizes)
        // A theme from a later revision reads as no theme, so one icon can't fail a listing.
        theme = try container.decodeIfPresent(String.self, forKey: .theme).flatMap(Theme.init(rawValue:))
    }
}
