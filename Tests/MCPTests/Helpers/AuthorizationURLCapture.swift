@preconcurrency import Foundation
import Testing

@testable import MCP

/// An authorization delegate that records each authorization URL and answers
/// with `code` and the URL's own `state`.
actor AuthorizationURLCapture: OAuthAuthorizationDelegate {
    let code: String
    private(set) var capturedURLs: [URL] = []

    init(code: String = "the-code") {
        self.code = code
    }

    /// The last authorization URL presented.
    var capturedURL: URL? { capturedURLs.last }

    /// The `scope` of the last authorization URL, split into its values.
    var capturedScopes: Set<String>? {
        capturedURL.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
            .queryItems?.first(where: { $0.name == "scope" })?.value
            .map { Set($0.split(separator: " ").map(String.init)) }
    }

    func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL {
        capturedURLs.append(url)
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let state = components?.queryItems?.first(where: { $0.name == "state" })?.value ?? ""
        return try #require(URL(string: "\(redirectURI.absoluteString)?code=\(code)&state=\(state)"))
    }
}
