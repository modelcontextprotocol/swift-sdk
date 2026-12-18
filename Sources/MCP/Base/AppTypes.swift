import Foundation

// MCP Apps (SEP-1865): a server delivers interactive HTML views as `ui://`
// resources, and its tools refer to them in `_meta.ui`. The specification is
// the `io.modelcontextprotocol/ui` extension: modelcontextprotocol/ext-apps
// at v2.0.4 (7af9a75d), specification/draft/apps.mdx. This file has the wire
// types. The View-Host bridge (`ui/*` messages) is not implemented.

extension ExtensionID {
    /// The MCP Apps extension (SEP-1865).
    public static let ui = "io.modelcontextprotocol/ui"
}

/// The settings of the MCP Apps extension that a client (a host) declares in
/// `capabilities.extensions`.
public struct UIExtensionSettings: Hashable, Codable, Sendable {
    /// The content types of the views that the host renders, such as
    /// ``UIResource/mimeType``.
    public var mimeTypes: [String]

    /// Creates the settings.
    ///
    /// The default is the HTML views of the specification.
    ///
    /// - Parameter mimeTypes: See ``mimeTypes``.
    public init(mimeTypes: [String] = [UIResource.mimeType]) {
        self.mimeTypes = mimeTypes
    }

    /// MCP Apps extension settings supporting the specification's HTML views
    /// (``UIResource/mimeType``).
    public static let enabled = UIExtensionSettings()

    /// Creates MCP Apps extension settings for the given view MIME types.
    ///
    /// - Parameter mimeTypes: The content types of views the host renders.
    /// - Returns: Settings declaring the MCP Apps extension with `mimeTypes`.
    public static func enabled(mimeTypes: [String]) -> UIExtensionSettings {
        UIExtensionSettings(mimeTypes: mimeTypes)
    }

    /// Creates settings from a capabilities `extensions` dictionary, or returns
    /// `nil` when it does not declare the extension with an object.
    ///
    /// Entries of `mimeTypes` that are not strings are ignored.
    ///
    /// - Parameter extensions: The capabilities `extensions` dictionary to read from.
    public init?(extensions: [String: Value]?) {
        guard let value = extensions?[ExtensionID.ui]?.objectValue else { return nil }
        mimeTypes = value["mimeTypes"]?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    /// Returns whether the host renders views of `mimeType`.
    ///
    /// - Parameter mimeType: The view MIME type to check.
    /// - Returns: `true` if ``mimeTypes`` contains `mimeType`; otherwise, `false`.
    public func supports(_ mimeType: String = UIResource.mimeType) -> Bool {
        mimeTypes.contains(mimeType)
    }

    /// The settings as the value of `extensions[ExtensionID.ui]`.
    var value: Value {
        ["mimeTypes": .array(mimeTypes.map(Value.string))]
    }
}

extension Client.Capabilities {
    /// The MCP Apps extension settings in ``extensions``; `nil` when the
    /// client does not declare the extension.
    ///
    /// Set it to declare the extension; setting it replaces the extension's
    /// settings object.
    ///
    /// - Complexity: O(*n*), where *n* is the number of entries in `mimeTypes`;
    ///   reads and decodes ``extensions`` on each access.
    public var ui: UIExtensionSettings? {
        get { UIExtensionSettings(extensions: extensions) }
        set {
            var updated = extensions ?? [:]
            updated[ExtensionID.ui] = newValue?.value
            extensions = updated.isEmpty ? nil : updated
        }
    }
}

// MARK: - Resource metadata

/// The `_meta.ui` of a view resource: its security and rendering
/// configuration.
///
/// It can be on the `resources/list` entry, on the `resources/read` content
/// item, or on both. The content item's value takes precedence. Decoding is
/// lenient: a field of the wrong type is read as absent.
public struct UIResourceMetadata: Hashable, Codable, Sendable {
    /// The external origins that the view uses. `nil` means the restrictive
    /// default policy, ``CSP/restrictiveDefault``.
    public var csp: CSP?
    /// The browser features that the view asks for. A host can refuse them.
    public var permissions: Permissions?
    /// A dedicated origin for the view. The format is host-specific.
    public var domain: String?
    /// Whether the host shows a border and background. `nil` lets the host
    /// decide.
    public var prefersBorder: Bool?

