import Foundation

// MCP Apps (SEP-1865) on the server: the views that `serveAppResources`
// serves. The wire types are in Base/AppTypes.swift.

/// A view that a server serves: an HTML document at a `ui://` URI, with its
/// metadata.
///
/// The server lists it with ``ui`` on the `resources/list` entry, and
/// reads it with ``ui`` on the content item, so that a host can review the
/// metadata before it reads the view.
public struct UIResource: Hashable, Sendable {
    /// The content type of a view: an HTML5 document.
    public static let mimeType = "text/html;profile=mcp-app"

    /// The URI of the view. It starts with `ui://`, in lowercase.
    public let uri: String
    /// The name of the view.
    public var name: String
    /// The human-readable title of the view.
    public var title: String?
    /// What the view does.
    public var description: String?
    /// The HTML document.
    public var body: Body
    /// The security and rendering configuration of the view.
    public var ui: UIResourceMetadata?

    /// The HTML document of a view: text, or bytes sent base64-encoded.
    ///
    /// The same type as the body of the view's content item.
    public typealias Body = Resource.Content.Body

    /// A view that is not valid.
    public struct ValidationError: Error, LocalizedError, Hashable, Sendable, CustomStringConvertible {
        /// What is wrong.
        public let message: String
        /// A textual description of the error.
        public var description: String { message }
        /// The message, for `localizedDescription`.
        public var errorDescription: String? { message }

        /// Creates a UI resource validation error.
        ///
        /// - Parameter message: A human-readable description of what is wrong.
        public init(_ message: String) {
            self.message = message
        }
    }

    /// Creates a view.
    ///
    /// - Parameters:
    ///   - uri: See ``uri``.
    ///   - name: See ``name``.
    ///   - body: See ``body``.
    ///   - title: See ``title``.
    ///   - description: See ``description``.
    ///   - ui: See ``ui``.
    /// - Throws: ``ValidationError`` when `uri` does not start with `ui://`
    ///   (lowercase) or has nothing after it.
    public init(
        uri: String, name: String, body: Body, title: String? = nil, description: String? = nil,
        ui: UIResourceMetadata? = nil
    ) throws {
        let scheme = "ui://"
        // Lowercase, as the extension writes it: views are looked up by the
        // exact URI.
        guard uri.count > scheme.count, uri.hasPrefix(scheme) else {
            throw ValidationError("\(uri) is not a ui:// URI")
        }
        self.uri = uri
        self.name = name
        self.title = title
        self.description = description
        self.body = body
        self.ui = ui
    }

    /// Creates a view from an HTML document as text.
    ///
    /// - Parameters:
    ///   - uri: See ``uri``.
    ///   - name: See ``name``.
    ///   - html: The HTML document text for ``body``.
    ///   - title: See ``title``.
    ///   - description: See ``description``.
    ///   - ui: See ``ui``.
    /// - Throws: ``ValidationError`` when `uri` does not start with `ui://`
    ///   (lowercase) or has nothing after it.
    public init(
        uri: String, name: String, html: String, title: String? = nil, description: String? = nil,
        ui: UIResourceMetadata? = nil
    ) throws {
        try self.init(uri: uri, name: name, body: .text(html), title: title, description: description, ui: ui)
    }

    /// The `resources/list` entry of the view.
    ///
    /// - Complexity: O(*n*) in the size of ``ui`` (encodes ``ui`` through JSON
    ///   when non-`nil`).
    public var listing: Resource {
        var resource = Resource(
            name: name, uri: uri, title: title, description: description, mimeType: Self.mimeType)
        resource.ui = ui
        return resource
    }

    /// The `resources/read` content item of the view.
    ///
    /// - Complexity: O(*n*) in the size of ``ui`` (encodes ``ui`` through JSON
    ///   when non-`nil`).
    public var content: Resource.Content {
        var content = Resource.Content(uri: uri, body: body, mimeType: Self.mimeType)
        content.ui = ui
        return content
    }
}

/// The views of ``Server/serveAppResources(_:listsInResources:)``, held in
/// memory.
struct AppResourceCatalog: Sendable {
    private let resources: [UIResource]
    private let byURI: [String: UIResource]
    private let pageSize: Int

    /// The views, in order. A later view with the URI of an earlier one
    /// replaces it.
    init(_ resources: [UIResource], pageSize: Int = 100) {
        var seen = Set<String>()
        self.resources = resources.reversed().filter { seen.insert($0.uri).inserted }.reversed()
        byURI = Dictionary(resources.map { ($0.uri, $0) }) { _, later in later }
        self.pageSize = max(1, pageSize)
    }

    func read(uri: String) -> ReadResource.Result? {
        byURI[uri].map { ReadResource.Result(contents: [$0.content]) }
    }

    func list(cursor: String?) throws -> ListResources.Result {
        var start = 0
        if let cursor {
            guard let offset = Int(cursor), offset >= 0, offset <= resources.count else {
                throw MCPError.invalidParams("Invalid cursor")
            }
            start = offset
        }
        let end = min(resources.count, start + pageSize)
        return ListResources.Result(
            resources: resources[start..<end].map(\.listing), nextCursor: end < resources.count ? String(end) : nil)
    }
}

extension Server {
    /// Serves the views `resources` (SEP-1865). Call before ``start(transport:)``; a later call before startup replaces them.
    ///
    /// The server declares the `io.modelcontextprotocol/ui` extension and the
    /// `resources` capability. A `resources/read` of a view is answered
    /// before the application's handler; other URIs, including other
    /// `ui://` URIs, go to the application's handler. With
    /// `listsInResources`, `resources/list` includes the views: the first page
    /// is the application handler's first page and the views' first page,
    /// and the cursors are the server's own. Without it, hosts find the views
    /// only through the tools' ``Tool/ui``. A later view with the URI of an
    /// earlier one replaces it. Call before `start(transport:)`; a second call
    /// before startup replaces the views. This always advertises the MCP Apps
    /// extension, even when capability derivation is disabled.
    ///
    /// Give each tool that renders a view a ``Tool/ui`` with the view's URI,
    /// and results with meaningful `content` for hosts without views.
    ///
    /// - Parameters:
    ///   - resources: The UI resources to serve. A later view with the same URI
    ///     replaces an earlier one.
    ///   - listsInResources: Whether `resources/list` includes the views alongside
    ///     application resources. Defaults to `true`.
    public func serveAppResources(_ resources: [UIResource], listsInResources: Bool = true) {
        precondition(!isRunning, "Register app resources before starting the server")
        installAppResources(AppResourceCatalog(resources), listInResources: listsInResources)
    }
}
