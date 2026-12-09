#if os(macOS)
import CryptoKit
import Foundation
import Security

/// One active, single-use pairing code minted when the Mac QR sheet opens (P1-1).
/// Never written to disk; automatically invalidated on exchange, expiry, or sheet close.
public struct DirectSyncActivePairingGrant: Equatable, Sendable {
    public let code: String
    public let formattedCode: String
    public let createdAt: Date
    public let expiresAt: Date

    public init(code: String, createdAt: Date, expiresAt: Date) {
        self.code = code
        self.formattedCode = DirectSyncPairingURL.formatCodeForDisplay(code)
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    public func isExpired(at now: Date) -> Bool {
        !(now < expiresAt)
    }
}

public enum DirectSyncExchangeResult: Equatable, Sendable {
    case success(accessToken: String, device: DirectSyncPairedDeviceSummary)
    case noActiveGrant
    case expired
    case invalidCode
    case rateLimited(retryAfterSeconds: Int)
}

/// Manages single-use pairing grants, brute-force rate limiting, and SHA-256-hashed revocable
/// device bearer sessions persisted with `0600` permissions (R4, KTD5, P1-1).
///
/// Failed pairing attempts are counted per grant: minting, clearing or expiring a grant starts
/// a clean count, and a lockout never touches paired devices' bearer requests. Anyone the
/// listener admits can still spend a grant's five attempts, which makes the user get a new
/// code.
public final class DirectSyncAuthStore: @unchecked Sendable {
    public static let maxFailedAttempts = 5
    public static let lockoutDurationSeconds: TimeInterval = 60

    private struct StoredSession: Codable, Equatable {
        let deviceID: String
        let tokenHashHex: String
        var deviceName: String
        var deviceModel: String
        let pairedAt: Date
        var lastSeenAt: Date?
        var lastRouteKind: DirectSyncRouteKind?

        var summary: DirectSyncPairedDeviceSummary {
            DirectSyncPairedDeviceSummary(
                deviceID: deviceID,
                deviceName: deviceName,
                deviceModel: deviceModel,
                pairedAt: pairedAt,
                lastSeenAt: lastSeenAt,
                lastRouteKind: lastRouteKind)
        }
    }

    private struct PersistedFile: Codable {
        var format: Int = 1
        var sessions: [StoredSession] = []
    }

    private struct FailureWindow {
        var failures: Int = 0
        var lockedUntil: Date?
    }

    private let lock = NSLock()
    private let fileURL: URL?
    private let now: @Sendable () -> Date
    private var activeGrant: DirectSyncActivePairingGrant?
    private var sessions: [StoredSession] = []
    private var peerFailures: [String: FailureWindow] = [:]
    private var globalFailures = FailureWindow()

    public init(
        fileURL: URL? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.fileURL = fileURL
        self.now = now
        if let fileURL, let data = try? Data(contentsOf: fileURL),
            let file = try? JSONDecoder().decode(PersistedFile.self, from: data),
            file.format == 1
        {
            self.sessions = file.sessions
        }
    }

    public static func defaultStorageURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("Headroom", isDirectory: true)
            .appendingPathComponent("direct-sync-sessions.json")
    }

    /// Mints a new single-use 12-char rejection-sampled pairing code, replacing any previous grant.
    @discardableResult
    public func mintPairingGrant(ttl: TimeInterval = DirectSyncProtocol.defaultPairingTTLSeconds)
        -> DirectSyncActivePairingGrant
    {
        lock.withLock {
            let created = now()
            let code = Self.generatePairingCode()
            let grant = DirectSyncActivePairingGrant(
                code: code,
                createdAt: created,
                expiresAt: created.addingTimeInterval(max(10, ttl)))
            activeGrant = grant
            resetFailuresLocked()
            return grant
        }
    }

    public var currentGrant: DirectSyncActivePairingGrant? {
        lock.withLock {
            guard let grant = activeGrant else { return nil }
            if grant.isExpired(at: now()) {
                activeGrant = nil
                resetFailuresLocked()
                return nil
            }
            return grant
        }
    }

    /// Immediately invalidates any unused pairing grant (called when the Mac QR sheet closes).
    public func clearActiveGrant() {
        lock.withLock {
            activeGrant = nil
            resetFailuresLocked()
        }
    }

