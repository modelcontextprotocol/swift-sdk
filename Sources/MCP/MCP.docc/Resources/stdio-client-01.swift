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
#endif