    /// Creates resource metadata.
    ///
    /// - Parameters:
    ///   - csp: See ``csp``.
    ///   - permissions: See ``permissions``.
    ///   - domain: See ``domain``.
    ///   - prefersBorder: See ``prefersBorder``.
    public init(csp: CSP? = nil, permissions: Permissions? = nil, domain: String? = nil, prefersBorder: Bool? = nil) {
        self.csp = csp
        self.permissions = permissions
        self.domain = domain
        self.prefersBorder = prefersBorder
    }

    /// The Content Security Policy for the view: ``CSP/contentSecurityPolicy`` of
    /// ``csp``, or ``CSP/restrictiveDefault`` when ``csp`` is `nil`.
    ///
    /// - Complexity: O(*n*), where *n* is the number of declared domains in ``csp``
    ///   (or O(1) when ``csp`` is `nil`); builds the policy string on each read.
    public var contentSecurityPolicy: String {
        csp?.contentSecurityPolicy ?? CSP.restrictiveDefault
    }

    private enum CodingKeys: String, CodingKey {
        case csp, permissions, domain, prefersBorder
    }

    static let keys = ["csp", "permissions", "domain", "prefersBorder"]

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        csp = (try? container.decodeIfPresent(CSP.self, forKey: .csp)) ?? nil
        permissions = (try? container.decodeIfPresent(Permissions.self, forKey: .permissions)) ?? nil
        domain = (try? container.decodeIfPresent(String.self, forKey: .domain)) ?? nil
        prefersBorder = (try? container.decodeIfPresent(Bool.self, forKey: .prefersBorder)) ?? nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(csp, forKey: .csp)
        try container.encodeIfPresent(permissions, forKey: .permissions)
        try container.encodeIfPresent(domain, forKey: .domain)
        try container.encodeIfPresent(prefersBorder, forKey: .prefersBorder)
    }

    /// The external origins of a view, from which a host builds the view's
    /// Content Security Policy.
    ///
    /// An origin can have a wildcard subdomain, such as
    /// `https://*.example.com`. An empty or `nil` list allows no external
    /// origin.
    public struct CSP: Hashable, Codable, Sendable {
        /// The origins of network requests (fetch, XHR, WebSocket):
        /// `connect-src`.
        public var connectDomains: [String]?
        /// The origins of scripts, styles, images, fonts and media:
        /// `script-src`, `style-src`, `img-src`, `font-src` and `media-src`.
        public var resourceDomains: [String]?
        /// The origins of nested frames: `frame-src`.
        public var frameDomains: [String]?
        /// The allowed base URIs of the document: `base-uri`.
        public var baseURIDomains: [String]?

        /// Creates an empty origin configuration allowing no external origins.
        public init() {
            self.connectDomains = nil
            self.resourceDomains = nil
            self.frameDomains = nil
            self.baseURIDomains = nil
        }

        /// Creates the origins of a view.
        ///
        /// - Parameters:
        ///   - connectDomains: See ``connectDomains``.
        ///   - resourceDomains: See ``resourceDomains``.
        ///   - frameDomains: See ``frameDomains``.
        ///   - baseURIDomains: See ``baseURIDomains``.
        public init(
            connectDomains: [String]? = nil, resourceDomains: [String]? = nil, frameDomains: [String]? = nil,
            baseURIDomains: [String]? = nil
        ) {
            self.connectDomains = connectDomains
            self.resourceDomains = resourceDomains
            self.frameDomains = frameDomains
            self.baseURIDomains = baseURIDomains
        }

        /// The policy that a host must use for a view without `csp`.
        public static let restrictiveDefault = [
            "default-src 'none'",
            "script-src 'self' 'unsafe-inline'",
            "style-src 'self' 'unsafe-inline'",
            "img-src 'self' data:",
            "media-src 'self' data:",
            "object-src 'none'",
            "connect-src 'none'",
        ].joined(separator: "; ")

