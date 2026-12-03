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

        XCTAssertEqual(try store.status(provider: provider, host: "api.example.invalid"), KeyStatus.none)
        try store.save(key, provider: provider, host: "api.example.invalid", accessibility: .whenUnlockedThisDeviceOnly)
        XCTAssertEqual(try store.key(provider: provider, host: "api.example.invalid"), key)
        XCTAssertEqual(try store.status(provider: provider, host: "api.example.invalid"), .saved(accessibility: .whenUnlockedThisDeviceOnly))

        // Bound to its host.
        XCTAssertNil(try store.key(provider: provider, host: "other.example.invalid"))
        XCTAssertEqual(try store.status(provider: provider, host: "other.example.invalid"), .savedForOtherHost)

        // Background use re-saves it for after the first unlock, and the class is kept.
        try store.changeAccessibility(provider: provider, host: "api.example.invalid", to: .afterFirstUnlockThisDeviceOnly)
        XCTAssertEqual(try store.status(provider: provider, host: "api.example.invalid"), .saved(accessibility: .afterFirstUnlockThisDeviceOnly))
        XCTAssertEqual(try store.key(provider: provider, host: "api.example.invalid"), key)

        try store.remove(provider: provider)
        XCTAssertNil(try store.key(provider: provider, host: "api.example.invalid"))
        XCTAssertEqual(try store.status(provider: provider, host: "api.example.invalid"), KeyStatus.none)
    }

    func testKeysAreNeverSynchronized() throws {
        let service = "com.tinatsntx.pendantkeeper.tests.\(UUID().uuidString)"
        let dataProtection = [kSecUseDataProtectionKeychain as String: KeychainCredentialStore.KeychainValue(kCFBooleanTrue)]
        let store = KeychainCredentialStore(service: service, addAttributes: dataProtection, searchAttributes: dataProtection)
        defer { try? store.remove(provider: "openai") }
        try store.save(try XCTUnwrap(APIKey(syntheticKey)), provider: "openai", host: "api.example.invalid", accessibility: .whenUnlockedThisDeviceOnly)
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