    /// Attempts to exchange a pairing code for a 32-byte revocable bearer session.
    public func exchange(
        code: String,
        peerKey: String,
        deviceID: String,
        deviceName: String,
        deviceModel: String,
        routeKind: DirectSyncRouteKind? = nil
    ) -> DirectSyncExchangeResult {
        lock.withLock {
            let currentTime = now()

            // 1. Check per-peer and global rate limits (P1-1)
            if let retryAfter = remainingLockoutSeconds(peerKey: peerKey, now: currentTime) {
                return .rateLimited(retryAfterSeconds: retryAfter)
            }

            // 2. Require an active, unexpired grant (pairing accepted only while sheet open).
            // With no grant there is nothing to guess, so nothing counts toward a lockout.
            guard let grant = activeGrant else {
                return .noActiveGrant
            }
            if grant.isExpired(at: currentTime) {
                activeGrant = nil
                resetFailuresLocked()
                return .expired
            }

            // 3. Constant-time comparison on normalized SHA-256 hashes
            let submitted = DirectSyncPairingURL.normalizeCode(code)
            guard Self.constantTimeEqual(Self.sha256Data(submitted), Self.sha256Data(grant.code)) else {
                recordFailureLocked(peerKey: peerKey, now: currentTime)
                return .invalidCode
            }

            // 4. Consume grant atomically and mint a 32-byte bearer token
            activeGrant = nil
            resetFailuresLocked()

            let cleanDeviceID = deviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? UUID().uuidString.lowercased()
                : String(deviceID.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
            let cleanName = String(
                (deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "iPhone" : deviceName)
                    .prefix(64))
            let cleanModel = String(
                (deviceModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "iOS" : deviceModel)
                    .prefix(64))

            let token = Self.generateBearerToken()
            let hashHex = Self.sha256Hex(token)

            // Replace any prior session for the same deviceID so re-pairing stays clean.
            sessions.removeAll { $0.deviceID == cleanDeviceID }
            let stored = StoredSession(
                deviceID: cleanDeviceID,
                tokenHashHex: hashHex,
                deviceName: cleanName,
                deviceModel: cleanModel,
                pairedAt: currentTime,
                lastSeenAt: currentTime,
                lastRouteKind: routeKind)
            sessions.append(stored)
            persistLocked()
            return .success(accessToken: token, device: stored.summary)
        }
    }

    /// Validates a bearer token in constant time and updates `lastSeenAt`.
    public func authenticate(
        bearerToken: String,
        routeKind: DirectSyncRouteKind? = nil
    ) -> DirectSyncPairedDeviceSummary? {
        let trimmed = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidateHash = Self.sha256Data(trimmed)

        return lock.withLock {
            let currentTime = now()
            for index in sessions.indices {
                if let storedBytes = Self.hexToData(sessions[index].tokenHashHex),
                    Self.constantTimeEqual(candidateHash, storedBytes)
                {
                    let shouldPersist = sessions[index].lastSeenAt.map { currentTime.timeIntervalSince($0) >= 60 } ?? true
                        || (routeKind != nil && sessions[index].lastRouteKind != routeKind)
                    sessions[index].lastSeenAt = currentTime
                    if let routeKind { sessions[index].lastRouteKind = routeKind }
                    if shouldPersist { persistLocked() }
                    return sessions[index].summary
                }
            }
            return nil
        }
    }

    public func pairedDevices() -> [DirectSyncPairedDeviceSummary] {
        lock.withLock {
            sessions.map(\.summary).sorted { ($0.lastSeenAt ?? $0.pairedAt) > ($1.lastSeenAt ?? $1.pairedAt) }
        }
    }

    @discardableResult
    public func revokeDevice(deviceID: String) -> Bool {
        lock.withLock {
            let before = sessions.count
            sessions.removeAll { $0.deviceID == deviceID }
            guard sessions.count != before else { return false }
            persistLocked()
            return true
        }
    }

    public func revokeAllDevices() {
        lock.withLock {
            sessions.removeAll()
            persistLocked()
        }
    }

    // MARK: - Rate Limiting

    private func remainingLockoutSeconds(peerKey: String, now: Date) -> Int? {
        var remaining: TimeInterval = 0
        if let until = globalFailures.lockedUntil, until > now {
            remaining = max(remaining, until.timeIntervalSince(now))
        } else if globalFailures.lockedUntil != nil {
            globalFailures = FailureWindow()
        }
        if let until = peerFailures[peerKey]?.lockedUntil, until > now {
            remaining = max(remaining, until.timeIntervalSince(now))
        } else if peerFailures[peerKey]?.lockedUntil != nil {
            peerFailures[peerKey] = nil
        }
        guard remaining > 0 else { return nil }
        return max(1, Int(ceil(remaining)))
    }

    private func resetFailuresLocked() {
        peerFailures = [:]
        globalFailures = FailureWindow()
    }

    private func recordFailureLocked(peerKey: String, now: Date) {
        globalFailures.failures += 1
        if globalFailures.failures >= Self.maxFailedAttempts {
            globalFailures.lockedUntil = now.addingTimeInterval(Self.lockoutDurationSeconds)
        }
        var peer = peerFailures[peerKey] ?? FailureWindow()
        peer.failures += 1
        if peer.failures >= Self.maxFailedAttempts {
            peer.lockedUntil = now.addingTimeInterval(Self.lockoutDurationSeconds)
        }
        peerFailures[peerKey] = peer
    }

    // MARK: - Persistence (0600)

    private func persistLocked() {
        guard let fileURL else { return }
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(PersistedFile(sessions: sessions)) else { return }
        // P2-6: create the staging file directly with 0600 permissions before atomic replace so
        // the sessions file is never even briefly world-readable.
        let tempURL = directory.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        if FileManager.default.createFile(
            atPath: tempURL.path,
            contents: data,
            attributes: [.posixPermissions: 0o600])
        {
            if (try? FileManager.default.replaceItemAt(fileURL, withItemAt: tempURL)) == nil {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }
    }

    // MARK: - Cryptographic Primitives

    /// Rejection-sampled 12-character code from T3 Code's 32-char alphabet (exact power-of-2
    /// alphabet size eliminates modulo bias cleanly; uses `SecRandomCopyBytes`).
    public static func generatePairingCode() -> String {
        let alphabet = DirectSyncPairingURL.codeAlphabet
        let count = DirectSyncPairingURL.codeLength
        let limit = (256 / alphabet.count) * alphabet.count
        var result: [Character] = []
        result.reserveCapacity(count)
        while result.count < count {
            var byte: UInt8 = 0
            let status = SecRandomCopyBytes(kSecRandomDefault, 1, &byte)
            precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
            if Int(byte) < limit {
                result.append(alphabet[Int(byte) % alphabet.count])
            }
        }
        return String(result)
    }

    public static func generateBearerToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        let encoded = Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "hr_\(encoded)"
    }

    public static func sha256Data(_ text: String) -> Data {
        Data(SHA256.hash(data: Data(text.utf8)))
    }

    public static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func hexToData(_ hex: String) -> Data? {
        guard hex.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) { diff |= a ^ b }
        return diff == 0
    }
}
#endif
