# XPCExample

Demonstrates hosting and connecting to an MCP server over native Apple XPC (`xpc_connection_t`) using `XPCTransport` and `XPCTransport.Listener`.

## Quick walkthrough (anonymous XPC listener)

Run the self-contained walkthrough—no `.xpc` bundle or `launchd.plist` required:

```bash
swift run XPCExample
```

This creates an anonymous `XPCTransport.Listener`, admits callers by checking `transport.peerIdentity` inside `Server.AdmissionCheck`, starts a `Server` with `greet` and `inspect_caller` tools, connects a `Client` over `listener.endpoint`, calls both tools, and shuts down cleanly.

## LaunchAgent Mach service (macOS)

`--mach-server` and `--mach-client` enforce `peerRequirement: .sameTeam()`. Because `swift build` and `swift run` produce ad-hoc-signed binaries with no Apple Team ID, `.sameTeam()` rejects every peer until the built binary is signed with an Apple Developer signing identity (both server and client must share the same team):

```bash
swift build --product XPCExample
codesign --force --sign "Apple Development: Your Name (TEAMID)" .build/debug/XPCExample
```

Then install a LaunchAgent plist in `~/Library/LaunchAgents/com.example.mcp.xpc.plist` pointing `ProgramArguments` at the signed binary:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.mcp.xpc</string>
    <key>ProgramArguments</key>
    <array>
        <string>/path/to/signed/XPCExample</string>
        <string>--mach-server</string>
        <string>com.example.mcp.xpc</string>
    </array>
    <key>MachServices</key>
    <dict>
        <key>com.example.mcp.xpc</key>
        <true/>
    </dict>
</dict>
</plist>
```

Load the agent with `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.example.mcp.xpc.plist`, then run the signed binary directly as the client (not `swift run`, which would re-sign ad hoc):

```bash
/path/to/signed/XPCExample --mach-client com.example.mcp.xpc
```

## Bundled `.xpc` service (`xpc_main`)

Inside a macOS `.xpc` service target embedded in your app's `Contents/XPCServices/`, call `XPCTransport.Listener.runService` from the service's entry point:

```swift
import MCP

XPCTransport.Listener.runService(peerRequirement: .sameTeam()) { transport in
    let server = Server(name: "bundled-xpc-tools", version: "1.0.0", capabilities: [.tools])
    await server.addTool(
        Tool(
            name: "greet",
            description: "Greets a caller over XPC",
            inputSchema: [
                "type": "object",
                "properties": ["name": ["type": "string"]],
                "required": ["name"],
            ]
        )
    ) { arguments, _ in
        let name = arguments["name"]?.stringValue ?? "World"
        return .text("Hello, \(name)!")
    }
    do {
        try await server.start(transport: transport)
        try await server.waitUntilFinished()
    } catch {
        transport.logger.error("Bundled XPC server failed: \(error)")
    }
    await server.stop()
}
```

Then connect from the host app with `XPCTransport(serviceName: "com.example.app.tools", peerRequirement: .sameTeam())`.
