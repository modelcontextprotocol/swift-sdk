import Foundation
import Testing

@testable import MCP

@Suite("Client elicitation modes", .timeLimit(.minutes(2)))
struct ElicitationModeTests {
    private actor Recorder<Element: Sendable> {
        var values: [Element] = []
        func record(_ value: Element) { values.append(value) }
    }

    enum Declaration: CaseIterable, Sendable {
        case formOnly, urlOnly, both, empty, absent

        var capabilities: Client.Capabilities {
            switch self {
            case .formOnly: return [.elicitation]
            case .urlOnly: return [.elicitation(url: true)]
            case .both: return [.elicitation(form: true, url: true)]
            case .empty: return .init(elicitation: .init(form: nil, url: nil))
            case .absent: return .init()
            }
        }

        func accepts(_ mode: String) -> Bool {
            switch self {
            case .formOnly, .empty: return mode != "url"
            case .urlOnly: return mode != "form"
            case .both: return true
            case .absent: return false
            }
        }
    }

    private static let modeCases = [
        (mode: "form", includesMode: false),
        (mode: "form", includesMode: true),
        (mode: "url", includesMode: true),
        (mode: "voice", includesMode: true),
    ]

    private func parameters(_ mode: String, includesMode: Bool = false) -> CreateElicitation.Parameters {
        switch mode {
        case "form":
            return .form(.init(message: "Fill form", includesMode: includesMode, requestedSchema: .init()))
        case "url":
            return .url(.init(message: "Open URL", url: "https://example.com/auth", elicitationID: "probe"))
        default: return .unknown(mode: .init(rawValue: mode), ["mode": .string(mode), "message": "Future mode"])
        }
    }

    @Test("Request modes are checked before calling the handler",
          arguments: Declaration.allCases, Self.modeCases)
    func requestMode(declaration: Declaration, modeCase: (mode: String, includesMode: Bool)) async throws {
        let mode = modeCase.mode
        // Drive the peer directly: the Swift server checks client capabilities before sending.
        let (clientEnd, serverEnd) = InMemoryTransport.makePair()
        let client = Client(info: .init(name: "c", version: "1"),
                            capabilities: declaration.capabilities, configuration: .handshake)
        let received = Recorder<CreateElicitation.Parameters>()
        await client.setElicitationHandler { params, _ in
            await received.record(params)
            return .decline
        }
        try await serverEnd.connect()
        var incoming = await serverEnd.receive().makeAsyncIterator()
        defer { Task { await client.disconnect(); await serverEnd.disconnect() } }
        let connecting = Task { try await client.connect(transport: clientEnd) }
        let initialize = try JSONDecoder().decode(Value.self, from: #require(try await incoming.next()))
        let id = try #require(initialize.objectValue?["id"])
        let reply: Value = [
            "jsonrpc": "2.0", "id": id,
            "result": ["protocolVersion": "2025-11-25", "capabilities": [:],
                       "serverInfo": ["name": "s", "version": "1"]],
        ]
        try await serverEnd.send(JSONEncoder().encode(reply))
        _ = try await connecting.value
        _ = try await incoming.next() // notifications/initialized

        let params = parameters(mode, includesMode: modeCase.includesMode)
        let request: Value = ["jsonrpc": "2.0", "id": "probe", "method": "elicitation/create",
                              "params": try Value(encoding: params)]
        try await serverEnd.send(JSONEncoder().encode(request))
        let response = try JSONDecoder().decode(Value.self, from: #require(try await incoming.next()))
        if declaration.accepts(mode) {
            expectWire(response, matches: ["id": "probe", "result": ["action": "decline"]])
            #expect(await received.values == [params])
        } else {
            expectWire(response, matches: ["id": "probe", "error": [
                "code": -32602,
                "message": .string("Invalid params: The client did not declare elicitation mode '\(mode)'"),
            ]])
            #expect(await received.values.isEmpty)
        }
    }

    @Test("Input-request modes are checked before calling the handler",
          arguments: Declaration.allCases, Self.modeCases)
    func inputRequestMode(declaration: Declaration, modeCase: (mode: String, includesMode: Bool)) async throws {
        let mode = modeCase.mode
        // Bypass the server's capability validation, as a non-Swift peer could do.
        let client = Client(info: .init(name: "c", version: "1"), capabilities: declaration.capabilities)
        let received = Recorder<CreateElicitation.Parameters>()
        await client.setElicitationHandler { params, _ in
            await received.record(params)
            return .decline
        }
        let params = parameters(mode, includesMode: modeCase.includesMode)
        do {
            let responses = try await client.fulfillInputRequests(["probe": .elicitation(params)]) {
                .inputRequest(key: $0, requestID: 1)
            }
            #expect(declaration.accepts(mode))
            #expect(responses["probe"]?.elicitation?.action == .decline)
            #expect(await received.values == [params])
        } catch let error as MCPError {
            #expect(!declaration.accepts(mode))
            #expect(error == .invalidParams("The client did not declare elicitation mode '\(mode)'"))
            #expect(await received.values.isEmpty)
        }
    }

    @Test("An unsupported input request rejects the entire batch before any handler runs")
    func inputRequestBatchPreflight() async throws {
        let client = Client(info: .init(name: "c", version: "1"), capabilities: [.elicitation, .roots])
        let calls = Recorder<String>()
        await client.setElicitationHandler { _, _ in
            await calls.record("elicitation")
            return .decline
        }
        await client.setHandler(for: ListRoots.self) { _, _ in
            await calls.record("roots")
            return .init(roots: [])
        }
        let requests: [String: InputRequest] = [
            "form": .elicitation(parameters("form")),
            "url": .elicitation(parameters("url")),
            "roots": .listRoots(),
        ]
        await #expect(throws: MCPError.invalidParams("The client did not declare elicitation mode 'url'")) {
            _ = try await client.fulfillInputRequests(requests) {
                .inputRequest(key: $0, requestID: 1)
            }
        }
        #expect(await calls.values.isEmpty)
    }

}
