/// The Model Context Protocol includes an optional ping mechanism that allows either party to verify that their counterpart is still responsive and the connection is alive.
///
/// `ping` exists only in the revisions that use the `initialize` handshake. 2026-07-28 removes it
/// ([SEP-2575](https://github.com/modelcontextprotocol/modelcontextprotocol/pull/2575)): a server that
/// serves stateless requests answers a stateless `ping` with -32601 (method not found), and
/// ``Client/ping()`` sends `server/discover` instead on a stateless connection.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/ping
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/changelog
public enum Ping: Method {
    public static let name: String = "ping"

    /// The result of `ping`.
    public struct Result: Hashable, Codable, Sendable {
        /// Optional metadata about this result.
        public var meta: Metadata?

        /// Creates a `ping` result.
        ///
        /// - Parameter meta: See ``meta``.
        public init(meta: Metadata? = nil) {
            self.meta = meta
        }

        private enum CodingKeys: String, CodingKey {
            case meta = "_meta"
        }
    }

    /// Creates a `ping` response.
    ///
    /// - Parameters:
    ///   - id: The ID of the request being answered.
    ///   - meta: Optional result metadata.
    /// - Returns: A success response carrying ``Result``.
    public static func response(id: ID, meta: Metadata? = nil) -> Response<Self> {
        Response(id: id, result: Result(meta: meta))
    }
}
