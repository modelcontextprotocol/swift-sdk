/**
 * Everything client - a single conformance test client that handles all scenarios.
 *
 * Usage: mcp-everything-client <server-url>
 *
 * The scenario name is read from the MCP_CONFORMANCE_SCENARIO environment variable,
 * which is set by the conformance test runner.
 *
 * This client routes to the appropriate behavior based on the scenario name,
 * consolidating all the individual test clients into one.
 */

import Crypto
import Foundation
import Logging
import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// MARK: - Scenario Handlers

typealias ScenarioHandler = ([String]) async throws -> Void

/// The protocol mode for the harness leg: discover-first at 2026-07-28 and
/// later (and outside the harness), the `initialize` handshake otherwise.
let conformanceProtocolMode: Client.ProtocolMode = {
    guard let version = ProcessInfo.processInfo.environment["MCP_CONFORMANCE_PROTOCOL_VERSION"],
        Version.handshake.contains(version)
    else { return .automatic }
    return .handshake
}()

/// A client configured for the harness leg.
func makeConformanceClient(capabilities: Client.Capabilities = .init()) -> Client {
    Client(
        info: .init(name: "test-client", version: "1.0.0"),
        capabilities: capabilities,
        configuration: .init(protocolMode: conformanceProtocolMode))
}

// MARK: - Authorization Scenarios

private func loadConformanceContext() -> [String: String] {
    let env = ProcessInfo.processInfo.environment

    if let raw = env["MCP_CONFORMANCE_CONTEXT"],
        let data = raw.data(using: .utf8),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    {
        var parsed: [String: String] = [:]
        for (key, value) in json {
            if let value = value as? String {
                parsed[key] = value
            }
        }
        return parsed
    }

    var parsed: [String: String] = [:]
    if let clientID = env["MCP_CONFORMANCE_CLIENT_ID"] {
        parsed["client_id"] = clientID
    }
    if let clientSecret = env["MCP_CONFORMANCE_CLIENT_SECRET"] {
        parsed["client_secret"] = clientSecret
    }
    return parsed
}

/// Placeholder delegate cleared immediately so the conformance client uses the
/// built-in no-redirect HTTP path for the authorization code flow.
private struct NoOpAuthorizationDelegate: OAuthAuthorizationDelegate {
    func presentAuthorizationURL(_ url: URL, redirectURI: URL) async throws -> URL {
        throw ConformanceError.invalidArguments("Unexpected interactive authorization")
    }
}

private func makeHeadlessAuthorizationCodeConfiguration(
    authentication: OAuthConfiguration.TokenEndpointAuthentication
) -> OAuthConfiguration {
    let port = Int.random(in: 49152...65535)
    let redirectURI = URL(string: "http://127.0.0.1:\(port)/callback")!
    var configuration = OAuthConfiguration.authorizationCode(
        authentication: authentication,
        redirectURI: redirectURI,
        delegate: NoOpAuthorizationDelegate()
    )
    configuration.authorizationDelegate = nil
    return configuration
}

private let defaultCIMDURL = URL(string: "https://conformance-test.local/client-metadata.json")!

private func requiredContextValue(_ key: String, in context: [String: String]) throws -> String {
    guard let value = context[key], !value.isEmpty else {
        throw ConformanceError.invalidArguments("Missing required conformance context field '\(key)'")
    }
    return value
}

private func publicClientAuthentication(
    for clientID: String?
) -> OAuthConfiguration.TokenEndpointAuthentication {
    guard let clientID, !clientID.isEmpty else {
        return .dynamicRegistration
    }
    if let url = URL(string: clientID), url.scheme != nil {
        return .clientIDMetadataDocument(url)
    }
    return .publicClient(clientID: clientID)
}

