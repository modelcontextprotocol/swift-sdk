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
}
