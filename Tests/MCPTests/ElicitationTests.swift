import Testing

import struct Foundation.Data
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder
import struct Foundation.URL

@testable import MCP

@Suite("Elicitation Tests")
struct ElicitationTests {
    @Test("Request schema encoding and decoding")
    func testSchemaCoding() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let decoder = JSONDecoder()

        let schema = Elicitation.RequestedSchema(
            title: "Contact Information",
            description: "Used to follow up after onboarding",
            properties: [
                "name": [
                    "type": "string",
                    "title": "Full Name",
                    "description": "Enter your legal name",
                    "minLength": 2,
                    "maxLength": 120,
                ],
                "email": [
                    "type": "string",
                    "title": "Email Address",
                    "description": "Where we can reach you",
                    "format": "email",
                ],
                "age": [
                    "type": "integer",
                    "minimum": 18,
                    "maximum": 110,
                ],
                "marketingOptIn": [
                    "type": "boolean",
                    "title": "Marketing opt-in",
                    "default": false,
                ],
            ],
            requiredProperties: ["name", "email"]
        )

        let data = try encoder.encode(schema)
        let decoded = try decoder.decode(Elicitation.RequestedSchema.self, from: data)

        #expect(decoded == schema)
    }

    @Test("RequestedSchema.requiredProperties encodes under the wire key required")
    func testRequestedSchemaRequiredWireKey() throws {
        let schema = Elicitation.RequestedSchema(requiredProperties: ["a"])
        let wire = try wireString(schema)
        #expect(wire == #"{"properties":{},"required":["a"],"type":"object"}"#)
        let decoded = try JSONDecoder().decode(Elicitation.RequestedSchema.self, from: Data(wire.utf8))
        #expect(decoded == schema)
        #expect(decoded.requiredProperties == ["a"])
    }

    @Test("RequestedSchema.defaultValues extracts all SEP-1034 primitive types")
    func testDefaultValuesPrimitiveTypes() {
        let schema = Elicitation.RequestedSchema(properties: [
            "name": ["type": "string", "default": "John Doe"],
            "age": ["type": "integer", "default": 30],
            "score": ["type": "number", "default": 95.5],
            "status": ["type": "string", "enum": ["active", "inactive"], "default": "active"],
            "titledStatus": [
                "type": "string",
                "oneOf": [
                    ["const": "active", "title": "Active"],
                    ["const": "inactive", "title": "Inactive"],
                ],
                "default": "active",
            ],
            "verified": ["type": "boolean", "default": true],
            "emptyString": ["type": "string", "default": ""],
            "zeroCount": ["type": "integer", "default": 0],
            "disabled": ["type": "boolean", "default": false],
        ])

        #expect(
            schema.defaultValues == [
                "name": .string("John Doe"),
                "age": .int(30),
                "score": .double(95.5),
                "status": .string("active"),
                "titledStatus": .string("active"),
                "verified": .bool(true),
                "emptyString": .string(""),
                "zeroCount": .int(0),
                "disabled": .bool(false),
            ]
        )
    }

    @Test("RequestedSchema.defaultValues extracts multi-select array defaults")
    func testDefaultValuesMultiSelectArray() {
        let schema = Elicitation.RequestedSchema(properties: [
            "tags": [
                "type": "array",
                "items": ["type": "string", "enum": ["a", "b", "c"]],
                "default": ["a", "b"],
            ],
            "titledTags": [
                "type": "array",
                "items": [
                    "anyOf": [
                        ["const": "swift", "title": "Swift"],
                        ["const": "mcp", "title": "MCP"],
                    ]
                ],
                "default": ["swift", "mcp"],
            ],
            "emptyTags": [
                "type": "array",
                "items": ["type": "string", "enum": ["x", "y"]],
                "default": [],
            ],
        ])

        #expect(
            schema.defaultValues == [
                "tags": .array([.string("a"), .string("b")]),
                "titledTags": .array([.string("swift"), .string("mcp")]),
                "emptyTags": .array([]),
            ]
        )
    }

    @Test("RequestedSchema.defaultValues omits missing, invalid-shape, and non-object fragments")
    func testDefaultValuesOmitsMissingNullAndNonObjectFragments() {
        let schema = Elicitation.RequestedSchema(properties: [
            "kept": ["type": "string", "default": "value"],
            "keptEmptyArray": ["type": "array", "default": .array([])],
            "keptStringArray": ["type": "array", "default": .array([.string("a")])],
            "noDefault": ["type": "string"],
            "nullDefault": ["type": "string", "default": .null],
            "objectDefault": ["type": "object", "default": .object(["nested": .string("v")])],
            "mixedArrayDefault": ["type": "array", "default": .array([.string("a"), .int(1)])],
            "nullArrayDefault": ["type": "array", "default": .array([.null])],
            "boolFragment": .bool(true),
            "stringFragment": .string("bad"),
            "intFragment": .int(42),
            "arrayFragment": .array([.string("a")]),
            "nullFragment": .null,
        ])

        #expect(
            schema.defaultValues == [
                "kept": .string("value"),
                "keptEmptyArray": .array([]),
                "keptStringArray": .array([.string("a")]),
            ]
        )
    }

    @Test("RequestedSchema.defaultValues returns empty dictionary when properties are empty")
    func testDefaultValuesEmptyProperties() {
        let schema = Elicitation.RequestedSchema()
        #expect(schema.defaultValues.isEmpty)
    }

    @Test("RequestedSchema.defaultValues works on wire-decoded and round-tripped form parameters")
    func testDefaultValuesDecodedFromWireFormParameters() throws {
        let wireJSON = #"""
        {
            "mode": "form",
            "message": "Provide details",
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "name": {"type": "string", "default": "John Doe"},
                    "age": {"type": "integer", "default": 30},
                    "score": {"type": "number", "default": 95.5},
                    "status": {"type": "string", "enum": ["active", "pending"], "default": "active"},
                    "verified": {"type": "boolean", "default": true},
                    "tags": {
                        "type": "array",
                        "items": {"type": "string", "enum": ["a", "b"]},
                        "default": ["a", "b"]
                    },
                    "optional": {"type": "string"},
                    "cleared": {"type": "string", "default": null}
                }
            }
        }
        """#

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(CreateElicitation.Parameters.self, from: Data(wireJSON.utf8))
        let expected: [String: Value] = [
            "name": .string("John Doe"),
            "age": .int(30),
            "score": .double(95.5),
            "status": .string("active"),
            "verified": .bool(true),
            "tags": .array([.string("a"), .string("b")]),
        ]

        guard case .form(let form) = decoded else {
            Issue.record("Expected form parameters, got \(decoded)")
            return
        }
        #expect(form.requestedSchema.defaultValues == expected)

        let roundTrippedData = try MCPJSON.makeEncoder().encode(decoded)
        let roundTripped = try decoder.decode(CreateElicitation.Parameters.self, from: roundTrippedData)
        guard case .form(let roundTrippedForm) = roundTripped else {
            Issue.record("Expected round-tripped form parameters, got \(roundTripped)")
            return
        }
        #expect(roundTrippedForm.requestedSchema.defaultValues == expected)
    }

    @Test("Enumeration support")
    func testEnumerationSupport() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let property: Value = [
            "type": "string",
            "title": "Department",
            "enum": ["engineering", "design", "product"],
            "enumNames": ["Engineering", "Design", "Product"],
        ]

        let data = try encoder.encode(property)
        let decoded = try decoder.decode(Value.self, from: data)

        let object = decoded.objectValue
        let enumeration = object?["enum"]?.arrayValue?.compactMap { $0.stringValue }
        let enumNames = object?["enumNames"]?.arrayValue?.compactMap { $0.stringValue }

        #expect(enumeration == ["engineering", "design", "product"])
        #expect(enumNames == ["Engineering", "Design", "Product"])
    }

    @Test("CreateElicitation.Parameters coding")
    func testParametersCoding() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let schema = Elicitation.RequestedSchema(
            properties: [
                "username": [
                    "type": "string",
                    "minLength": 2,
                    "maxLength": 39,
                ]
            ],
            requiredProperties: ["username"]
        )

        let parameters = CreateElicitation.Parameters.form(
            .init(
                message: "Please share your GitHub username",
                requestedSchema: schema,
                meta: Metadata(fields: ["flow": "onboarding"])
            )
        )

        let data = try encoder.encode(parameters)
        let decoded = try decoder.decode(CreateElicitation.Parameters.self, from: data)

        #expect(decoded == parameters)
    }

    @Test("CreateElicitation.Result coding")
    func testResultCoding() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let result = CreateElicitation.Result(
            action: .accept,
            content: ["username": "octocat", "age": 30]
        )

        let data = try encoder.encode(result)
        let decoded = try decoder.decode(CreateElicitation.Result.self, from: data)

        #expect(decoded == result)
    }

    @Test("Client capabilities include elicitation")
    func testClientCapabilitiesIncludeElicitation() throws {
        let capabilities = Client.Capabilities(
            elicitation: .init()
        )

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(capabilities)
        let decoded = try decoder.decode(Client.Capabilities.self, from: data)

        #expect(decoded == capabilities)
    }

    @Test("Client elicitation handler registration")
    func testClientElicitationHandlerRegistration() async throws {
        let client = Client(info: .init(name: "TestClient", version: "1.0"), configuration: .handshake)

        await client.setElicitationHandler { parameters, _ in
            if case .form(let formParams) = parameters {
                #expect(formParams.message == "Collect input")
            }
            return CreateElicitation.Result(action: .decline)
        }
    }
}

@Suite("Elicitation 2025-11-25 Spec Tests")
struct Elicitation2025_11_25Tests {
    @Test("URL mode parameters encoding and decoding")
    func testURLModeParameters() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let params = CreateElicitation.Parameters.url(
            .init(
                message: "Please authenticate",
                url: "https://example.com/auth",
                elicitationID: "elicit-123"
            )
        )

        let data = try encoder.encode(params)
        let decoded = try decoder.decode(CreateElicitation.Parameters.self, from: data)

        #expect(decoded == params)
    }

    @Test("Form mode backward compatibility")
    func testFormModeBackwardCompatibility() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let params = CreateElicitation.Parameters.form(
            .init(message: "Enter your name", requestedSchema: .init())
        )

        let data = try encoder.encode(params)
        let decoded = try decoder.decode(CreateElicitation.Parameters.self, from: data)

        #expect(decoded == params)
    }

    @Test("ElicitationCompleteNotification")
    func testElicitationCompleteNotification() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let notification = ElicitationCompleteNotification.Parameters(
            elicitationID: "elicit-456"
        )

        let data = try encoder.encode(notification)
        let decoded = try decoder.decode(
            ElicitationCompleteNotification.Parameters.self, from: data
        )

        #expect(decoded == notification)
    }

    @Test("Client elicitation capabilities with sub-capabilities")
    func testElicitationSubCapabilities() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let capabilities = Client.Capabilities(
            elicitation: .init(form: .init(), url: .init())
        )

        let data = try encoder.encode(capabilities)
        let decoded = try decoder.decode(Client.Capabilities.self, from: data)

        #expect(decoded == capabilities)
    }

    @Test("URLElicitationRequiredError encoding and decoding")
    func testURLElicitationRequiredError() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let elicitationInfo = URLElicitationInfo(
            elicitationID: "elicit-789",
            url: "https://example.com/verify",
            message: "Please verify your identity"
        )

        let error = MCPError.urlElicitationRequired(
            message: "Authentication required",
            elicitations: [elicitationInfo]
        )

        let data = try encoder.encode(error)
        let decoded = try decoder.decode(MCPError.self, from: data)

        #expect(decoded == error)
    }
}

@Suite("Elicitation Integration Tests")
struct ElicitationIntegrationTests {

    @Test("Form-based elicitation flow")
    func testFormElicitationFlow() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "FormTestServer", version: "1.0")
        )

        let client = Client(
            info: .init(name: "FormTestClient", version: "1.0"),
            capabilities: .init(elicitation: .init()),
            configuration: .handshake
        )

        // Register handler on client that validates parameters
        await client.setElicitationHandler { parameters, _ in
            if case .form(let formParams) = parameters {
                #expect(formParams.message == "Please enter your details")
                #expect(formParams.requestedSchema.properties["email"] != nil)
                #expect(formParams.meta?["flow"]?.stringValue == "onboarding")

                // Return accepted response
                return CreateElicitation.Result(
                    action: .accept,
                    content: [
                        "email": "user@example.com",
                        "name": "Test User"
                    ]
                )
            } else {
                Issue.record("Expected form parameters")
                return CreateElicitation.Result(action: .decline)
            }
        }

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        // Server requests elicitation with form parameters
        let schema = Elicitation.RequestedSchema(
            title: "User Details",
            properties: [
                "email": ["type": "string", "format": "email"],
                "name": ["type": "string", "minLength": 2]
            ],
            requiredProperties: ["email"]
        )

        let result = try await server.requestElicitation(
            message: "Please enter your details",
            requestedSchema: schema,
            meta: Metadata(fields: ["flow": "onboarding"])
        )

        // Verify the response
        #expect(result.action == .accept)
        #expect(result.content?["email"]?.stringValue == "user@example.com")
        #expect(result.content?["name"]?.stringValue == "Test User")

        await server.stop()
        await client.disconnect()
    }

    @Test("Form elicitation handler returns RequestedSchema.defaultValues end to end")
    func testFormElicitationDefaultValuesFlow() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "DefaultsTestServer", version: "1.0")
        )

        let client = Client(
            info: .init(name: "DefaultsTestClient", version: "1.0"),
            capabilities: .init(elicitation: .init()),
            configuration: .handshake
        )

        await client.setElicitationHandler { parameters, _ in
            guard case .form(let formParams) = parameters else {
                Issue.record("Expected form parameters")
                return .decline
            }
            return .accept(formParams.requestedSchema.defaultValues)
        }

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        let schema = Elicitation.RequestedSchema(
            properties: [
                "name": ["type": "string", "default": "Ada"],
                "retries": ["type": "integer", "default": 3],
                "threshold": ["type": "number", "default": 0.75],
                "enabled": ["type": "boolean", "default": true],
                "tags": [
                    "type": "array",
                    "items": ["type": "string", "enum": ["a", "b"]],
                    "default": ["a", "b"],
                ],
                "nullDefault": ["type": "string", "default": .null],
                "objectDefault": ["type": "object", "default": ["nested": "value"]],
                "mixedArrayDefault": ["type": "array", "default": [.string("a"), .int(1)]],
                "omitted": ["type": "string"],
            ]
        )

        let result = try await server.requestElicitation(
            message: "Confirm defaults",
            requestedSchema: schema
        )

        #expect(result.action == .accept)
        #expect(
            result.content == [
                "name": .string("Ada"),
                "retries": .int(3),
                "threshold": .double(0.75),
                "enabled": .bool(true),
                "tags": .array([.string("a"), .string("b")]),
            ]
        )

        await server.stop()
        await client.disconnect()
    }

    @Test("URL-based elicitation flow")
    func testURLElicitationFlow() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "URLTestServer", version: "1.0")
        )

        let client = Client(
            info: .init(name: "URLTestClient", version: "1.0"),
            capabilities: .init(elicitation: .init(url: .init())),
            configuration: .handshake
        )

        // Register handler on client that validates URL parameters
        await client.setElicitationHandler { parameters, _ in
            if case .url(let urlParams) = parameters {
                #expect(urlParams.message == "Please authenticate")
                #expect(urlParams.url == "https://example.com/auth")
                #expect(urlParams.elicitationID.isEmpty == false)
                #expect(urlParams.meta?["provider"]?.stringValue == "oauth")

                // Return accepted response
                return CreateElicitation.Result(
                    action: .accept,
                    content: ["token": "auth-token-123"]
                )
            } else {
                Issue.record("Expected URL parameters")
                return CreateElicitation.Result(action: .decline)
            }
        }

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        // Server requests elicitation with URL parameters
        let result = try await server.requestElicitation(
            message: "Please authenticate",
            url: try #require(URL(string: "https://example.com/auth")),
            elicitationID: "elicit-test-123",
            meta: Metadata(fields: ["provider": "oauth"])
        )

        // Verify the response
        #expect(result.action == .accept)
        #expect(result.content?["token"]?.stringValue == "auth-token-123")

        await server.stop()
        await client.disconnect()
    }

    @Test("Declined elicitation")
    func testDeclinedElicitation() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "DeclineTestServer", version: "1.0")
        )

        let client = Client(
            info: .init(name: "DeclineTestClient", version: "1.0"),
            capabilities: .init(elicitation: .init()),
            configuration: .handshake
        )

        // Register handler that declines
        await client.setElicitationHandler { _, _ in
            CreateElicitation.Result(action: .decline)
        }

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        let result = try await server.requestElicitation(
            message: "Optional question",
            requestedSchema: .init()
        )

        #expect(result.action == .decline)
        #expect(result.content == nil)

        await server.stop()
        await client.disconnect()
    }

    @Test("Elicitation without handler fails")
    func testElicitationWithoutHandlerFails() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "ErrorTestServer", version: "1.0")
        )

        let client = Client(
            info: .init(name: "ErrorTestClient", version: "1.0"),
            configuration: .handshake
        )

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        // Should throw an error because client doesn't have elicitation capability
        await #expect(throws: MCPError.self) {
            _ = try await server.requestElicitation(
                message: "Test message",
                requestedSchema: .init()
            )
        }

        await server.stop()
        await client.disconnect()
    }

    @Test("Strict mode succeeds when client declares elicitation capability")
    func testElicitationStrictCapabilitiesSuccess() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "StrictTestServer", version: "1.0"),
            configuration: .strict
        )

        let client = Client(
            info: .init(name: "StrictTestClient", version: "1.0"),
            capabilities: .init(elicitation: .init()),
            configuration: .strictHandshake
        )

        // Register elicitation handler
        await client.setElicitationHandler { _, _ in
            CreateElicitation.Result(
                action: .accept,
                content: ["response": "strict mode success"]
            )
        }

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        // Should succeed because client declares elicitation capability
        let result = try await server.requestElicitation(
            message: "Test message",
            requestedSchema: .init()
        )

        #expect(result.action == .accept)
        #expect(result.content?["response"]?.stringValue == "strict mode success")

        await server.stop()
        await client.disconnect()
    }

    @Test("Strict mode fails when client doesn't declare elicitation capability")
    func testElicitationStrictCapabilitiesError() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "StrictTestServer", version: "1.0"),
            configuration: .strict
        )

        // Client WITHOUT elicitation capability in strict mode
        let client = Client(
            info: .init(name: "StrictTestClient", version: "1.0"),
            capabilities: .init(),
            configuration: .strictHandshake
        )

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        // Should fail because client doesn't declare elicitation capability in strict mode
        await #expect(throws: MCPError.self) {
            _ = try await server.requestElicitation(
                message: "Test message",
                requestedSchema: .init()
            )
        }

        await server.stop()
        await client.disconnect()
    }

    @Test("Strict mode Server.requestElicitation enforces form vs URL capability modes")
    func testServerRequestElicitationStrictModeChecks() async throws {
        // 1. Form-only client rejects URL elicitation in strict mode.
        do {
            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            let server = Server(info: .init(name: "s", version: "1"), configuration: .strict)
            let client = Client(
                info: .init(name: "c", version: "1"),
                capabilities: .init(elicitation: .init(form: .init())),
                configuration: .strictHandshake
            )
            try await server.start(transport: serverTransport)
            try await client.connect(transport: clientTransport)
            defer { Task { await server.stop(); await client.disconnect() } }

            await #expect(throws: MCPError.self) {
                _ = try await server.requestElicitation(
                    message: "Open URL",
                    url: URL(string: "https://example.com/auth")!,
                    elicitationID: "elicit-1"
                )
            }
        }

        // 2. URL-only client rejects form elicitation in strict mode.
        do {
            let (clientTransport, serverTransport) = InMemoryTransport.makePair()
            let server = Server(info: .init(name: "s", version: "1"), configuration: .strict)
            let client = Client(
                info: .init(name: "c", version: "1"),
                capabilities: .init(elicitation: .init(url: .init())),
                configuration: .strictHandshake
            )
            try await server.start(transport: serverTransport)
            try await client.connect(transport: clientTransport)
            defer { Task { await server.stop(); await client.disconnect() } }

            await #expect(throws: MCPError.self) {
                _ = try await server.requestElicitation(
                    message: "Fill form",
                    requestedSchema: .init()
                )
            }
        }
    }

    @Test("Client refuses undeclared elicitation even with a non-strict server")
    func testElicitationNonStrictCapabilities() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "NonStrictTestServer", version: "1.0"),
            configuration: .default  // Non-strict mode
        )

        // Client WITHOUT elicitation capability in non-strict mode
        let client = Client(
            info: .init(name: "NonStrictTestClient", version: "1.0"),
            capabilities: .init(),
            configuration: .handshake
        )

        let calls = Counter()
        await client.setElicitationHandler { _, _ in
            await calls.increment()
            return .accept
        }

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        await #expect(throws: MCPError.invalidParams("The client did not declare elicitation mode 'form'")) {
            _ = try await server.requestElicitation(message: "Test message", requestedSchema: .init())
        }
        #expect(await calls.value == 0)

        await server.stop()
        await client.disconnect()
    }

    @Test("Complex schema validation")
    func testComplexSchemaValidation() async throws {
        let schema = Elicitation.RequestedSchema(
            title: "User Profile",
            description: "Complete user profile information",
            properties: [
                "username": [
                    "type": "string",
                    "minLength": 3,
                    "maxLength": 20,
                    "pattern": "^[a-zA-Z0-9_]+$"
                ],
                "email": [
                    "type": "string",
                    "format": "email"
                ],
                "age": [
                    "type": "integer",
                    "minimum": 18,
                    "maximum": 120
                ],
                "preferences": [
                    "type": "object",
                    "properties": [
                        "theme": ["type": "string", "enum": ["light", "dark"]],
                        "notifications": ["type": "boolean"]
                    ]
                ]
            ],
            requiredProperties: ["username", "email"]
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let decoder = JSONDecoder()

        let data = try encoder.encode(schema)
        let decoded = try decoder.decode(Elicitation.RequestedSchema.self, from: data)

        #expect(decoded == schema)
    }

    @Test("Multiple elicitation requests in sequence")
    func testSequentialElicitations() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        let server = Server(
            info: .init(name: "SequentialTestServer", version: "1.0")
        )

        let client = Client(
            info: .init(name: "SequentialTestClient", version: "1.0"),
            capabilities: .init(elicitation: .init()),
            configuration: .handshake
        )

        // Register handler that echoes the message
        await client.setElicitationHandler { parameters, _ in
            if case .form(let formParams) = parameters {
                return CreateElicitation.Result(
                    action: .accept,
                    content: ["echo": Value(stringLiteral: formParams.message)]
                )
            } else {
                return CreateElicitation.Result(action: .decline)
            }
        }

        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        // Make multiple sequential requests
        let result1 = try await server.requestElicitation(message: "First question", requestedSchema: .init())
        #expect(result1.action == .accept)
        #expect(result1.content?["echo"]?.stringValue == "First question")

        let result2 = try await server.requestElicitation(message: "Second question", requestedSchema: .init())
        #expect(result2.action == .accept)
        #expect(result2.content?["echo"]?.stringValue == "Second question")

        let result3 = try await server.requestElicitation(message: "Third question", requestedSchema: .init())
        #expect(result3.action == .accept)
        #expect(result3.content?["echo"]?.stringValue == "Third question")

        await server.stop()
        await client.disconnect()
    }

    @Test(
        "Cancelling the task awaiting requestElicitation withdraws the request",
        .timeLimit(.minutes(1)), arguments: [false, true])
    func testCancellingRequestElicitationWithdrawsRequest(url: Bool) async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "ElicitationCancelServer", version: "1.0"))
        let client = Client(
            info: .init(name: "ElicitationCancelClient", version: "1.0"),
            capabilities: .init(elicitation: .init(form: .init(), url: .init())), configuration: .handshake)
        let started = Flag()
        let handlerCancelled = Flag()
        await client.setElicitationHandler { _, _ in
            await started.set()
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                if error is CancellationError { await handlerCancelled.set() }
                throw error
            }
            return CreateElicitation.Result(action: .decline)
        }
        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        let elicitation = Task {
            if url {
                try await server.requestElicitation(
                    message: "Sign in",
                    url: try #require(URL(string: "https://example.com/auth")),
                    elicitationID: "e-1")
            } else {
                try await server.requestElicitation(message: "Your name?", requestedSchema: .init())
            }
        }
        try #require(await eventually { await started.isSet })
        elicitation.cancel()

        let result = await outcome(within: .seconds(30)) { try await elicitation.value }
        #expect(result.error is CancellationError, "got \(result)")
        // The client got notifications/cancelled and cancelled its handler.
        #expect(await eventually { await handlerCancelled.isSet })

        await client.disconnect()
        await server.stop()
    }

    @Test(
        "Cancelling a tool call whose handler awaits requestElicitation cancels the client's elicitation",
        .timeLimit(.minutes(1)))
    func testCancellingToolCallWithdrawsElicitation() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = Server(info: .init(name: "ElicitationCancelServer", version: "1.0"), capabilities: .init(tools: .init()))
        let toolCancelled = Flag()
        await server.setHandler(for: CallTool.self) { _, context in
            do {
                _ = try await context.requestElicitation(message: "Confirm?", requestedSchema: .init())
            } catch {
                if error is CancellationError { await toolCancelled.set() }
                throw error
            }
            return CallTool.Result(content: [])
        }
        let client = Client(
            info: .init(name: "ElicitationCancelClient", version: "1.0"),
            capabilities: .init(elicitation: .init()), configuration: .handshake)
        let started = Flag()
        let handlerCancelled = Flag()
        await client.setElicitationHandler { _, _ in
            await started.set()
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                if error is CancellationError { await handlerCancelled.set() }
                throw error
            }
            return CreateElicitation.Result(action: .decline)
        }
        try await server.start(transport: serverTransport)
        try await client.connect(transport: clientTransport)

        let context = try await client.send(CallTool.request(.init(name: "confirm")))
        try #require(await eventually { await started.isSet })
        try await client.cancelRequest(context.id, reason: "The user closed the chat")

        // The server cancels the tool's handler, which withdraws its elicitation.
        #expect(await eventually { await toolCancelled.isSet })
        #expect(await eventually { await handlerCancelled.isSet })

        await client.disconnect()
        await server.stop()
    }

    @Test("CreateElicitation.Parameters meta accessor and Request.meta merging")
    func testElicitationParametersMetaAndMerging() throws {
        var form: CreateElicitation.Parameters = .form(
            message: "Name?",
            meta: Metadata(fields: ["k": "own"]))
        #expect(form.meta?["k"] == .string("own"))
        form.meta = Metadata(fields: ["k": "updated"])
        #expect(form.meta?["k"] == .string("updated"))

        let formReq = CreateElicitation.request(
            form, id: 1, meta: Metadata(fields: ["k": "outer", "extra": "yes"]))
        let formJSON = try JSONDecoder().decode(Value.self, from: MCPJSON.makeEncoder().encode(formReq))
        let formMeta = formJSON.objectValue?["params"]?.objectValue?["_meta"]?.objectValue
        #expect(formMeta?["k"] == .string("updated"))
        #expect(formMeta?["extra"] == .string("yes"))

        var url: CreateElicitation.Parameters = .url(
            message: "Sign in", url: "https://example.com/auth", elicitationID: "e1",
            meta: Metadata(fields: ["k": "url-own"]))
        #expect(url.meta?["k"] == .string("url-own"))
        url.meta = Metadata(fields: ["k": "url-updated"])
        #expect(url.meta?["k"] == .string("url-updated"))
        let urlReq = CreateElicitation.request(
            url, id: 2, meta: Metadata(fields: ["k": "outer", "extra": "yes"]))
        let urlJSON = try JSONDecoder().decode(Value.self, from: MCPJSON.makeEncoder().encode(urlReq))
        let urlMeta = urlJSON.objectValue?["params"]?.objectValue?["_meta"]?.objectValue
        #expect(urlMeta?["k"] == .string("url-updated"))
        #expect(urlMeta?["extra"] == .string("yes"))

        // .unknown preserves, updates, clears, and merges _meta in its raw object payload.
        var unknownWithMeta: CreateElicitation.Parameters = .unknown(
            mode: Elicitation.Mode(rawValue: "biometric"),
            ["mode": "biometric", "prompt": "Touch ID", "_meta": ["k": "unk-own"]])
        #expect(unknownWithMeta.meta?["k"] == .string("unk-own"))
        unknownWithMeta.meta = Metadata(fields: ["k": "unk-updated"])
        #expect(unknownWithMeta.meta?["k"] == .string("unk-updated"))
        let unknownReq1 = CreateElicitation.request(
            unknownWithMeta, id: 3, meta: Metadata(fields: ["k": "outer", "extra": "yes"]))
        let unknownJSON1 = try JSONDecoder().decode(Value.self, from: MCPJSON.makeEncoder().encode(unknownReq1))
        let unknownMeta1 = unknownJSON1.objectValue?["params"]?.objectValue?["_meta"]?.objectValue
        #expect(unknownMeta1?["k"] == .string("unk-updated"))
        #expect(unknownMeta1?["extra"] == .string("yes"))

        unknownWithMeta.meta = nil
        #expect(unknownWithMeta.meta == nil)
        let unknownReq2 = CreateElicitation.request(
            unknownWithMeta, id: 4, meta: Metadata(fields: ["extra": "injected"]))
        let unknownJSON2 = try JSONDecoder().decode(Value.self, from: MCPJSON.makeEncoder().encode(unknownReq2))
        let unknownMeta2 = unknownJSON2.objectValue?["params"]?.objectValue?["_meta"]?.objectValue
        #expect(unknownMeta2?["extra"] == .string("injected"))
        #expect(unknownMeta2?["k"] == nil)

        // Defensive branches: non-object .unknown payload and non-object _meta field.
        var unknownRaw: CreateElicitation.Parameters = .unknown(
            mode: Elicitation.Mode(rawValue: "biometric"), .string("raw"))
        #expect(unknownRaw.meta == nil)
        unknownRaw.meta = nil
        #expect(unknownRaw == .unknown(mode: Elicitation.Mode(rawValue: "biometric"), .string("raw")))
        let unknownRawReq = CreateElicitation.request(
            unknownRaw, id: 5, meta: Metadata(fields: ["extra": "from-outer"]))
        let unknownRawJSON = try JSONDecoder().decode(Value.self, from: MCPJSON.makeEncoder().encode(unknownRawReq))
        let unknownRawParams = unknownRawJSON.objectValue?["params"]?.objectValue
        #expect(unknownRawParams?["mode"] == .string("biometric"))
        #expect(unknownRawParams?["_meta"]?.objectValue?["extra"] == .string("from-outer"))
        unknownRaw.meta = Metadata(fields: ["k": "set-on-raw"])
        #expect(unknownRaw.meta?["k"] == .string("set-on-raw"))

        var unknownNonObjectMeta: CreateElicitation.Parameters = .unknown(
            mode: Elicitation.Mode(rawValue: "biometric"),
            ["mode": "biometric", "_meta": "not-an-object"])
        #expect(unknownNonObjectMeta.meta == nil)
        let unknownNonObjReq = CreateElicitation.request(
            unknownNonObjectMeta, id: 6, meta: Metadata(fields: ["extra": "merged"]))
        let unknownNonObjJSON = try JSONDecoder().decode(
            Value.self, from: MCPJSON.makeEncoder().encode(unknownNonObjReq))
        let unknownNonObjMeta = unknownNonObjJSON.objectValue?["params"]?.objectValue?["_meta"]?.objectValue
        #expect(unknownNonObjMeta?["extra"] == .string("merged"))
        unknownNonObjectMeta.meta = nil
        if case .unknown(_, .object(let fields)) = unknownNonObjectMeta {
            #expect(fields["_meta"] == nil)
        } else {
            Issue.record("Expected object payload after clearing non-object _meta")
        }

        // Form.mode is read-only (.form or nil), includesMode controls wire presence, and decode rejects non-form.
        let omittedModeForm = CreateElicitation.Parameters.Form(message: "Enter")
        #expect(omittedModeForm.mode == nil)
        let omittedWire = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(omittedModeForm)).objectValue
        #expect(omittedWire?["mode"] == nil)

        let explicitModeForm = CreateElicitation.Parameters.Form(message: "Enter", includesMode: true)
        #expect(explicitModeForm.mode == .form)
        let explicitWire = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(explicitModeForm)).objectValue
        #expect(explicitWire?["mode"] == .string("form"))
        let decodedExplicitForm = try JSONDecoder().decode(
            CreateElicitation.Parameters.Form.self,
            from: Data(#"{"mode":"form","message":"Enter","requestedSchema":{"type":"object","properties":{}}}"#.utf8))
        #expect(decodedExplicitForm.mode == .form)
        let decodedOmittedForm = try JSONDecoder().decode(
            CreateElicitation.Parameters.Form.self,
            from: Data(#"{"message":"Enter","requestedSchema":{"type":"object","properties":{}}}"#.utf8))
        #expect(decodedOmittedForm.mode == nil)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(
                CreateElicitation.Parameters.Form.self,
                from: Data(#"{"mode":"url","message":"Enter","requestedSchema":{"type":"object","properties":{}}}"#.utf8))
        }

        // Direct URLMode decoding rejects a mismatched mode value.
        let mismatchedMode = Data(
            #"{"mode":"form","message":"Sign in","url":"https://example.com","elicitationId":"e1"}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(CreateElicitation.Parameters.URLMode.self, from: mismatchedMode)
        }
    }
}

@Suite("Elicitation 2026-07-28 Spec Tests")
struct Elicitation2026_07_28Tests {
    /// `schema/2026-07-28/examples/ElicitRequestURLParams/elicit-sensitive-data.json`:
    /// 2026-07-28 dropped `elicitationId` from URL-mode requests.
    let specExample = """
        {
          "mode": "url",
          "url": "https://mcp.example.com/ui/set_api_key",
          "message": "Please provide your API key to continue."
        }
        """

    @Test("URL mode parameters without elicitationId decode")
    func testURLModeWithoutElicitationIDDecodes() throws {
        let decoded = try JSONDecoder().decode(
            CreateElicitation.Parameters.self, from: Data(specExample.utf8))

        guard case .url(let params) = decoded else {
            Issue.record("Expected URL mode, got \(decoded)")
            return
        }
        #expect(params.message == "Please provide your API key to continue.")
        #expect(params.url == "https://mcp.example.com/ui/set_api_key")
        #expect(params.elicitationID == "")

        let direct = try JSONDecoder().decode(
            CreateElicitation.Parameters.URLMode.self, from: Data(specExample.utf8))
        #expect(direct == params)
    }

    @Test("URL mode parameters without elicitationId re-encode without it")
    func testURLModeWithoutElicitationIDRoundTrips() throws {
        let decoded = try JSONDecoder().decode(
            CreateElicitation.Parameters.self, from: Data(specExample.utf8))
        let expected: Value = [
            "mode": "url",
            "url": "https://mcp.example.com/ui/set_api_key",
            "message": "Please provide your API key to continue.",
        ]

        #expect(try Value(encoding: decoded) == expected)
        guard case .url(let params) = decoded else {
            Issue.record("Expected URL mode, got \(decoded)")
            return
        }
        #expect(try Value(encoding: params) == expected)
    }

    @Test("URL mode parameters with an elicitationId still encode it")
    func testURLModeWithElicitationIDEncodesIt() throws {
        let params = CreateElicitation.Parameters.URLMode(
            message: "Please authenticate",
            url: "https://example.com/auth",
            elicitationID: "elicit-123"
        )

        let viaEnum = try Value(encoding: CreateElicitation.Parameters.url(params))
        #expect(viaEnum.objectValue?["elicitationId"] == "elicit-123")
        #expect(try Value(encoding: params).objectValue?["elicitationId"] == "elicit-123")
    }

    @Test("A non-string elicitationId fails to decode", arguments: ["42", "true", "{}"])
    func testNonStringElicitationIDThrows(raw: String) throws {
        let json = #"{"mode":"url","message":"m","url":"https://example.com","elicitationId":\#(raw)}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(CreateElicitation.Parameters.self, from: Data(json.utf8))
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(CreateElicitation.Parameters.URLMode.self, from: Data(json.utf8))
        }
    }

    @Test("A null or empty elicitationId decodes as empty and re-encodes without it",
          arguments: ["null", #""""#])
    func testNullOrEmptyElicitationID(raw: String) throws {
        let json = #"{"mode":"url","message":"m","url":"https://example.com","elicitationId":\#(raw)}"#
        let decoded = try JSONDecoder().decode(CreateElicitation.Parameters.self, from: Data(json.utf8))
        guard case .url(let params) = decoded else {
            Issue.record("Expected URL mode, got \(decoded)")
            return
        }
        #expect(params.elicitationID == "")
        #expect(
            try JSONDecoder().decode(CreateElicitation.Parameters.URLMode.self, from: Data(json.utf8)) == params)
        let expected: Value = ["mode": "url", "message": "m", "url": "https://example.com"]
        #expect(try Value(encoding: decoded) == expected)
    }

    @Test("An empty elicitationId is left out while _meta is kept")
    func testEmptyElicitationIDKeepsMeta() throws {
        let params = CreateElicitation.Parameters.URLMode(
            message: "m", url: "https://example.com", elicitationID: "",
            meta: Metadata(fields: ["own": "yes"]))
        let encoded = try Value(encoding: CreateElicitation.Parameters.url(params)).objectValue
        #expect(encoded?.keys.contains("elicitationId") == false)
        #expect(encoded?["_meta"] == ["own": "yes"])

        // Request-level metadata merges into the same `_meta`.
        let request = CreateElicitation.request(.url(params), meta: Metadata(fields: ["extra": 1]))
        let wire = try Value(encoding: request).objectValue?["params"]?.objectValue
        #expect(wire?.keys.contains("elicitationId") == false)
        #expect(wire?["_meta"]?.objectValue?["own"] == "yes")
        #expect(wire?["_meta"]?.objectValue?["extra"] == 1)
    }

    @Test("Form mode encodes through Form")
    func testFormEncodesThroughForm() throws {
        let form = CreateElicitation.Parameters.Form(
            message: "Fill", requestedSchema: .init(), meta: Metadata(fields: ["own": "yes"]))
        #expect(try Value(encoding: CreateElicitation.Parameters.form(form)) == Value(encoding: form))
    }
}
