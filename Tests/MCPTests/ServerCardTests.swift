import Crypto
import Foundation
import Synchronization
import Testing

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import MCP

// Server Cards (SEP-2127), against the examples of the extension at the
// pinned commit (Generated/ServerCardExamples.swift).

private func decode(_ text: String) throws -> ServerCard {
    try JSONDecoder().decode(ServerCard.self, from: Data(text.utf8))
}

private func json(_ text: String) throws -> Value {
    try JSONDecoder().decode(Value.self, from: Data(text.utf8))
}

private let validCard = ServerCard(
    name: "com.example/weather", version: "1.2.0", description: "Current weather for a city.",
    title: "Weather",
    remotes: [.init(type: .streamableHTTP, url: "https://example.com/mcp", supportedProtocolVersions: ["2026-07-28", "2025-11-25"])])

@Suite("Server Cards: the format")
struct ServerCardFormatTests {
    @Test("The examples are vendored as published")
    func vendored() {
        #expect(serverCardExamples.count == 7)
        for example in serverCardExamples {
            let digest = SHA256.hash(data: Data(example.contents.utf8)).map { String(format: "%02x", $0) }.joined()
            #expect(digest == example.sha256, "\(example.path)")
        }
    }

    @Test("Valid examples decode, pass the checks and encode as they were")
    func valid() throws {
        for example in serverCardExamples where example.isValid {
            let card = try decode(example.text)
            try card.validate()
            let encoded = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(card))
            #expect(encoded == (try json(example.text)), "\(example.path)")
        }
    }

    @Test("Invalid examples fail to decode or fail the checks")
    func invalid() throws {
        var reasons: [String: String] = [:]
        for example in serverCardExamples where !example.isValid {
            do {
                try decode(example.text).validate()
                Issue.record("\(example.path) passed")
            } catch let error as ServerCardError {
                reasons[example.path] = error.reason.rawValue
            } catch is DecodingError {
                reasons[example.path] = "decoding"
            }
        }
        #expect(
            reasons == [
                "examples/ServerCard/invalid/bad-name-pattern.json": "invalidCard",
                "examples/ServerCard/invalid/date-versioned-schema.json": "invalidCard",
                "examples/ServerCard/invalid/missing-name.json": "decoding",
                "examples/ServerCard/invalid/missing-schema.json": "decoding",
                "examples/ServerCard/invalid/wrong-schema-name.json": "invalidCard",
            ])
    }

    @Test("Unknown fields are ignored")
    func unknownFields() throws {
        let card = try decode(
            #"{"$schema":"https://static.modelcontextprotocol.io/schemas/v1/server-card.schema.json","name":"a.b/c","version":"1","description":"d","later":true,"remotes":[{"type":"websocket","url":"https://x.example/mcp","later":1}]}"#
        )
        try card.validate()
        #expect(card.remotes?.first?.type == ServerCard.Remote.TransportType(rawValue: "websocket"))
    }

    @Test("The checks of the schema", arguments: [
        ("name", "nameless", false), ("name", "a/b/c", false), ("name", "ab", false), ("name", "a.b/c", true),
        ("name", "io.github.user/my_server-1.0", true), ("name", "a b/c", false),
        ("version", "^1.2.3", false), ("version", "~1.2.3", false), ("version", ">=1.2.3", false),
        ("version", "1.x", false), ("version", "1.*", false), ("version", "2.1.0-alpha", true),
        ("version", "2026.10.28", true), ("version", String(repeating: "1", count: 256), false),
        ("version", "1.0.0+build.x", true), ("version", "1.0.0-alpha.x", true), ("version", "1.x.0-beta", false),
        ("description", "", false), ("description", String(repeating: "d", count: 101), false),
        ("description", String(repeating: "d", count: 100), true),
        ("url", "https://example.com/mcp", true), ("url", "{base}/mcp", true), ("url", "ftp://example.com", false),
        ("url", "https://", false), ("url", "https://a b", false), ("url", "{1x}/mcp", false),
    ])
    func checks(field: String, value: String, valid: Bool) {
        var card = validCard
        switch field {
        case "name": card.name = value
        case "version": card.version = value
        case "description": card.description = value
        default: card.remotes = [.init(type: .streamableHTTP, url: value)]
        }
        #expect(card.problems().isEmpty == valid, "\(field) \(value): \(card.problems())")
    }

    @Test("A card from the server's implementation information")
    func builder() throws {
        let info = Implementation(
            name: "com.example/weather", version: "1.2.0", title: "Weather", description: "Current weather for a city.")
        let card = ServerCard(
            info: info, endpoint: URL(string: "https://example.com/mcp")!,
            protocolVersions: ["2026-07-28", "2025-11-25"])
        #expect(card == validCard)
        try card.validate()

        // The usual implementation name is not reverse-DNS, and a card needs a description.
        let plain = ServerCard(
            info: .init(name: "weather", version: "1.0"), endpoint: URL(string: "https://example.com/mcp")!,
            protocolVersions: [])
        #expect(plain.problems().count == 2)
        let named = ServerCard(
            info: .init(name: "weather", version: "1.0"), endpoint: URL(string: "https://example.com/mcp")!,
            protocolVersions: [], name: "com.example/weather", description: "Weather.")
        try named.validate()
    }

    @Test("The recommended location is <endpoint>/server-card")
    func cardURL() {
        func url(_ endpoint: String) -> String {
            ServerCard.url(forEndpoint: URL(string: endpoint)!).absoluteString
        }
        #expect(url("https://host/mcp") == "https://host/mcp/server-card")
        #expect(url("https://host/mcp/") == "https://host/mcp/server-card")
        #expect(url("https://host/server/mcp?x=1#f") == "https://host/server/mcp/server-card")
        #expect(url("http://127.0.0.1:3000") == "http://127.0.0.1:3000/server-card")
        // The path keeps its encoding.
        #expect(url("https://h/a%2Fb/mcp") == "https://h/a%2Fb/mcp/server-card")
        #expect(url("https://h/a%20b/mcp/") == "https://h/a%20b/mcp/server-card")
    }

    @Test("URL templates take values, then the variable's value, then its default")
    func templates() throws {
        let card = try decode(try #require(serverCardExamples.first { $0.path.hasSuffix("templated-remote.json") }).text)
        let remote = try #require(card.remotes?.first)
        #expect(try remote.url().absoluteString == "https://default.example.com/mcp")
        #expect(try remote.url(resolving: ["tenant": "acme"]).absoluteString == "https://acme.example.com/mcp")

        let required = ServerCard.Remote(
            type: .streamableHTTP, url: "https://{tenant}.example.com/mcp", variables: ["tenant": .init(isRequired: true)])
        #expect(throws: ServerCardError.self) { _ = try required.url() }
        let undeclared = ServerCard.Remote(type: .streamableHTTP, url: "{base}/mcp")
        #expect { _ = try undeclared.url() } throws: { ($0 as? ServerCardError)?.reason == .missingVariable }
        #expect(try undeclared.url(resolving: ["base": "https://x.example"]).absoluteString == "https://x.example/mcp")
        let optional = ServerCard.Remote(
            type: .streamableHTTP, url: "https://example.com/{prefix}mcp", variables: ["prefix": .init()])
        #expect(try optional.url().absoluteString == "https://example.com/mcp")
        #expect { _ = try undeclared.url(resolving: ["base": "javascript:"]) } throws: {
            ($0 as? ServerCardError)?.reason == .invalidCard
        }
        // The message names the template, not a value, which can be a secret.
        #expect { _ = try undeclared.url(resolving: ["base": "javascript:s3cret"]) } throws: {
            guard let error = $0 as? ServerCardError else { return false }
            return error.reason == .invalidCard && error.message.contains("{base}/mcp")
                && !error.message.contains("s3cret") && !error.localizedDescription.contains("s3cret")
        }
        // `localizedDescription` is the message.
        #expect((ServerCardError(.tooLarge, "too large") as any Error).localizedDescription == "too large")
    }

    @Test("A value cannot change the host, path or query of the URL")
    func templateValuesAreEncoded() throws {
        let remote = ServerCard.Remote(type: .streamableHTTP, url: "https://{tenant}.example.com/mcp/{path}")
        for tenant in ["evil.com/x?", "evil.com#", "user@evil.com", "evil.com:443/"] {
            do {
                let resolved = try remote.url(resolving: ["tenant": tenant, "path": "a"])
                #expect(resolved.host?.hasSuffix(".example.com") == true, "\(tenant): \(resolved)")
                #expect(resolved.path == "/mcp/a" && resolved.query == nil && resolved.user == nil, "\(resolved)")
            } catch {
                #expect(error.reason == .invalidCard)
            }
        }
        let resolved = try remote.url(resolving: ["tenant": "acme", "path": "a/b?c=d#e"])
        #expect(resolved.absoluteString == "https://acme.example.com/mcp/a%2Fb%3Fc%3Dd%23e")
        #expect(try remote.url(resolving: ["tenant": "a-b_c.d~e", "path": "x"]).host == "a-b_c.d~e.example.com")
    }

    @Test("Only the placeholder that starts the URL is inserted as given, even when it is empty")
    func templateEmptyLeadingPlaceholder() throws {
        // RFC 3986 §2.1: the value after an empty {prefix} is data, not the scheme and host.
        let remote = ServerCard.Remote(
            type: .streamableHTTP, url: "{prefix}{tenant}.example.com/mcp", variables: ["prefix": .init(), "tenant": .init()])
        for values in [["tenant": "https://evil.com/x?"], ["prefix": "", "tenant": "https://evil.com/x?"]] {
            #expect { _ = try remote.url(resolving: values) } throws: {
                ($0 as? ServerCardError)?.reason == .invalidCard
            }
        }
        let leading = ServerCard.Remote(type: .streamableHTTP, url: "{base}{path}")
        #expect(try leading.url(resolving: ["base": "https://x.example/", "path": "a?b"]).absoluteString == "https://x.example/a%3Fb")
    }

    @Test("Mismatches with server/discover")
    func mismatches() {
        var meta = Metadata()
        meta.serverInfo = .init(name: "com.example/weather", version: "1.3.0", title: "Weather")
        let live = DiscoverServer.Result(supportedVersions: ["2026-07-28"], capabilities: .init(), meta: meta)
        let found = validCard.mismatches(with: live)
        #expect(found.map(\.field) == [.version, .protocolVersion])
        #expect(found.first?.cardValue == "1.2.0" && found.first?.serverValue == "1.3.0")
        #expect(found.last?.cardValue == "2025-11-25")
        // Without serverInfo only the versions are compared.
        let anonymous = DiscoverServer.Result(supportedVersions: ["2026-07-28", "2025-11-25"], capabilities: .init())
        #expect(validCard.mismatches(with: anonymous).isEmpty)
    }

    @Test("Typed throws expose ServerCardError directly in catch blocks")
    func typedThrows() {
        let missing = ServerCard.Remote(type: .streamableHTTP, url: "https://{tenant}.example.com/mcp")
        do {
            _ = try missing.url(resolving: [:])
            Issue.record("Expected missingVariable")
        } catch {
            let reason: ServerCardError.Reason = error.reason
            #expect(reason == .missingVariable)
        }

        var invalid = validCard
        invalid.description = ""
        do {
            try invalid.validate()
            Issue.record("Expected invalidCard")
        } catch {
            let reason: ServerCardError.Reason = error.reason
            #expect(reason == .invalidCard)
        }
    }
}

