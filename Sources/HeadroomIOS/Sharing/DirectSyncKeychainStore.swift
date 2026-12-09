import Foundation
import Security

/// iOS Keychain storage for the Direct Sync bearer token (KTD5, P2-4).
///
/// Uses `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so tokens never leave this device
/// via iCloud Keychain or unencrypted backups. Also wipes orphaned Keychain items if the app
/// was deleted and reinstalled without App Group pairing metadata (P2-4).
final class DirectSyncKeychainStore: Sendable {
    static let shared = DirectSyncKeychainStore()

    private let service: String
    private let account: String

    init(
        service: String = "com.kylezantos.headroom.directsync",
        account: String = "bearerToken.v1"
    ) {
        self.service = service
        self.account = account
    }

    func loadToken() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    func saveToken(_ token: String) -> Bool {
        guard let data = token.data(using: .utf8) else { return false }
        deleteToken()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    func deleteToken() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// P2-4: Keychain items survive app uninstall; if App Group pairing metadata is absent on
    /// launch, remove any leftover token cleanly.
    func wipeIfOrphaned(hasPairedProfile: Bool) {
        if !hasPairedProfile {
            deleteToken()
        }
    }
}
