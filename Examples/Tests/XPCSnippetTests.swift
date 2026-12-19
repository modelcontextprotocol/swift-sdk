#if canImport(XPC)
    import Darwin
    import Foundation
    import Testing

    @testable import MCP
    @testable import ProtocolSnippets

    @Suite("XPC snippets", .timeLimit(.minutes(2)))
    struct XPCSnippetTests {
        @Test(
            "Anonymous XPC listener snippet serves greet tool across both protocol eras",
            arguments: [Client.ProtocolMode.handshake, Client.ProtocolMode.automatic]
        )
        func anonymousXPCSnippet(mode: Client.ProtocolMode) async throws {
            let reply = try await connectOverAnonymousXPC(protocolMode: mode)
            #expect(reply == "Hello, XPC!")
        }

        @Test(
            "PeerIdentity admission and PrincipalResolver snippet succeeds across both protocol eras",
            arguments: [Client.ProtocolMode.handshake, Client.ProtocolMode.automatic]
        )
        func peerIdentityAdmissionSnippet(mode: Client.ProtocolMode) async throws {
            let principal = try await connectWithPeerIdentityAdmission(protocolMode: mode)
            #expect(principal == "uid:\(geteuid())")
        }
    }
#endif
