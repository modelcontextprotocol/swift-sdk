import Foundation

/// A block of content: in a tool result, a prompt message, or a sampling tool result.
///
/// No other case is added in 1.x: a kind from a later revision is ``unknown(type:_:)``.
///
/// Binary `image` and `audio` blocks decode `data` as standard RFC 4648 §4 base64 (accepting
/// ASCII whitespace and omitted trailing `=` padding). Per the MCP specification, non-standard
/// URL-safe base64 (`-`, `_`), invalid base64, or an embedded ``Resource/Content`` with both
/// or neither of `text` and `blob` throws `DecodingError.dataCorrupted` and fails decoding of
/// the containing result.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/tools#tool-result
public enum ContentBlock: Hashable, Sendable {
    /// Text content.
    case text(_ text: String, annotations: Annotations? = nil, meta: Metadata? = nil)
    /// Image content: the image's bytes, sent base64-encoded in `data`, and its MIME type.
    case image(_ data: Data, mimeType: String, annotations: Annotations? = nil, meta: Metadata? = nil)
    /// Audio content: the audio's bytes, sent base64-encoded in `data`, and its MIME type.
    case audio(_ data: Data, mimeType: String, annotations: Annotations? = nil, meta: Metadata? = nil)
    /// Embedded resource content (`EmbeddedResource` from the specification).
    case resource(_ content: Resource.Content, annotations: Annotations? = nil, meta: Metadata? = nil)
    /// A link to a resource; the server may not list it.
    case resourceLink(Resource)
    /// A block of a type the SDK does not know, from a later revision: its
    /// `type` and the whole block as received.
    ///
    /// It encodes back to the same JSON value, except that a number is read
    /// as an `Int` or a `Double`, so one outside their range or precision is
    /// rounded. The bytes can differ: key order, whitespace, string escapes
    /// and number formatting may change.
    case unknown(type: String, Value)

    /// The text string when this block is ``text(_:annotations:meta:)``; otherwise `nil`.
    public var textValue: String? {
        if case .text(let text, _, _) = self { return text }
        return nil
    }

    // MARK: - Unavailable 0.12.1 Tombstones

    /// Replaced by ``text(_:annotations:meta:)``.
    @available(*, unavailable, renamed: "text(_:annotations:meta:)")
    public static func text(
        text: String,
        annotations: Annotations? = nil,
        _meta: Metadata? = nil
    ) -> Self {
        fatalError()
    }

    /// Replaced by ``resource(_:annotations:meta:)``.
    @available(*, unavailable, renamed: "resource(_:annotations:meta:)")
    public static func resource(
        resource: Resource.Content,
        annotations: Annotations? = nil,
        _meta: Metadata? = nil
    ) -> Self {
        fatalError()
    }

    /// Replaced by ``resourceLink(_:)``.
    @available(*, unavailable, message: "Pass a Resource: .resourceLink(Resource(name:uri:...))")
    public static func resourceLink(
        uri: String,
        name: String,
        title: String? = nil,
        description: String? = nil,
        mimeType: String? = nil,
        annotations: Annotations? = nil
    ) -> Self {
        fatalError()
    }

    /// Replaced by ``image(_:mimeType:annotations:meta:)``.
    @available(*, unavailable, message: "Pass Data directly with .image(_:mimeType:annotations:meta:) instead")
    public static func image(
        data: String,
        mimeType: String,
        annotations: Annotations? = nil,
        _meta: Metadata? = nil
    ) -> Self {
        fatalError()
    }

    /// Replaced by ``audio(_:mimeType:annotations:meta:)``.
    @available(*, unavailable, message: "Pass Data directly with .audio(_:mimeType:annotations:meta:) instead")
    public static func audio(
        data: String,
        mimeType: String,
        annotations: Annotations? = nil,
        _meta: Metadata? = nil
    ) -> Self {
        fatalError()
    }

    /// Replaced by ``text(_:annotations:meta:)``.
    @available(*, unavailable, message: "Use .text(_:annotations:meta:); metadata: is now meta:")
    public static func text(_ text: String, metadata: Metadata? = nil) -> Self {
        fatalError()
    }

    /// Replaced by ``text(_:annotations:meta:)``.
    @available(*, unavailable, message: "Use .text(_:annotations:meta:); drop the text: label and rename metadata: to meta:")
    public static func text(text: String, metadata: Metadata? = nil) -> Self {
        fatalError()
    }

    /// Replaced by ``image(_:mimeType:annotations:meta:)``.
    @available(*, unavailable, message: "Pass Data directly with .image(_:mimeType:annotations:meta:)")
    public static func image(_ data: String, _ mimeType: String, metadata: Metadata? = nil) -> Self {
        fatalError()
    }

