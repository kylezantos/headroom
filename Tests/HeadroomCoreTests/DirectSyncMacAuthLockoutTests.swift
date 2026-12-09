#if os(macOS)
import Foundation
import Testing

@testable import HeadroomCore

/// The pairing lockout belongs to one grant: a new code starts clean, attempts with no grant
/// open count for nothing, and paired devices are never locked out.
@Suite
struct DirectSyncMacAuthLockoutTests {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
    }

    private func guess(_ store: DirectSyncAuthStore, peer: String = "100.72.14.2", code: String = "ZZZZ-ZZZZ-ZZZZ")
        -> DirectSyncExchangeResult
    {
        store.exchange(code: code, peerKey: peer, deviceID: "d1", deviceName: "iPhone", deviceModel: "iPhone")
    }

    /// Distinct peers, so only the global count reaches the limit: the case where anyone on
    /// the network could lock pairing for everyone.
    private func lockOut(_ store: DirectSyncAuthStore) {
        for n in 0..<DirectSyncAuthStore.maxFailedAttempts {
            _ = guess(store, peer: "100.72.14.\(n + 10)")
        }
    }

    @Test func aNewGrantStartsWithACleanCount() {
        let clock = Clock()
        let store = DirectSyncAuthStore(now: { clock.now })
        store.mintPairingGrant()
        lockOut(store)
        guard case .rateLimited = guess(store) else {
            Issue.record("Expected the grant to be locked")
            return
        }
        let fresh = store.mintPairingGrant()
        guard case .success = guess(store, code: fresh.code) else {
            Issue.record("A new grant must not inherit the old grant's lockout")
            return
        }
    }

    @Test func closingThePairingSheetEndsTheLockout() {
        let clock = Clock()
        let store = DirectSyncAuthStore(now: { clock.now })
        store.mintPairingGrant()
        lockOut(store)
        store.clearActiveGrant()
        #expect(guess(store) == .noActiveGrant)
        let fresh = store.mintPairingGrant()
        guard case .success = guess(store, code: fresh.code) else {
            Issue.record("Expected success with a clean count")
            return
        }
    }

    @Test func anExpiredGrantTakesItsLockoutWithIt() {
        let clock = Clock()
        let store = DirectSyncAuthStore(now: { clock.now })
        store.mintPairingGrant(ttl: 30)
        lockOut(store)
        clock.advance(31)
        #expect(store.currentGrant == nil)
        let fresh = store.mintPairingGrant()
        guard case .success = guess(store, code: fresh.code) else {
            Issue.record("Expected success with a clean count")
            return
        }
    }

    @Test func attemptsWithNoGrantOpenCountForNothing() {
        let clock = Clock()
        let store = DirectSyncAuthStore(now: { clock.now })
        for _ in 0..<(DirectSyncAuthStore.maxFailedAttempts * 3) {
            #expect(guess(store) == .noActiveGrant)
        }
        let grant = store.mintPairingGrant()
        guard case .success = guess(store, code: grant.code) else {
            Issue.record("No-grant attempts must not lock the next grant")
            return
        }
    }

    @Test func aLockoutNeverBlocksAPairedDevice() {
        let clock = Clock()
        let store = DirectSyncAuthStore(now: { clock.now })
        let first = store.mintPairingGrant()
        guard case .success(let token, _) = guess(store, code: first.code) else {
            Issue.record("Expected the first pairing to succeed")
            return
        }
        store.mintPairingGrant()
        lockOut(store)
        #expect(store.authenticate(bearerToken: token)?.deviceID == "d1")
    }
}
#endif