@Suite("Server Cards: serving")
struct ServerCardResponderTests {
    private let responder = try! ServerCardResponder(card: validCard, endpointPath: "/mcp/")

    private func request(_ method: String = "GET", path: String = "/mcp/server-card", headers: [String: String] = [:])
        -> HTTPRequest
    {
        HTTPRequest(method: method, headers: headers, body: nil, path: path)
    }

    @Test("GET answers the card with its media type, an ETag, caching and CORS headers")
    func get() throws {
        let response = try #require(responder.response(to: request()))
        #expect(response.statusCode == 200)
        #expect(response.headers[HTTPHeaderName.contentType] == ServerCard.mediaType)
        #expect(response.headers[HTTPHeaderName.cacheControl] == "public, max-age=3600")
        #expect(response.headers["Access-Control-Allow-Origin"] == "*")
        #expect(response.headers["Access-Control-Expose-Headers"] == "ETag")
        let etag = try #require(response.headers[HTTPHeaderName.etag])
        #expect(etag.hasPrefix("\"") && etag.hasSuffix("\""))
        #expect(try JSONDecoder().decode(ServerCard.self, from: try #require(response.bodyData)) == validCard)
        #expect(responder.path == "/mcp/server-card")
    }

    @Test("maxAge formats Cache-Control max-age from Duration")
    func cacheControlMaxAge() throws {
        let sixtySeconds = try ServerCardResponder(card: validCard, endpointPath: "/mcp/", maxAge: .seconds(60))
        #expect(sixtySeconds.response(to: request())?.headers[HTTPHeaderName.cacheControl] == "public, max-age=60")

        let fractional = try ServerCardResponder(card: validCard, endpointPath: "/mcp/", maxAge: .milliseconds(1500))
        #expect(fractional.response(to: request())?.headers[HTTPHeaderName.cacheControl] == "public, max-age=1")

        let negative = try ServerCardResponder(card: validCard, endpointPath: "/mcp/", maxAge: .seconds(-1))
        #expect(negative.response(to: request())?.headers[HTTPHeaderName.cacheControl] == "public, max-age=0")
    }

