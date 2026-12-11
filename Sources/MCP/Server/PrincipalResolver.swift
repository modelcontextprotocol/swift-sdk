/// Identifies the caller of a request, such as the authenticated user, for binding tasks and
/// request state to it and limiting `subscriptions/listen` streams per caller.
public struct PrincipalResolver: Sendable {
    private let resolve: @Sendable (Server.HandlerContext) async -> String?

    /// Creates a resolver from a closure.
    ///
    /// - Parameter resolve: A closure that returns the principal identifier for a
    ///   request context, or `nil` when the request has no principal.
    public init(_ resolve: @escaping @Sendable (Server.HandlerContext) async -> String?) {
        self.resolve = resolve
    }

    /// Returns the principal of the request that `context` serves, or `nil`.
    ///
    /// - Parameter context: The context of the incoming request.
    /// - Returns: The resolved principal identifier, or `nil` when the request
    ///   has no principal.
    public func principal(for context: Server.HandlerContext) async -> String? {
        await resolve(context)
    }
}
