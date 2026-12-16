import Foundation
import Security

/// The bearer token's storage, behind a protocol so Direct Sync clients on iOS and macOS can
/// run against a fake in tests. What to do with each lookup result is `DirectSyncPairingRestore`.
public protocol DirectSyncTokenStoring: Sendable {
    func loadToken() -> DirectSyncTokenLookup
    @discardableResult func saveToken(_ token: String) -> Bool
    @discardableResult func deleteToken() -> Bool
}

/// Keychain storage for the Direct Sync bearer token (KTD5, P2-4).
///
/// Uses `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so tokens never leave this device
/// via iCloud Keychain or unencrypted backups.
public final class DirectSyncKeychainStore: DirectSyncTokenStoring {
    public static let shared = DirectSyncKeychainStore()

    private let service: String
    private let account: String

    public init(
        service: String = "com.kylezantos.headroom.directsync",
        account: String = "bearerToken.v1"
    ) {
        self.service = service
        self.account = account
    }

    /// Only `errSecItemNotFound` means there is no token. Any other failure, such as
    /// `errSecInteractionNotAllowed` before the first unlock after a restart, is temporary and
    /// must never unpair the device.
    public func loadToken() -> DirectSyncTokenLookup {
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
    public func saveToken(_ token: String) -> Bool {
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
    public func deleteToken() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

#if os(macOS)
/// `0600` owner-only file storage for the macOS Direct Sync mirror bearer token.
///
/// Mirrors `DirectSyncAuthStore`'s persistence model in `Application Support/Headroom/` so
/// ad-hoc or locally rebuilt macOS apps never trigger repeated Keychain ACL prompts and never
/// write bearer tokens into `UserDefaults` or iCloud.
public final class DirectSyncFileTokenStore: DirectSyncTokenStoring, @unchecked Sendable {
    private struct PersistedToken: Codable {
        let format: Int
        let token: String
    }

    private let lock = NSLock()
    private let fileURL: URL

    public init(fileURL: URL = DirectSyncFileTokenStore.defaultStorageURL()) {
        self.fileURL = fileURL
    }

    public static func defaultStorageURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Headroom", isDirectory: true)
            .appendingPathComponent("direct-sync-mirror-token.json", isDirectory: false)
    }

    public func loadToken() -> DirectSyncTokenLookup {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return .notFound
        }
        guard let data = try? Data(contentsOf: fileURL) else {
            return .unavailable
        }
        guard let persisted = try? JSONDecoder().decode(PersistedToken.self, from: data),
            persisted.format == 1,
            !persisted.token.isEmpty
        else {
            return .notFound
        }
        return .found(persisted.token)
    }

    @discardableResult
    public func saveToken(_ token: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let directory = fileURL.deletingLastPathComponent()
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil,
            let data = try? JSONEncoder().encode(PersistedToken(format: 1, token: token))
        else { return false }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        // Mirror KTD11: the staging file is created 0600 and renamed over the token in one
        // step, so the token is never readable by others and any failure leaves the current
        // pairing's token as it was.
        let staging = directory.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(staging.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { return false }
        let written = data.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        let closed = close(descriptor) == 0
        guard written == data.count, closed, rename(staging.path, fileURL.path) == 0 else {
            unlink(staging.path)
            return false
        }
        return true
    }

    @discardableResult
    public func deleteToken() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return true }
        do {
            try FileManager.default.removeItem(at: fileURL)
            return true
        } catch {
            return false
        }
    }
}
#endif