    @Test("If-None-Match with the ETag answers 304 without a body")
    func revalidation() throws {
        let etag = try #require(responder.response(to: request())?.headers[HTTPHeaderName.etag])
        for header in [etag, "W/\(etag)", "\"other\", \(etag)", "*"] {
            let response = try #require(responder.response(to: request(headers: ["If-None-Match": header])))
            #expect(response.statusCode == 304, "\(header)")
            if case .empty = response.body {} else { Issue.record("304 must use .empty") }
            #expect(response.headers[HTTPHeaderName.etag] == etag)
        }
        #expect(responder.response(to: request(headers: ["if-none-match": "\"other\""]))?.statusCode == 200)
    }

    @Test("OPTIONS is a CORS preflight; other methods are 405; other paths are not answered")
    func methodsAndPaths() {
        let preflight = responder.response(to: request("OPTIONS"))
        #expect(preflight?.statusCode == 204)
        if case .empty? = preflight?.body {} else { Issue.record("OPTIONS must use .empty") }
        #expect(preflight?.headers["Access-Control-Allow-Methods"] == "GET")
        #expect(preflight?.headers["Access-Control-Allow-Headers"] == "Content-Type, If-None-Match")
        let head = responder.response(to: request("HEAD"))
        #expect(head?.statusCode == 200)
        if case .empty? = head?.body {} else { Issue.record("HEAD must use .empty") }
        #expect(head?.headers["Content-Length"] == responder.response(to: request())?.bodyData.map { String($0.count) })
        #expect(head?.headers[HTTPHeaderName.etag] == responder.response(to: request())?.headers[HTTPHeaderName.etag])
        #expect(responder.response(to: request("POST"))?.statusCode == 405)
        #expect(responder.response(to: request(path: "/mcp")) == nil)
        #expect(responder.response(to: request(path: "/mcp/server-card/x")) == nil)
    }