        /// The Content Security Policy for these origins, as the
        /// specification constructs it.
        ///
        /// The policy uses the declared sources as given, except that a source
        /// that contains whitespace, a control character, `;`, `,`, `'` or `"`
        /// is dropped, so that it cannot add a source keyword or a directive.
        /// A declared `*`, or a scheme such as `https:`, allows any origin: a
        /// host that does not trust the server's declarations filters
        /// ``connectDomains`` and the other lists first. A host can make the
        /// policy more restrictive, but must not allow more origins.
        ///
        /// - Complexity: O(*n*), where *n* is the number of declared domains;
        ///   filters and joins the policy string on each read.
        public var contentSecurityPolicy: String {
            func sources(_ domains: [String]?) -> String {
                (domains ?? []).filter(Self.isSafeSource).joined(separator: " ")
            }
            func directive(_ name: String, _ fixed: String, _ domains: [String]?) -> String {
                [name, fixed, sources(domains)].filter { !$0.isEmpty }.joined(separator: " ")
            }
            let frames = sources(frameDomains)
            let bases = sources(baseURIDomains)
            return [
                "default-src 'none'",
                directive("script-src", "'self' 'unsafe-inline'", resourceDomains),
                directive("style-src", "'self' 'unsafe-inline'", resourceDomains),
                directive("connect-src", "'self'", connectDomains),
                directive("img-src", "'self' data:", resourceDomains),
                directive("font-src", "'self'", resourceDomains),
                directive("media-src", "'self' data:", resourceDomains),
                "frame-src " + (frames.isEmpty ? "'none'" : frames),
                "object-src 'none'",
                "base-uri " + (bases.isEmpty ? "'self'" : bases),
            ].joined(separator: "; ")
        }

        static func isSafeSource(_ source: String) -> Bool {
            !source.isEmpty
                && !source.unicodeScalars.contains {
                    $0.properties.isWhitespace || $0.properties.generalCategory == .control
                        || ";,'\"".unicodeScalars.contains($0)
                }
        }

        private enum CodingKeys: String, CodingKey {
            case connectDomains, resourceDomains, frameDomains
            case baseURIDomains = "baseUriDomains"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            func strings(_ key: CodingKeys) -> [String]? {
                ((try? container.decodeIfPresent([Value].self, forKey: key)) ?? nil)?
                    .compactMap(\.stringValue)
            }
            connectDomains = strings(.connectDomains)
            resourceDomains = strings(.resourceDomains)
            frameDomains = strings(.frameDomains)
            baseURIDomains = strings(.baseURIDomains)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(connectDomains, forKey: .connectDomains)
            try container.encodeIfPresent(resourceDomains, forKey: .resourceDomains)
            try container.encodeIfPresent(frameDomains, forKey: .frameDomains)
            try container.encodeIfPresent(baseURIDomains, forKey: .baseURIDomains)
        }
    }

    /// The browser features that a view asks for. On the wire, each feature
    /// is a key with an empty object. Decoding also accepts `true`; other
    /// values do not ask.
    public struct Permissions: Hashable, Codable, Sendable, ExpressibleByArrayLiteral {
        /// A single browser permission descriptor used to construct
        /// ``UIResourceMetadata/Permissions`` from an array or array literal.
        ///
        /// Open type: new static members can appear in minor releases.
        public struct Permission: Hashable, Sendable {
            fileprivate enum Storage: Hashable, Sendable {
                case camera
                case microphone
                case geolocation
                case clipboardWrite
            }

            fileprivate let storage: Storage

            private init(_ storage: Storage) {
                self.storage = storage
            }

            /// Requests camera access (`camera`).
            public static let camera = Permission(.camera)
            /// Requests microphone access (`microphone`).
            public static let microphone = Permission(.microphone)
            /// Requests location access (`geolocation`).
            public static let geolocation = Permission(.geolocation)
            /// Requests clipboard write access (`clipboard-write`).
            public static let clipboardWrite = Permission(.clipboardWrite)
        }

        /// The camera: Permissions Policy `camera`.
        public var camera: Bool
        /// The microphone: Permissions Policy `microphone`.
        public var microphone: Bool
        /// The location: Permissions Policy `geolocation`.
        public var geolocation: Bool
        /// Writing to the clipboard: Permissions Policy `clipboard-write`.
        public var clipboardWrite: Bool

