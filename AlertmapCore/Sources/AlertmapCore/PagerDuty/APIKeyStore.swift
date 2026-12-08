import Foundation
import Security

/// An API key in the login keychain. Never written to the scopes file or to defaults.
public struct APIKeyStore: Sendable {
    public static let pagerDuty = APIKeyStore(service: "Alertmap PagerDuty API key")

    let service: String

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
    }

    public func load() -> String? {
        var request = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// An empty key removes the stored one. False when the keychain refused.
    @discardableResult
    public func save(_ key: String) -> Bool {
        let removed = SecItemDelete(query as CFDictionary)
        guard !key.isEmpty else { return removed == errSecSuccess || removed == errSecItemNotFound }
        var item = query
        item[kSecValueData as String] = Data(key.utf8)
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
