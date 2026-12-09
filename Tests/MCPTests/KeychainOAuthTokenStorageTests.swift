#if canImport(Security)
import Foundation
import Security
import Synchronization
import Testing

@testable import MCP

private typealias Store = KeychainOAuthTokenStorage

/// Values are inspected synchronously, before the query leaves the storage queue.
private struct Backend: KeychainBackend {
    var copy: @Sendable ([String: Any]) -> (OSStatus, Data?) = { _ in
        Issue.record("Unexpected copy"); return (errSecParam, nil)
    }
    var insert: @Sendable ([String: Any]) -> OSStatus = { _ in
        Issue.record("Unexpected add"); return errSecParam
    }
    var change: @Sendable ([String: Any], [String: Any]) -> OSStatus = { _, _ in
        Issue.record("Unexpected update"); return errSecParam
    }
    var remove: @Sendable ([String: Any]) -> OSStatus = { _ in
        Issue.record("Unexpected delete"); return errSecParam
    }

    func copyMatching(_ query: [String: Any]) -> (OSStatus, Data?) { copy(query) }
    func add(_ attributes: [String: Any]) -> OSStatus { insert(attributes) }
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus { change(query, attributes) }
    func delete(_ query: [String: Any]) -> OSStatus { remove(query) }
}

private let resource = URL(string: "https://example.org/mcp")!
private let token = OAuthAccessToken(value: "example-access", refreshToken: "example-refresh")

private func identity(_ resource: URL?, group: String?) -> [String: Any] {
    var attributes: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "test",
        kSecAttrSynchronizable as String: false,
        kSecUseDataProtectionKeychain as String: true,
    ]
    attributes[kSecAttrAccount as String] = resource?.absoluteString
    attributes[kSecAttrAccessGroup as String] = group
    return attributes
}

@Suite("Keychain OAuth token storage")
struct KeychainOAuthTokenStorageTests {
    @Test("Blank services and access groups reject every operation", arguments: ["", "  ", "\t\n"])
    func invalidConfiguration(blank: String) async {
        for (service, group) in [(blank, nil as String?), (blank, "shared"), ("test", blank)] {
            // Every method on the default fake records an unexpected call.
            let store = Store(service: service, accessGroup: group,
                              accessibility: .whenUnlockedThisDeviceOnly, backend: Backend())
            let invalid = Store.KeychainError(status: errSecParam)
            await #expect(throws: invalid) { try await store.load(for: resource) }
            await #expect(throws: invalid) { try await store.save(token, for: resource) }
            await #expect(throws: invalid) { try await store.clear(for: resource) }
            await #expect(throws: invalid) { try await store.removeAll() }
            await #expect(throws: invalid) { try await store.verifyAccess() }
        }
    }