private func authorizationCodeAuthentication(
    from context: [String: String]
) -> OAuthConfiguration.TokenEndpointAuthentication {
    if let clientID = context["client_id"], !clientID.isEmpty {
        if let clientSecret = context["client_secret"], !clientSecret.isEmpty {
            return .clientSecretBasic(clientID: clientID, clientSecret: clientSecret)
        }
        return publicClientAuthentication(for: clientID)
    }
    return .clientIDMetadataDocument(defaultCIMDURL)
}

private func makeOAuthConfiguration(
    for scenario: String,
    context: [String: String]
) throws -> OAuthConfiguration {
    var configuration: OAuthConfiguration
    switch scenario {
    case "auth/client-credentials-basic":
        let clientID = try requiredContextValue("client_id", in: context)
        let clientSecret = try requiredContextValue("client_secret", in: context)
        configuration = .clientCredentials(
            authentication: .clientSecretBasic(
                clientID: clientID,
                clientSecret: clientSecret
            )
        )

    case "auth/client-credentials-jwt":
        let clientID = try requiredContextValue("client_id", in: context)
        let privateKeyPEM = try requiredContextValue("private_key_pem", in: context)
        let signingAlgorithm = context["signing_algorithm"] ?? "ES256"
        guard signingAlgorithm.uppercased() == "ES256" else {
            throw ConformanceError.invalidArguments(
                "Unsupported signing algorithm: \(signingAlgorithm)"
            )
        }
        let privateKey = try P256.Signing.PrivateKey(pemRepresentation: privateKeyPEM)
        configuration = .clientCredentials(
            authentication: .privateKeyJWT(
                clientID: clientID,
                key: privateKey
            )
        )

    case "auth/enterprise-managed-authorization":
        // SEP-990: ID token -> ID-JAG at the IdP -> access token at the AS.
        // The harness names the AS only in the protected resource metadata.
        let clientID = try requiredContextValue("client_id", in: context)
        let clientSecret = try requiredContextValue("client_secret", in: context)
        let idToken = try requiredContextValue("idp_id_token", in: context)
        let idpTokenEndpointString = try requiredContextValue("idp_token_endpoint", in: context)
        guard let idpTokenEndpoint = URL(string: idpTokenEndpointString),
            idpTokenEndpoint.scheme != nil,
            idpTokenEndpoint.host != nil
        else {
            throw ConformanceError.invalidArguments(
                "Invalid conformance context URL for 'idp_token_endpoint': \(idpTokenEndpointString)"
            )
        }
        let idpClientID = try requiredContextValue("idp_client_id", in: context)
        var identityProvider = OAuthConfiguration.EnterpriseIdentityProvider(
            endpoint: .tokenEndpoint(idpTokenEndpoint),
            authentication: publicClientAuthentication(for: idpClientID))
        identityProvider.allowsLoopbackHTTP = true
        configuration = .enterpriseManaged(
            authentication: .clientSecretBasic(clientID: clientID, clientSecret: clientSecret),
            authorizationServer: nil,
            identityProvider: identityProvider,
            idTokenProvider: { _ in idToken },
            allowsDiscoveredAuthorizationServer: true)

    case "auth/wif-jwt-bearer":
        // SEP-1933: the workload's JWT is the assertion; the client is public.
        let workloadJWT = try requiredContextValue("valid_jwt", in: context)
        // The harness names the AS only in the protected resource metadata.
        configuration = .jwtBearer(assertionProvider: { _, _ in workloadJWT })
        configuration.allowsDiscoveredAuthorizationServer = true

    case "auth/dpop", "auth/dpop-nonce":
        // SEP-1932: DPoP-bound tokens.
        configuration = makeHeadlessAuthorizationCodeConfiguration(
            authentication: authorizationCodeAuthentication(from: context)
        )
        configuration.dpop = .ephemeral()

    // An empty client ID registers dynamically; a supplied one is pre-registered.
    case let s where s.hasPrefix("auth/client-credentials"):
        configuration = .clientCredentials(
            authentication: publicClientAuthentication(for: context["client_id"])
        )

    default:
        configuration = makeHeadlessAuthorizationCodeConfiguration(
            authentication: authorizationCodeAuthentication(from: context)
        )
    }

    // Conformance harness currently uses loopback http AS endpoints.
    configuration.allowLoopbackHTTPAuthorizationServerEndpoints = true
    return configuration
}

