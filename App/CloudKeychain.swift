import Foundation
import CryptoKit
import Security

/// The cloud master key, one per account, as a generic password in the
/// login keychain. Deliberately not synchronizable and not in the data
/// protection keychain: the app is ad-hoc signed and has no keychain
/// access group to use them with.
enum CloudKeychain {
    private static let service = "com.gaurav.imageindex.cloud-key"

    /// nil only when there is no item; any other failure (locked keychain,
    /// access denied) throws, so a caller never mistakes it for "no key".
    static func load(userID: String) throws -> SymmetricKey? {
        var query = itemQuery(userID: userID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw error(status) }
        guard let data = item as? Data, data.count == 32 else { throw error(errSecDecode) }
        return SymmetricKey(data: data)
    }

    static func save(_ key: SymmetricKey, userID: String) throws {
        let data = key.withUnsafeBytes { Data($0) }
        let query = itemQuery(userID: userID)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "ImageIndex cloud encryption key"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw error(status) }
    }

    private static func error(_ status: OSStatus) -> NSError {
        NSError(
            domain: NSOSStatusErrorDomain, code: Int(status),
            userInfo: [NSLocalizedDescriptionKey: SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error \(status)"]
        )
    }

    private static func itemQuery(userID: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: userID,
        ]
    }
}