    @Test("Default access verification uses distinct probe accounts")
    func defaultVerification() async throws {
        let accounts = Mutex<[String]>([])
        let calls = Mutex<[String]>([])
        let backend = Backend(insert: { item in
            calls.withLock { $0.append("add") }
            let account = item[kSecAttrAccount as String] as? String
            #expect(account?.hasPrefix("mcp.keychain-probe.") == true)
            if let account { accounts.withLock { $0.append(account) } }
            var expected = identity(nil, group: nil)
            expected[kSecAttrAccount as String] = account
            expected[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            expected[kSecValueData as String] = Data()
            #expect(NSDictionary(dictionary: item).isEqual(to: expected))
            return errSecSuccess
        }, remove: { query in
            calls.withLock { $0.append("delete") }
            var expected = identity(nil, group: nil)
            expected[kSecAttrAccount as String] = accounts.withLock { $0.last }
            #expect(NSDictionary(dictionary: query).isEqual(to: expected))
            return errSecSuccess
        })
        let store = Store(service: "test", accessGroup: nil,
                          accessibility: .afterFirstUnlockThisDeviceOnly, backend: backend)
        // The public initializer uses these same defaults with the system backend.
        try await store.verifyAccess()
        try await store.verifyAccess()
        let names = accounts.withLock { $0 }
        #expect(names.count == 2)
        #expect(Set(names).count == 2)
        #expect(calls.withLock { $0 } == ["add", "delete", "add", "delete"])
    }

    @Test("Access verification adds an empty probe and deletes only a successfully added account")
    func verifyAccessQueries() async throws {
        let group = "TEAM.shared"
        for (addStatus, deleteStatus) in [
            (errSecSuccess, errSecSuccess),
            (errSecMissingEntitlement, errSecSuccess),
            (errSecSuccess, errSecInteractionNotAllowed),
            (errSecSuccess, errSecItemNotFound),
        ] {
            let calls = Mutex<[String]>([])
            let account = Mutex<String?>(nil)
            let backend = Backend(insert: { item in
                calls.withLock { $0.append("add") }
                let name = item[kSecAttrAccount as String] as? String
                let prefix = "mcp.keychain-probe."
                #expect(name?.hasPrefix(prefix) == true)
                #expect(name.flatMap { UUID(uuidString: String($0.dropFirst(prefix.count))) } != nil)
                #expect(name != resource.absoluteString)
                account.withLock { $0 = name }
                var expected = identity(nil, group: group)
                expected[kSecAttrAccount as String] = name
                expected[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                expected[kSecValueData as String] = Data()
                #expect(NSDictionary(dictionary: item).isEqual(to: expected))
                return addStatus
            }, remove: { query in
                calls.withLock { $0.append("delete") }
                var expected = identity(nil, group: group)
                expected[kSecAttrAccount as String] = account.withLock { $0 }
                #expect(NSDictionary(dictionary: query).isEqual(to: expected))
                return deleteStatus
            })
            let store = Store(service: "test", accessGroup: group, accessibility: .whenUnlockedThisDeviceOnly,
                              backend: backend)
            let status = addStatus == errSecSuccess ? deleteStatus : addStatus
            if status == errSecSuccess {
                try await store.verifyAccess()
            } else {
                await #expect(throws: Store.KeychainError(status: status)) { try await store.verifyAccess() }
            }
            #expect(calls.withLock { $0 } == (addStatus == errSecSuccess ? ["add", "delete"] : ["add"]))
        }
    }

    @Test("Saving to a group without its entitlement propagates the add error")
    func saveMissingGroupEntitlement() async {
        let group = "TEAM.shared"
        let calls = Mutex<[String]>([])
        @Sendable func checkValues(_ values: [String: Any]) {
            #expect(Set(values.keys) == [kSecAttrAccessible as String, kSecValueData as String])
            let accessible = kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
            #expect(values[kSecAttrAccessible as String] as? String == accessible)
            let decoded = (values[kSecValueData as String] as? Data).flatMap {
                try? JSONDecoder().decode(OAuthAccessToken.self, from: $0)
            }
            #expect(decoded == token)
        }
        let backend = Backend(insert: { item in
            calls.withLock { $0.append("add") }
            var attrs = item
            let values = [kSecAttrAccessible, kSecValueData].reduce(into: [String: Any]()) {
                $0[$1 as String] = attrs.removeValue(forKey: $1 as String)
            }
            checkValues(values)
            #expect(NSDictionary(dictionary: attrs).isEqual(to: identity(resource, group: group)))
            return errSecMissingEntitlement
        }, change: { query, values in
            calls.withLock { $0.append("update") }
            #expect(NSDictionary(dictionary: query).isEqual(to: identity(resource, group: group)))
            checkValues(values)
            return errSecItemNotFound
        })
        let store = Store(service: "test", accessGroup: group, accessibility: .whenUnlockedThisDeviceOnly,
                          backend: backend)
        await #expect(throws: Store.KeychainError(status: errSecMissingEntitlement)) {
            try await store.save(token, for: resource)
        }
        #expect(calls.withLock { $0 } == ["update", "add"])
    }

    @Test("Every accessibility choice writes only device-bound data, even after cancellation")
    func writes() async throws {
        for (choice, expected) in [
            (Store.Accessibility.afterFirstUnlockThisDeviceOnly,
             kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String),
            (.whenUnlockedThisDeviceOnly, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String),
        ] {
            for group in [nil, "shared"] as [String?] {
                let calls = Mutex<[String]>([])
                @Sendable func checkValues(_ values: [String: Any]) {
                    #expect(Set(values.keys) == [kSecAttrAccessible as String, kSecValueData as String])
                    #expect(values[kSecAttrAccessible as String] as? String == expected)
                    let decoded = (values[kSecValueData as String] as? Data).flatMap {
                        try? JSONDecoder().decode(OAuthAccessToken.self, from: $0)
                    }
                    #expect(decoded == token)
                }
                let backend = Backend(insert: { query in
                    #expect(query.keys.contains(kSecAttrAccessGroup as String) == (group != nil))
                    var attrs = query
                    let values = [kSecAttrAccessible, kSecValueData].reduce(into: [String: Any]()) {
                        $0[$1 as String] = attrs.removeValue(forKey: $1 as String)
                    }
                    checkValues(values)
                    #expect(NSDictionary(dictionary: attrs).isEqual(to: identity(resource, group: group)))
                    calls.withLock { $0.append("add") }
                    return errSecDuplicateItem
                }, change: { query, values in
                    #expect(NSDictionary(dictionary: query).isEqual(to: identity(resource, group: group)))
                    checkValues(values)
                    return calls.withLock {
                        $0.append("update")
                        return $0.count == 1 ? errSecItemNotFound : errSecSuccess
                    }
                })
                let store = Store(service: "test", accessGroup: group, accessibility: choice, backend: backend)
                try await Task {
                    withUnsafeCurrentTask { $0?.cancel() }
                    try await store.save(token, for: resource)
                }.value
                #expect(calls.withLock { $0 } == ["update", "add", "update"])
            }
        }
    }

    @Test("Save propagates the failing write status and stops immediately")
    func saveFailures() async {
        let locked = errSecInteractionNotAllowed
        let scenarios: [(firstUpdate: OSStatus, add: OSStatus, calls: [String])] = [
            (locked, errSecSuccess, ["update"]),
            (errSecItemNotFound, locked, ["update", "add"]),
            (errSecItemNotFound, errSecDuplicateItem, ["update", "add", "update"]),
        ]
        for scenario in scenarios {
            let calls = Mutex<[String]>([])
            let backend = Backend(insert: { _ in
                calls.withLock { $0.append("add") }
                return scenario.add
            }, change: { _, _ in
                calls.withLock {
                    $0.append("update")
                    return $0.count == 1 ? scenario.firstUpdate : locked
                }
            })
            let store = Store(
                service: "test", accessGroup: nil, accessibility: .afterFirstUnlockThisDeviceOnly, backend: backend)
            await #expect(throws: Store.KeychainError(status: locked)) {
                try await store.save(token, for: resource)
            }
            #expect(calls.withLock { $0 } == scenario.calls)
        }
    }

