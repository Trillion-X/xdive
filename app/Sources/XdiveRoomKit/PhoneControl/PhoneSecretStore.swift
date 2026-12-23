import Foundation
import Security

/// Keychain-backed store for Phone Control secrets (model API keys and paired `RunnerCredentials`).
/// Uses `kSecClassGenericPassword` under service `"ai.xdive.phone-control"`.
public final class PhoneSecretStore: @unchecked Sendable {
    public static let defaultService = "ai.xdive.phone-control"
    public static let runnerCredentialsKey = "runner_credentials_v1"
    public static let defaultAPIKeyAccount = "phone_agent_api_key"

    public let service: String
    private let accessGroup: String?
    private let lock = NSLock()
    /// Optional in-memory storage used only in isolated unit tests when Keychain is unavailable.
    private var ephemeralStorage: [String: String]?

    public init(service: String = PhoneSecretStore.defaultService, accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
        self.ephemeralStorage = nil
    }

    /// Creates an in-memory store for unit tests so tests never touch the developer's login Keychain.
    public static func inMemoryForTesting() -> PhoneSecretStore {
        let store = PhoneSecretStore(service: "ai.xdive.phone-control.testing")
        store.ephemeralStorage = [:]
        return store
    }

    public func get(_ key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let ephemeralStorage {
            return ephemeralStorage[key]
        }
        var query = baseQuery(account: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    public func set(_ value: String, for key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if ephemeralStorage != nil {
            ephemeralStorage?[key] = value
            return true
        }
        let encoded = Data(value.utf8)
        var query = baseQuery(account: key)
        SecItemDelete(query as CFDictionary)
        query[kSecValueData as String] = encoded
        #if os(iOS) || os(watchOS)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    public func remove(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if ephemeralStorage != nil {
            return ephemeralStorage?.removeValue(forKey: key) != nil
        }
        let status = SecItemDelete(baseQuery(account: key) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    // MARK: - Typed RunnerCredentials helpers

    public func loadRunnerCredentials(for key: String = PhoneSecretStore.runnerCredentialsKey) -> RunnerCredentials? {
        guard let json = get(key), let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RunnerCredentials.self, from: data)
    }

    @discardableResult
    public func saveRunnerCredentials(
        _ credentials: RunnerCredentials,
        for key: String = PhoneSecretStore.runnerCredentialsKey
    ) -> Bool {
        guard let data = try? JSONEncoder().encode(credentials),
              let json = String(data: data, encoding: .utf8) else {
            return false
        }
        return set(json, for: key)
    }

    @discardableResult
    public func removeRunnerCredentials(for key: String = PhoneSecretStore.runnerCredentialsKey) -> Bool {
        remove(key)
    }

    private func baseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }
}
