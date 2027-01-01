#if canImport(Security) && HTTPClient
import Testing

@testable import ProtocolSnippets

@Suite("Keychain authorization snippet")
struct KeychainSnippetTests {
    @Test("Constructs an authorizer with persistent storage")
    func constructsAuthorizer() {
        let configuration = dpopConfiguration { url in url }
        _ = keychainAuthorizer(configuration: configuration)
    }
}
#endif