func runAuthorizationScenario(scenario: String, args: [String]) async throws {
    var logger = Logger(
        label: "mcp.conformance.client.auth",
        factory: { StreamLogHandler.standardError(label: $0) }
    )
    logger.logLevel = .debug

    logger.debug("Starting auth scenario", metadata: ["scenario": "\(scenario)"])

    guard let serverURLString = args.last,
        let serverURL = URL(string: serverURLString)
    else {
        throw ConformanceError.invalidArguments("Valid server URL is required")
    }

    let context = loadConformanceContext()
    let oauthConfig = try makeOAuthConfiguration(for: scenario, context: context)

    let transport = HTTPClientTransport(
        endpoint: serverURL,
        opensStandaloneStream: true,
        authorizer: OAuthAuthorizer(configuration: oauthConfig),
        logger: logger
    )

    let client = makeConformanceClient()

    _ = try await client.connect(transport: transport)

    // Exercise both initialization and regular request paths.
    let tools = try await client.listTools().tools
    logger.debug("Auth scenario listed tools", metadata: ["count": "\(tools.count)"])

    if let firstTool = tools.first {
        _ = try await client.callTool(name: firstTool.name, arguments: stubArguments(for: firstTool))
    }

    await client.disconnect()
    logger.debug("Auth scenario completed", metadata: ["scenario": "\(scenario)"])
}

// MARK: - Basic Scenarios

/// Basic client that connects, initializes, and lists tools
func runInitializeScenario(_ args: [String]) async throws {
    var logger = Logger(
        label: "mcp.conformance.client.initialize",
        factory: { StreamLogHandler.standardError(label: $0) }
    )
    logger.logLevel = .debug

    logger.debug("Starting initialize scenario")

    // Get server URL from args
    guard let serverURLString = args.last,
          let serverURL = URL(string: serverURLString) else {
        throw ConformanceError.invalidArguments("Valid server URL is required")
    }

    // Create HTTP transport
    let transport = HTTPClientTransport(
        endpoint: serverURL,
        logger: logger
    )

    // Create client
    let client = makeConformanceClient()

    // Connect
    let initResult = try await client.connect(transport: transport)
    logger.debug("Successfully connected to MCP server", metadata: [
        "serverName": "\(initResult.serverInfo?.name ?? "-")",
        "serverVersion": "\(initResult.serverInfo?.version ?? "-")"
    ])

    // List tools
    let tools = try await client.listTools().tools
    logger.debug("Successfully listed tools", metadata: [
        "toolCount": "\(tools.count)"
    ])

    // Disconnect
    await client.disconnect()

    logger.debug("Initialize scenario completed successfully")
}

/// Client that calls the add_numbers tool
func runToolsCallScenario(_ args: [String]) async throws {
    var logger = Logger(
        label: "mcp.conformance.client.tools_call",
        factory: { StreamLogHandler.standardError(label: $0) }
    )
    logger.logLevel = .debug

    logger.debug("Starting tools_call scenario")

    // Get server URL from args
    guard let serverURLString = args.last,
          let serverURL = URL(string: serverURLString) else {
        throw ConformanceError.invalidArguments("Valid server URL is required")
    }

    // Create HTTP transport
    let transport = HTTPClientTransport(
        endpoint: serverURL,
        logger: logger
    )

    // Create client
    let client = makeConformanceClient()

    // Connect
    try await client.connect(transport: transport)
    logger.debug("Successfully connected to MCP server")

    // List tools
    let tools = try await client.listTools().tools
    logger.debug("Successfully listed tools", metadata: [
        "toolCount": "\(tools.count)"
    ])

    // Call the add_numbers tool
    if tools.contains(where: { $0.name == "add_numbers" }) {
        let result = try await client.callTool(
            name: "add_numbers",
            arguments: ["a": 5, "b": 3]
        )
        logger.debug("Tool call result", metadata: [
            "isError": "\(result.isError)",
            "contentCount": "\(result.content.count)"
        ])
    } else {
        logger.warning("add_numbers tool not found")
    }

    // Disconnect
    await client.disconnect()

    logger.debug("Tools call scenario completed successfully")
}

