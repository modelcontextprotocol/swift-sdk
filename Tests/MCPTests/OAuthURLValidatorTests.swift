import Foundation
import Logging
import Synchronization
import Testing

@testable import MCP

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@Suite("OAuthURLPolicy")
struct OAuthURLValidatorTests {

    // MARK: - validateHTTPSOrLoopback

    @Test("Accepts HTTPS URL")
    func testValidateHTTPSOrLoopbackAcceptsHTTPS() throws {
        try OAuthURLPolicy().validateHTTPSOrLoopback(
            URL(string: "https://example.com/mcp")!, context: "test")
    }

    @Test("Accepts loopback HTTP")
    func testValidateHTTPSOrLoopbackAcceptsLoopback() throws {
        try OAuthURLPolicy().validateHTTPSOrLoopback(
            URL(string: "http://localhost:8080/mcp")!, context: "test")
        try OAuthURLPolicy().validateHTTPSOrLoopback(
            URL(string: "http://127.0.0.1:9000/mcp")!, context: "test")
    }

    @Test("Accepts IPv6 loopback HTTP")
    func testValidateHTTPSOrLoopbackAcceptsIPv6Loopback() throws {
        try OAuthURLPolicy().validateHTTPSOrLoopback(
            URL(string: "http://[::1]:9000/mcp")!, context: "test")
    }