        /// Creates permissions with no browser features requested.
        public init() {
            self.camera = false
            self.microphone = false
            self.geolocation = false
            self.clipboardWrite = false
        }

        /// Creates the features of a view.
        ///
        /// - Parameters:
        ///   - camera: See ``camera``.
        ///   - microphone: See ``microphone``.
        ///   - geolocation: See ``geolocation``.
        ///   - clipboardWrite: See ``clipboardWrite``.
        public init(camera: Bool = false, microphone: Bool = false, geolocation: Bool = false, clipboardWrite: Bool = false)
        {
            self.camera = camera
            self.microphone = microphone
            self.geolocation = geolocation
            self.clipboardWrite = clipboardWrite
        }

        /// Creates permissions from an array of permission descriptors.
        ///
        /// - Parameter permissions: The browser features to request.
        public init(_ permissions: [Permission]) {
            self.init()
            for permission in permissions {
                switch permission.storage {
                case .camera: camera = true
                case .microphone: microphone = true
                case .geolocation: geolocation = true
                case .clipboardWrite: clipboardWrite = true
                }
            }
        }

        /// Creates permissions from an array literal of permission descriptors.
        ///
        /// - Parameter elements: The browser features to request.
        public init(arrayLiteral elements: Permission...) {
            self.init(elements)
        }

        /// The Permissions Policy features of the requested permissions, for
        /// the `allow` attribute of the view's frame.
        public var policyFeatures: [String] {
            [
                (camera, "camera"), (microphone, "microphone"), (geolocation, "geolocation"),
                (clipboardWrite, "clipboard-write"),
            ].filter(\.0).map(\.1)
        }

        private enum CodingKeys: String, CodingKey {
            case camera, microphone, geolocation, clipboardWrite
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            func requested(_ key: CodingKeys) -> Bool {
                guard let value = try? container.decodeIfPresent(Value.self, forKey: key) else { return false }
                switch value {
                case .object, .bool(true): return true
                default: return false
                }
            }
            camera = requested(.camera)
            microphone = requested(.microphone)
            geolocation = requested(.geolocation)
            clipboardWrite = requested(.clipboardWrite)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            for (requested, key) in [
                (camera, CodingKeys.camera), (microphone, .microphone), (geolocation, .geolocation),
                (clipboardWrite, .clipboardWrite),
            ] where requested {
                try container.encode([String: Value](), forKey: key)
            }
        }
    }
}

// MARK: - Tool metadata

/// The `_meta.ui` of a tool: the view that renders its results, and who can
/// call it.
///
/// Decoding is lenient: a field of the wrong type is read as absent, and
/// entries of `visibility` that are not strings are ignored.
public struct UIToolMetadata: Hashable, Codable, Sendable {
    /// The `ui://` URI of the view that renders the tool's results.
    public var resourceURI: String?
    /// Who can call the tool. `nil` means both ``Visibility/model`` and
    /// ``Visibility/app``.
    public var visibility: [Visibility]?

    /// Creates tool metadata.
    ///
    /// - Parameters:
    ///   - resourceURI: See ``resourceURI``.
    ///   - visibility: See ``visibility``.
    public init(resourceURI: String? = nil, visibility: [Visibility]? = nil) {
        self.resourceURI = resourceURI
        self.visibility = visibility
    }

    /// Who can call a tool.
    ///
    /// Open to values this SDK does not know.
    public struct Visibility: RawRepresentable, Hashable, Codable, Sendable, ExpressibleByStringLiteral,
        CustomStringConvertible
    {
        public let rawValue: String

        public init(rawValue: String) {
            self.rawValue = rawValue
        }

        public init(stringLiteral value: String) {
            self.rawValue = value
        }

        public var description: String { rawValue }

        /// The agent (the model) sees the tool and can call it.
        public static let model: Self = "model"
        /// The view can call the tool, from the same server connection only.
        public static let app: Self = "app"
    }

    /// The deprecated flat key of the view URI, `_meta["ui/resourceUri"]`.
    /// The SDK reads it and never writes it.
    static let legacyResourceUriKey = "ui/resourceUri"

    static let keys = ["resourceUri", "visibility"]