/// Lists tools and echoes the `json_schema_2020_12_tool` input schema back
/// through `json_schema_echo`, so the harness can check that no JSON Schema
/// 2020-12 keyword was dropped while decoding `tools/list`.
func runJSONSchemaPreservationScenario(_ args: [String]) async throws {
    var logger = Logger(
        label: "mcp.conformance.client.json_schema",
        factory: { StreamLogHandler.standardError(label: $0) }
    )
    logger.logLevel = .debug

    guard let serverURLString = args.last,
          let serverURL = URL(string: serverURLString) else {
        throw ConformanceError.invalidArguments("Valid server URL is required")
    }

    let client = makeConformanceClient()
    try await client.connect(transport: HTTPClientTransport(endpoint: serverURL, logger: logger))

    let tools = try await client.listTools().tools
    guard let focal = tools.first(where: { $0.name == "json_schema_2020_12_tool" }) else {
        throw ConformanceError.invalidArguments("json_schema_2020_12_tool not listed")
    }
    _ = try await client.callTool(name: "json_schema_echo", arguments: ["schema": focal.inputSchema])

    await client.disconnect()
}

/// Connects with every client capability declared, then lists tools and
/// calls `add_numbers`. The harness checks each request's `_meta` envelope and
/// `MCP-Protocol-Version` header (SEP-2575).
func runRequestMetadataScenario(_ args: [String]) async throws {
    guard let serverURLString = args.last, let serverURL = URL(string: serverURLString) else {
        throw ConformanceError.invalidArguments("Valid server URL is required")
    }
    let client = makeConformanceClient(
        capabilities: Client.Capabilities(
            sampling: .init(), elicitation: .init(form: .init(), url: .init()),
            roots: .init(listChanged: true)))
    await client.withSamplingHandler { _ in
        CreateSamplingMessage.Result(model: "stub", role: .assistant, content: .text("stub"), stopReason: .endTurn)
    }
    await client.setElicitationHandler { _, _ in CreateElicitation.Result(action: .decline) }
    await client.withRootsHandler { [] }

    try await client.connect(transport: HTTPClientTransport(endpoint: serverURL))
    _ = try await client.listTools()
    _ = try await client.callTool(name: "add_numbers", arguments: ["a": 5, "b": 3])
    await client.disconnect()
}

/// Lists tools; the scenario fails if the client fetches a network `$ref` (SEP-2106).
func runJSONSchemaRefNoDerefScenario(_ args: [String]) async throws {
    guard let serverURLString = args.last, let serverURL = URL(string: serverURLString) else {
        throw ConformanceError.invalidArguments("Valid server URL is required")
    }
    let client = makeConformanceClient()
    try await client.connect(transport: HTTPClientTransport(endpoint: serverURL))
    _ = try await client.listTools()
    await client.disconnect()
}

// MARK: - Request Header Scenarios (SEP-2243)

/// Stub arguments for the required properties of a tool input schema.
private func stubArguments(for tool: Tool) -> [String: Value] {
    let schema = tool.inputSchema.objectValue
    let properties = schema?["properties"]?.objectValue ?? [:]
    var arguments: [String: Value] = [:]
    for name in schema?["required"]?.arrayValue?.compactMap(\.stringValue) ?? [] {
        switch properties[name]?.objectValue?["type"]?.stringValue {
        case "integer", "number": arguments[name] = 0
        case "boolean": arguments[name] = false
        case "object": arguments[name] = [:]
        case "array": arguments[name] = []
        default: arguments[name] = "stub"
        }
    }
    return arguments
}