    @Test("Reads and deletes have exact scopes and propagate Keychain failures")
    func readsAndDeletes() async throws {
        for group in [nil, "shared"] as [String?] {
            let replies = Mutex<[OSStatus]>([errSecItemNotFound, errSecInteractionNotAllowed, errSecSuccess])
            let deletes = Mutex<[String?]>([])
            let backend = Backend(copy: { query in
                #expect(query.keys.contains(kSecAttrAccessGroup as String) == (group != nil))
                var expected = identity(resource, group: group)
                expected[kSecReturnData as String] = true
                expected[kSecMatchLimit as String] = kSecMatchLimitOne
                #expect(NSDictionary(dictionary: query).isEqual(to: expected))
                return (replies.withLock { $0.removeFirst() }, Data("corrupt".utf8))
            }, remove: { query in
                #expect(query.keys.contains(kSecAttrAccessGroup as String) == (group != nil))
                let account = query[kSecAttrAccount as String] as? String
                let expected = identity(account == nil ? nil : resource, group: group)
                #expect(NSDictionary(dictionary: query).isEqual(to: expected))
                deletes.withLock { $0.append(account) }
                return errSecItemNotFound
            })
            let store = Store(
                service: "test", accessGroup: group, accessibility: .whenUnlockedThisDeviceOnly, backend: backend)
            #expect(try await store.load(for: resource) == nil)
            do {
                _ = try await store.load(for: resource)
                Issue.record("Expected locked Keychain error")
            } catch let error as Store.KeychainError {
                #expect(error.status == errSecInteractionNotAllowed)
                #expect(!error.description.contains(token.value))
                #expect(!error.description.contains(resource.absoluteString))
            }
            #expect(try await store.load(for: resource) == nil)
            try await store.clear(for: resource)
            try await store.removeAll()
            #expect(deletes.withLock { $0 } == [resource.absoluteString, resource.absoluteString, nil])
        }
    }

