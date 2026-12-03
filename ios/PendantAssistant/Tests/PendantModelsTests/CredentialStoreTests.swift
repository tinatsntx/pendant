import Foundation
import Testing
@testable import PendantModels
#if canImport(Security)
import Security
#endif

private let syntheticKey = "sk-synthetic-TEST-0000-not-a-real-key"

/// Round trip, host binding and removal, for any store.
/// File keychains (the macOS test keychain) do not keep the accessibility class; the data-protection
/// keychain the app uses does, and the Keeper simulator tests check it there.
func exercise(_ store: some CredentialStore, provider: String, keepsAccessibility: Bool = true) throws {
    let key = try #require(APIKey(syntheticKey))
    #expect(try store.status(provider: provider, host: "api.example.invalid") == KeyStatus.none)
    try store.save(key, provider: provider, host: "API.Example.invalid", accessibility: .whenUnlockedThisDeviceOnly)
    #expect(try store.key(provider: provider, host: "api.example.invalid") == key)
    #expect(try store.status(provider: provider, host: "api.example.invalid") == .saved(accessibility: .whenUnlockedThisDeviceOnly))
    // Bound to its host: a config edit that points elsewhere gets nothing.
    #expect(try store.key(provider: provider, host: "other.example.invalid") == nil)
    #expect(try store.status(provider: provider, host: "other.example.invalid") == .savedForOtherHost)
    // Background cloud re-saves it for after first unlock.
    try store.changeAccessibility(provider: provider, host: "api.example.invalid", to: .afterFirstUnlockThisDeviceOnly)
    if keepsAccessibility {
        #expect(try store.status(provider: provider, host: "api.example.invalid") == .saved(accessibility: .afterFirstUnlockThisDeviceOnly))
    }
    #expect(try store.key(provider: provider, host: "api.example.invalid") == key)
    // Saving again replaces, and removal removes.
    let second = try #require(APIKey("sk-synthetic-TEST-0001"))
    try store.save(second, provider: provider, host: "api.example.invalid", accessibility: .whenUnlockedThisDeviceOnly)
    #expect(try store.key(provider: provider, host: "api.example.invalid") == second)
    try store.remove(provider: provider)
    #expect(try store.key(provider: provider, host: "api.example.invalid") == nil)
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

    @Test func savedCredentialsFollowTheHost() throws {
        let catalog = try ModelCatalog.resolve(defaults: Data(tieredConfig.utf8), user: nil)
        let store = InMemoryCredentialStore()
        let cloud = try #require(catalog.provider("cloud"))
        try store.save(try #require(APIKey(syntheticKey)), provider: "cloud", host: "api.example.invalid", accessibility: .whenUnlockedThisDeviceOnly)
        #expect(store.providersWithKeys(catalog.providers) == ["cloud"])
        var moved = cloud
        moved.baseURL = URL(string: "https://elsewhere.example.invalid")
        #expect(store.providersWithKeys([moved]).isEmpty)
    }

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
