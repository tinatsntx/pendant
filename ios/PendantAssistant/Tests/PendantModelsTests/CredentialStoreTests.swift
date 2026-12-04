import Foundation
import Testing
@testable import PendantModels
#if canImport(Security)
import Security
#endif

private let syntheticKey = "sk-synthetic-TEST-0000-not-a-real-key"

private func origin(_ text: String) throws -> KeyOrigin { try #require(KeyOrigin(text)) }

/// Round trip, origin binding and removal, for any store.
/// File keychains (the macOS test keychain) do not keep the accessibility class; the data-protection
/// keychain the app uses does, and the Keeper simulator tests check it there.
func exercise(_ store: some CredentialStore, provider: String, keepsAccessibility: Bool = true) throws {
    let key = try #require(APIKey(syntheticKey))
    let home = try origin("https://api.example.invalid")
    #expect(try store.status(provider: provider, origin: home) == KeyStatus.none)
    try store.save(key, provider: provider, origin: try origin("https://API.Example.invalid:443/"), accessibility: .whenUnlockedThisDeviceOnly)
    #expect(try store.key(provider: provider, origin: home) == key)
    #expect(try store.status(provider: provider, origin: home) == .saved(accessibility: .whenUnlockedThisDeviceOnly))
    // Bound to its origin: a config edit that points at another host, port or scheme gets nothing.
    for other in ["https://other.example.invalid", "https://api.example.invalid:8443", "http://api.example.invalid",
                  "http://api.example.invalid:443"] {
        #expect(try store.key(provider: provider, origin: origin(other)) == nil, "\(other)")
        #expect(try store.status(provider: provider, origin: origin(other)) == .savedForOtherOrigin, "\(other)")
    }
    // Background cloud makes it readable after first unlock, for its own origin only.
    try store.changeAccessibility(provider: provider, origin: try origin("https://api.example.invalid:8443"), to: .afterFirstUnlockThisDeviceOnly)
    #expect(try store.status(provider: provider, origin: home) == .saved(accessibility: .whenUnlockedThisDeviceOnly))
    try store.changeAccessibility(provider: provider, origin: home, to: .afterFirstUnlockThisDeviceOnly)
    if keepsAccessibility {
        #expect(try store.status(provider: provider, origin: home) == .saved(accessibility: .afterFirstUnlockThisDeviceOnly))
    }
    #expect(try store.key(provider: provider, origin: home) == key)
    // Listing names every stored key, and narrowing needs no origin.
    #expect(try store.storedKeys().keys.contains(provider))
    try store.restrictToUnlocked(provider: provider)
    #expect(try store.status(provider: provider, origin: home) == .saved(accessibility: .whenUnlockedThisDeviceOnly))
    try store.restrictToUnlocked(provider: "\(provider)-never-saved")
    // Saving again replaces, and removal removes.
    let second = try #require(APIKey("sk-synthetic-TEST-0001"))
    try store.save(second, provider: provider, origin: home, accessibility: .whenUnlockedThisDeviceOnly)
    #expect(try store.key(provider: provider, origin: home) == second)
    try store.remove(provider: provider)
    #expect(try store.key(provider: provider, origin: home) == nil)
    #expect(try !store.storedKeys().keys.contains(provider))
    try store.remove(provider: provider)
}

@Suite struct CredentialStoreTests {
    @Test func inMemoryRoundTrip() throws {
        try exercise(InMemoryCredentialStore(), provider: "anthropic")
    }

    @Test func keysAreValidatedAndRedacted() throws {
        #expect(APIKey("") == nil)
        #expect(APIKey("has space") == nil)
        #expect(APIKey("line\nbreak") == nil)
        #expect(APIKey("ключ") == nil)
        #expect(APIKey(String(repeating: "a", count: 513)) == nil)
        let key = try #require(APIKey("  \(syntheticKey)\n"))
        #expect(key.secret == syntheticKey)
        #expect("\(key)" == "APIKey(redacted)")
        #expect(!String(reflecting: key).contains("synthetic"))
    }

    @Test func savedCredentialsFollowTheOrigin() throws {
        let catalog = try ModelCatalog.resolve(defaults: Data(tieredConfig.utf8), user: nil)
        let store = InMemoryCredentialStore()
        let cloud = try #require(catalog.provider("cloud"))
        let saved = try #require(cloud.keyOrigin)
        try store.save(try #require(APIKey(syntheticKey)), provider: "cloud", origin: saved, accessibility: .whenUnlockedThisDeviceOnly)
        #expect(store.providersWithKeys(catalog.providers) == ["cloud"])
        // Another host, another port, or plain http: the key no longer counts as saved.
        for address in ["https://elsewhere.example.invalid", "https://api.example.invalid:8443", "http://api.example.invalid"] {
            var moved = cloud
            moved.baseURL = URL(string: address)
            #expect(store.providersWithKeys([moved]).isEmpty, "\(address)")
        }
        // The same origin written another way still counts.
        var same = cloud
        same.baseURL = URL(string: "https://API.example.invalid:443/v1")
        #expect(store.providersWithKeys([same]) == ["cloud"])
    }

    /// Finding 1: the key is bound to scheme, host and port, normalized.
    @Test func originsNormalizeAndDiffer() throws {
        // Default port, explicit or implied, is the same origin.
        #expect(try origin("https://api.example.invalid") == origin("https://api.example.invalid:443"))
        #expect(try origin("http://api.example.invalid") == origin("http://api.example.invalid:80"))
        #expect(try origin("https://api.example.invalid") == origin("https://API.EXAMPLE.invalid/"))
        // A trailing dot is another destination (PR 18 round 3, finding 4).
        #expect(try origin("https://api.example.invalid.") != origin("https://API.EXAMPLE.invalid/"))
        #expect(try origin("https://api.example.invalid.") == origin("https://API.EXAMPLE.invalid./"))
        // A port change or a scheme change is another origin.
        #expect(try origin("https://api.example.invalid") != origin("https://api.example.invalid:8443"))
        #expect(try origin("https://api.example.invalid") != origin("http://api.example.invalid"))
        #expect(try origin("https://api.example.invalid:443") != origin("http://api.example.invalid:443"))
        // An IDN host and its punycode are the same origin, however the URL spelled it.
        let punycode = try origin("https://xn--bcher-kva.example")
        #expect(punycode.host == "xn--bcher-kva.example")
        #expect(try origin("https://bücher.example") == punycode)
        #expect(try origin("https://BÜCHER.example:443") == punycode)
        #expect(KeyOrigin(url: try #require(URL(string: "https://b%C3%BCcher.example/v1"))) == punycode)
        #expect(KeyOrigin.normalize(host: "bücher.example") == "xn--bcher-kva.example")
        #expect(KeyOrigin.normalize(host: "BU\u{0308}CHER.example") == "xn--bcher-kva.example")   // decomposed ü
        // RFC 3492 sample strings.
        #expect(Punycode.encode("münchen") == "mnchen-3ya")
        #expect(Punycode.encode("bücher") == "bcher-kva")
        #expect(Punycode.encode("例え") == "r8jz45g")
        #expect(KeyOrigin.normalize(host: "例え.テスト") == "xn--r8jz45g.xn--zckzah")
        // IPv6 literals keep their brackets in text and round-trip.
        let v6 = try origin("http://[::1]:11434")
        #expect(v6.description == "http://[::1]:11434")
        #expect(KeyOrigin(v6.description) == v6)
        #expect(try origin("https://api.example.invalid").description == "https://api.example.invalid:443")
        // A bare host, as an earlier build saved, is no origin, so its key is never sent.
        #expect(KeyOrigin("api.example.invalid") == nil)
        #expect(KeyOrigin("ftp://api.example.invalid") == nil)
    }

    /// Finding 1: a key saved for an https origin is not sent after a change of port or scheme.
    @Test func portAndSchemeChangesNeedTheKeyAgain() throws {
        let store = InMemoryCredentialStore()
        let key = try #require(APIKey(syntheticKey))
        try store.save(key, provider: "p", origin: try origin("https://api.example.invalid"), accessibility: .whenUnlockedThisDeviceOnly)
        #expect(try store.key(provider: "p", origin: origin("https://api.example.invalid:8443")) == nil)
        #expect(try store.key(provider: "p", origin: origin("http://api.example.invalid")) == nil)
        #expect(try store.key(provider: "p", origin: origin("https://api.example.invalid:443")) == key)
    }

    #if canImport(Security)
    /// Finding 7: replacing a key or changing its class updates the item in place. A Keychain that
    /// refuses the update leaves the original key readable; nothing is deleted first.
    @Test func aFailedKeychainUpdateKeepsTheOriginalKey() throws {
        let fake = FakeKeychain()
        let store = KeychainCredentialStore(service: "com.tinatsntx.pendantkeeper.tests.fake", operations: fake.operations)
        let home = try origin("https://api.example.invalid")
        let first = try #require(APIKey(syntheticKey))
        try store.save(first, provider: "p", origin: home, accessibility: .whenUnlockedThisDeviceOnly)
        #expect(try store.key(provider: "p", origin: home) == first)

        fake.failUpdates = true
        #expect(throws: CredentialStoreError.self) {
            try store.save(try #require(APIKey("sk-synthetic-TEST-0002")), provider: "p", origin: home, accessibility: .whenUnlockedThisDeviceOnly)
        }
        #expect(throws: CredentialStoreError.self) {
            try store.changeAccessibility(provider: "p", origin: home, to: .afterFirstUnlockThisDeviceOnly)
        }
        #expect(try store.key(provider: "p", origin: home) == first)
        #expect(try store.status(provider: "p", origin: home) == .saved(accessibility: .whenUnlockedThisDeviceOnly))

        fake.failUpdates = false
        try store.changeAccessibility(provider: "p", origin: home, to: .afterFirstUnlockThisDeviceOnly)
        #expect(try store.status(provider: "p", origin: home) == .saved(accessibility: .afterFirstUnlockThisDeviceOnly))
        let second = try #require(APIKey("sk-synthetic-TEST-0003"))
        try store.save(second, provider: "p", origin: home, accessibility: .afterFirstUnlockThisDeviceOnly)
        #expect(try store.key(provider: "p", origin: home) == second)
        #expect(!fake.calls.contains("delete"))
        #expect(fake.calls.filter { $0 == "add" }.count == 1)
    }
    #endif

    #if os(macOS)
    /// A real Keychain round trip in a temporary file keychain, so the login keychain is never touched.
    @Test func keychainRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "keeper-keychain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "test.keychain-db").path
        var keychain: SecKeychain?
        let password = "synthetic"
        let status = SecKeychainCreate(path, UInt32(password.utf8.count), password, false, nil, &keychain)
        try #require(status == errSecSuccess, "SecKeychainCreate returned \(status)")
        let created = try #require(keychain)
        defer { SecKeychainDelete(created) }
        let store = KeychainCredentialStore(service: "com.tinatsntx.pendantkeeper.tests.\(UUID().uuidString)",
                                            addAttributes: [kSecUseKeychain as String: .init(created)],
                                            searchAttributes: [kSecMatchSearchList as String: .init([created] as CFArray)])
        try exercise(store, provider: "anthropic", keepsAccessibility: false)
    }
    #endif
}

