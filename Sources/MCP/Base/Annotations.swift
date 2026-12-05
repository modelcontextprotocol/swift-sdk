import Foundation

/// The sender or recipient of messages and data in a conversation.
///
/// Frozen: no case is added in 1.x (every revision has `user` and `assistant` only).
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/prompts
public enum Role: String, Hashable, Codable, Sendable {
    /// A user message or content intended for end users.
    case user
    /// An assistant message or content intended for AI assistants.
    case assistant
}

/// Hints about how a client uses or displays a resource or content block.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/server/resources#annotations
public struct Annotations: Hashable, Codable, Sendable {
    /// An array indicating the intended audience(s) for this object. For example,
    /// `[.user, .assistant]` indicates content useful for both.
    public var audience: [Role]?
    /// A number from 0.0 to 1.0 indicating the importance of this object. A value of 1 means
    /// "most important" (effectively required), while 0 means "least important".
    public var priority: Double?
    /// An ISO 8601 formatted timestamp indicating when the object was last modified
    /// (for example `"2025-01-12T15:00:58Z"`).
    public var lastModified: String?

    /// Creates annotations.
    ///
    /// - Parameters:
    ///   - audience: See ``audience``.
    ///   - priority: See ``priority``.
    ///   - lastModified: See ``lastModified``.
    public init(
        audience: [Role]? = nil,
        priority: Double? = nil,
        lastModified: String? = nil
    ) {
        self.audience = audience
        self.priority = priority
        self.lastModified = lastModified
    }

    /// Renamed to ``Role``.
    @available(*, unavailable, renamed: "Role")
    public typealias Audience = Role
}