/// Exercises every request that carries `Mcp-Method` and `Mcp-Name`.
func runHTTPStandardHeadersScenario(_ args: [String]) async throws {
    guard let serverURLString = args.last, let serverURL = URL(string: serverURLString) else {
        throw ConformanceError.invalidArguments("Valid server URL is required")
    }
    let client = makeConformanceClient()
    try await client.connect(transport: HTTPClientTransport(endpoint: serverURL))
    for tool in try await client.listTools().tools {
        _ = try await client.callTool(name: tool.name, arguments: stubArguments(for: tool))
    }
    for resource in try await client.listResources().resources {
        _ = try await client.readResource(uri: resource.uri)
    }
    for prompt in try await client.listPrompts().prompts {
        _ = try await client.getPrompt(name: prompt.name)
    }
    await client.disconnect()
}

/// Calls the tools named in `context.toolCalls` with their arguments.
func runHTTPCustomHeadersScenario(_ args: [String]) async throws {
    guard let serverURLString = args.last, let serverURL = URL(string: serverURLString) else {
        throw ConformanceError.invalidArguments("Valid server URL is required")
    }
    struct Context: Decodable {
        struct ToolCall: Decodable {
            let name: String
            let arguments: [String: Value]?
        }
        let toolCalls: [ToolCall]
    }
    let raw = ProcessInfo.processInfo.environment["MCP_CONFORMANCE_CONTEXT"] ?? "{}"
    let context = try JSONDecoder().decode(Context.self, from: Data(raw.utf8))

    let client = makeConformanceClient()
    try await client.connect(transport: HTTPClientTransport(endpoint: serverURL))
    _ = try await client.listTools()
    for call in context.toolCalls {
        _ = try await client.callTool(name: call.name, arguments: call.arguments)
    }
    await client.disconnect()
}

/// Calls every listed tool; the client must have dropped tools with invalid
/// `x-mcp-header` annotations.
func runHTTPInvalidToolHeadersScenario(_ args: [String]) async throws {
    guard let serverURLString = args.last, let serverURL = URL(string: serverURLString) else {
        throw ConformanceError.invalidArguments("Valid server URL is required")
    }
    let client = makeConformanceClient()
    try await client.connect(transport: HTTPClientTransport(endpoint: serverURL))
    for tool in try await client.listTools().tools {
        _ = try await client.callTool(name: tool.name, arguments: stubArguments(for: tool))
    }
    await client.disconnect()
}

// MARK: - Multi round-trip (SEP-2322)

/// Calls the mock's MRTR tools. The first elicitation also calls an
/// unrelated tool, between the rounds of another call.
func runMultiRoundTripClientScenario(_ args: [String]) async throws {
    guard let serverURLString = args.last, let serverURL = URL(string: serverURLString) else {
        throw ConformanceError.invalidArguments("Valid server URL is required")
    }
    let client = makeConformanceClient(capabilities: .init(elicitation: .init()))
    let calledUnrelated = Flag()
    await client.setElicitationHandler { _, _ in
        if await calledUnrelated.set() {
            _ = try await client.callTool(name: "test_mrtr_unrelated")
        }
        return CreateElicitation.Result(action: .accept, content: ["confirmed": true])
    }
    try await client.connect(transport: HTTPClientTransport(endpoint: serverURL))
    _ = try await client.listTools()
    for name in ["test_mrtr_echo_state", "test_mrtr_no_state", "test_mrtr_no_result_type"] {
        _ = try await client.callTool(name: name)
    }
    await client.disconnect()
}

/// Reports whether it was set before.
actor Flag {
    private var isSet = false
    func set() -> Bool {
        defer { isSet = true }
        return !isSet
    }
}

