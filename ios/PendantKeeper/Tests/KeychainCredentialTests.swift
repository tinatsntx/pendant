// The app's real Keychain store, in the data-protection keychain the app uses, on the Simulator.
// PendantModels is linked only by the Xcode test target, so the SwiftPM build of these tests skips it.
#if canImport(PendantModels) && canImport(Security) && os(iOS)
import Foundation
import PendantModels
@testable import PendantKeeper
import XCTest

final class KeychainCredentialTests: XCTestCase {
    private let syntheticKey = "sk-synthetic-TEST-0000-not-a-real-key"

    func testDataProtectionKeychainRoundTrip() throws {
        let dataProtection = [kSecUseDataProtectionKeychain as String: KeychainCredentialStore.KeychainValue(kCFBooleanTrue)]
        let store = KeychainCredentialStore(service: "com.tinatsntx.pendantkeeper.tests.\(UUID().uuidString)",
                                            addAttributes: dataProtection, searchAttributes: dataProtection)
        let provider = "anthropic"
        defer { try? store.remove(provider: provider) }
        let key = try XCTUnwrap(APIKey(syntheticKey))
        let home = try XCTUnwrap(KeyOrigin("https://api.example.invalid"))
        let other = try XCTUnwrap(KeyOrigin("https://api.example.invalid:8443"))

        XCTAssertEqual(try store.status(provider: provider, origin: home), KeyStatus.none)
        try store.save(key, provider: provider, origin: home, accessibility: .whenUnlockedThisDeviceOnly)
        XCTAssertEqual(try store.key(provider: provider, origin: home), key)
        XCTAssertEqual(try store.status(provider: provider, origin: home), .saved(accessibility: .whenUnlockedThisDeviceOnly))

        // Bound to its origin: another port gets nothing.
        XCTAssertNil(try store.key(provider: provider, origin: other))
        XCTAssertEqual(try store.status(provider: provider, origin: other), .savedForOtherOrigin)

        // Background use changes the class in place, and the key is kept.
        try store.changeAccessibility(provider: provider, origin: home, to: .afterFirstUnlockThisDeviceOnly)
        XCTAssertEqual(try store.status(provider: provider, origin: home), .saved(accessibility: .afterFirstUnlockThisDeviceOnly))
        XCTAssertEqual(try store.key(provider: provider, origin: home), key)

        // Replacing the key updates the item in place, keeping its class.
        let second = try XCTUnwrap(APIKey("sk-synthetic-TEST-0001"))
        try store.save(second, provider: provider, origin: home, accessibility: .afterFirstUnlockThisDeviceOnly)
        XCTAssertEqual(try store.key(provider: provider, origin: home), second)
        XCTAssertEqual(try store.status(provider: provider, origin: home), .saved(accessibility: .afterFirstUnlockThisDeviceOnly))
        try store.changeAccessibility(provider: provider, origin: home, to: .whenUnlockedThisDeviceOnly)
        XCTAssertEqual(try store.status(provider: provider, origin: home), .saved(accessibility: .whenUnlockedThisDeviceOnly))

        try store.remove(provider: provider)
        XCTAssertNil(try store.key(provider: provider, origin: home))
        XCTAssertEqual(try store.status(provider: provider, origin: home), KeyStatus.none)
    }

