/// Identifies the caller of a request, such as the authenticated user, for binding tasks and
/// request state to it.
public struct PrincipalResolver: Sendable {
    private let resolve: @Sendable (Server.HandlerContext) async -> String?

    /// Creates a resolver; return `nil` when the request has no principal.
    public init(_ resolve: @escaping @Sendable (Server.HandlerContext) async -> String?) {
        self.resolve = resolve
    }

    /// The principal of the request `context` serves, or `nil`.
    public func principal(for context: Server.HandlerContext) async -> String? {
        await resolve(context)
    }
}
