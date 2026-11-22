import Foundation
import Security

enum RelayKeychain {
    private static let service = "satmux-relay-psk"

    // The matching shared access group is the first group in both targets’ entitlements.
    // Security uses the first group by default for SecItemAdd.
    private static let baseQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service
    ]

    static func add(_ key: Data) throws -> Data {
        var query = baseQuery
        query[kSecAttrAccount as String] = UUID().uuidString
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        query[kSecAttrSynchronizable as String] = false
        query[kSecValueData as String] = key
        query[kSecReturnPersistentRef as String] = true
        var result: CFTypeRef?
        guard SecItemAdd(query as CFDictionary, &result) == errSecSuccess,
              let reference = result as? Data else {
            throw TunnelIssue.credentialUnavailable
        }
        return reference
    }

    static func read(reference: Data) throws -> Data {
        var query = baseQuery
        query[kSecMatchItemList as String] = [reference]
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let key = result as? Data, (1...4096).contains(key.count) else {
            throw TunnelIssue.credentialUnavailable
        }
        return key
    }

    static func delete(reference: Data) throws {
        var query = baseQuery
        query[kSecMatchItemList as String] = [reference]
        try delete(query)
    }

    static func deleteAll() throws {
        try delete(baseQuery())
    }

    private static func delete(_ query: [String: Any]) throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw TunnelIssue.credentialUnavailable
        }
    }
}