    @Test("Rejects remote HTTP")
    func testValidateHTTPSOrLoopbackRejectsRemoteHTTP() {
        #expect(throws: OAuthAuthorizationError.self) {
            try OAuthURLPolicy().validateHTTPSOrLoopback(
                URL(string: "http://example.com/mcp")!, context: "test")
        }
    }

    @Test("Rejects URL with fragment")
    func testValidateHTTPSOrLoopbackRejectsFragment() {
        #expect(throws: OAuthAuthorizationError.self) {
            try OAuthURLPolicy().validateHTTPSOrLoopback(
                URL(string: "https://example.com/mcp#frag")!, context: "test")
        }
    }

    // MARK: - validateAuthorizationServer

    @Test("Accepts HTTPS authorization server")
    func testValidateAuthorizationServerAcceptsHTTPS() throws {
        try OAuthURLPolicy().validateAuthorizationServer(
            URL(string: "https://auth.example.com")!, context: "test")
    }

    @Test("Rejects HTTP authorization server by default")
    func testValidateAuthorizationServerRejectsHTTP() {
        #expect(throws: OAuthAuthorizationError.self) {
            try OAuthURLPolicy().validateAuthorizationServer(
                URL(string: "http://auth.example.com")!, context: "test")
        }
    }

    @Test("Accepts loopback HTTP when flag is set")
    func testValidateAuthorizationServerAcceptsLoopbackWhenAllowed() throws {
        let v = OAuthURLPolicy(allowLoopbackHTTPForAuthorizationServer: true)
        try v.validateAuthorizationServer(
            URL(string: "http://localhost:8080")!, context: "test")
        try v.validateAuthorizationServer(
            URL(string: "http://[::1]:8080")!, context: "test")
    }

    @Test("Rejects loopback HTTP when flag is not set")
    func testValidateAuthorizationServerRejectsLoopbackWhenNotAllowed() {
        #expect(throws: OAuthAuthorizationError.self) {
            try OAuthURLPolicy().validateAuthorizationServer(
                URL(string: "http://localhost:8080")!, context: "test")
        }
    }

    @Test("Accepts authorization endpoint with query and rejects fragment")
    func testValidateAuthorizationServerQueryAndFragment() throws {
        let policy = OAuthURLPolicy()
        let queryEndpoint = try #require(
            URL(string: "https://auth.example.com/oauth2/v2.0/authorize?p=B2C_1_signin"))
        let fragmentEndpoint = try #require(
            URL(string: "https://auth.example.com/oauth2/v2.0/authorize?p=B2C_1_signin#frag"))
        try policy.validateAuthorizationServer(queryEndpoint, context: "Authorization endpoint")
        #expect(throws: OAuthAuthorizationError.self) {
            try policy.validateAuthorizationServer(fragmentEndpoint, context: "Authorization endpoint")
        }
    }

    // MARK: - validateRedirectURI

    @Test("Accepts HTTPS redirect URI")
    func testValidateRedirectURIAcceptsHTTPS() throws {
        try OAuthURLPolicy().validateRedirectURI(
            URL(string: "https://app.example.com/callback")!)
    }

    @Test("Accepts loopback HTTP redirect URI")
    func testValidateRedirectURIAcceptsLoopback() throws {
        try OAuthURLPolicy().validateRedirectURI(
            URL(string: "http://localhost:8080/callback")!)
        try OAuthURLPolicy().validateRedirectURI(
            URL(string: "http://[::1]:8080/callback")!)
    }

    @Test("Rejects remote HTTP redirect URI")
    func testValidateRedirectURIRejectsRemoteHTTP() {
        #expect(throws: OAuthAuthorizationError.self) {
            try OAuthURLPolicy().validateRedirectURI(
                URL(string: "http://app.example.com/callback")!)
        }
    }

    @Test("Rejects redirect URI with fragment")
    func testValidateRedirectURIRejectsFragment() {
        #expect(throws: OAuthAuthorizationError.self) {
            try OAuthURLPolicy().validateRedirectURI(
                URL(string: "https://app.example.com/callback#section")!)
        }
    }

    // MARK: - isPrivateIPHost

    @Test("Identifies private IPv4 ranges")
    func testIsPrivateIPHostIPv4() {
        let v = OAuthURLPolicy()
        #expect(v.isPrivateIPHost("10.0.0.1"))
        #expect(v.isPrivateIPHost("172.16.0.1"))
        #expect(v.isPrivateIPHost("172.31.255.255"))
        #expect(v.isPrivateIPHost("192.168.1.1"))
        #expect(v.isPrivateIPHost("169.254.169.254"))
        #expect(v.isPrivateIPHost("100.64.0.1"))
    }

    @Test("Does not block public IPv4 addresses")
    func testIsPrivateIPHostPublicIPv4() {
        let v = OAuthURLPolicy()
        #expect(!v.isPrivateIPHost("1.2.3.4"))
        #expect(!v.isPrivateIPHost("8.8.8.8"))
        #expect(!v.isPrivateIPHost("203.0.113.1"))
    }

    @Test("Identifies private IPv6 ULA and link-local addresses")
    func testIsPrivateIPHostIPv6() {
        let v = OAuthURLPolicy()
        #expect(v.isPrivateIPHost("fc00::1"))
        #expect(v.isPrivateIPHost("fd12:3456::1"))
        #expect(v.isPrivateIPHost("fe80::1"))
    }

    @Test("Does not block public hostnames")
    func testIsPrivateIPHostPublicHostname() {
        let v = OAuthURLPolicy()
        #expect(!v.isPrivateIPHost("example.com"))
        #expect(!v.isPrivateIPHost("localhost"))
    }

    @Test("Host names that start like IPv6 prefixes are not blocked")
    func testIsPrivateIPHostHexLikeHostnames() {
        let v = OAuthURLPolicy()
        #expect(!v.isPrivateIPHost("fdic.gov"))
        #expect(!v.isPrivateIPHost("fcbarcelona.com"))
        #expect(!v.isPrivateIPHost("fe8.example.com"))
        #expect(!v.isPrivateIPHost("10.0.0.1.example.com"))
    }

    @Test("Bracketed, zoned and IPv4-mapped IPv6 literals are checked")
    func testIsPrivateIPHostIPv6Forms() {
        let v = OAuthURLPolicy()
        #expect(v.isPrivateIPHost("[fd00::1]"))
        #expect(v.isPrivateIPHost("fe80::1%en0"))
        #expect(v.isPrivateIPHost("::ffff:10.0.0.1"))
        #expect(v.isPrivateIPHost("::ffff:169.254.169.254"))
        #expect(!v.isPrivateIPHost("::ffff:8.8.8.8"))
        #expect(v.isPrivateIPHost("0.0.0.0"))
        #expect(!v.isPrivateIPHost("2001:db8::1"))
    }

    @Test(
        "Every spelling of a private address is blocked",
        arguments: [
            "[::ffff:a00:1]", "[0:0:0:0:0:ffff:10.0.0.1]", "[::ffff:a9fe:a9fe]", "[64:ff9b::a00:1]",
            "[::10.0.0.1]", "167772161", "10.1", "0x0a.0.0.1", "012.0.0.1", "0251.0376.0251.0376",
            "198.18.0.1", "224.0.0.1", "255.255.255.255", "192.0.0.8", "[::]", "[ff02::1]", "[fec0::1]",
        ])
    func testIsPrivateIPHostSpellings(host: String) {
        #expect(OAuthURLPolicy().isPrivateIPHost(host))
    }

    @Test("Public and loopback addresses in any spelling are not blocked")
    func testIsPrivateIPHostPublicSpellings() {
        let v = OAuthURLPolicy()
        #expect(!v.isPrivateIPHost("[::ffff:808:808]"))
        #expect(!v.isPrivateIPHost("[64:ff9b::808:808]"))
        #expect(!v.isPrivateIPHost("[::1]"))
        #expect(!v.isPrivateIPHost("127.0.0.1"))
        #expect(!v.isPrivateIPHost("1e100.net"))
        #expect(!v.isPrivateIPHost("deadbeef.example"))
    }

    // MARK: - parseNumbersAndDots

    /// Texts in the numbers-and-dots notation and the addresses they stand for.
    static let numbersAndDots = [
        ("127.1", "127.0.0.1"), ("0x7f.1", "127.0.0.1"), ("017700000001", "127.0.0.1"),
        ("2130706433", "127.0.0.1"), ("1.2.3", "1.2.0.3"), ("1.16777215", "1.255.255.255"),
        ("1.0x10.0377.1", "1.16.255.1"), ("0x1.0x2", "1.0.0.2"), ("0", "0.0.0.0"),
        ("00", "0.0.0.0"), ("0x0", "0.0.0.0"), ("4294967295", "255.255.255.255"),
        ("0xffffffff", "255.255.255.255"), ("255.255.255.255", "255.255.255.255"),
        ("0XA.0.0.1", "10.0.0.1"),
    ]

    /// Texts that are no address in the numbers-and-dots notation. glibc's inet_aton and
    /// Windows' inet_addr reject them; Darwin's inet_aton wraps `4294967296` and
    /// `0x100000000` around to 0.0.0.0 and reads `0x.1` as 0.0.0.1.
    static let notNumbersAndDots = [
        "", "0x", "0x.1", "1.0x", "1..2", "1.2.", ".1", "08", "09.1", "1e", "1.2.3.4.5",
        "256.1.1.1", "1.16777216", "1.2.65536", "1.2.3.256", "4294967296", "0x100000000",
        "99999999999999999999", "1.2.3.-4", "１.2.3.4",
    ]

    @Test(
        "Reads every form of the numbers-and-dots notation",
        arguments: OAuthURLValidatorTests.numbersAndDots)
    func testParseNumbersAndDots(text: String, address: String) {
        let value = OAuthURLPolicy.parseNumbersAndDots(text)
        let octets = value.map { [$0 >> 24, $0 >> 16 & 0xff, $0 >> 8 & 0xff, $0 & 0xff] }
        #expect(octets?.map(String.init).joined(separator: ".") == address)
    }

    @Test(
        "Rejects what is no address in the numbers-and-dots notation",
        arguments: OAuthURLValidatorTests.notNumbersAndDots)
    func testParseNumbersAndDotsRejects(text: String) {
        #expect(OAuthURLPolicy.parseNumbersAndDots(text) == nil)
    }

    #if canImport(Glibc)
        /// More edge cases for the comparison with glibc, valid and not.
        static let glibcEdgeCases = [
            "0x0x1", "00x1", "0xx1", "x1", "0000000000000000000127.1",
            "0x000000000000000000007f.1", "1.2.3.4.", "1.", ".", "0.0.0.0", "1.2.3.4",
            "0377.0377.0377.0377", "0400.1.1.1", "0x100.1.1.1", "0xg", "0ab", "12a",
        ]

        // Checks the claim that the parser reads the notation as glibc's inet_aton does,
        // against inet_aton itself: the inputs of the two tests above and more edge cases.
        @Test(
            "Reads the numbers-and-dots notation as glibc's inet_aton does",
            arguments: OAuthURLValidatorTests.numbersAndDots.map(\.0)
                + OAuthURLValidatorTests.notNumbersAndDots
                + OAuthURLValidatorTests.glibcEdgeCases)
        func testParseNumbersAndDotsMatchesGlibc(text: String) {
            var address = in_addr()
            let expected = inet_aton(text, &address) != 0 ? UInt32(bigEndian: address.s_addr) : nil
            #expect(OAuthURLPolicy.parseNumbersAndDots(text) == expected)
        }
    #endif

    /// The host of `url`, extracted the same way the OAuth flow does before calling
    /// `isPrivateIPHost`. `URLComponents` keeps the brackets around an IPv6 literal.
    private func host(of url: String) throws -> String {
        let components = URLComponents(
            url: try #require(URL(string: url)), resolvingAgainstBaseURL: false)
        return try #require(components?.host).lowercased()
    }

    @Test(
        "Blocks private IPv6 literals taken from a URL",
        arguments: [
            "https://[fc00::1]/", "https://[fd12:3456::1]/", "https://[fe80::1]/",
            "https://[fec0::1]/", "https://[ff02::1]/", "https://[::]/",
            "https://[64:ff9b:1::a00:1]/",
        ])
    func testIsPrivateIPHostBracketedIPv6(url: String) throws {
        #expect(OAuthURLPolicy().isPrivateIPHost(try host(of: url)))
    }

    @Test("Ignores the zone index of a link-local IPv6 address")
    func testIsPrivateIPHostZoneIndex() {
        let v = OAuthURLPolicy()
        #expect(v.isPrivateIPHost("[fe80::1%en0]"))
        #expect(v.isPrivateIPHost("fe80::1%en0"))
    }

    @Test(
        "Blocks IPv6 addresses that embed a private IPv4 address",
        arguments: [
            "https://[::ffff:169.254.169.254]/", "https://[::ffff:a9fe:a9fe]/",
            "https://[0:0:0:0:0:ffff:10.0.0.1]/", "https://[::ffff:0:169.254.169.254]/",
            "https://[::10.0.0.1]/", "https://[64:ff9b::a9fe:a9fe]/",
            "https://[2002:c0a8:101::1]/", "https://[::ffff:192.0.0.192]/",
            "https://[64:ff9b::c612:1]/", "https://[2002:c612:1::1]/",
        ])
    func testIsPrivateIPHostEmbeddedIPv4(url: String) throws {
        #expect(OAuthURLPolicy().isPrivateIPHost(try host(of: url)))
    }

    @Test(
        "Blocks IPv4 addresses that are not a canonical dotted quad",
        arguments: [
            "https://2852039166/", "https://169.254.43518/", "https://0251.0376.0251.0376/",
            "https://0xa9.0xfe.0xa9.0xfe/", "https://012.0.0.1/", "https://10.1/",
            "https://10.0.0.1./", "https://[::ffff:012.0.0.1]/",
        ])
    func testIsPrivateIPHostNonCanonicalIPv4(url: String) throws {
        #expect(OAuthURLPolicy().isPrivateIPHost(try host(of: url)))
    }

    @Test(
        "Blocks brackets around anything but an IPv6 address",
        arguments: [
            "[169.254.169.254]", "[10.0.0.1]", "[2852039166]", "[127.0.0.1]", "[::1", "::1]",
        ])
    func testIsPrivateIPHostBracketedNonIPv6(host: String) {
        #expect(OAuthURLPolicy().isPrivateIPHost(host))
    }

    @Test("Blocks the unspecified, multicast and reserved IPv4 ranges")
    func testIsPrivateIPHostReservedIPv4() {
        let v = OAuthURLPolicy()
        #expect(v.isPrivateIPHost("0.0.0.0"))
        #expect(v.isPrivateIPHost("0.1.2.3"))
        #expect(v.isPrivateIPHost("224.0.0.1"))
        #expect(v.isPrivateIPHost("255.255.255.255"))
    }

    @Test(
        "Blocks the first and last addresses of each range",
        arguments: [
            "0.255.255.255", "10.0.0.0", "10.255.255.255", "100.64.0.0", "100.127.255.255",
            "169.254.0.0", "169.254.255.255", "172.16.0.0", "172.31.255.255", "192.0.0.0",
            "192.0.0.255", "192.168.0.0", "192.168.255.255", "198.18.0.0", "198.19.255.255",
            "224.0.0.0", "[fc00::]", "[fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff]",
            "[fe80::]", "[febf:ffff::1]", "[fec0::]", "[feff:ffff::1]", "[ff00::]",
            "[64:ff9b:1::]", "[64:ff9b:1:ffff:ffff:ffff:ffff:ffff]",
        ])
    func testIsPrivateIPHostRangeEdges(host: String) {
        #expect(OAuthURLPolicy().isPrivateIPHost(host))
    }

    @Test(
        "Does not block the addresses next to each range",
        arguments: [
            "1.0.0.0", "9.255.255.255", "11.0.0.0", "100.63.255.255", "100.128.0.0",
            "169.253.255.255", "169.255.0.0", "172.15.255.255", "172.32.0.0", "191.255.255.255",
            "192.0.1.0", "192.167.255.255", "192.169.0.0", "198.17.255.255", "198.20.0.0",
            "223.255.255.255", "[fbff:ffff::1]", "[fe00::1]", "[fe7f:ffff::1]", "[64:ff9b:2::1]",
        ])
    func testIsPrivateIPHostRangeNeighbours(host: String) {
        #expect(!OAuthURLPolicy().isPrivateIPHost(host))
    }

    @Test("Host names taken from a URL that start like an address are not blocked")
    func testIsPrivateIPHostHexLikeHostnamesFromURL() throws {
        let v = OAuthURLPolicy()
        #expect(!v.isPrivateIPHost(try host(of: "https://fd-auth.example.com/")))
        #expect(!v.isPrivateIPHost(try host(of: "https://fcm.googleapis.com/")))
        #expect(!v.isPrivateIPHost(try host(of: "https://fe80.example.com/")))
        #expect(!v.isPrivateIPHost(try host(of: "https://feature.example.com/")))
        #expect(!v.isPrivateIPHost(try host(of: "https://10.0.0.1.example.com/")))
        #expect(!v.isPrivateIPHost(try host(of: "https://1e100.net/")))
    }

    @Test("Does not block public IPv6 addresses or IPv6 forms of public IPv4 addresses")
    func testIsPrivateIPHostPublicIPv6() throws {
        let v = OAuthURLPolicy()
        #expect(!v.isPrivateIPHost(try host(of: "https://[2606:4700:4700::1111]/")))
        #expect(!v.isPrivateIPHost(try host(of: "https://[::ffff:8.8.8.8]/")))
        #expect(!v.isPrivateIPHost(try host(of: "https://[::ffff:808:808]/")))
        #expect(!v.isPrivateIPHost(try host(of: "https://[64:ff9b::808:808]/")))
        #expect(!v.isPrivateIPHost(try host(of: "https://[2002:808:808::1]/")))
    }

    @Test("Does not block loopback addresses")
    func testIsPrivateIPHostLoopback() throws {
        let v = OAuthURLPolicy()
        #expect(!v.isPrivateIPHost("127.0.0.1"))
        #expect(!v.isPrivateIPHost("::1"))
        #expect(!v.isPrivateIPHost(try host(of: "http://[::1]:8080/")))
        #expect(!v.isPrivateIPHost(try host(of: "http://[::ffff:127.0.0.1]:8080/")))
    }

    @Test("Blocks a host that contains a colon but is not an IPv6 address")
    func testIsPrivateIPHostMalformedIPv6() {
        #expect(OAuthURLPolicy().isPrivateIPHost("fc00::1::2"))
    }

    // MARK: - OAuthLoopbackHost

    @Test("Treats only the bracketed IPv6 loopback as a bracketed loopback host")
    func testLoopbackHostBrackets() {
        #expect(OAuthLoopbackHost.isLoopback("[::1]"))
        #expect(OAuthLoopbackHost.isLoopback("::1"))
        #expect(!OAuthLoopbackHost.isLoopback("[127.0.0.1]"))
        #expect(!OAuthLoopbackHost.isLoopback("[localhost]"))
        #expect(!OAuthLoopbackHost.isLoopback("[::2]"))
    }

    // MARK: - Loopback hosts a server names

    @Test(
        "Every spelling of this machine is a loopback host",
        arguments: [
            "localhost", "LOCALHOST", "localhost.", "a.b.localhost", "127.0.0.1", "127.255.255.254", "::1",
            "[::1]", "[::ffff:127.0.0.1]", "[::127.0.0.1]", "[64:ff9b::7f00:1]",
        ])
    func testIsLoopbackHost(host: String) {
        #expect(OAuthURLPolicy.isLoopbackHost(host))
    }

    @Test(
        "Hosts that only look like this machine are not loopback hosts",
        arguments: [
            "localhost.example.com", "notlocalhost", "evil-localhost", "localhostx", "example.com", "[::2]",
            "128.0.0.1", "10.0.0.1", "[::ffff:10.0.0.1]", "[localhost]", "",
        ])
    func testIsNotLoopbackHost(host: String) {
        #expect(!OAuthURLPolicy.isLoopbackHost(host))
    }

    @Test("A URL is on loopback only when its host is")
    func testIsLoopbackURL() {
        #expect(OAuthURLPolicy.isLoopback(URL(string: "https://localhost:8443/token")))
        #expect(OAuthURLPolicy.isLoopback(URL(string: "http://[::1]:8080/mcp")))
        #expect(!OAuthURLPolicy.isLoopback(URL(string: "https://mcp.example.com/mcp")))
        #expect(!OAuthURLPolicy.isLoopback(URL(string: "file:///tmp/x")))
        #expect(!OAuthURLPolicy.isLoopback(nil))
    }

    @Test("A loopback URL is refused unless loopback is allowed; a private one always is")
    func testRejectPrivateIPAllowingLoopback() throws {
        let v = OAuthURLPolicy()
        let isBlocked: (any Error) -> Bool = { ($0 as? OAuthAuthorizationError)?.code == .privateIPAddressBlocked }
        let loopback = URL(string: "https://127.0.0.1:9443/token")!
        #expect { try v.rejectPrivateIP(loopback, context: "Token endpoint", allowingLoopback: false) } throws: {
            isBlocked($0)
        }
        try v.rejectPrivateIP(loopback, context: "Token endpoint", allowingLoopback: true)
        for allowingLoopback in [false, true] {
            #expect {
                try v.rejectPrivateIP(
                    URL(string: "https://10.0.0.1/token")!, context: "Token endpoint", allowingLoopback: allowingLoopback)
            } throws: { isBlocked($0) }
        }
        try v.rejectPrivateIP(
            URL(string: "https://auth.example.com/token")!, context: "Token endpoint", allowingLoopback: false)
    }

    // MARK: - Redirects

    @Test("Discovery redirects must stay https and public")
    func testRedirectGuardValidated() {
        let guardDelegate = OAuthRedirectGuard(policy: .validated, validator: OAuthURLPolicy())
        let https = URL(string: "https://mcp.example.com/.well-known/oauth-protected-resource")!
        #expect(guardDelegate.allows(from: https, to: URL(string: "https://other.example.com/metadata")!))
        #expect(!guardDelegate.allows(from: https, to: URL(string: "http://other.example.com/metadata")!))
        #expect(!guardDelegate.allows(from: https, to: URL(string: "https://169.254.169.254/latest")!))
        #expect(!guardDelegate.allows(from: https, to: URL(string: "https://[fd00::1]/metadata")!))
        #expect(!guardDelegate.allows(from: https, to: URL(string: "http://localhost:3000/metadata")!))
        let loopback = URL(string: "http://localhost:3000/.well-known/oauth-protected-resource")!
        #expect(guardDelegate.allows(from: loopback, to: URL(string: "http://127.0.0.1:3000/metadata")!))
        #expect(guardDelegate.allows(from: loopback, to: URL(string: "http://[::1]:3000/metadata")!))
        #expect(!guardDelegate.allows(
            from: https, to: URL(string: "https://[::ffff:0:10.0.0.1]/metadata")!))
    }

    @Test("Discovery redirects reach a loopback host only from a loopback host")
    func testRedirectGuardLoopback() {
        let guardDelegate = OAuthRedirectGuard(policy: .validated, validator: OAuthURLPolicy())
        let https = URL(string: "https://mcp.example.com/.well-known/oauth-protected-resource")!
        for target in [
            "https://127.0.0.1:8443/metadata", "https://127.0.0.2/metadata", "https://localhost/metadata",
            "https://a.localhost/metadata", "https://localhost./metadata", "https://[::1]/metadata",
            "https://[::ffff:127.0.0.1]/metadata", "https://[::127.0.0.1]/metadata",
        ] {
            #expect(!guardDelegate.allows(from: https, to: URL(string: target)!), "\(target)")
        }
        let loopback = URL(string: "https://localhost:8443/.well-known/oauth-protected-resource")!
        #expect(guardDelegate.allows(from: loopback, to: URL(string: "https://127.0.0.1:8443/metadata")!))
        #expect(guardDelegate.allows(from: loopback, to: URL(string: "https://[::1]:8443/metadata")!))
        // The previous hop decides: a public https hop does not reach loopback http.
        #expect(!guardDelegate.allows(from: https, to: URL(string: "http://127.0.0.1:3000/metadata")!))
    }

    // MARK: - Credentials across redirects

    /// A POST to `url` with credentials in any case of their names, and
    /// other headers.
    private static func credentialedRequest(_ url: String) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("Bearer t", forHTTPHeaderField: "authorization")
        request.setValue("Basic cHJveHk6cHc=", forHTTPHeaderField: "PROXY-AUTHORIZATION")
        request.setValue("proof", forHTTPHeaderField: "dpop")
        request.setValue("sid=1", forHTTPHeaderField: "cookie")
        request.setValue("s1", forHTTPHeaderField: "mcp-session-id")
        for (name, value) in otherHeaders { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    private static let otherHeaders = [
        "Content-Type": "application/json", "Accept": "application/json, text/event-stream",
        "MCP-Protocol-Version": "2025-11-25", "X-Custom": "kept",
    ]

    /// `headers` with lowercased names: swift-corelibs-foundation rewrites them.
    private static func lowercased(_ headers: [String: String]?) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (headers ?? [:]).map { ($0.key.lowercased(), $0.value) })
    }

    // The Fetch standard, curl, Go and Python requests: credentials follow a
    // redirect to the same scheme, host and port only.
    @Test(
        "A redirect keeps Authorization, Proxy-Authorization, Cookie and Mcp-Session-Id on the same origin only, and never DPoP",
        arguments: [
            ("https://mcp.example.com/mcp", "https://mcp.example.com/mcp/", true),
            ("https://mcp.example.com/mcp", "https://MCP.example.com:443/v2/mcp", true),
            ("http://127.0.0.1:3000/mcp", "http://127.0.0.1:3000/other", true),
            ("https://mcp.example.com/mcp", "https://other.example.com/mcp", false),
            ("https://mcp.example.com/mcp", "https://mcp.example.com:8443/mcp", false),
            ("https://mcp.example.com/mcp", "http://mcp.example.com/mcp", false),
            ("http://127.0.0.1:3000/mcp", "https://127.0.0.1:3000/mcp", false),
            ("http://mcp.example.com/mcp", "https://mcp.example.com/mcp", false),
        ])
    func testRedirectCredentials(from first: String, to target: String, sameOrigin: Bool) {
        let original = Self.credentialedRequest(first)
        // URLSession on Apple platforms proposes the redirect without
        // Authorization and Proxy-Authorization; they are put back.
        for proposesCredentials in [true, false] {
            var proposed = original
            proposed.url = URL(string: target)!
            if !proposesCredentials {
                proposed.setValue(nil, forHTTPHeaderField: "Authorization")
                proposed.setValue(nil, forHTTPHeaderField: "Proxy-Authorization")
            }
            var chain = HTTPRedirectChain()
            let (followed, isSameOrigin) = HTTPRedirect.request(
                redirectedTo: proposed, original: original, from: original.url, chain: &chain)
            #expect(isSameOrigin == sameOrigin)
            #expect(chain.leftOrigin == (sameOrigin ? nil : URL(string: target)!))
            #expect(followed.value(forHTTPHeaderField: "Authorization") == (sameOrigin ? "Bearer t" : nil))
            #expect(
                followed.value(forHTTPHeaderField: "Proxy-Authorization") == (sameOrigin ? "Basic cHJveHk6cHc=" : nil))
            #expect(followed.value(forHTTPHeaderField: "Cookie") == (sameOrigin ? "sid=1" : nil))
            #expect(followed.value(forHTTPHeaderField: "Mcp-Session-Id") == (sameOrigin ? "s1" : nil))
            #expect(followed.value(forHTTPHeaderField: "DPoP") == nil)
            var expected = Self.lowercased(Self.otherHeaders)
            if sameOrigin {
                expected["authorization"] = "Bearer t"
                expected["proxy-authorization"] = "Basic cHJveHk6cHc="
                expected["cookie"] = "sid=1"
                expected["mcp-session-id"] = "s1"
            }
            #expect(Self.lowercased(followed.allHTTPHeaderFields) == expected)
            #expect(followed.url == URL(string: target)!)
            #expect(followed.httpMethod == "POST")
            #expect(followed.httpBody == original.httpBody)
        }
    }

    @Test("The credentials of a configuration's additional headers are taken out of a copy")
    func testSeparatingConfigurationCredentials() throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpAdditionalHeaders = [
            "authorization": "Bearer t", "Proxy-Authorization": "Basic cHJveHk6cHc=", "DPOP": "proof",
            "COOKIE": "sid=1", "Mcp-Session-Id": "s1", "X-Custom": "kept",
        ]
        let (separated, credentials) = HTTPRedirect.separatingCredentials(of: configuration)
        #expect(separated !== configuration)
        #expect(Self.lowercased(credentials) == [
            "authorization": "Bearer t", "proxy-authorization": "Basic cHJveHk6cHc=", "dpop": "proof",
            "cookie": "sid=1", "mcp-session-id": "s1",
        ])
        #expect(separated.httpAdditionalHeaders?.count == 1)
        #expect(separated.httpAdditionalHeaders?["X-Custom"] as? String == "kept")
        #expect(configuration.httpAdditionalHeaders?.count == 6)

        // A request's own header wins.
        var request = URLRequest(url: URL(string: "https://mcp.example.com/mcp")!)
        request.setValue("Bearer request", forHTTPHeaderField: "Authorization")
        HTTPRedirect.addingCredentials(credentials, to: &request)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer request")
        #expect(request.value(forHTTPHeaderField: "Proxy-Authorization") == "Basic cHJveHk6cHc=")
        #expect(request.value(forHTTPHeaderField: "DPoP") == "proof")
        #expect(request.value(forHTTPHeaderField: "Cookie") == "sid=1")
        #expect(request.value(forHTTPHeaderField: "Mcp-Session-Id") == "s1")

        let plain = URLSessionConfiguration.ephemeral
        plain.httpAdditionalHeaders = ["X-Custom": "kept"]
        let unchanged = HTTPRedirect.separatingCredentials(of: plain)
        #expect(unchanged.configuration === plain)
        #expect(unchanged.credentials.isEmpty)
    }

    @Test("A chain that left the origin doesn't get the credentials back when it returns")
    func testRedirectBackToOriginHasNoCredentials() {
        let original = Self.credentialedRequest("https://mcp.example.com/mcp")
        var chain = HTTPRedirectChain()
        var proposed = original
        proposed.url = URL(string: "https://other.example.com/hop")!
        let (away, awaySameOrigin) = HTTPRedirect.request(
            redirectedTo: proposed, original: original, from: original.url, chain: &chain)
        #expect(!awaySameOrigin)
        #expect(away.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(away.value(forHTTPHeaderField: "Mcp-Session-Id") == nil)
        #expect(chain.leftOrigin == URL(string: "https://other.example.com/hop")!)

        // Back on the origin, from a hop that is on it too: still none.
        for source in ["https://other.example.com/hop", "https://mcp.example.com/back"] {
            proposed = away
            proposed.url = URL(string: "https://mcp.example.com/landed")!
            let (back, backSameOrigin) = HTTPRedirect.request(
                redirectedTo: proposed, original: original, from: URL(string: source)!, chain: &chain)
            #expect(!backSameOrigin, "\(source)")
            #expect(back.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(back.value(forHTTPHeaderField: "Proxy-Authorization") == nil)
            #expect(back.value(forHTTPHeaderField: "Cookie") == nil)
            #expect(back.value(forHTTPHeaderField: "Mcp-Session-Id") == nil)
            #expect(chain.leftOrigin == URL(string: "https://other.example.com/hop")!)
        }

        // A hop from another origin is one away from it, whatever the chain recorded.
        var fresh = HTTPRedirectChain()
        let (fromOther, fromOtherSameOrigin) = HTTPRedirect.request(
            redirectedTo: proposed, original: original, from: URL(string: "https://other.example.com/hop")!,
            chain: &fresh)
        #expect(!fromOtherSameOrigin)
        #expect(fromOther.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(fromOther.value(forHTTPHeaderField: "Mcp-Session-Id") == nil)
        #expect(fresh.leftOrigin != nil)
    }

    // What swift-corelibs-foundation proposes, except that 307 and 308 keep
    // the body, which it drops (RFC 9110 §15.4.8, §15.4.9).
    @Test(
        "The proposed redirect of a POST keeps its method, body and representation headers for 307 and 308 only, and strips Host",
        arguments: [
            (307, "POST", true), (308, "POST", true), (301, "GET", false), (302, "GET", false),
            (303, "GET", false),
        ])
    func testProposedRedirect(status: Int, method: String, keepsBody: Bool) throws {
        var request = Self.credentialedRequest("https://mcp.example.com/mcp")
        request.setValue("mcp.example.com", forHTTPHeaderField: "Host")
        request.setValue("2", forHTTPHeaderField: "Content-Length")
        request.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
        request.setValue("en", forHTTPHeaderField: "Content-Language")
        request.setValue("/orig", forHTTPHeaderField: "Content-Location")
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Location": "/v2/mcp"])!
        let proposed = try #require(HTTPRedirect.proposedRequest(after: request, response: response))
        #expect(proposed.url == URL(string: "https://mcp.example.com/v2/mcp"))
        #expect(proposed.httpMethod == method)
        #expect(proposed.httpBody == (keepsBody ? request.httpBody : nil))
        #expect(proposed.value(forHTTPHeaderField: "Host") == nil)
        for header in ["Content-Type", "Content-Length", "Content-Encoding", "Content-Language", "Content-Location"] {
            if keepsBody {
                #expect(proposed.value(forHTTPHeaderField: header) != nil, "\(status) \(header)")
            } else {
                #expect(proposed.value(forHTTPHeaderField: header) == nil, "\(status) \(header)")
            }
        }
    }

    @Test("A 303 redirect preserves HEAD instead of rewriting it to GET")
    func testProposedRedirectPreservesHEADOn303() throws {
        var request = URLRequest(url: URL(string: "https://mcp.example.com/mcp")!)
        request.httpMethod = "HEAD"
        request.setValue("mcp.example.com", forHTTPHeaderField: "Host")
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 303, httpVersion: "HTTP/1.1", headerFields: ["Location": "/v2/mcp"])!
        let proposed = try #require(HTTPRedirect.proposedRequest(after: request, response: response))
        #expect(proposed.httpMethod == "HEAD")
        #expect(proposed.value(forHTTPHeaderField: "Host") == nil)
    }

    @Test("A 300, 304, 305, 306 or a 3xx without Location proposes no redirect")
    func testNoProposedRedirect() {
        let request = Self.credentialedRequest("https://mcp.example.com/mcp")
        for (status, headers) in [
            (300, ["Location": "/a"]), (304, ["Location": "/a"]), (305, ["Location": "/a"]),
            (306, ["Location": "/a"]), (307, [:]),
        ] {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            #expect(HTTPRedirect.proposedRequest(after: request, response: response) == nil, "\(status)")
        }
    }

    // The Fetch standard's HTTP-redirect fetch, step 6; no remote-to-loopback
    // hop; no https to http downgrade (even on loopback); and no hop from a
    // loopback host to non-loopback http. The loopback servers of the transport
    // tests have no TLS, so the https hops are tested here only.
    @Test(
        "A redirect to another scheme, to loopback from remote, from https to http, or from loopback to remote http is refused",
        arguments: [
            ("https://mcp.example.com/mcp", "ftp://example.com/x", true),
            ("https://mcp.example.com/mcp", "data:,x", true),
            ("https://mcp.example.com/mcp", "file:///etc/hosts", true),
            ("http://127.0.0.1:3000/mcp", "ws://127.0.0.1:3000/mcp", true),
            ("https://mcp.example.com/mcp", "https:///mcp", true),
            ("https://mcp.example.com/mcp", "http://mcp.example.com/mcp", true),
            ("https://mcp.example.com/mcp", "HTTP://other.example.com/mcp", true),
            ("https://mcp.example.com/mcp", "http://10.0.0.5/mcp", true),
            ("https://mcp.example.com/mcp", "http://127.0.0.1:3000/mcp", true),
            ("https://mcp.example.com/mcp", "http://localhost/mcp", true),
            ("https://mcp.example.com/mcp", "http://[::1]:8080/mcp", true),
            ("https://mcp.example.com/mcp", "https://127.0.0.1:3000/mcp", true),
            ("https://mcp.example.com/mcp", "https://localhost/mcp", true),
            ("https://mcp.example.com/mcp", "https://sub.localhost/mcp", true),
            ("http://mcp.example.com/mcp", "http://127.0.0.1:3000/mcp", true),
            // Non-canonical loopback and unspecified spellings are refused from remote hosts.
            ("https://mcp.example.com/mcp", "https://127.1:8443/mcp", true),
            ("https://mcp.example.com/mcp", "https://2130706433:8443/mcp", true),
            ("https://mcp.example.com/mcp", "https://0177.0.0.1:8443/mcp", true),
            ("https://mcp.example.com/mcp", "https://0x7f000001:8443/mcp", true),
            ("https://mcp.example.com/mcp", "https://127.0.0.1.:8443/mcp", true),
            ("https://mcp.example.com/mcp", "https://0.0.0.0:8443/mcp", true),
            ("https://mcp.example.com/mcp", "https://[::]:8443/mcp", true),
            ("http://mcp.example.com/mcp", "http://127.1:3000/mcp", true),
            ("http://mcp.example.com/mcp", "http://2130706433:3000/mcp", true),
            ("http://mcp.example.com/mcp", "http://0177.0.0.1:3000/mcp", true),
            ("http://mcp.example.com/mcp", "http://0x7f000001:3000/mcp", true),
            ("http://mcp.example.com/mcp", "http://127.0.0.1.:3000/mcp", true),
            ("http://mcp.example.com/mcp", "http://0.0.0.0:3000/mcp", true),
            ("http://mcp.example.com/mcp", "http://[::]:3000/mcp", true),
            // Non-canonical loopback sources cannot redirect to remote cleartext http.
            ("http://127.1:3000/mcp", "http://other.example.com/mcp", true),
            ("http://2130706433:3000/mcp", "http://other.example.com/mcp", true),
            ("http://0177.0.0.1:3000/mcp", "http://other.example.com/mcp", true),
            ("http://0x7f000001:3000/mcp", "http://other.example.com/mcp", true),
            ("http://127.0.0.1.:3000/mcp", "http://other.example.com/mcp", true),
            ("http://0.0.0.0:3000/mcp", "http://other.example.com/mcp", true),
            ("http://[::]:3000/mcp", "http://other.example.com/mcp", true),
            // RFC 1918 private-network targets remain allowed for MCP requests.
            ("https://mcp.example.com/mcp", "https://10.0.0.5/mcp", false),
            ("http://mcp.example.com/mcp", "http://10.0.0.5/mcp", false),
            ("https://localhost:8443/mcp", "http://localhost:3000/mcp", true),
            ("https://127.0.0.1:8443/mcp", "http://127.0.0.1:3000/mcp", true),
            ("https://localhost:8443/mcp", "https://127.0.0.1:8443/mcp", false),
            ("https://mcp.example.com/mcp", "https://other.example.com/mcp", false),
            ("https://mcp.example.com/mcp", "HTTPS://other.example.com/mcp", false),
            ("http://127.0.0.1:3000/mcp", "http://other.example.com/mcp", true),
            ("http://localhost:3000/mcp", "http://10.0.0.5/mcp", true),
            ("http://[::1]:3000/mcp", "http://other.example.com/mcp", true),
            ("http://127.0.0.2:3000/mcp", "http://other.example.com/mcp", true),
            ("http://mcp.localhost:3000/mcp", "http://other.example.com/mcp", true),
            ("http://127.0.0.1:3000/mcp", "http://127.0.0.1:4000/mcp", false),
            ("http://127.0.0.1:3000/mcp", "http://localhost:4000/mcp", false),
            ("http://127.0.0.1:3000/mcp", "https://127.0.0.1:4000/mcp", false),
            ("http://127.0.0.1:3000/mcp", "https://other.example.com/mcp", false),
            ("http://mcp.example.com/mcp", "http://other.example.com/mcp", false),
        ])
    func testRedirectRefusal(from source: String, to target: String, refused: Bool) {
        #expect((HTTPRedirect.refusal(of: URL(string: target)!, from: URL(string: source)!) != nil) == refused)
    }

    @Test(
        "Non-canonical IPv4 and embedded IPv6 loopback and unspecified literals are classified as local hosts",
        arguments: [
            "127.1", "2130706433", "0177.0.0.1", "0x7f000001", "127.0.0.1.", "0.0.0.0", "0", "::", "[::]",
            "[::ffff:0177.0.0.1]", "[::ffff:127.1]", "[::ffff:127.0.0.1.]", "[::ffff:0.0.0.0]",
            "[::ffff:2130706433]", "[::ffff:0x7f000001]", "[64:ff9b::127.1]",
        ])
    func testNonCanonicalLoopbackAndUnspecifiedHosts(host: String) {
        #expect(OAuthURLPolicy.isLoopbackOrUnspecifiedHost(host))
        // Non-loopback private and public hosts are not misclassified.
        #expect(!OAuthURLPolicy.isLoopbackOrUnspecifiedHost("10.0.0.5"))
        #expect(!OAuthURLPolicy.isLoopbackOrUnspecifiedHost("192.168.1.1"))
        #expect(!OAuthURLPolicy.isLoopbackOrUnspecifiedHost("[::ffff:10.0.0.1]"))
        #expect(!OAuthURLPolicy.isLoopbackOrUnspecifiedHost("[::ffff:1]"))
        #expect(!OAuthURLPolicy.isLoopbackOrUnspecifiedHost("example.com"))
    }

    @Test("The client's policy follows no refused redirect, logs it, and doesn't ask the authorizer")
    func testClientRedirectsRefuse() async {
        let asked = Mutex(0)
        let log = CapturingLogHandler()
        let redirects = HTTPClientRedirects(
            authorize: { _, _ in
                asked.withLock { $0 += 1 }
                return ["Authorization": "DPoP fresh"]
            }, logger: Logger(label: "redirects", factory: { _ in log }))
        for target in ["ftp://mcp.example.com/x", "http://mcp.example.com/mcp", "https://127.0.0.1:3000/mcp"] {
            let original = Self.credentialedRequest("https://mcp.example.com/mcp")
            var proposed = original
            proposed.url = URL(string: target)!
            let response = HTTPURLResponse(
                url: original.url!, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: ["Location": target])!
            var chain = HTTPRedirectChain()
            let followed = await redirects.request(redirectedTo: proposed, by: response, original: original, chain: &chain)
            #expect(followed == nil, "\(target)")
            #expect(chain.failure == nil)
        }
        #expect(asked.withLock { $0 } == 0)
        #expect(log.messages == [
            "Redirect not followed: its target is not an http or https URL",
            "Redirect not followed: it goes from https to http",
            "Redirect not followed: it goes to a loopback host from a host that is not a loopback host",
        ])
    }

    @Test("A same-origin hop for which the authorizer has no headers carries no Authorization and no DPoP")
    func testClientRedirectsWithoutHeadersForTarget() async {
        let original = Self.credentialedRequest("https://mcp.example.com/mcp")
        let redirects = HTTPClientRedirects(authorize: { _, _ in [:] })
        var proposed = original
        proposed.url = URL(string: "https://mcp.example.com/v2")!
        let response = HTTPURLResponse(
            url: original.url!, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: [:])!
        var chain = HTTPRedirectChain()
        let followed = await redirects.request(redirectedTo: proposed, by: response, original: original, chain: &chain)
        #expect(followed != nil)
        // Never the first request's token, so never `DPoP <token>` without a proof (RFC 9449 §7.1).
        #expect(followed?.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(followed?.value(forHTTPHeaderField: "DPoP") == nil)
        #expect(followed?.value(forHTTPHeaderField: "Proxy-Authorization") == "Basic cHJveHk6cHc=")
        #expect(followed?.value(forHTTPHeaderField: "Cookie") == "sid=1")
        #expect(followed?.value(forHTTPHeaderField: "Mcp-Session-Id") == "s1")
        #expect(chain.leftOrigin == nil && chain.failure == nil)
        #expect(chain.sentAuthorization == .some(nil))
    }

    @Test("A same-origin redirect gets the authorizer's headers for its URL; a failure stops it")
    func testClientRedirectsAuthorizeSameOrigin() async {
        let original = Self.credentialedRequest("https://mcp.example.com/mcp")
        let asked = Mutex<[String]>([])
        let log = CapturingLogHandler()
        let redirects = HTTPClientRedirects(
            authorize: { url, method in
                asked.withLock { $0.append("\(method) \(url.absoluteString)") }
                guard url.path != "/refused" else { throw URLError(.userAuthenticationRequired) }
                return ["Authorization": "DPoP fresh", "DPoP": "proof for \(method) \(url.absoluteString)"]
            }, logger: Logger(label: "redirects", factory: { _ in log }))
        func redirect(to target: String, chain: inout HTTPRedirectChain) async -> URLRequest? {
            var proposed = original
            proposed.url = URL(string: target)!
            let response = HTTPURLResponse(
                url: original.url!, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: ["Location": target])!
            return await redirects.request(redirectedTo: proposed, by: response, original: original, chain: &chain)
        }

        var chain = HTTPRedirectChain()
        let same = await redirect(to: "https://mcp.example.com/v2", chain: &chain)
        #expect(same?.value(forHTTPHeaderField: "Authorization") == "DPoP fresh")
        #expect(same?.value(forHTTPHeaderField: "DPoP") == "proof for POST https://mcp.example.com/v2")
        #expect(same?.value(forHTTPHeaderField: "Proxy-Authorization") == "Basic cHJveHk6cHc=")
        #expect(same?.value(forHTTPHeaderField: "Cookie") == "sid=1")
        #expect(same?.value(forHTTPHeaderField: "Mcp-Session-Id") == "s1")
        #expect(chain.leftOrigin == nil && chain.failure == nil)
        #expect(chain.sentAuthorization == .some("DPoP fresh"))
        // Another origin: no credentials, and the authorizer is not asked.
        chain = HTTPRedirectChain()
        let other = await redirect(to: "https://other.example.com/v2", chain: &chain)
        #expect(other != nil)
        #expect(other?.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(other?.value(forHTTPHeaderField: "Mcp-Session-Id") == nil)
        #expect(other?.value(forHTTPHeaderField: "DPoP") == nil)
        #expect(chain.leftOrigin == URL(string: "https://other.example.com/v2")!)
        #expect(chain.sentAuthorization == .some(nil))
        // A failure stops the redirect, is recorded for the transport, and logged.
        #expect(log.messages.isEmpty)
        chain = HTTPRedirectChain()
        #expect(await redirect(to: "https://mcp.example.com/refused", chain: &chain) == nil)
        #expect((chain.failure as? URLError)?.code == .userAuthenticationRequired)
        #expect(log.messages == ["Redirect not followed: no authorization headers for its target"])
        #expect(asked.withLock { $0 } == ["POST https://mcp.example.com/v2", "POST https://mcp.example.com/refused"])

        // Without an authorizer the credentials stay, and DPoP goes.
        let plain = HTTPClientRedirects(authorize: nil)
        var proposed = original
        proposed.url = URL(string: "https://mcp.example.com/v2")!
        let response = HTTPURLResponse(
            url: original.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: [:])!
        chain = HTTPRedirectChain()
        let kept = await plain.request(redirectedTo: proposed, by: response, original: original, chain: &chain)
        #expect(kept?.value(forHTTPHeaderField: "Authorization") == "Bearer t")
        #expect(kept?.value(forHTTPHeaderField: "Cookie") == "sid=1")
        #expect(kept?.value(forHTTPHeaderField: "Mcp-Session-Id") == "s1")
        #expect(kept?.value(forHTTPHeaderField: "DPoP") == nil)
    }

    @Test("A discovery redirect the guard follows keeps credentials on the same origin only")
    func testGuardRedirectCredentials() {
        let original = Self.credentialedRequest("https://mcp.example.com/.well-known/oauth-protected-resource")
        let guardDelegate = OAuthRedirectGuard(policy: .validated)
        var proposed = original
        proposed.url = URL(string: "https://mcp.example.com/metadata")!
        var chain = HTTPRedirectChain()
        let same = guardDelegate.request(redirectedTo: proposed, original: original, from: original.url, chain: &chain)
        #expect(same?.value(forHTTPHeaderField: "Authorization") == "Bearer t")
        #expect(same?.value(forHTTPHeaderField: "Cookie") == "sid=1")
        #expect(same?.value(forHTTPHeaderField: "Mcp-Session-Id") == "s1")
        proposed.url = URL(string: "https://other.example.com/metadata")!
        let other = guardDelegate.request(redirectedTo: proposed, original: original, from: original.url, chain: &chain)
        #expect(other != nil)
        #expect(other?.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(other?.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(other?.value(forHTTPHeaderField: "Mcp-Session-Id") == nil)
        // Back on the origin after the other one: no credentials.
        proposed.url = URL(string: "https://mcp.example.com/metadata")!
        let back = guardDelegate.request(
            redirectedTo: proposed, original: original, from: URL(string: "https://other.example.com/metadata")!,
            chain: &chain)
        #expect(back != nil)
        #expect(back?.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(back?.value(forHTTPHeaderField: "Mcp-Session-Id") == nil)
        proposed.url = URL(string: "http://other.example.com/metadata")!
        chain = HTTPRedirectChain()
        #expect(guardDelegate.request(redirectedTo: proposed, original: original, from: original.url, chain: &chain) == nil)
        #expect(OAuthRedirectGuard(policy: .none).request(
            redirectedTo: proposed, original: original, from: original.url, chain: &chain) == nil)
    }

    // LoopbackHTTPServer uses POSIX sockets.
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        @Test(
            "URLSession.oauthData strips configuration credentials on cross-origin redirects",
            .timeLimit(.minutes(1)), arguments: [false, true])
        func testOAuthDataSeparatesConfigurationCredentials(crossOrigin: Bool) async throws {
            let server = try LoopbackHTTPServer()
            defer { server.stop() }
            let other = try LoopbackHTTPServer()
            defer { other.stop() }
            let landing = crossOrigin ? other : server
            server.routes = ["/meta": (302, ["Location": "\(landing.baseURL)/landed"], Data())]
            landing.routes["/landed"] = (200, ["Content-Type": "application/json"], Data("{}".utf8))
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpAdditionalHeaders = [
                "Authorization": "Bearer cfg-token", "Cookie": "sid=cfg", "Mcp-Session-Id": "sess-cfg",
                "X-Config": "kept",
            ]
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }

            let (data, response) = try await session.oauthData(
                for: URLRequest(url: URL(string: "\(server.baseURL)/meta")!),
                redirects: .validated, validator: OAuthURLPolicy())
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(data == Data("{}".utf8))
            let first = try #require(server.requests.first)
            #expect(first.headers["authorization"] == "Bearer cfg-token")
            #expect(first.headers["cookie"] == "sid=cfg")
            #expect(first.headers["mcp-session-id"] == "sess-cfg")
            let landed = try #require(landing.requests.first { $0.path == "/landed" })
            #expect(landed.headers["authorization"] == (crossOrigin ? nil : "Bearer cfg-token"))
            #expect(landed.headers["cookie"] == (crossOrigin ? nil : "sid=cfg"))
            #expect(landed.headers["mcp-session-id"] == (crossOrigin ? nil : "sess-cfg"))
            #expect(landed.headers["x-config"] == "kept")
            #expect(session.configuration.httpAdditionalHeaders?["Authorization"] as? String == "Bearer cfg-token")
        }
    #endif

    @Test("Token and registration requests follow no redirect")
    func testRedirectGuardNone() {
        let guardDelegate = OAuthRedirectGuard(policy: .none, validator: OAuthURLPolicy())
        #expect(!guardDelegate.allows(
            from: URL(string: "https://auth.example.com/token")!,
            to: URL(string: "https://auth.example.com/token2")!))
    }

    #if canImport(FoundationNetworking)
        // With a URL cache, swift-corelibs-foundation can fail a task
        // cancelled during its cache lookup after it has left the session's
        // registry, which traps.
        @Test("A guarded OAuth request runs in a session with no URL cache")
        func testGuardedSessionHasNoURLCache() async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [URLCacheProbe.self]
            #expect(configuration.urlCache != nil)
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            let path = "/token/\(UUID().uuidString)"
            let (data, response) = try await session.oauthData(
                for: URLRequest(url: URL(string: "https://auth.example.com\(path)")!),
                redirects: .none, validator: OAuthURLPolicy())
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(data == Data("{}".utf8))
            #expect(URLCacheProbe.hadURLCache(path: path) == false)
        }
    #endif
}
