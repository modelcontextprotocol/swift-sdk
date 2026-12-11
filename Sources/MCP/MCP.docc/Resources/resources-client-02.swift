import Foundation
import MCP

actor UpdateInbox {
    private(set) var snapshots: [(uri: String, body: String)] = []

    func record(uri: String, body: String) {
        snapshots.append((uri, body))
    }
}

func runWalkthrough() async throws {
    let store = ConfigStore()
    let server = try await makeResourcesServer(store: store)
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)

    let client = Client(name: "live-config-client", version: "1.0.0")
    let inbox = UpdateInbox()

    await client.addNotificationHandler(for: ResourceUpdatedNotification.self) { [weak client] message in
        guard let client else { return }
        let uri = message.params.uri
        do {
            let contents = try await client.readResource(uri: uri).contents
            guard case .text(let body)? = contents.first?.body else { return }
            print("  [Updated] \(uri) -> \(body)")
            await inbox.record(uri: uri, body: body)
        } catch {
            FileHandle.standardError.write(Data("Failed to refresh \(uri): \(error)\n".utf8))
        }
    }

    let connection = try await client.connect(transport: clientTransport)
    print("Connected to \(connection.serverInfo?.name ?? "server") at \(connection.protocolVersion)")

    let resources = try await client.listResources().resources
    let templates = try await client.listResourceTemplates().templates
    print("Resources:", resources.map(\.uri).joined(separator: ", "))
    print("Templates:", templates.map(\.uriTemplate).joined(separator: ", "))

    let settingsURI = "config://app/settings.json"
    if case .text(let initial)? = try await client.readResource(uri: settingsURI).contents.first?.body {
        print("Initial \(settingsURI):", initial)
    }
    if case .text(let staging)? = try await client.readResource(uri: "config://env/staging").contents.first?.body {
        print("Template config://env/staging:\n\(staging.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    try await client.subscribeToResource(uri: settingsURI)
    print("Subscribed URIs:", await client.subscribedResourceURIs.sorted().joined(separator: ", "))

    try await store.update(
        settingsURI,
        content: #"{"theme":"dark","refreshSeconds":10}"#,
        notify: server)

    let deadline = ContinuousClock.now + .seconds(30)
    while await inbox.snapshots.isEmpty && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    guard await !inbox.snapshots.isEmpty else {
        throw MCPError.internalError("Timed out waiting for resource update notification for \(settingsURI)")
    }

    try await client.unsubscribeFromResource(uri: settingsURI)
    await client.disconnect()
    await server.stop()
}
