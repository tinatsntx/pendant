import Foundation
#if canImport(Darwin) && canImport(Security)
import Security
#endif

protocol ReceiptKeyStore {
    func loadKey() throws -> Data?
}

#if canImport(Darwin) && canImport(Security)
/// The later trial runner provisions this item after owner approval.
struct KeychainReceiptKeyStore: ReceiptKeyStore {
    private var item: [String: Any] {
        var attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "PendantCore.AckTrial",
            kSecAttrAccount as String: "pc-receipt-key",
            kSecAttrSynchronizable as String: false,
        ]
        #if os(macOS)
        attributes[kSecUseDataProtectionKeychain as String] = true
        #endif
        return attributes
    }

    func loadKey() throws -> Data? {
        var query = item
        query[kSecReturnAttributes as String] = true
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let attributes = result as? [String: Any],
              let accessibility = attributes[kSecAttrAccessible as String] as? String,
              accessibility == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String,
              let key = attributes[kSecValueData as String] as? Data, key.count == 32 else {
            throw AckPlanner.Refusal.receiptUnavailable
        }
        return key
    }

    func provision(_ key: Data) throws {
        guard key.count == 32 else { throw AckPlanner.Refusal.receiptUnavailable }
        var attributes = item
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        attributes[kSecValueData as String] = key
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else {
            throw AckPlanner.Refusal.receiptUnavailable
        }
    }
}
#endif
