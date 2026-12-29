import Foundation
import Security

/// Secrets belong to this installation. They are never synced to iCloud or sent to Telegram.
public enum AvaDeviceSecrets {
    public struct KeychainError: Error {
        public let status: OSStatus
    }

    private static func query(_ name: String) -> [String: Any] {
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "AvaGram") + ".private",
            kSecAttrAccount as String: name,
            kSecAttrSynchronizable as String: false
        ]
    }

    public static func read(_ name: String) throws -> Data? {
        var request = query(name)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let bytes = item as? Data else {
            throw KeychainError(status: status)
        }
        return bytes
    }

    public static func write(_ data: Data, name: String, afterUnlock: Bool = false) throws {
        var request = query(name)
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: afterUnlock ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        request.merge(values) { _, value in value }
        var status = SecItemAdd(request as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query(name) as CFDictionary, values as CFDictionary)
        }
        guard status == errSecSuccess else {
            throw KeychainError(status: status)
        }
    }

    public static func delete(_ name: String) throws {
        let status = SecItemDelete(query(name) as CFDictionary)
        if status != errSecItemNotFound && status != errSecSuccess {
            throw KeychainError(status: status)
        }
    }
}