    @Test("A card that does not follow the format is refused")
    func invalidCard() {
        var card = validCard
        card.name = "weather"
        #expect(throws: ServerCardError.self) { _ = try ServerCardResponder(card: card) }
    }

    @Test("A card that does not encode is refused instead of served empty")
    func unencodableCard() {
        var card = validCard
        var meta = Metadata()
        meta.fields["ratio"] = .double(.infinity)
        card.meta = meta
        #expect { _ = try ServerCardResponder(card: card) } throws: {
            ($0 as? ServerCardError)?.reason == .invalidCard
        }
    }

    @Test("Both HTTP server transports pass the responder's answers")
    func transports() async throws {
        let stateless = StatelessHTTPServerTransport(validators: [responder])
        let etag = try #require(await stateless.handleRequest(request()).headers[HTTPHeaderName.etag])
        #expect(await stateless.handleRequest(request()).statusCode == 200)
        #expect(await stateless.handleRequest(request(headers: ["If-None-Match": etag])).statusCode == 304)
        #expect(await stateless.handleRequest(request("OPTIONS")).statusCode == 204)
        #expect(await stateless.handleRequest(request("HEAD")).statusCode == 200)
        #expect(await stateless.handleRequest(request("HEAD", headers: ["If-None-Match": etag])).statusCode == 304)

        let stateful = StatefulHTTPServerTransport(validators: [responder])
        #expect(await stateful.handleRequest(request()).statusCode == 200)
        #expect(await stateful.handleRequest(request(headers: ["If-None-Match": etag])).statusCode == 304)
        #expect(await stateful.handleRequest(request("OPTIONS")).statusCode == 204)
        #expect(await stateful.handleRequest(request("HEAD")).statusCode == 200)
        #expect(await stateful.handleRequest(request("HEAD", headers: ["If-None-Match": etag])).statusCode == 304)
        // Without a validator that answers, OPTIONS stays 405.
        #expect(await StatefulHTTPServerTransport().handleRequest(request("OPTIONS")).statusCode == 405)
    }
}

