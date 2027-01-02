import Foundation
import Testing
@testable import MCP

@Suite("Saved configuration defaults and validation")
struct ConfigurationValidationTests {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        return try decoder.decode(type, from: Data(json.utf8))
    }

    private func rejects<T: Decodable>(_ type: T.Type, _ key: String, _ value: String) {
        #expect(throws: (any Error).self) {
            do {
                _ = try decode(type, "{\"\(key)\":\(value)}")
            } catch DecodingError.dataCorrupted(let context) {
                #expect(context.codingPath.last?.stringValue == key)
                throw DecodingError.dataCorrupted(context)
            } catch {
                Issue.record("Expected dataCorrupted for \(key), got \(error)")
                throw error
            }
        }
    }

    @Test("Client defaults and 0.12 strict key survive the naming alignment")
    func clientConfigurationJSON() throws {
        #expect(try decode(Client.Configuration.self, "{}") == .default)
        #expect(try decode(Client.Configuration.self, #"{"strict":true}"#) == .strict)
        #expect(try wireString(Client.Configuration.strict) ==
            #"{"discoveryTimeoutMs":10000,"maximumConcurrentServerRequests":4,"maximumContextInclusion":"none","multiRoundTrip":{"isEnabled":true,"maximumInputRequests":16,"maximumRounds":10},"protocolMode":{"automatic":{}},"strict":true}"#)
        rejects(Client.Configuration.self, "maximumConcurrentServerRequests", "0")
        for key in ["discoveryTimeoutMs", "connectTimeoutMs"] {
            for value in ["-1", #""Infinity""#, #""NaN""#] {
                rejects(Client.Configuration.self, key, value)
            }
        }
    }

    @Test("Server defaults, 0.12 strict, and golden maximum keys")
    func serverConfigurationJSON() throws {
        #expect(try decode(Server.Configuration.self, "{}") == .default)
        #expect(try decode(Server.Configuration.self, #"{"strict":true}"#) == .strict)
        let config = Server.Configuration(isStrict: true, protocolVersions: ["2025-11-25"])
        #expect(try wireString(config) ==
            #"{"cacheHints":{},"defaultCacheHint":{"scope":"private","ttlMs":0},"maximumQueuedRequests":0,"maximumSubscriptionStreams":1000,"maximumSubscriptionStreamsPerPrincipal":100,"maximumSubscriptionsPerStream":256,"protocolVersions":["2025-11-25"],"strict":true}"#)
        for key in ["maximumSubscriptionStreams", "maximumSubscriptionStreamsPerPrincipal", "maximumSubscriptionsPerStream"] {
            rejects(Server.Configuration.self, key, "-1")
        }
    }

    @Test("Multi-round-trip defaults, maximum keys, and invalid counts")
    func multiRoundTripJSON() throws {
        typealias Options = Client.Configuration.MultiRoundTripOptions
        #expect(try decode(Options.self, "{}") == .init())
        #expect(try wireString(Options()) == #"{"isEnabled":true,"maximumInputRequests":16,"maximumRounds":10}"#)
        rejects(Options.self, "maximumRounds", "0")
        rejects(Options.self, "maximumInputRequests", "-1")
    }

    @Test("Zero-capable saved limits preserve zero and reject negatives")
    func zeroCapableCountsJSON() throws {
        let server = try decode(Server.Configuration.self,
            #"{"maximumSubscriptionStreams":0,"maximumSubscriptionStreamsPerPrincipal":0,"maximumSubscriptionsPerStream":0}"#)
        #expect(server.maximumSubscriptionStreams == 0)
        #expect(server.maximumSubscriptionStreamsPerPrincipal == 0)
        #expect(server.maximumSubscriptionsPerStream == 0)
        let wire = try wireString(server)
        for key in ["maximumSubscriptionStreams", "maximumSubscriptionStreamsPerPrincipal", "maximumSubscriptionsPerStream"] {
            #expect(wire.contains("\"\(key)\":0"))
        }
        #expect(try decode(Server.Configuration.self, wire) == server)
        let options = try decode(Client.Configuration.MultiRoundTripOptions.self, #"{"maximumInputRequests":0}"#)
        #expect(options.maximumInputRequests == 0)
        #expect(try wireString(options) == #"{"isEnabled":true,"maximumInputRequests":0,"maximumRounds":10}"#)
    }

    @Test("Task options default missing fields and reject invalid milliseconds")
    func taskOptionsJSON() throws {
        typealias Options = Client.Configuration.TaskOptions
        #expect(try decode(Options.self, "{}") == .init())
        #expect(try wireString(Options()) ==
            #"{"augmentation":"whenRequired","defaultPollIntervalMs":1000,"maximumPollIntervalMs":30000,"minimumPollIntervalMs":100}"#)
        for key in ["minimumPollIntervalMs", "maximumPollIntervalMs", "defaultPollIntervalMs", "requestedTimeToLiveMs"] {
            for value in ["-1", #""Infinity""#, #""NaN""#] { rejects(Options.self, key, value) }
        }
    }

    @Test("Negative legacy Duration values are rejected under their legacy key")
    func negativeLegacyDurations() throws {
        let negative = String(decoding: try JSONEncoder().encode(Duration.seconds(-2)), as: UTF8.self)
        rejects(Client.Configuration.self, "discoveryTimeout", negative)
        for key in ["minimumPollInterval", "maximumPollInterval", "defaultPollInterval", "requestedTTL"] {
            rejects(Client.Configuration.TaskOptions.self, key, negative)
        }
    }

    @Test("Cache hints clamp negative lifetimes and reject a negative saved ttlMs")
    func cacheHintValidation() throws {
        var hint = CacheHint(timeToLive: .seconds(-1), scope: .private)
        #expect(hint.timeToLive == .zero)
        hint.timeToLive = .milliseconds(-5)
        #expect(hint.timeToLive == .zero)
        // A clamped hint round-trips equal.
        let data = try JSONEncoder().encode(hint)
        #expect(try JSONDecoder().decode(CacheHint.self, from: data) == hint)

        rejects(CacheHint.self, "ttlMs", "-5")
        #expect(throws: DecodingError.self) {
            _ = try decode(Server.Configuration.self, #"{"defaultCacheHint":{"scope":"private","ttlMs":-5}}"#)
        }
        #expect(throws: DecodingError.self) {
            _ = try decode(Server.Configuration.self, #"{"cacheHints":{"tools/list":{"scope":"private","ttlMs":-1}}}"#)
        }
        let zero = try decode(Server.Configuration.self, #"{"defaultCacheHint":{"scope":"private","ttlMs":0}}"#)
        #expect(zero.defaultCacheHint == .uncached)
    }

    @Test("Request timeout retains its required duration and defaults optional fields")
    func requestTimeoutJSON() throws {
        #expect(try decode(RequestTimeout.self, #"{"durationMs":20}"#) == RequestTimeout(.milliseconds(20)))
        #expect(try wireString(RequestTimeout(.milliseconds(20))) == #"{"durationMs":20,"resetsOnProgress":false}"#)
        do {
            _ = try decode(RequestTimeout.self, "{}")
            Issue.record("Missing durationMs must fail")
        } catch DecodingError.keyNotFound(let key, _) {
            #expect(key.stringValue == "durationMs")
        }
        for value in ["-1", #""Infinity""#, #""NaN""#] {
            rejects(RequestTimeout.self, "durationMs", value)
        }
    }

    @Test("Retry policy defaults and rejects invalid counts, multipliers, and durations")
    func retryPolicyJSON() throws {
        #expect(try decode(RetryPolicy.self, "{}") == .none)
        #expect(try wireString(RetryPolicy.none) ==
            #"{"initialDelayMs":250,"maximumAttempts":1,"maximumDelayMs":10000,"multiplier":2,"respectsRetryAfter":true,"retriesNonIdempotentMethods":false,"usesJitter":true}"#)
        rejects(RetryPolicy.self, "maximumAttempts", "0")
        for value in ["0.5", #""Infinity""#, #""NaN""#] { rejects(RetryPolicy.self, "multiplier", value) }
        for key in ["initialDelayMs", "maximumDelayMs"] {
            for value in ["-1", #""Infinity""#, #""NaN""#] { rejects(RetryPolicy.self, key, value) }
        }
    }

    @Test("Value configs clamp invalid construction and mutation")
    func valueConfigurationClamps() {
        var client = Client.Configuration(discoveryTimeout: .seconds(-1), maximumConcurrentServerRequests: 0,
            connectTimeout: .seconds(-1))
        #expect(client.discoveryTimeout == .zero && client.connectTimeout == .zero)
        #expect(client.maximumConcurrentServerRequests == 1)
        client.discoveryTimeout = .seconds(-2)
        client.connectTimeout = .seconds(-2)
        client.maximumConcurrentServerRequests = -2
        #expect(client.discoveryTimeout == .zero && client.connectTimeout == .zero)
        #expect(client.maximumConcurrentServerRequests == 1)
        var rounds = Client.Configuration.MultiRoundTripOptions(maximumRounds: 0, maximumInputRequests: -1)
        #expect(rounds.maximumRounds == 1 && rounds.maximumInputRequests == 0)
        rounds.maximumRounds = -1
        rounds.maximumInputRequests = -2
        #expect(rounds.maximumRounds == 1 && rounds.maximumInputRequests == 0)
        var tasks = Client.Configuration.TaskOptions(minimumPollInterval: .seconds(-1),
            maximumPollInterval: .seconds(-1), defaultPollInterval: .seconds(-1), requestedTimeToLive: .seconds(-1))
        #expect(tasks.minimumPollInterval == .zero && tasks.maximumPollInterval == .zero)
        #expect(tasks.defaultPollInterval == .zero && tasks.requestedTimeToLive == .zero)
        tasks.minimumPollInterval = .seconds(-2)
        tasks.maximumPollInterval = .seconds(-2)
        tasks.defaultPollInterval = .seconds(-2)
        tasks.requestedTimeToLive = .seconds(-2)
        #expect(tasks.minimumPollInterval == .zero && tasks.maximumPollInterval == .zero)
        #expect(tasks.defaultPollInterval == .zero && tasks.requestedTimeToLive == .zero)
        var server = Server.Configuration(maximumSubscriptionStreams: 0,
            maximumSubscriptionStreamsPerPrincipal: -1, maximumSubscriptionsPerStream: 0)
        #expect(server.maximumSubscriptionStreams == 0)
        #expect(server.maximumSubscriptionStreamsPerPrincipal == 0 && server.maximumSubscriptionsPerStream == 0)
        server.maximumSubscriptionStreams = -1
        server.maximumSubscriptionStreamsPerPrincipal = 0
        server.maximumSubscriptionsPerStream = -1
        #expect(server.maximumSubscriptionStreams == 0)
        #expect(server.maximumSubscriptionStreamsPerPrincipal == 0 && server.maximumSubscriptionsPerStream == 0)
        #if HTTPClient
        var oauth = OAuthConfiguration.clientCredentials(authentication: .publicClient(clientID: "test"))
        oauth.proactiveRefreshWindow = .seconds(-1)
        #expect(oauth.proactiveRefreshWindow == .zero)
        var limits = OAuthConfiguration.AuthorizationLimits(maximumAuthorizationAttempts: 0, maximumScopeUpgradeAttempts: -1)
        #expect(limits.maximumAuthorizationAttempts == 1 && limits.maximumScopeUpgradeAttempts == 1)
        limits.maximumAuthorizationAttempts = -1
        limits.maximumScopeUpgradeAttempts = 0
        #expect(limits.maximumAuthorizationAttempts == 1 && limits.maximumScopeUpgradeAttempts == 1)
        #endif
    }
}