    /// Replaced by ``image(_:mimeType:annotations:meta:)``.
    @available(*, unavailable, message: "Pass Data directly with .image(_:mimeType:annotations:meta:)")
    public static func image(data: String, mimeType: String, metadata: Metadata? = nil) -> Self {
        fatalError()
    }

    /// Replaced by ``audio(_:mimeType:annotations:meta:)``.
    @available(*, unavailable, message: "Pass Data directly with .audio(_:mimeType:annotations:meta:)")
    public static func audio(_ data: String, _ mimeType: String, metadata: Metadata? = nil) -> Self {
        fatalError()
    }

    /// Replaced by ``audio(_:mimeType:annotations:meta:)``.
    @available(*, unavailable, message: "Pass Data directly with .audio(_:mimeType:annotations:meta:)")
    public static func audio(data: String, mimeType: String, metadata: Metadata? = nil) -> Self {
        fatalError()
    }
}

// MARK: - Codable

extension ContentBlock: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case text
        case data
        case mimeType
        case resource
        case annotations
        case meta = "_meta"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)

        switch type {
        case "text":
            let text = try container.decode(String.self, forKey: .text)
            let annotations = try container.decodeIfPresent(Annotations.self, forKey: .annotations)
            let meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            self = .text(text, annotations: annotations, meta: meta)
        case "image":
            let data = try container.decodeBase64(forKey: .data)
            let mimeType = try container.decode(String.self, forKey: .mimeType)
            let annotations = try container.decodeIfPresent(Annotations.self, forKey: .annotations)
            let meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            self = .image(data, mimeType: mimeType, annotations: annotations, meta: meta)
        case "audio":
            let data = try container.decodeBase64(forKey: .data)
            let mimeType = try container.decode(String.self, forKey: .mimeType)
            let annotations = try container.decodeIfPresent(Annotations.self, forKey: .annotations)
            let meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            self = .audio(data, mimeType: mimeType, annotations: annotations, meta: meta)
        case "resource":
            let content = try container.decode(Resource.Content.self, forKey: .resource)
            let annotations = try container.decodeIfPresent(Annotations.self, forKey: .annotations)
            let meta = try container.decodeIfPresent(Metadata.self, forKey: .meta)
            self = .resource(content, annotations: annotations, meta: meta)
        case "resource_link":
            let resource = try Resource(from: decoder)
            self = .resourceLink(resource)
        default:
            self = .unknown(type: type, try UnknownBlock.decode(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        if case .unknown(let type, let block) = self {
            try UnknownBlock.encode(block, kind: type, to: encoder)
            return
        }
        var container = encoder.container(keyedBy: CodingKeys.self)

        switch self {
        case .text(let text, let annotations, let meta):
            try container.encode("text", forKey: .type)
            try container.encode(text, forKey: .text)
            try container.encodeIfPresent(annotations, forKey: .annotations)
            try container.encodeIfPresent(meta, forKey: .meta)
        case .image(let data, let mimeType, let annotations, let meta):
            try container.encode("image", forKey: .type)
            try container.encodeBase64(data, forKey: .data)
            try container.encode(mimeType, forKey: .mimeType)
            try container.encodeIfPresent(annotations, forKey: .annotations)
            try container.encodeIfPresent(meta, forKey: .meta)
        case .audio(let data, let mimeType, let annotations, let meta):
            try container.encode("audio", forKey: .type)
            try container.encodeBase64(data, forKey: .data)
            try container.encode(mimeType, forKey: .mimeType)
            try container.encodeIfPresent(annotations, forKey: .annotations)
            try container.encodeIfPresent(meta, forKey: .meta)
        case .resource(let content, let annotations, let meta):
            try container.encode("resource", forKey: .type)
            try container.encode(content, forKey: .resource)
            try container.encodeIfPresent(annotations, forKey: .annotations)
            try container.encodeIfPresent(meta, forKey: .meta)
        case .resourceLink(let resource):
            try container.encode("resource_link", forKey: .type)
            try resource.encode(to: encoder)
        case .unknown:
            return
        }
    }
}

// MARK: - ExpressibleByStringLiteral

extension ContentBlock: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) {
        self = .text(value)
    }
}

// MARK: - ExpressibleByStringInterpolation

extension ContentBlock: ExpressibleByStringInterpolation {
    public init(stringInterpolation: DefaultStringInterpolation) {
        self = .text(String(stringInterpolation: stringInterpolation))
    }
}
