// HelloClient: starts the HelloServer example as a subprocess, connects to
// it over stdio, lists its tools and calls `greet`.
//
//   swift build --target HelloServer --target HelloClient
//   "$(swift build --show-bin-path)/HelloClient" [path/to/HelloServer]
//
// Without an argument, the client starts the HelloServer executable in its
// own directory. It exits with status 0 when the call succeeds. iOS, tvOS,
// watchOS and visionOS cannot start a process: there it only compiles.

#if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
    import Foundation

    print("HelloClient starts HelloServer as a subprocess, which this platform cannot do.")
    exit(1)
#elseif os(Windows)
    // Foundation's `FileHandle` has no `fileDescriptor` on Windows, so this variant makes
    // the pipes with swift-system and hands the server its ends as file handles.
    import Foundation
    import MCP
    import SystemPackage

    let serverPath =
        CommandLine.arguments.dropFirst().first
        ?? URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent().appendingPathComponent("HelloServer.exe").path

    let (serverInput, toServer) = try FileDescriptor.pipe()
    let (fromServer, serverOutput) = try FileDescriptor.pipe()
    let serverStandardInput = FileHandle(fileDescriptor: serverInput.rawValue, closeOnDealloc: true)
    let serverStandardOutput = FileHandle(fileDescriptor: serverOutput.rawValue, closeOnDealloc: true)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: serverPath)
    process.standardInput = serverStandardInput
    process.standardOutput = serverStandardOutput
    try process.run()
    // The server has its own copies of its ends now.
    try serverStandardInput.close()
    try serverStandardOutput.close()

    let transport = StdioTransport(input: fromServer, output: toServer)
    let client = Client(name: "hello-client", version: "1.0.0")
    try await client.connect(transport: transport)

    let tools = try await client.listTools().tools
    print("Tools:", tools.map(\.name).joined(separator: ", "))

    let result = try await client.callTool(name: "greet", arguments: ["name": "Swift"])
    for text in result.content.compactMap(\.textValue) {
        print(text)
    }

    await client.disconnect()
    try toServer.close()  // EOF on the server's stdin: it exits.
    process.waitUntilExit()
    try fromServer.close()
    exit(result.isError ? 1 : 0)
#else
    // snippet: hello-client-spawn
    import Foundation
    import MCP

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
    // endsnippet

    // snippet: hello-client
    let transport = StdioTransport(
        input: FileDescriptor(rawValue: fromServer.fileHandleForReading.fileDescriptor),
        output: FileDescriptor(rawValue: toServer.fileHandleForWriting.fileDescriptor))
    let client = Client(name: "hello-client", version: "1.0.0")
    try await client.connect(transport: transport)

    let tools = try await client.listTools().tools
    print("Tools:", tools.map(\.name).joined(separator: ", "))

    let result = try await client.callTool(name: "greet", arguments: ["name": "Swift"])
    for text in result.content.compactMap(\.textValue) {
        print(text)
    }
    // endsnippet

    // snippet: hello-client-exit
    await client.disconnect()
    try toServer.fileHandleForWriting.close()  // EOF on the server's stdin: it exits.
    try fromServer.fileHandleForReading.close()
    process.waitUntilExit()
    exit(result.isError ? 1 : 0)
    // endsnippet
#endif
