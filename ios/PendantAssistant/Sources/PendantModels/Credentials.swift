import Foundation
#if canImport(Security)
import Security
#endif

/// An API key. Its description never shows the key, so printing or interpolating one by mistake
/// reveals nothing (§4.4, §4.5).
public struct APIKey: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    /// The key itself, for the transport's auth header only.
    public let secret: String

    /// Nil for an empty key, or one that is too long or has spaces, line breaks or non-ASCII
    /// characters, which could not go in a header anyway.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 512,
              trimmed.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7f }) else { return nil }
        secret = trimmed
    }

    public var description: String { "APIKey(redacted)" }
    public var debugDescription: String { description }
}

/// When a key can be read. Keys are readable only while the phone is unlocked, unless the owner
/// turned on background cloud use for a feature, which needs the key after the first unlock (§4.4).
public enum KeyAccessibility: String, Sendable, Codable, Equatable {
    case whenUnlockedThisDeviceOnly
    case afterFirstUnlockThisDeviceOnly
}

/// What the store knows about a provider's key, without the key.
public enum KeyStatus: Sendable, Equatable {
    case none
    case saved(accessibility: KeyAccessibility)
    /// A key was saved for another host. It is never sent, and must be entered again (§4.4).
    case savedForOtherHost
}

public struct CredentialStoreError: Error, Sendable, Equatable, CustomStringConvertible {
    /// A Keychain status code or a short static reason. Never the key.
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// Where API keys live: the iPhone Keychain in the app, memory in tests and on Linux.
///
/// A key is bound to the host it was entered for. Reading it for any other host returns nothing,
/// so a config edit that points a provider elsewhere cannot send the key there (§4.4). Keys never
/// appear in config files, UserDefaults, logs, exports or the activity log.
public protocol CredentialStore: Sendable {
    func save(_ key: APIKey, provider: String, host: String, accessibility: KeyAccessibility) throws
    /// The key, only when it was saved for exactly this host.
    func key(provider: String, host: String) throws -> APIKey?
    func status(provider: String, host: String) throws -> KeyStatus
    func remove(provider: String) throws
}

extension CredentialStore {
    /// Providers whose key matches their configured host, for `RoutingState.savedCredentials`.
    public func providersWithKeys(_ providers: [ProviderSpec]) -> Set<String> {
        Set(providers.compactMap { spec in
            guard spec.requiresCredential, let host = spec.host,
                  case .saved = (try? status(provider: spec.id, host: host)) ?? .none else { return nil }
            return spec.id
        })
    }

    /// Re-saves a provider's key with new accessibility, keeping its host. Used when the owner turns
    /// background cloud use on or off.
    public func changeAccessibility(provider: String, host: String, to accessibility: KeyAccessibility) throws {
        guard let key = try key(provider: provider, host: host) else { return }
        try save(key, provider: provider, host: host, accessibility: accessibility)
    }
}

/// Keys in memory, for tests and Linux.
public final class InMemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private struct Entry { var key: APIKey; var host: String; var accessibility: KeyAccessibility }
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    public init() {}

    public func save(_ key: APIKey, provider: String, host: String, accessibility: KeyAccessibility) throws {
        locked { entries[provider] = Entry(key: key, host: host.lowercased(), accessibility: accessibility) }
    }

    public func key(provider: String, host: String) throws -> APIKey? {
        locked { entries[provider].flatMap { $0.host == host.lowercased() ? $0.key : nil } }
    }

    public func status(provider: String, host: String) throws -> KeyStatus {
        locked {
            guard let entry = entries[provider] else { return .none }
            return entry.host == host.lowercased() ? .saved(accessibility: entry.accessibility) : .savedForOtherHost
        }
    }

    public func remove(provider: String) throws { locked { entries[provider] = nil } }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

#if canImport(Security)
/// Keys as Keychain generic passwords: one item per provider, never synchronized, readable only on
/// this device. The item's generic attribute holds the host the key was entered for (§4.4).
public struct KeychainCredentialStore: CredentialStore {
    public static let defaultService = "com.tinatsntx.pendantkeeper.ai-keys"

    public let service: String
    /// Extra attributes for adding an item, and for finding, reading and deleting one. The app passes
    /// `kSecUseDataProtectionKeychain` to both; macOS tests pass a temporary file keychain
    /// (`kSecUseKeychain` to add, `kSecMatchSearchList` to find) so they never touch the login keychain.
    private let addAttributes: [String: KeychainValue]
    private let searchAttributes: [String: KeychainValue]

    /// A Sendable wrapper for the few Keychain values a query needs.
    public struct KeychainValue: @unchecked Sendable {
        public let value: AnyObject
        public init(_ value: AnyObject) { self.value = value }
    }

    public init(service: String = KeychainCredentialStore.defaultService, addAttributes: [String: KeychainValue] = [:],
                searchAttributes: [String: KeychainValue] = [:]) {
        self.service = service
        self.addAttributes = addAttributes
        self.searchAttributes = searchAttributes
    }

    /// The app's store: the data-protection keychain.
    public static func app() -> KeychainCredentialStore {
        let dataProtection = [kSecUseDataProtectionKeychain as String: KeychainValue(kCFBooleanTrue)]
        return KeychainCredentialStore(addAttributes: dataProtection, searchAttributes: dataProtection)
    }

    private func baseQuery(provider: String, adding: Bool = false) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        for (name, value) in adding ? addAttributes : searchAttributes { query[name] = value.value }
        return query
    }

    public func save(_ key: APIKey, provider: String, host: String, accessibility: KeyAccessibility) throws {
        try remove(provider: provider)
        var item = baseQuery(provider: provider, adding: true)
        item[kSecValueData as String] = Data(key.secret.utf8)
        item[kSecAttrGeneric as String] = Data(host.lowercased().utf8)
        item[kSecAttrAccessible as String] = accessibility == .afterFirstUnlockThisDeviceOnly
            ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecAttrLabel as String] = "Pendant Keeper AI key"
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            AILog.notice(.keys, "key not saved", .status(Int(status)))
            throw CredentialStoreError("The Keychain refused the key (status \(status)).")
        }
    }

    public func key(provider: String, host: String) throws -> APIKey? {
        guard let (data, storedHost, _) = try read(provider: provider), storedHost == host.lowercased() else { return nil }
        return String(data: data, encoding: .utf8).flatMap(APIKey.init)
    }

    public func status(provider: String, host: String) throws -> KeyStatus {
        guard let (_, storedHost, accessibility) = try read(provider: provider) else { return .none }
        return storedHost == host.lowercased() ? .saved(accessibility: accessibility) : .savedForOtherHost
    }

    public func remove(provider: String) throws {
        let status = SecItemDelete(baseQuery(provider: provider) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            AILog.notice(.keys, "key not removed", .status(Int(status)))
            throw CredentialStoreError("The Keychain could not remove the key (status \(status)).")
        }
    }

    private func read(provider: String) throws -> (Data, String, KeyAccessibility)? {
        var query = baseQuery(provider: provider)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecReturnAttributes as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let attributes = result as? [String: Any],
              let data = attributes[kSecValueData as String] as? Data else {
            AILog.notice(.keys, "key not read", .status(Int(status)))
            throw CredentialStoreError("The Keychain could not read the key (status \(status)).")
        }
        let host = (attributes[kSecAttrGeneric as String] as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let accessible = attributes[kSecAttrAccessible as String] as? String
        let accessibility: KeyAccessibility = accessible == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
            ? .afterFirstUnlockThisDeviceOnly : .whenUnlockedThisDeviceOnly
        return (data, host, accessibility)
    }
}
#endif
