import Foundation
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@Suite("HTTP client transport configuration")
struct HTTPClientTransportConfigurationTests {
    // Server-to-client replies need a connection while each call holds one
    // for its response.
    @Test("The default configuration allows many connections per host")
    func connectionLimit() {
        let configuration = HTTPClientTransport.defaultConfiguration
        #expect(configuration.httpMaximumConnectionsPerHost == HTTPClientTransport.defaultMaximumConnectionsPerHost)
        #expect(HTTPClientTransport.defaultMaximumConnectionsPerHost >= 32)
    }

    // A server may send nothing until a tool finishes. The system's 60 seconds
    // would end the call, whatever timeout the client allows.
    @Test("The default configuration has a long idle timeout")
    func idleTimeout() {
        let configuration = HTTPClientTransport.defaultConfiguration
        #expect(configuration.timeoutIntervalForRequest == HTTPClientTransport.listenIdleTimeout)
    }

    // JSON-RPC responses are never cacheable; the default session would
    // otherwise read and write the shared on-disk cache for every request.
    @Test("The default configuration turns off the URL cache")
    func cacheOff() {
        let configuration = HTTPClientTransport.defaultConfiguration
        #expect(configuration.urlCache == nil)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test("The default configuration leaves cookie handling at the system defaults")
    func cookiesUnchanged() {
        let system = URLSessionConfiguration.default
        let configuration = HTTPClientTransport.defaultConfiguration
        #expect(configuration.httpShouldSetCookies == system.httpShouldSetCookies)
        #expect(configuration.httpCookieAcceptPolicy == system.httpCookieAcceptPolicy)
        #expect(configuration.httpCookieStorage === system.httpCookieStorage)
    }
}
