import Foundation
import MCP

#if !(os(iOS) || os(tvOS) || os(watchOS) || os(visionOS))
    #if canImport(System)
        import System
    #else
        import SystemPackage
    #endif

    let serverPath =
        CommandLine.arguments.dropFirst().first
        ?? URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent().appendingPathComponent("HelloServer").path

    let toServer = Pipe()
    let fromServer = Pipe()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: serverPath)
    process.standardInput = toServer
    process.standardOutput = fromServer
    try process.run()

    let transport = StdioTransport(
        input: FileDescriptor(rawValue: fromServer.fileHandleForReading.fileDescriptor),
        output: FileDescriptor(rawValue: toServer.fileHandleForWriting.fileDescriptor))
    let client = Client(name: "hello-client", version: "1.0.0")

    let isError: Bool
    do {
        try await client.connect(transport: transport)

        let tools = try await client.listTools().tools
        print("Tools:", tools.map(\.name).joined(separator: ", "))

        let result = try await client.callTool(name: "greet", arguments: ["name": "Swift"])
        for text in result.content.compactMap(\.textValue) {
            print(text)
        }
        isError = result.isError
    } catch {
        await client.disconnect()
        try? toServer.fileHandleForWriting.close()
        try? fromServer.fileHandleForReading.close()
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        throw error
    }

    await client.disconnect()
    try toServer.fileHandleForWriting.close()  // EOF on the server's stdin: it exits.
    try fromServer.fileHandleForReading.close()
    process.waitUntilExit()
    exit(isError ? 1 : 0)
#endif