#if swift(>=6.1)
    @Suite("Server Cards: fetching")
    struct ServerCardFetchTests {
        private let url = URL(string: "https://example.com/mcp/server-card")!

        private func serve(
            status: Int = 200, body: Data, headers: [String: String] = [:],
            check: @escaping @Sendable (URLRequest) -> Void = { _ in }
        ) async -> URLSession {
            let (session, key) = makeIsolatedSession()
            await IsolatedMockURLProtocol.setHandler(key: key) { request in
                check(request)
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
                return (response, body)
            }
            return session
        }

        @Test("A card is fetched with the media type in Accept, and its ETag is returned")
        func fetch() async throws {
            let body = try JSONEncoder().encode(validCard)
            let session = await serve(body: body, headers: ["ETag": "\"v1\""]) { request in
                #expect(request.value(forHTTPHeaderField: "Accept") == ServerCard.mediaType)
            }
            #expect(try await ServerCard.fetch(from: url, session: session) == validCard)
            #expect(try await ServerCard.fetch(from: url, ifNoneMatch: nil, session: session) == .card(validCard, etag: "\"v1\""))
        }

        @Test("If-None-Match is sent, and 304 is notModified")
        func notModified() async throws {
            let session = await serve(status: 304, body: Data()) { request in
                #expect(request.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"")
            }
            #expect(try await ServerCard.fetch(from: url, ifNoneMatch: "\"v1\"", session: session) == .notModified)
        }

        @Test("Refusals", arguments: [
            ("http://example.com/mcp/server-card", 200, "card", "insecureURL"),
            ("https://example.com/mcp/server-card", 404, "card", "httpStatus"),
            ("https://example.com/mcp/server-card", 200, "large", "tooLarge"),
            ("https://example.com/mcp/server-card", 200, "html", "notACard"),
            ("https://example.com/mcp/server-card", 200, "invalid", "invalidCard"),
        ])
        func refusals(address: String, status: Int, body: String, reason: String) async throws {
            var invalid = validCard
            invalid.description = ""
            let data: Data
            switch body {
            case "card": data = try JSONEncoder().encode(validCard)
            case "large": data = Data(repeating: 0x20, count: ServerCard.maximumByteCount + 1)
            case "html": data = Data("<html></html>".utf8)
            default: data = try JSONEncoder().encode(invalid)
            }
            let session = await serve(status: status, body: data)
            do {
                _ = try await ServerCard.fetch(from: URL(string: address)!, session: session)
                Issue.record("Expected \(reason)")
            } catch let error as ServerCardError {
                #expect(error.reason.rawValue == reason)
            }
        }

        @Test("A body larger than the limit is not read to its end")
        func streamedBodyIsCutOff() async throws {
            // 40 MiB in 64 KiB chunks. Past the limit the mock waits for the
            // cancellation instead of racing it.
            let chunk = 64 << 10
            let (session, log) = CardURLProtocol.session([
                url.absoluteString: .stream(chunk: chunk, count: 640, pauseAfter: ServerCard.maximumByteCount)
            ])
            await #expect { _ = try await ServerCard.fetch(from: url, session: session) } throws: {
                ($0 as? ServerCardError)?.reason == .tooLarge
            }
            let delivered = await log.deliveredWhenStopped()
            #expect(delivered == ServerCard.maximumByteCount + chunk, "\(delivered) bytes were delivered")
        }

        @Test("A Content-Length over the limit is refused before the body is read")
        func contentLength() async throws {
            let contentLength = 10 << 20
            let (session, _) = CardURLProtocol.session([
                url.absoluteString: .stream(chunk: 64 << 10, count: 160, contentLength: contentLength)
            ])
            let error = await #expect(throws: ServerCardError.self) {
                _ = try await ServerCard.fetch(from: url, session: session)
            }
            // Refused on the headers: the message gives the Content-Length. A body
            // read to the limit ends in "more than \(maximumByteCount) bytes" instead.
            #expect(error?.reason == .tooLarge)
            #expect(error?.message == "The card has \(contentLength) bytes, more than \(ServerCard.maximumByteCount)")
        }

        // swift-corelibs-foundation cannot redirect a URLProtocol's request
        // (it traps); there a loopback server tests them instead.
        #if !canImport(FoundationNetworking)
            @Test("Redirects are checked before they are followed", arguments: [
                ["https://example.com/card", "http://127.0.0.1/x"],
                ["https://example.com/card", "http://10.0.0.5/"],
                ["https://example.com/card", "https://10.0.0.5/card"],
                ["https://example.com/card", "https://[fd00::1]/card"],
                ["https://example.com/card", "http://example.com/card", "https://other.example/card"],
                ["http://127.0.0.1:3000/card", "http://example.com/card"],
                ["http://127.0.0.1:3000/card", "http://192.168.1.1/card"],
            ])
            func redirects(chain: [String]) async throws {
                var steps: [String: CardURLProtocol.Step] = [:]
                for (from, to) in zip(chain, chain.dropFirst()) { steps[from] = .redirect(to) }
                steps[chain.last!] = .card
                let (session, log) = CardURLProtocol.session(steps)
                await #expect { _ = try await ServerCard.fetch(from: URL(string: chain[0])!, session: session) } throws: {
                    ($0 as? ServerCardError)?.reason == .insecureURL
                }
                #expect(log.requested == [chain[0]])
            }

            @Test("A refused later hop is judged from the hop that sent it")
            func refusedLaterRedirect() async throws {
                // The guard refuses https -> loopback http; the first URL being
                // loopback http does not make the refusal an HTTP status.
                let chain = ["http://127.0.0.1:3000/card", "https://example.com/card", "http://127.0.0.1:3000/admin"]
                let (session, log) = CardURLProtocol.session([
                    chain[0]: .redirect(chain[1]), chain[1]: .redirect(chain[2]), chain[2]: .card,
                ])
                await #expect { _ = try await ServerCard.fetch(from: URL(string: chain[0])!, session: session) } throws: {
                    ($0 as? ServerCardError)?.reason == .insecureURL
                }
                #expect(log.requested == Array(chain.prefix(2)))
            }

            @Test("Redirects to https, and from loopback http to loopback http, are followed")
            func allowedRedirects() async throws {
                for chain in [
                    ["https://example.com/card", "https://cards.example/card"],
                    ["http://127.0.0.1:3000/card", "http://localhost:3000/server-card"],
                ] {
                    let (session, log) = CardURLProtocol.session([chain[0]: .redirect(chain[1]), chain[1]: .card])
                    #expect(try await ServerCard.fetch(from: URL(string: chain[0])!, session: session) == validCard)
                    #expect(log.requested == chain)
                }
            }
        #else
            // LoopbackHTTPServer uses POSIX sockets.
            #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
                @Test("Redirects of a real session are checked before they are followed", .timeLimit(.minutes(1)))
                func loopbackRedirects() async throws {
                    let card = try JSONEncoder().encode(validCard)
                    let server = try LoopbackHTTPServer()
                    defer { server.stop() }
                    let base = "http://127.0.0.1:\(server.port)"
                    server.routes = [
                        "/private": (302, ["Location": "http://0.0.0.0:\(server.port)/card"], Data()),
                        "/loopback": (302, ["Location": "\(base)/card"], Data()),
                        "/card": (200, [:], card),
                    ]
                    await #expect { _ = try await ServerCard.fetch(from: URL(string: "\(base)/private")!) } throws: {
                        ($0 as? ServerCardError)?.reason == .insecureURL
                    }
                    #expect(server.requested == ["/private"])
                    #expect(try await ServerCard.fetch(from: URL(string: "\(base)/loopback")!) == validCard)
                    #expect(server.requested == ["/private", "/loopback", "/card"])
                }
            #endif
        #endif

        #if !canImport(FoundationNetworking)
            /// Records the session and task calls it gets.
            final class RecordingSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
                private let state = Mutex<(invalidated: [ObjectIdentifier], metrics: [URL])>(([], []))

                var invalidated: [ObjectIdentifier] { state.withLock { $0.invalidated } }
                var metricsURLs: [URL] { state.withLock { $0.metrics } }

                func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
                    state.withLock { $0.invalidated.append(ObjectIdentifier(session)) }
                }

                func urlSession(
                    _ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics
                ) {
                    state.withLock { $0.metrics += task.originalRequest?.url.map { [$0] } ?? [] }
                }
            }

            // The fetch runs in a session of its own when the configuration has
            // credentials; the caller's delegate must not learn that it ended.
            @Test(
                "A fetch with configuration credentials passes its task calls to the session's delegate, but not the end of its own session",
                .timeLimit(.minutes(1)))
            func delegateOfFetchSession() async throws {
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                server.routes = ["/card": (200, [:], try JSONEncoder().encode(validCard))]
                let configuration = URLSessionConfiguration.ephemeral
                configuration.httpAdditionalHeaders = ["Authorization": "Bearer card-token"]
                let delegate = RecordingSessionDelegate()
                let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
                let url = URL(string: "\(server.baseURL)/card")!

                #expect(try await ServerCard.fetch(from: url, session: session) == validCard)

                #expect(server.requests.first?.headers["authorization"] == "Bearer card-token")
                // Its session ended before the fetch returned: the task's calls came, its end didn't.
                #expect(delegate.metricsURLs == [url])
                #expect(delegate.invalidated.isEmpty)
                // The end of the caller's own session does.
                session.finishTasksAndInvalidate()
                let deadline = ContinuousClock.now + .seconds(10)
                while delegate.invalidated.isEmpty && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(delegate.invalidated == [ObjectIdentifier(session)])
            }
        #endif

        // LoopbackHTTPServer uses POSIX sockets.
        #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
            @Test(
                "Credentials of the session's configuration follow a card redirect to the same origin only",
                .timeLimit(.minutes(1)), arguments: [false, true])
            func configurationCredentials(crossOrigin: Bool) async throws {
                let card = try JSONEncoder().encode(validCard)
                let server = try LoopbackHTTPServer()
                defer { server.stop() }
                let other = try LoopbackHTTPServer()
                defer { other.stop() }
                let landing = crossOrigin ? other : server
                server.routes = ["/card": (302, ["Location": "\(landing.baseURL)/landed"], Data())]
                landing.routes["/landed"] = (200, [:], card)
                let configuration = URLSessionConfiguration.ephemeral
                configuration.httpAdditionalHeaders = [
                    "Authorization": "Bearer card-token", "cookie": "sid=card", "X-Config": "kept",
                ]
                let session = URLSession(configuration: configuration)
                defer { session.finishTasksAndInvalidate() }

                #expect(try await ServerCard.fetch(from: URL(string: "\(server.baseURL)/card")!, session: session) == validCard)

                let first = try #require(server.requests.first)
                #expect(first.headers["authorization"] == "Bearer card-token")
                #expect(first.headers["cookie"] == "sid=card")
                let landed = try #require(landing.requests.first { $0.path == "/landed" })
                #expect(landed.headers["authorization"] == (crossOrigin ? nil : "Bearer card-token"))
                #expect(landed.headers["cookie"] == (crossOrigin ? nil : "sid=card"))
                #expect(landed.headers["x-config"] == "kept")
                // The caller's configuration is not changed.
                #expect(session.configuration.httpAdditionalHeaders?["Authorization"] as? String == "Bearer card-token")
            }
        #endif

        @Test("http is allowed on a loopback host")
        func loopback() async throws {
            let session = await serve(body: try JSONEncoder().encode(validCard))
            for address in [
                "http://127.0.0.1:3000/mcp/server-card", "http://localhost/mcp/server-card", "http://[::1]:8080/server-card",
                "https://127.0.0.1/server-card", "https://[::1]/server-card",
            ] {
                #expect(try await ServerCard.fetch(from: URL(string: address)!, session: session) == validCard)
            }
        }

        @Test("The first URL is held to the rules of a redirect target, before it is requested", arguments: [
            "https://169.254.169.254/card",
            "https://10.0.0.5/card",
            "http://10.0.0.5/card",
            "https://192.168.1.1/card",
            "https://0.0.0.0/card",
            "https://167772161/card",
            "https://[fd00::1]/card",
            "https://[fe80::1]/card",
            "https://[::ffff:10.0.0.1]/card",
            "https:///mcp/server-card",
            "http://[127.0.0.1]/card",
            "http://[localhost]/card",
        ])
        func firstURL(address: String) async throws {
            // A URL that Foundation does not parse cannot be passed at all.
            guard let url = URL(string: address) else { return }
            let (session, log) = CardURLProtocol.session([address: .card])
            await #expect { _ = try await ServerCard.fetch(from: url, session: session) } throws: {
                ($0 as? ServerCardError)?.reason == .insecureURL
            }
            #expect(log.requested.isEmpty)
        }
    }

    /// Serves cards, redirects and long bodies by URL, and records the
    /// requests and the bytes delivered.
    private final class CardURLProtocol: URLProtocol {
        enum Step: Sendable {
            case card
            case redirect(String)
            case stream(chunk: Int, count: Int, contentLength: Int? = nil, pauseAfter: Int? = nil)
        }

        final class Log: @unchecked Sendable {
            private let lock = NSLock()
            private var urls: [String] = []
            private var bytes = 0
            private var stopped = false

            var requested: [String] { lock.withLock { urls } }
            func request(_ url: String) { lock.withLock { urls.append(url) } }
            func delivered(_ count: Int) { lock.withLock { bytes += count } }
            func stop() { lock.withLock { stopped = true } }

            /// The bytes delivered, once the loading stopped or all chunks went out.
            func deliveredWhenStopped() async -> Int {
                _ = await eventually(within: .seconds(30)) { self.lock.withLock { self.stopped } }
                return lock.withLock { bytes }
            }
        }

        private static let keyHeader = "X-Card-Key"
        private static let lock = NSLock()
        nonisolated(unsafe) private static var scripts: [String: ([String: Step], Log)] = [:]

        static func session(_ steps: [String: Step]) -> (URLSession, Log) {
            let key = UUID().uuidString
            let log = Log()
            lock.withLock { scripts[key] = (steps, log) }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [CardURLProtocol.self]
            configuration.httpAdditionalHeaders = [keyHeader: key]
            return (URLSession(configuration: configuration), log)
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        /// Ends the client calls made after `startLoading()` returns, at
        /// `stopLoading()`: see ``URLProtocolStop``.
        private let stop = URLProtocolStop()
        private let stateLock = NSLock()
        private var log: Log?

        override func startLoading() {
            let key = request.value(forHTTPHeaderField: Self.keyHeader) ?? ""
            guard let url = request.url, let (steps, log) = Self.lock.withLock({ Self.scripts[key] }),
                let step = steps[url.absoluteString]
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                return
            }
            stateLock.withLock { self.log = log }
            log.request(url.absoluteString)
            switch step {
            case .card:
                let body = try! JSONEncoder().encode(validCard)
                respond(url, status: 200, headers: [:])
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            case .redirect(let target):
                let response = HTTPURLResponse(
                    url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target])!
                var next = URLRequest(url: URL(string: target)!)
                next.setValue(key, forHTTPHeaderField: Self.keyHeader)
                client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
                // A followed redirect stops this loading; a refused one gets
                // the 3xx as the response.
                let loader = SendableURLProtocol(self)
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
                    loader.value.finish(with: response)
                }
            case .stream(let chunk, let count, let contentLength, let pauseAfter):
                respond(url, status: 200, headers: contentLength.map { ["Content-Length": String($0)] } ?? [:])
                let loader = SendableURLProtocol(self)
                // A thread of its own: the stream blocks while it waits, which on
                // a Dispatch thread would hold one of Swift's pool on Linux.
                Thread.detachNewThread {
                    loader.value.stream(chunk: chunk, count: count, pauseAfter: pauseAfter)
                }
            }
        }

        private func finish(with response: HTTPURLResponse) {
            stop.ifLoading(self) { [self] in client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            stop.ifLoading(self) { [self] in client?.urlProtocolDidFinishLoading(self) }
        }

        /// Sends `count` chunks. Once more than `pauseAfter` bytes went out, it
        /// waits up to 30 s for the loading to stop before it sends the rest.
        private func stream(chunk: Int, count: Int, pauseAfter: Int?) {
            var sent = 0
            var paused = false
            for _ in 0..<count {
                guard !stop.isStopped else { return }
                if let pauseAfter, sent > pauseAfter, !paused {
                    paused = true
                    let deadline = Date().addingTimeInterval(30)
                    while !stop.isStopped && Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
                    guard !stop.isStopped else { return }
                }
                stop.ifLoading(self) { [self] in
                    client?.urlProtocol(self, didLoad: Data(repeating: 0x20, count: chunk))
                    stateLock.withLock { log }?.delivered(chunk)
                }
                sent += chunk
                Thread.sleep(forTimeInterval: 0.002)
            }
            stop.ifLoading(self) { [self] in
                stateLock.withLock { log }?.stop()
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        private func respond(_ url: URL, status: Int, headers: [String: String]) {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }

        override func stopLoading() {
            stop.stop()
            stateLock.withLock { log }?.stop()
        }
    }
#endif