#if canImport(Security)
/// A Keychain in memory: one item per account, holding the key, its origin and its class.
final class FakeKeychain: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: [String: Any]] = [:]
    private var _calls: [String] = []
    private var _failUpdates = false
    private var _refuseValueReads = false
    private var _refuseAllReads = false
    private var _valueReads = 0

    var calls: [String] { lock.lock(); defer { lock.unlock() }; return _calls }
    var failUpdates: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _failUpdates }
        set { lock.lock(); _failUpdates = newValue; lock.unlock() }
    }
    /// As on a locked phone: reading an unlocked-only key's value is refused, its attributes are not.
    var refuseValueReads: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _refuseValueReads }
        set { lock.lock(); _refuseValueReads = newValue; lock.unlock() }
    }
    /// Every single-item read is refused.
    var refuseAllReads: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _refuseAllReads }
        set { lock.lock(); _refuseAllReads = newValue; lock.unlock() }
    }
    /// Single-item reads that asked for the key's value.
    var valueReads: Int { lock.lock(); defer { lock.unlock() }; return _valueReads }
    /// The origin label the item for `account` holds, as text.
    func generic(of account: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return (items[account]?[kSecAttrGeneric as String] as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static let kept = [kSecValueData as String, kSecAttrGeneric as String, kSecAttrAccessible as String]

    private func account(_ query: CFDictionary) -> String {
        ((query as NSDictionary) as? [String: Any])?[kSecAttrAccount as String] as? String ?? ""
    }

    private func attributes(_ dictionary: CFDictionary) -> [String: Any] {
        ((dictionary as NSDictionary) as? [String: Any] ?? [:]).filter { Self.kept.contains($0.key) }
    }

    var operations: KeychainOperations {
        KeychainOperations(
            add: { [self] item in
                lock.lock(); defer { lock.unlock() }
                _calls.append("add")
                let name = account(item)
                guard items[name] == nil else { return errSecDuplicateItem }
                items[name] = attributes(item)
                return errSecSuccess
            },
            update: { [self] query, changes in
                lock.lock(); defer { lock.unlock() }
                _calls.append("update")
                let name = account(query)
                guard items[name] != nil else { return errSecItemNotFound }
                guard !_failUpdates else { return errSecIO }
                items[name]?.merge(attributes(changes)) { $1 }
                return errSecSuccess
            },
            delete: { [self] query in
                lock.lock(); defer { lock.unlock() }
                _calls.append("delete")
                return items.removeValue(forKey: account(query)) == nil ? errSecItemNotFound : errSecSuccess
            },
            copyMatching: { [self] query, result in
                lock.lock(); defer { lock.unlock() }
                let dictionary = (query as NSDictionary) as? [String: Any] ?? [:]
                if (dictionary[kSecMatchLimit as String] as? String) == (kSecMatchLimitAll as String) {
                    // A listing returns attributes only, never the key.
                    _calls.append("list")
                    guard !items.isEmpty else { return errSecItemNotFound }
                    result.pointee = items.map { name, item -> NSDictionary in
                        var attributes = item.filter { $0.key != kSecValueData as String }
                        attributes[kSecAttrAccount as String] = name
                        return attributes as NSDictionary
                    } as NSArray
                    return errSecSuccess
                }
                _calls.append("copy")
                guard let item = items[account(query)] else { return errSecItemNotFound }
                guard !_refuseAllReads else { return errSecInteractionNotAllowed }
                let wantsValue = (dictionary[kSecReturnData as String] as? Bool) == true
                if wantsValue {
                    _valueReads += 1
                    if _refuseValueReads,
                       (item[kSecAttrAccessible as String] as? String) == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String) {
                        return errSecInteractionNotAllowed
                    }
                    result.pointee = item as NSDictionary
                } else {
                    result.pointee = item.filter { $0.key != kSecValueData as String } as NSDictionary
                }
                return errSecSuccess
            })
    }
}
#endif
