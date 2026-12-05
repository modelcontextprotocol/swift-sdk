@testable import MCP

extension Client.Configuration {
    /// Strict mode over the `initialize` handshake.
    static let strictHandshake = Client.Configuration(isStrict: true, protocolMode: .handshake)
}