    private enum CodingKeys: String, CodingKey {
        case resourceURI = "resourceUri"
        case visibility
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        resourceURI = (try? container.decodeIfPresent(String.self, forKey: .resourceURI)) ?? nil
        visibility = ((try? container.decodeIfPresent([Value].self, forKey: .visibility)) ?? nil)?
            .compactMap(\.stringValue).map(Visibility.init(rawValue:))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(resourceURI, forKey: .resourceURI)
        try container.encodeIfPresent(visibility, forKey: .visibility)
    }
}

// MARK: - Accessors

extension Tool {
    /// The MCP Apps metadata in `_meta.ui`; `nil` when the tool has none.
    ///
    /// The getter reads the deprecated flat key `_meta["ui/resourceUri"]`
    /// when `_meta.ui` has no `resourceUri`. The setter writes the known
    /// fields of `_meta.ui`, keeps its other top-level keys, and removes the
    /// flat key. Setting `nil` removes `_meta.ui`.
    ///
    /// - Complexity: Decodes `_meta.ui` through JSON on each read, and encodes
    ///   on each write.
    public var ui: UIToolMetadata? {
        get {
            var ui: UIToolMetadata? = UIMetaField.read(meta)
            if ui?.resourceURI == nil, let legacy = meta?[UIToolMetadata.legacyResourceUriKey]?.stringValue {
                ui = UIToolMetadata(resourceURI: legacy, visibility: ui?.visibility)
            }
            return ui
        }
        set {
            UIMetaField.write(newValue, keys: UIToolMetadata.keys, into: &meta)
            UIMetaField.remove(UIToolMetadata.legacyResourceUriKey, from: &meta)
        }
    }

    /// Whether the agent sees the tool: its visibility includes
    /// ``UIToolMetadata/Visibility/model``, or it has no visibility.
    ///
    /// A host must not give the agent a tool for which this is `false`.
    ///
    /// - Complexity: Reads ``ui``, decoding `_meta.ui` through JSON on each read.
    public var isVisibleToModel: Bool {
        ui?.visibility?.contains(.model) ?? true
    }

    /// Whether a view can call the tool: its visibility includes
    /// ``UIToolMetadata/Visibility/app``, or it has no visibility.
    ///
    /// A host must refuse a view's `tools/call` of a tool for which this is
    /// `false`, and of any tool of another server.
    ///
    /// - Complexity: Reads ``ui``, decoding `_meta.ui` through JSON on each read.
    public var isCallableFromApp: Bool {
        ui?.visibility?.contains(.app) ?? true
    }
}

extension Resource {
    /// The MCP Apps metadata in `_meta.ui` of a `resources/list` entry; `nil`
    /// when it has none.
    ///
    /// The setter writes the known fields of `_meta.ui` and keeps its other
    /// top-level keys; `csp` and `permissions` are written as the SDK models
    /// them. Setting `nil` removes `_meta.ui`.
    ///
    /// - Complexity: Decodes `_meta.ui` through JSON on each read, and encodes
    ///   on each write.
    public var ui: UIResourceMetadata? {
        get { UIMetaField.read(meta) }
        set { UIMetaField.write(newValue, keys: UIResourceMetadata.keys, into: &meta) }
    }
}

extension Resource.Content {
    /// The MCP Apps metadata in `_meta.ui` of a `resources/read` content
    /// item; `nil` when it has none. It takes precedence over the
    /// `resources/list` entry's.
    ///
    /// The setter writes the known fields of `_meta.ui` and keeps its other
    /// top-level keys; `csp` and `permissions` are written as the SDK models
    /// them. Setting `nil` removes `_meta.ui`.
    ///
    /// - Complexity: Decodes `_meta.ui` through JSON on each read, and encodes
    ///   on each write.
    public var ui: UIResourceMetadata? {
        get { UIMetaField.read(meta) }
        set { UIMetaField.write(newValue, keys: UIResourceMetadata.keys, into: &meta) }
    }
}

/// Reads and writes `_meta.ui`. The raw `_meta` stays the source of truth.
private enum UIMetaField {
    static let key = "ui"

    static func read<T: Decodable>(_ meta: Metadata?) -> T? {
        guard let value = meta?[key], case .object = value, let data = try? MCPJSON.makeEncoder().encode(value) else {
            return nil
        }
        return try? MCPJSON.makeDecoder().decode(T.self, from: data)
    }

