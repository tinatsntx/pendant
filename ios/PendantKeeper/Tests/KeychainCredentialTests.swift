// The app's real Keychain store, in the data-protection keychain the app uses, on the Simulator.
// PendantModels is linked only by the Xcode test target, so the SwiftPM build of these tests skips it.
#if canImport(PendantModels) && canImport(Security) && os(iOS)
import Foundation
import PendantModels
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
#endif
