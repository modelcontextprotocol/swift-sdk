@testable import MCP

/// The method `M` with a raw `Value` result, so a test server can answer `M` with JSON that
/// `M.Result` refuses, as a peer could send it.
///
/// Register it with `server.setHandler(for: RawResult<ReadResource>.self) { _, _ in ... }`; the
/// client still decodes the reply as `M.Result`.
enum RawResult<M: MCP.Method>: MCP.Method {
    static var name: String { M.name }
    typealias Parameters = M.Parameters
    typealias Result = Value
}