    @Test("Clear and removeAll propagate delete results", arguments: [errSecSuccess, errSecInteractionNotAllowed])
    func deleteResults(status: OSStatus) async throws {
        let calls = Mutex<[String?]>([])
        let backend = Backend(remove: { query in
            let account = query[kSecAttrAccount as String] as? String
            calls.withLock { $0.append(account) }
            let expected = identity(account == nil ? nil : resource, group: "shared")
            #expect(NSDictionary(dictionary: query).isEqual(to: expected))
            return status
        })
        let store = Store(service: "test", accessGroup: "shared", accessibility: .whenUnlockedThisDeviceOnly,
                          backend: backend)
        if status == errSecSuccess {
            try await store.clear(for: resource)
            try await store.removeAll()
        } else {
            let error = Store.KeychainError(status: status)
            await #expect(throws: error) { try await store.clear(for: resource) }
            await #expect(throws: error) { try await store.removeAll() }
        }
        #expect(calls.withLock { $0 } == [resource.absoluteString, nil])
    }

    @Test("Failed corrupt-entry cleanup propagates its status without retrying")
    func corruptEntryDeleteFails() async {
        let calls = Mutex<[String]>([])
        let backend = Backend(copy: { _ in
            calls.withLock { $0.append("copy") }
            return (errSecSuccess, Data("corrupt".utf8))
        }, remove: { _ in
            calls.withLock { $0.append("delete") }
            return errSecInteractionNotAllowed
        })
        let store = Store(
            service: "test", accessGroup: nil, accessibility: .whenUnlockedThisDeviceOnly, backend: backend)
        await #expect(throws: Store.KeychainError(status: errSecInteractionNotAllowed)) {
            try await store.load(for: resource)
        }
        #expect(calls.withLock { $0 } == ["copy", "delete"])
    }

    @Test("Transport diagnostics preserve the Security message")
    func knownErrorDescription() throws {
        let status = errSecInteractionNotAllowed
        let error = Store.KeychainError(status: status)
        let message = try #require(SecCopyErrorMessageString(status, nil) as String?)
        #expect(error.description == message)
        #expect(error.localizedDescription == message)
        #expect(MCPError.transportError(error).localizedDescription.contains(message))
        let missing = Store.KeychainError(status: errSecMissingEntitlement)
        #expect(MCPError.transportError(error) != .transportError(missing))
    }

    @Test("Unknown Keychain errors describe only their numeric status")
    func unknownErrorDescription() {
        #expect(Store.KeychainError(status: .max).description == String(Int32.max))
    }

    @Test("Concurrent callers preserve resource and service boundaries")
    func concurrentCallers() async throws {
        let items = Mutex<[String: Data]>([:])
        @Sendable func key(_ query: [String: Any]) -> String {
            #expect(query[kSecUseDataProtectionKeychain as String] as? Bool == true)
            guard let service = query[kSecAttrService as String] as? String,
                let account = query[kSecAttrAccount as String] as? String
            else {
                Issue.record("Expected service and account in query")
                return ""
            }
            return service + "|" + account
        }
        let backend = Backend(copy: { query in
            let data = items.withLock { $0[key(query)] }
            return (data == nil ? errSecItemNotFound : errSecSuccess, data)
        }, insert: { query in
            items.withLock { $0[key(query)] = query[kSecValueData as String] as? Data }
            return errSecSuccess
        }, change: { query, _ in
            _ = key(query)
            return errSecItemNotFound
        })
        try await withThrowingTaskGroup(of: Void.self) { tasks in
            for service in ["one", "two"] {
                let store = Store(
                    service: service, accessGroup: nil, accessibility: .whenUnlockedThisDeviceOnly, backend: backend)
                for index in 0..<10 {
                    tasks.addTask {
                        let url = resource.appendingPathComponent(String(index))
                        let expected = OAuthAccessToken(value: service + String(index))
                        try await store.save(expected, for: url)
                        #expect(try await store.load(for: url) == expected)
                    }
                }
            }
            try await tasks.waitForAll()
        }
    }

    @Test("Stores sharing a resource serialize saves, reads, and deletes", .timeLimit(.minutes(2)))
    func sharedResourceContention() async throws {
        let item = Mutex<Data?>(nil)
        let calls = Mutex<[String]>([])
        let inFlight = Mutex<Int>(0)
        @Sendable func record<T>(_ call: String, _ operation: () -> T) -> T {
            let active = inFlight.withLock { $0 += 1; return $0 }
            defer { inFlight.withLock { $0 -= 1 } }
            #expect(active == 1)
            calls.withLock { $0.append(call) }
            return operation()
        }
        let backend = Backend(copy: { _ in
            record("load") {
                item.withLock { ($0 == nil ? errSecItemNotFound : errSecSuccess, $0) }
            }
        }, insert: { query in
            record("add") {
                item.withLock { $0 = query[kSecValueData as String] as? Data }
                return errSecSuccess
            }
        }, change: { _, values in
            let active = inFlight.withLock { $0 += 1; return $0 }
            defer { inFlight.withLock { $0 -= 1 } }
            #expect(active == 1)
            let (call, status) = item.withLock { data -> (String, OSStatus) in
                if data == nil { return ("miss", errSecItemNotFound) }
                data = values[kSecValueData as String] as? Data
                return ("update", errSecSuccess)
            }
            calls.withLock { $0.append(call) }
            return status
        }, remove: { _ in
            record("clear") {
                item.withLock { $0 = nil }
                return errSecSuccess
            }
        })
        try await withThrowingTaskGroup(of: Void.self) { tasks in
            for _ in 0..<32 {
                let store = Store(service: "shared", accessGroup: nil, accessibility: .whenUnlockedThisDeviceOnly,
                                  backend: backend)
                tasks.addTask {
                    try await store.save(token, for: resource)
                    if let loaded = try await store.load(for: resource) { #expect(loaded == token) }
                    try await store.clear(for: resource)
                }
            }
            try await tasks.waitForAll()
        }
        let trace = calls.withLock { $0 }
        #expect(trace.contains("miss"))
        for index in trace.indices where trace[index] == "miss" {
            #expect(trace.dropFirst(index + 1).first == "add")
        }
    }

    // An unsigned macOS swift test runner normally receives errSecMissingEntitlement
    // (-34018) when writing. An empty read can succeed without that entitlement.
    // CI may lack a Keychain (-25291) or disallow interaction while locked (-25308).
    private static func realKeychainAvailable() async throws -> Bool {
        let probe = Store(service: UUID().uuidString)
        do {
            try await probe.verifyAccess()
        } catch let error as Store.KeychainError
            where [errSecMissingEntitlement, errSecNotAvailable, errSecInteractionNotAllowed].contains(error.status)
        {
            print("Skipping real Keychain integration: OSStatus \(error.status)")
            return false
        }
        return true
    }

    @Test("Real Keychain round trip", .enabled { try await realKeychainAvailable() })
    func integration() async throws {
        let service = UUID().uuidString
        let store = Store(service: service)
        defer {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                kSecAttrSynchronizable as String: false, kSecUseDataProtectionKeychain as String: true,
            ]
            _ = SecItemDelete(query as CFDictionary)
        }
        try await store.verifyAccess()
        try await store.save(token, for: resource)
        #expect(try await store.load(for: resource) == token)
        let replacement = OAuthAccessToken(value: "new")
        try await store.save(replacement, for: resource)
        #expect(try await store.load(for: resource) == replacement)
        try await store.clear(for: resource)
        #expect(try await store.load(for: resource) == nil)
        let other = resource.appendingPathComponent("other")
        try await store.save(token, for: resource)
        try await store.save(replacement, for: other)
        try await store.removeAll()
        #expect(try await store.load(for: resource) == nil)
        #expect(try await store.load(for: other) == nil)
    }
}
#endif