    /// PR 18 round 3: every stored item is listed by its attributes, and narrowing reaches keys of
    /// removed providers and keys saved for an origin the provider no longer uses.
    func testReconcilingNarrowsEveryStoredKey() throws {
        let dataProtection = [kSecUseDataProtectionKeychain as String: KeychainCredentialStore.KeychainValue(kCFBooleanTrue)]
        let store = KeychainCredentialStore(service: "com.tinatsntx.pendantkeeper.tests.\(UUID().uuidString)",
                                            addAttributes: dataProtection, searchAttributes: dataProtection)
        defer { for provider in ["anthropic", "removed", "moved"] { try? store.remove(provider: provider) } }
        let key = try XCTUnwrap(APIKey(syntheticKey))
        XCTAssertEqual(try store.storedKeys(), [:])
        try store.save(key, provider: "anthropic", origin: try XCTUnwrap(KeyOrigin("https://api.example.invalid")), accessibility: .whenUnlockedThisDeviceOnly)
        try store.save(key, provider: "removed", origin: try XCTUnwrap(KeyOrigin("https://gone.example.invalid")), accessibility: .afterFirstUnlockThisDeviceOnly)
        try store.save(key, provider: "moved", origin: try XCTUnwrap(KeyOrigin("https://old.example.invalid")), accessibility: .afterFirstUnlockThisDeviceOnly)
        XCTAssertEqual(try store.storedKeys(), ["anthropic": .whenUnlockedThisDeviceOnly, "removed": .afterFirstUnlockThisDeviceOnly,
                                                "moved": .afterFirstUnlockThisDeviceOnly])
        let config = """
            { "schema": 1, "providers": [
              { "id": "apple", "kind": "apple-foundation-models", "name": "Apple", "models": [{ "id": "system", "context": 4096 }] },
              { "id": "anthropic", "kind": "anthropic-messages", "name": "Cloud", "baseURL": "https://api.example.invalid", "auth": "x-api-key",
                "models": [{ "id": "big", "context": 200000, "price": { "in": 2, "out": 10 } }] },
              { "id": "moved", "kind": "openai-chat-completions", "name": "Moved", "baseURL": "https://new.example.invalid/v1",
                "auth": "bearer", "models": [{ "id": "m", "context": 100000, "price": { "in": 1, "out": 1 } }] } ],
              "routes": { "ask": ["anthropic/big", "moved/m", "apple/system"] } }
            """
        let catalog = try ModelCatalog.resolve(defaults: Data(config.utf8), user: nil)
        let background: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowCloud: true, allowOffDeviceInBackground: true)]
        try store.reconcileAccessibility(catalog: catalog, policies: background)
        XCTAssertEqual(try store.storedKeys(), ["anthropic": .afterFirstUnlockThisDeviceOnly, "removed": .whenUnlockedThisDeviceOnly,
                                                "moved": .whenUnlockedThisDeviceOnly])
        // On device first: the router never reaches the cloud, so its key is narrowed again.
        let onDeviceFirst = try ModelCatalog.resolve(defaults: Data(config.utf8),
                                                     user: Data(#"{ "schema": 1, "routes": { "ask": ["apple/system", "anthropic/big"] } }"#.utf8))
        try store.reconcileAccessibility(catalog: onDeviceFirst, policies: background)
        XCTAssertEqual(try store.storedKeys(), ["anthropic": .whenUnlockedThisDeviceOnly, "removed": .whenUnlockedThisDeviceOnly,
                                                "moved": .whenUnlockedThisDeviceOnly])
        XCTAssertEqual(try store.key(provider: "anthropic", origin: try XCTUnwrap(KeyOrigin("https://api.example.invalid"))), key)
    }

    func testKeysAreNeverSynchronized() throws {
        let service = "com.tinatsntx.pendantkeeper.tests.\(UUID().uuidString)"
        let dataProtection = [kSecUseDataProtectionKeychain as String: KeychainCredentialStore.KeychainValue(kCFBooleanTrue)]
        let store = KeychainCredentialStore(service: service, addAttributes: dataProtection, searchAttributes: dataProtection)
        defer { try? store.remove(provider: "openai") }
        let home = try XCTUnwrap(KeyOrigin("https://api.example.invalid"))
        try store.save(try XCTUnwrap(APIKey(syntheticKey)), provider: "openai", origin: home, accessibility: .whenUnlockedThisDeviceOnly)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "openai",
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
        let items = try XCTUnwrap(result as? [[String: Any]])
        XCTAssertEqual(items.count, 1)
        XCTAssertNotEqual(items.first?[kSecAttrSynchronizable as String] as? Bool, true)
        XCTAssertEqual(items.first?[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }
}

/// The app's outbound gate follows Assistant Library's settings revision, so a request whose policy
/// snapshot a settings change overtook is refused at its last step (PR 20 round 3, finding 2).
final class AIServicesGateRevisionTests: XCTestCase {
    func testTheGateRevisionChangesWithTheSwitches() throws {
        let support = FileManager.default.temporaryDirectory.appending(path: "gate-revision-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let services = AIServices(privacy: KeeperPrivacy(library: AssistantLibrary(support: support)), credentials: InMemoryCredentialStore())
        let before = services.gate.revision()
        try services.library.savePolicies([.ask: FeaturePolicy(allowCloud: true)])
        XCTAssertNotEqual(services.gate.revision(), before)
    }
}
#endif
