import Foundation

#if HTTPClient && canImport(FoundationNetworking)
    import FoundationNetworking

    /// Records, for each request it answers, whether the session the request
    /// ran in had a URL cache.
    ///
    /// A request whose URL has `redirect_uri` and `state` query items gets a
    /// 302 to `redirect_uri` with `code=probe` and that `state`, as an
    /// authorization endpoint answers; any other gets a 200 with `{}`. Give
    /// each request a path of its own and read the result with
    /// ``hadURLCache(path:)``.
    ///
    /// swift-corelibs-foundation keeps the session of a task in an internal
    /// property, which the probe reads with `Mirror`.
    final class URLCacheProbe: URLProtocol {
        /// `@unchecked Sendable`: `lock` guards `hadCache`.
        private final class Records: @unchecked Sendable {
            let lock = NSLock()
            var hadCache: [String: Bool] = [:]
        }
        private static let records = Records()
        private let stop = URLProtocolStop()

        /// Whether the session of the request to `path` had a URL cache, or
        /// `nil` if no request to `path` reached the probe.
        static func hadURLCache(path: String) -> Bool? {
            records.lock.withLock { records.hadCache[path] }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else { return }
            let hadCache = Self.session(of: self).configuration.urlCache != nil
            Self.records.lock.withLock { Self.records.hadCache[url.path] = hadCache }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let response: HTTPURLResponse
            if let redirectURI = query.first(where: { $0.name == "redirect_uri" })?.value,
                let state = query.first(where: { $0.name == "state" })?.value
            {
                response = HTTPURLResponse(
                    url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "\(redirectURI)?code=probe&state=\(state)"])!
            } else {
                response = HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!
            }
            stop.ifLoading(self) { [self] in
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
            if response.statusCode == 200 {
                stop.ifLoading(self) { [self] in client?.urlProtocol(self, didLoad: Data("{}".utf8)) }
            }
            stop.ifLoading(self) { [self] in client?.urlProtocolDidFinishLoading(self) }
        }

        override func stopLoading() { stop.stop() }

        /// The session the task of `urlProtocol` runs in, swift-corelibs-foundation's
        /// internal `URLSessionTask.session`.
        private static func session(of urlProtocol: URLProtocol) -> URLSession {
            guard let task = urlProtocol.task else { fatalError("The protocol has no task") }
            var mirror: Mirror? = Mirror(reflecting: task)
            while let current = mirror {
                if let session = current.children.first(where: { $0.label == "session" })?.value as? URLSession {
                    return session
                }
                mirror = current.superclassMirror
            }
            fatalError("URLSessionTask has no session; swift-corelibs-foundation changed")
        }
    }
#endif
