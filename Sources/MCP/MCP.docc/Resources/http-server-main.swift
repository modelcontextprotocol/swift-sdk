import Foundation
import MCP
@preconcurrency import NIOCore
@preconcurrency import NIOHTTP1
@preconcurrency import NIOPosix

var port = 3000
if let index = CommandLine.arguments.firstIndex(of: "--port"), index + 1 < CommandLine.arguments.count {
    port = Int(CommandLine.arguments[index + 1]) ?? port
}

let router = try Router(port: port)
try await router.start()

let group = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
let bootstrap = ServerBootstrap(group: group)
    .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
    .childChannelInitializer { channel in
        channel.pipeline.configureHTTPServerPipeline().flatMap {
            // HTTPHandler converts NIO requests to MCP.HTTPRequest, dispatches
            // `/mcp` to `router.handle(_:)` and `/mcp/server-card` to `router.card`,
            // and streams `HTTPResponse.body` back (see Examples/http-server/main.swift).
            channel.pipeline.addHandler(HTTPHandler(router: router))
        }
    }
let channel = try await bootstrap.bind(host: "127.0.0.1", port: port).get()
print("MCP server listening on http://127.0.0.1:\(port)/mcp")
try await channel.closeFuture.get()