    static func write<T: Codable>(_ newValue: T?, keys: [String], into meta: inout Metadata?) {
        var fields = meta?.fields ?? [:]
        if let newValue, let encoded = (try? Value(encoding: newValue))?.objectValue {
            var ui = fields[key]?.objectValue ?? [:]
            for known in keys { ui[known] = nil }
            ui.merge(encoded) { _, new in new }
            fields[key] = .object(ui)
        } else {
            fields[key] = nil
        }
        set(fields, into: &meta)
    }

    static func remove(_ field: String, from meta: inout Metadata?) {
        guard var fields = meta?.fields, fields[field] != nil else { return }
        fields[field] = nil
        set(fields, into: &meta)
    }

    private static func set(_ fields: [String: Value], into meta: inout Metadata?) {
        guard !fields.isEmpty else {
            meta = nil
            return
        }
        var updated = meta ?? Metadata()
        updated.fields = fields
        meta = updated
    }
}

// MARK: - Presets

extension UIResourceMetadata.CSP: ExpressibleByArrayLiteral {
    /// A single Content Security Policy directive descriptor used to construct
    /// ``UIResourceMetadata/CSP`` from an array or array literal.
    ///
    /// Open type: new static members can appear in minor releases.
    public struct Directive: Hashable, Sendable {
        fileprivate enum Storage: Hashable, Sendable {
            case connect([String])
            case resources([String])
            case frames([String])
            case baseURIs([String])
        }

        fileprivate let storage: Storage

        private init(_ storage: Storage) {
            self.storage = storage
        }

        /// Allows network requests (`connect-src`) to `domains`.
        ///
        /// - Parameter domains: Origins for fetch, XHR, and WebSocket requests.
        /// - Returns: A directive adding `domains` to ``UIResourceMetadata/CSP/connectDomains``.
        public static func connect(_ domains: [String]) -> Directive {
            Directive(.connect(domains))
        }

        /// Allows scripts, styles, images, fonts, and media from `domains`.
        ///
        /// - Parameter domains: Origins for subresources.
        /// - Returns: A directive adding `domains` to ``UIResourceMetadata/CSP/resourceDomains``.
        public static func resources(_ domains: [String]) -> Directive {
            Directive(.resources(domains))
        }

        /// Allows nested frames (`frame-src`) from `domains`.
        ///
        /// - Parameter domains: Origins for nested frames.
        /// - Returns: A directive adding `domains` to ``UIResourceMetadata/CSP/frameDomains``.
        public static func frames(_ domains: [String]) -> Directive {
            Directive(.frames(domains))
        }

        /// Allows document base URIs (`base-uri`) from `domains`.
        ///
        /// - Parameter domains: Allowed base URI origins.
        /// - Returns: A directive adding `domains` to ``UIResourceMetadata/CSP/baseURIDomains``.
        public static func baseURIs(_ domains: [String]) -> Directive {
            Directive(.baseURIs(domains))
        }
    }

    /// Creates a Content Security Policy origin list from an array of directives.
    ///
    /// Repeated directives for the same category append their domains in order.
    ///
    /// - Parameter directives: The CSP directives to include.
    public init(_ directives: [Directive]) {
        self.init()
        for directive in directives {
            switch directive.storage {
            case .connect(let domains):
                if connectDomains == nil {
                    connectDomains = domains
                } else {
                    connectDomains?.append(contentsOf: domains)
                }
            case .resources(let domains):
                if resourceDomains == nil {
                    resourceDomains = domains
                } else {
                    resourceDomains?.append(contentsOf: domains)
                }
            case .frames(let domains):
                if frameDomains == nil {
                    frameDomains = domains
                } else {
                    frameDomains?.append(contentsOf: domains)
                }
            case .baseURIs(let domains):
                if baseURIDomains == nil {
                    baseURIDomains = domains
                } else {
                    baseURIDomains?.append(contentsOf: domains)
                }
            }
        }
    }

    /// Creates a Content Security Policy origin list from an array literal of directives.
    ///
    /// - Parameter elements: The CSP directives to include.
    public init(arrayLiteral elements: Directive...) {
        self.init(elements)
    }
}
