#if canImport(Security)
import Foundation
import Security

protocol KeychainBackend: Sendable {
    func copyMatching(_ query: [String: Any]) -> (OSStatus, Data?)
    func add(_ attributes: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

/// Forwards storage queries directly to Security. Items use accessibility classes
/// without access-control flags that require user interaction.
private struct SystemKeychain: KeychainBackend {
    func copyMatching(_ query: [String: Any]) -> (OSStatus, Data?) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data)
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

/// Stores OAuth tokens in the device's Keychain. Synchronization is disabled
/// (`kSecAttrSynchronizable = false`) and both accessibility options are
/// `ThisDeviceOnly`, so tokens neither sync to iCloud Keychain nor migrate through backups.
/// After restoring to another device, sign in again.
/// Set ``OAuthConfiguration/EndpointOverrides/resource`` so the first request after
/// launch finds its token. Persist the signing key for ``OAuthConfiguration/DPoP`` separately.
///
/// On macOS this uses the data-protection Keychain, which enforces device-only
/// accessibility. The file-based Keychain cannot enforce it. Use a signed app with
/// a Keychain access group (the default app ID group suffices). Unsigned executables,
/// including command-line tools and macOS Swift test runners, can receive
/// `errSecMissingEntitlement` (-34018) as ``KeychainError``. Such tools should supply
/// their own ``OAuthTokenStorage``.
public struct KeychainOAuthTokenStorage: OAuthTokenStorage {
    /// Controls access on this device. Synchronization is disabled and every option
    /// uses a `ThisDeviceOnly` class. Tokens never sync or migrate through backups;
    /// restoring to another device requires signing in again. This struct can gain
    /// additional accessibility options without breaking callers.
    public struct Accessibility: Hashable, Sendable {
        fileprivate let value: String

        /// Allows background refresh after the first unlock following a restart.
        public static let afterFirstUnlockThisDeviceOnly = Self(
            value: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)

        /// Allows access only while the device is unlocked.
        public static let whenUnlockedThisDeviceOnly = Self(
            value: kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }

    /// A Keychain failure identified by its operating system status.
    public struct KeychainError: LocalizedError, Hashable, Sendable, CustomStringConvertible {
        /// The status returned by Security.
        public let status: Int32

        /// Creates an error for a Security framework status.
        public init(status: Int32) {
            self.status = status
        }

        /// The message used when another error wraps this failure.
        public var errorDescription: String? { description }

        /// The system message, or just the numeric status for an unknown error.
        public var description: String {
            let number = String(status)
            // Security can synthesize "OSStatus <number>" for an unknown status.
            guard let message = SecCopyErrorMessageString(status, nil) as String?,
                message != "OSStatus \(status)"
            else { return number }
            return message
        }
    }

    private let service: String
    private let accessGroup: String?
    private let accessibility: Accessibility
    private let backend: any KeychainBackend
    // All instances share this queue to keep update/add/retry atomic among this process's
    // store operations and blocking SecItem calls off the Swift cooperative pool. The
    // duplicate-item retry handles other processes, such as extensions sharing an access group.
    private static let queue = DispatchQueue(label: "mcp.oauth.keychain")

    /// Creates a store for a service.
    ///
    /// With a nil access group, new items go in the app's default
    /// group. Reads, updates, and deletes match across all groups the app belongs to.
    /// For a shared Keychain group, pass its full entitlement value, including the Team ID
    /// prefix, e.g. `ABCDE12345.com.example.shared` (`$(AppIdentifierPrefix)com.example.shared`
    /// in Xcode). The group must appear in the app's `keychain-access-groups` entitlement,
    /// or be an entitled App Group used by its registered identifier.
    /// Initialization does not throw. An empty or whitespace-only service or group makes every operation
    /// throw ``KeychainError`` with `errSecParam` before accessing the Keychain.
    /// The default accessibility permits background refresh.
    public init(
        service: String,
        accessGroup: String? = nil,
        accessibility: Accessibility = .afterFirstUnlockThisDeviceOnly
    ) {
        self.init(service: service, accessGroup: accessGroup, accessibility: accessibility, backend: SystemKeychain())
    }

    init(service: String, accessGroup: String?, accessibility: Accessibility, backend: any KeychainBackend) {
        self.service = service
        self.accessGroup = accessGroup
        self.accessibility = accessibility
        self.backend = backend
    }

    private func query(account: String?) -> [String: Any] {
        var result: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
        ]
        result[kSecAttrAccessGroup as String] = accessGroup
        result[kSecAttrAccount as String] = account
        result[kSecUseDataProtectionKeychain as String] = true
        return result
    }

    private func perform<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        if service.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || accessGroup?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
        {
            throw KeychainError(status: errSecParam)
        }
        return try await withCheckedThrowingContinuation { continuation in
            Self.queue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    private func delete(_ resource: URL?) throws {
        let status = backend.delete(query(account: resource?.absoluteString))
        if status != errSecItemNotFound { try check(status) }
    }

    /// Checks that this app can write to and delete from the configured service and access group.
    ///
    /// Call at launch to check the configuration. Adds and deletes an empty item under a
    /// unique probe account. A missing entitlement throws ``KeychainError`` with
    /// `errSecMissingEntitlement` (-34018). A locked Keychain can throw
    /// `errSecInteractionNotAllowed`. A failed delete also throws and can leave an empty
    /// probe item in the Keychain.
    public func verifyAccess() async throws {
        try await perform {
            let identity = query(account: "mcp.keychain-probe.\(UUID().uuidString)")
            var item = identity
            item[kSecAttrAccessible as String] = accessibility.value
            item[kSecValueData as String] = Data()
            try check(backend.add(item))
            try check(backend.delete(identity))
        }
    }

    /// Loads one matching token, or returns nil if none exists. If decoding fails, deletes
    /// matching entries and returns nil. If deletion fails, throws the Keychain error.
    /// With a nil access group, matching spans every group the app belongs to.
    /// With a nil access group, cleanup of an undecodable entry removes this resource's entries
    /// in every group the app belongs to. Pass a group to scope the lookup and cleanup.
    public func load(for resource: URL) async throws -> OAuthAccessToken? {
        try await perform {
            var attributes = query(account: resource.absoluteString)
            attributes[kSecReturnData as String] = true
            attributes[kSecMatchLimit as String] = kSecMatchLimitOne
            let (status, data) = backend.copyMatching(attributes)
            if status == errSecItemNotFound { return nil }
            try check(status)
            guard let data, let token = try? JSONDecoder().decode(OAuthAccessToken.self, from: data) else {
                try delete(resource)
                return nil
            }
            return token
        }
    }

    /// Updates matching entries for the resource, or adds the token and its refresh token.
    /// With a nil access group, an add uses the app's default group. Updates can match
    /// existing entries in any access group the app belongs to.
    public func save(_ token: OAuthAccessToken, for resource: URL) async throws {
        try await perform {
            let identity = query(account: resource.absoluteString)
            let values: [String: Any] = [
                kSecValueData as String: try JSONEncoder().encode(token),
                kSecAttrAccessible as String: accessibility.value,
            ]
            var status = backend.update(identity, attributes: values)
            if status == errSecItemNotFound {
                status = backend.add(identity.merging(values) { _, new in new })
                if status == errSecDuplicateItem {
                    status = backend.update(identity, attributes: values)
                }
            }
            try check(status)
        }
    }

    /// Deletes entries matching this service and resource. With a nil access group, this
    /// matches every group the app belongs to. Pass a group at initialization to scope deletion.
    public func clear(for resource: URL) async throws {
        try await perform { try delete(resource) }
    }

    /// Deletes all tokens for this service. With a nil access group, this matches every group
    /// the app belongs to, including tokens an extension stored under this service in a shared
    /// group. Pass a group at initialization to limit deletion to that group.
    public func removeAll() async throws {
        try await perform { try delete(nil) }
    }
}
#endif