// MARK: - SSE Scenarios

/// Handler for SSE-related scenarios (retry, reconnection, etc.)
func runSSEScenario(_ args: [String]) async throws {
    var logger = Logger(
        label: "mcp.conformance.client.sse",
        factory: { StreamLogHandler.standardError(label: $0) }
    )
    logger.logLevel = .debug

    logger.debug("Starting SSE scenario")

    // Get server URL from args
    guard let serverURLString = args.last,
          let serverURL = URL(string: serverURLString) else {
        throw ConformanceError.invalidArguments("Valid server URL is required")
    }

    // POST response stream resumption runs independently of the standalone GET stream;
    // disabling the standalone stream avoids racing a background GET with tools/call.
    let transport = HTTPClientTransport(
        endpoint: serverURL,
        opensStandaloneStream: false,
        logger: logger
    )

    // Create client
    let client = makeConformanceClient()

    // Connect
    let initResult = try await client.connect(transport: transport)
    logger.debug("Successfully connected to MCP server", metadata: [
        "serverName": "\(initResult.serverInfo?.name ?? "-")",
        "serverVersion": "\(initResult.serverInfo?.version ?? "-")"
    ])

    // List tools and verify test_reconnection is advertised
    let tools = try await client.listTools().tools
    guard tools.contains(where: { $0.name == "test_reconnection" }) else {
        throw ConformanceError.invalidArguments("test_reconnection tool not listed")
    }

    // Call the test_reconnection tool to trigger SSE stream closure and retry test.
    // The server will close the POST SSE stream without the response,
    // then deliver it on the resumed GET SSE stream after we reconnect.
    logger.debug("Calling test_reconnection tool...")
    let result = try await client.callTool(name: "test_reconnection", arguments: [:])
    logger.debug("Tool call result received", metadata: [
        "isError": "\(result.isError)",
        "contentCount": "\(result.content.count)"
    ])

    // Disconnect
    await client.disconnect()

    logger.debug("SSE scenario completed")
}

/// Client that handles elicitation-sep1034-client-defaults scenario
/// Tests that client properly applies default values for omitted fields
func runElicitationSEP1034ClientDefaults(_ args: [String]) async throws {
    var logger = Logger(
        label: "mcp.conformance.client.elicitation_client_defaults",
        factory: { StreamLogHandler.standardError(label: $0) }
    )
    logger.logLevel = .debug

    logger.debug("Starting elicitation-sep1034-client-defaults scenario")

    // Get server URL from args
    guard let serverURLString = args.last,
          let serverURL = URL(string: serverURLString) else {
        throw ConformanceError.invalidArguments("Valid server URL is required")
    }

    // Create HTTP transport with streaming enabled for bidirectional communication
    let transport = HTTPClientTransport(
        endpoint: serverURL,
        opensStandaloneStream: true,
        logger: logger
    )

    // Create client with elicitation capabilities
    let client = makeConformanceClient(
        capabilities: Client.Capabilities(
            elicitation: Client.Capabilities.Elicitation(form: .init(), url: .init())
        )
    )

    // Set up elicitation handler that accepts defaults BEFORE connecting
    await client.setElicitationHandler { [logger] params, _ in
        switch params {
        case .form(let formParams):
            logger.debug("Elicitation handler invoked", metadata: [
                "message": "\(formParams.message)"
            ])
            return .accept(formParams.requestedSchema.defaultValues)
        case .url(let urlParams):
            logger.debug("Declining URL elicitation in form-defaults scenario", metadata: [
                "message": "\(urlParams.message)"
            ])
            return .decline
        case .unknown:
            return .decline
        }
    }

    // Connect
    try await client.connect(transport: transport)
    logger.debug("Successfully connected to MCP server")

    // List tools
    let tools = try await client.listTools().tools
    logger.debug("Successfully listed tools", metadata: [
        "toolCount": "\(tools.count)"
    ])

    // Call the test_client_elicitation_defaults tool
    guard tools.contains(where: { $0.name == "test_client_elicitation_defaults" }) else {
        await client.disconnect()
        throw ConformanceError.invalidArguments("test_client_elicitation_defaults tool not found")
    }

    let result = try await client.callTool(
        name: "test_client_elicitation_defaults",
        arguments: [:]
    )
    logger.debug("Tool call result", metadata: [
        "isError": "\(result.isError)",
        "contentCount": "\(result.content.count)"
    ])

    // Disconnect
    await client.disconnect()

    logger.debug("Elicitation client defaults scenario completed successfully")
}

