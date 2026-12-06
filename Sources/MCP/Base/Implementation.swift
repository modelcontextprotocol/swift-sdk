/// The name, version and display details of an MCP client or server.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle#initialization
public struct Implementation: Hashable, Codable, Sendable {
    /// The implementation name.
    public var name: String
    /// The implementation version.
    public var version: String
    /// A human-readable title for display.
    public var title: String?
    /// What the implementation does, for display.
    public var description: String?
    /// A URL for the implementation's website or documentation.
    public var websiteURL: String?
    /// Sized icons for display in a user interface.
    public var icons: [Icon]?

    /// Renamed to ``websiteURL``.
    @available(*, unavailable, renamed: "websiteURL")
    public var websiteUrl: String? {
        get { fatalError() }
        set { fatalError() }
    }

    /// Creates implementation information.
    ///
    /// - Parameters:
    ///   - name: See ``name``.
    ///   - version: See ``version``.
    ///   - title: See ``title``.
    ///   - description: See ``description``.
    ///   - websiteURL: See ``websiteURL``.
    ///   - icons: See ``icons``.
    public init(
        name: String,
        version: String,
        title: String? = nil,
        description: String? = nil,
        websiteURL: String? = nil,
        icons: [Icon]? = nil
    ) {
        self.name = name
        self.version = version
        self.title = title
        self.description = description
        self.websiteURL = websiteURL
        self.icons = icons
    }

    /// Replaced by ``init(name:version:title:description:websiteURL:icons:)``.
    @available(*, unavailable, renamed: "init(name:version:title:description:websiteURL:icons:)")
    public init(
        name: String,
        version: String,
        title: String? = nil,
        description: String? = nil,
        websiteUrl: String? = nil,
        icons: [Icon]? = nil
    ) {
        fatalError()
    }

    private enum CodingKeys: String, CodingKey {
        case name, title, version, description
        case websiteURL = "websiteUrl"
        case icons
    }
}
