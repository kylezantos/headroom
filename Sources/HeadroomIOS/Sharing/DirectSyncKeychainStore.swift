import Foundation
import Security

/// The bearer token's storage, behind a protocol so `PhoneDirectSyncManager` can run against a
/// fake. What to do with each lookup result is Core's `DirectSyncPairingRestore`.
protocol DirectSyncTokenStoring: Sendable {
    func loadToken() -> DirectSyncTokenLookup
    @discardableResult func saveToken(_ token: String) -> Bool
    @discardableResult func deleteToken() -> Bool
}

/// iOS Keychain storage for the Direct Sync bearer token (KTD5, P2-4).
///
/// Uses `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so tokens never leave this device
/// via iCloud Keychain or unencrypted backups.
final class DirectSyncKeychainStore: DirectSyncTokenStoring {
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

    /// Only `errSecItemNotFound` means there is no token. Any other failure, such as
    /// `errSecInteractionNotAllowed` before the first unlock after a restart, is temporary and
    /// must never unpair the phone.
    func loadToken() -> DirectSyncTokenLookup {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            // Bytes that are not a UTF-8 token never will be: treat them as no token.
            guard let data = result as? Data, let token = String(data: data, encoding: .utf8) else {
                return .notFound
            }
            return .found(token)
        case errSecItemNotFound:
            return .notFound
        default:
            return .unavailable
        }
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
}
