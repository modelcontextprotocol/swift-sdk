import Foundation
import Testing

@testable import MCP

@Suite("OriginValidator Tests")
struct OriginValidatorTests {
    private let context = HTTPValidationContext(method: "POST")

    private func request(host: String, origin: String? = nil) -> HTTPRequest {
        var headers = ["Host": host]
        if let origin { headers["Origin"] = origin }
        return HTTPRequest(method: "POST", headers: headers)
    }

    @Test("Localhost validator accepts loopback hosts with and without a port")
    func testAcceptsLoopbackHosts() {
        let validator = OriginValidator.localhost()
        for host in ["localhost:8080", "127.0.0.1:3000", "[::1]:9000", "localhost", "127.0.0.1", "[::1]"] {
            #expect(validator.validate(request(host: host), context: context) == nil, "\(host)")
        }
        for origin in [
            "http://localhost:8080", "http://127.0.0.1:3000", "http://[::1]:9000",
            "http://localhost", "http://127.0.0.1", "http://[::1]",
        ] {
            #expect(
                validator.validate(request(host: "localhost:8080", origin: origin), context: context) == nil,
                "\(origin)"
            )
        }
    }

    @Test("Localhost validator rejects other hosts and origins")
    func testRejectsOtherHosts() {
        let validator = OriginValidator.localhost()
        for host in ["evil.example", "evil.example:8080", "localhost.evil.example", "localhost:", "localhost:80x"] {
            #expect(validator.validate(request(host: host), context: context)?.statusCode == 421, "\(host)")
        }
        for origin in [
            "http://evil.example", "http://localhost.evil.example",
            "http://localhost:", "http://localhost:80x", "https://localhost", "null",
        ] {
            #expect(
                validator.validate(request(host: "localhost:8080", origin: origin), context: context)?
                    .statusCode == 403,
                "\(origin)"
            )
        }
    }

    @Test("Port-specific localhost validator still requires that port")
    func testPortSpecificValidator() {
        let validator = OriginValidator.localhost(port: 8080)
        #expect(validator.validate(request(host: "localhost:8080"), context: context) == nil)
        #expect(validator.validate(request(host: "localhost"), context: context)?.statusCode == 421)
        #expect(validator.validate(request(host: "localhost:9090"), context: context)?.statusCode == 421)
        #expect(
            validator.validate(request(host: "localhost:8080", origin: "http://localhost:8080"), context: context)
                == nil)
        #expect(
            validator.validate(request(host: "localhost:8080", origin: "http://localhost"), context: context)?
                .statusCode == 403)
        #expect(
            validator.validate(request(host: "localhost:8080", origin: "http://localhost:9090"), context: context)?
                .statusCode == 403)
    }

    @Test("Port 80 localhost validator also accepts no port")
    func testPort80ValidatorAcceptsNoPort() {
        let validator = OriginValidator.localhost(port: 80)
        for host in ["localhost", "127.0.0.1", "[::1]", "localhost:80"] {
            #expect(validator.validate(request(host: host), context: context) == nil, "\(host)")
        }
        for origin in ["http://localhost", "http://127.0.0.1", "http://[::1]", "http://localhost:80"] {
            #expect(
                validator.validate(request(host: "localhost:80", origin: origin), context: context) == nil,
                "\(origin)"
            )
        }
        // other ports, other hosts and https (whose default is 443) are still refused
        for host in ["localhost:8080", "localhost.evil.example", "evil.example"] {
            #expect(validator.validate(request(host: host), context: context)?.statusCode == 421, "\(host)")
        }
        for origin in ["http://localhost:8080", "https://localhost", "http://evil.example", "null"] {
            #expect(
                validator.validate(request(host: "localhost:80", origin: origin), context: context)?
                    .statusCode == 403,
                "\(origin)"
            )
        }
    }

    @Test("Validator matches Host and Origin ASCII case-insensitively without Unicode folding")
    func testASCIICaseInsensitiveMatching() {
        let localhost = OriginValidator.localhost()
        for host in ["LOCALHOST:8080", "LocalHost:3000", "LOCALHOST", "LocalHost"] {
            #expect(localhost.validate(request(host: host), context: context) == nil, "\(host)")
        }
        for origin in [
            "HTTP://localhost:8080", "http://LOCALHOST:8080", "Http://LocalHost",
            "HTTP://127.0.0.1:3000", "HTTP://[::1]:9000",
        ] {
            #expect(
                localhost.validate(request(host: "LOCALHOST:8080", origin: origin), context: context) == nil,
                "\(origin)"
            )
        }

        let port8080 = OriginValidator.localhost(port: 8080)
        #expect(port8080.validate(request(host: "LOCALHOST:8080"), context: context) == nil)
        #expect(
            port8080.validate(request(host: "LocalHost:8080", origin: "HTTP://LOCALHOST:8080"), context: context)
                == nil
        )
        #expect(port8080.validate(request(host: "LOCALHOST"), context: context)?.statusCode == 421)

        let port80 = OriginValidator.localhost(port: 80)
        for host in ["LOCALHOST", "LocalHost:80"] {
            #expect(port80.validate(request(host: host), context: context) == nil, "\(host)")
        }
        for origin in ["HTTP://LOCALHOST", "Http://LocalHost:80"] {
            #expect(
                port80.validate(request(host: "LOCALHOST:80", origin: origin), context: context) == nil,
                "\(origin)"
            )
        }

        let custom = OriginValidator(
            allowedHosts: [
                "MCP.Example.com", "[2001:db8::1]:*", "k.example.com:*",
                "K.example.com", "K2.example.com:*", "caf\u{00E9}.example",
            ],
            allowedOrigins: [
                "https://App.Example.com", "https://[2001:db8::1]:*", "https://k.example.com:*",
                "https://K.example.com", "https://K2.example.com:*", "https://caf\u{00E9}.example",
            ]
        )
        for host in ["mcp.example.com", "MCP.EXAMPLE.COM", "[2001:DB8::1]:8443", "[2001:DB8::1]"] {
            #expect(custom.validate(request(host: host), context: context) == nil, "\(host)")
        }
        for origin in ["HTTPS://app.example.com", "https://APP.EXAMPLE.COM", "HTTPS://[2001:DB8::1]:8443"] {
            #expect(
                custom.validate(request(host: "mcp.example.com", origin: origin), context: context) == nil,
                "\(origin)"
            )
        }

        // Unicode case-folding and canonical-equivalence confusables (U+212A Kelvin sign
        // decomposes to uppercase 'K', NFC/NFD accents, fullwidth ASCII) must not match.
        for host in [
            "\u{212A}.example.com:8080",
            "\u{212A}.example.com",
            "\u{212A}2.example.com:8080",
            "\u{212A}2.example.com",
            "cafe\u{0301}.example",
            "\u{FF4C}ocalhost:8080",
        ] {
            #expect(custom.validate(request(host: host), context: context)?.statusCode == 421, "\(host)")
            #expect(localhost.validate(request(host: host), context: context)?.statusCode == 421, "\(host)")
        }
        for origin in [
            "https://\u{212A}.example.com:8080",
            "https://\u{212A}.example.com",
            "https://\u{212A}2.example.com:8080",
            "https://\u{212A}2.example.com",
            "https://cafe\u{0301}.example",
        ] {
            #expect(
                custom.validate(request(host: "mcp.example.com", origin: origin), context: context)?.statusCode == 403,
                "\(origin)"
            )
        }
        #expect(
            localhost.validate(request(host: "localhost:8080", origin: "HTTPS://localhost:8080"), context: context)?
                .statusCode == 403
        )
        #expect(
            localhost.validate(request(host: "localhost:8080", origin: "NULL"), context: context)?.statusCode == 403
        )
    }

    @Test("Validator passes requests without Host or Origin headers (documented 1.0 behavior)")
    func testMissingHeadersPassThrough() {
        let validator = OriginValidator.localhost()
        #expect(validator.validate(HTTPRequest(method: "POST"), context: context) == nil)
        #expect(
            validator.validate(
                HTTPRequest(method: "POST", headers: ["Origin": "https://evil.example"]),
                context: context
            )?.statusCode == 403
        )
    }

    @Test("Wildcard port matching requires ASCII digits 0-9")
    func testWildcardPortRequiresASCIIDigits() {
        let validator = OriginValidator.localhost()
        // Arabic-Indic digits, fullwidth digits, superscript 2, vulgar fraction 1/2, combining accent.
        let nonASCIIPorts = [
            "\u{0663}\u{0660}\u{0660}\u{0660}",
            "\u{FF18}\u{FF10}\u{FF18}\u{FF10}",
            "\u{00B2}",
            "\u{00BD}",
            "80\u{0301}",
        ]
        for port in nonASCIIPorts {
            for prefix in ["localhost", "127.0.0.1", "[::1]"] {
                let host = "\(prefix):\(port)"
                #expect(validator.validate(request(host: host), context: context)?.statusCode == 421, "\(host)")
                let origin = "http://\(host)"
                #expect(
                    validator.validate(request(host: "localhost:8080", origin: origin), context: context)?.statusCode
                        == 403,
                    "\(origin)"
                )
            }
        }
        for host in [" localhost:8080", "localhost:8080 ", "localhost: 8080", "localhost:-80"] {
            #expect(validator.validate(request(host: host), context: context)?.statusCode == 421, "\(host)")
        }
    }

    @Test("Validator rejects repeated Host headers, spoofing tricks, and checks Host before Origin")
    func testRepeatedHostAndSpoofingTricks() {
        let validator = OriginValidator.localhost()

        let repeatedDifferent = HTTPRequest(
            method: "POST",
            headerFields: [("Host", "localhost:8080"), ("Host", "evil.example")]
        )
        #expect(validator.validate(repeatedDifferent, context: context)?.statusCode == 421)

        let repeatedIdentical = HTTPRequest(
            method: "POST",
            headerFields: [("Host", "localhost:8080"), ("Host", "localhost:8080")]
        )
        #expect(validator.validate(repeatedIdentical, context: context)?.statusCode == 421)

        let mixedCaseDict = HTTPRequest(
            method: "POST",
            headers: ["Host": "localhost:8080", "host": "evil.example"]
        )
        #expect(validator.validate(mixedCaseDict, context: context)?.statusCode == 421)

        // Repeated Host field lines are rejected explicitly even if a pattern contains ", ".
        let commaPatternValidator = OriginValidator(allowedHosts: ["a, b"], allowedOrigins: [])
        let repeatedMatchingJoined = HTTPRequest(
            method: "POST",
            headerFields: [("Host", "a"), ("Host", "b")]
        )
        #expect(commaPatternValidator.validate(repeatedMatchingJoined, context: context)?.statusCode == 421)

        for host in [
            "localhost:8080.evil.example",
            "localhost:8080@evil.example",
            "127.0.0.1.nip.io:8080",
            "evil.example@localhost:8080",
        ] {
            #expect(validator.validate(request(host: host), context: context)?.statusCode == 421, "\(host)")
        }

        // Disallowed Host fails with 421 even when Origin is allowed.
        #expect(
            validator.validate(
                request(host: "evil.example:3001", origin: "http://localhost:3001"),
                context: context
            )?.statusCode == 421
        )
    }

    @Test(
        "HTTP server transports reject disallowed Host with 421 across POST, GET, and DELETE",
        .timeLimit(.minutes(2))
    )
    func testTransportsRejectDisallowedHostAcrossMethods() async throws {
        let validator = OriginValidator.localhost()
        for method in ["POST", "GET", "DELETE"] {
            let req = HTTPRequest(method: method, headers: ["Host": "evil.example:8080"])
            let ctx = HTTPValidationContext(method: method)
            #expect(validator.validate(req, context: ctx)?.statusCode == 421, "\(method)")
        }

        // Stateful transport: GET and DELETE with disallowed Host get 421 and never open an SSE stream.
        let stateful = StatefulHTTPServerTransport()
        let statefulServer = Server(name: "origin-test", version: "1.0")
        try await statefulServer.start(transport: stateful)

        let statefulGet = await stateful.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: ["Host": "evil.example:8080", "Accept": "text/event-stream"]
            )
        )
        #expect(statefulGet.statusCode == 421)
        if case .stream = statefulGet.body {
            Issue.record("Disallowed Host on stateful GET must not open an SSE stream")
        }

        let statefulDelete = await stateful.handleRequest(
            HTTPRequest(method: "DELETE", headers: ["Host": "evil.example:8080"])
        )
        #expect(statefulDelete.statusCode == 421)

        let initializeBody = Data(
            """
            {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"\(Version.latestHandshake)","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}}}
            """.utf8
        )
        let statefulBadHostValidOrigin = await stateful.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    "Host": "evil.example:3001",
                    "Origin": "http://localhost:3001",
                    "Content-Type": "application/json",
                    "Accept": "application/json, text/event-stream",
                ],
                body: initializeBody
            )
        )
        #expect(statefulBadHostValidOrigin.statusCode == 421)

        let statefulUpperHost = await stateful.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    "Host": "LOCALHOST:8080",
                    "Content-Type": "application/json",
                    "Accept": "application/json, text/event-stream",
                ],
                body: initializeBody
            )
        )
        #expect(statefulUpperHost.statusCode == 200)
        await statefulServer.stop()

        // Stateless transport: GET and DELETE with disallowed Host get 421 (not masked by 405).
        let stateless = StatelessHTTPServerTransport()
        let statelessServer = Server(name: "origin-test", version: "1.0")
        try await statelessServer.start(transport: stateless)

        let statelessGet = await stateless.handleRequest(
            HTTPRequest(
                method: "GET",
                headers: ["Host": "evil.example:8080", "Accept": "text/event-stream"]
            )
        )
        #expect(statelessGet.statusCode == 421)

        let statelessDelete = await stateless.handleRequest(
            HTTPRequest(method: "DELETE", headers: ["Host": "evil.example:8080"])
        )
        #expect(statelessDelete.statusCode == 421)

        let pingBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
        let statelessBadHostValidOrigin = await stateless.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    "Host": "evil.example:3001",
                    "Origin": "http://localhost:3001",
                    "Content-Type": "application/json",
                    "Accept": "application/json",
                ],
                body: pingBody
            )
        )
        #expect(statelessBadHostValidOrigin.statusCode == 421)

        let statelessUnicodePort = await stateless.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    "Host": "localhost:\u{0663}\u{0660}\u{0660}\u{0660}",
                    "Content-Type": "application/json",
                    "Accept": "application/json",
                ],
                body: pingBody
            )
        )
        #expect(statelessUnicodePort.statusCode == 421)

        let statelessUpperHost = await stateless.handleRequest(
            HTTPRequest(
                method: "POST",
                headers: [
                    "Host": "LOCALHOST:8080",
                    "Content-Type": "application/json",
                    "Accept": "application/json",
                ],
                body: pingBody
            )
        )
        #expect(statelessUpperHost.statusCode == 200)
        await statelessServer.stop()
    }
}