// MARK: - Scenario Registry

nonisolated(unsafe) let scenarioHandlers: [String: ScenarioHandler] = [
    "initialize": runInitializeScenario,
    "tools_call": runToolsCallScenario,
    "sse-retry": runSSEScenario,
    "elicitation-sep1034-client-defaults": runElicitationSEP1034ClientDefaults,
    "json-schema-2020-12-preservation": runJSONSchemaPreservationScenario,
    "json-schema-ref-no-deref": runJSONSchemaRefNoDerefScenario,
    "request-metadata": runRequestMetadataScenario,
    "http-standard-headers": runHTTPStandardHeadersScenario,
    "http-custom-headers": runHTTPCustomHeadersScenario,
    "http-invalid-tool-headers": runHTTPInvalidToolHeadersScenario,
    "sep-2322-client-request-state": runMultiRoundTripClientScenario,
    "sep-2640-client-no-prefetch": runSkillsListingScenario,
    "sep-2640-client-verify-digest": runSkillsLoadingScenario,
    "sep-2640-client-verify-size": runSkillsLoadingScenario,
    "sep-2640-client-verify-frontmatter": runSkillsLoadingScenario,
]

// MARK: - Error Types

enum ConformanceError: Error, CustomStringConvertible {
    case missingScenario
    case unknownScenario(String)
    case invalidArguments(String)

    var description: String {
        switch self {
        case .missingScenario:
            return "MCP_CONFORMANCE_SCENARIO environment variable not set"
        case .unknownScenario(let scenario):
            return "Unknown conformance scenario: \(scenario)"
        case .invalidArguments(let message):
            return "Invalid arguments: \(message)"
        }
    }
}

struct ConformanceClient {
    static func run() async {
        do {
            // Get scenario from environment
            guard let scenario = ProcessInfo.processInfo.environment["MCP_CONFORMANCE_SCENARIO"] else {
                var stderr = StandardError()
                print("Error: MCP_CONFORMANCE_SCENARIO environment variable not set", to: &stderr)
                Foundation.exit(1)
            }

            // Get server URL from arguments (last argument)
            let args = Array(CommandLine.arguments.dropFirst())
            guard !args.isEmpty else {
                var stderr = StandardError()
                print("Usage: mcp-everything-client <server-url>", to: &stderr)
                print("Error: Server URL is required", to: &stderr)
                Foundation.exit(1)
            }

            // Get handler for scenario
            let handler: ScenarioHandler
            if let explicitHandler = scenarioHandlers[scenario] {
                handler = explicitHandler
            } else if scenario.hasPrefix("auth/") {
                handler = { args in
                    try await runAuthorizationScenario(scenario: scenario, args: args)
                }
            } else {
                throw ConformanceError.unknownScenario(scenario)
            }

            // Run the scenario
            try await handler(args)
            Foundation.exit(0)
        } catch {
            var stderr = StandardError()
            print("Error: \(error)", to: &stderr)
            Foundation.exit(1)
        }
    }
}

// MARK: - Helpers

struct StandardError: TextOutputStream {
    mutating func write(_ string: String) {
        FileHandle.standardError.write(Data(string.utf8))
    }
}

await ConformanceClient.run()
