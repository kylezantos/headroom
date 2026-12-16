#if os(macOS)
import Foundation
import Testing
@testable import HeadroomCore

/// Mirror plan U6 (KTD9, R13, AE6): the mirror's Refresh runs on the phone's
/// `CheckNowMachine` and follows only a request this Mac made.
@MainActor
@Suite("Mirror refresh")
struct MirrorRefreshTests {
    typealias Fixtures = MirroredFreshnessTests
    nonisolated static let hostSourceID = MirroredFreshnessTests.hostSourceID
    nonisolated static let ownRequest = "c4a1f7e2-8b3d-4e6f-9a0b-1c2d3e4f5a6b"
    nonisolated static let ceiling: TimeInterval = 45
    nonisolated static let otherDeviceRequest = "5d1e9a7c-3b4f-4c8e-a2d6-9f0b1c2d3e4f"

    /// A mirroring store with host content at generation 7, bound to an inert manager so
    /// receipts arrive through the same callback a live stream uses.
    @MainActor
    final class Rig {
        let base: MirroredFreshnessTests.Rig
        let manager: MacDirectSyncMirrorManager
        var store: UsageStore { base.store }
        var clock: ManualClock { base.clock }

        init(generation: Int64 = 7) throws {
            base = MirroredFreshnessTests.Rig()
            let suite = "headroom.mirror-refresh.\(UUID().uuidString)"
            manager = MacDirectSyncMirrorManager(
                defaults: UserDefaults(suiteName: suite)!,
                cacheDirectory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("headroom-u6-\(UUID().uuidString)", isDirectory: true),
                isInert: true)
            base.store.bindDirectSyncMirror(manager)
            base.store.applyMirroredSnapshot(
                Fixtures.resolved(try Fixtures.content(generation: generation)))
        }

        func deliver(_ receipt: CompanionReceipt) {
            manager.onCheckNowReceipt?(receipt)
        }

        func deliver(generation: Int64) throws {
            manager.onSnapshotIngested?(
                Fixtures.resolved(try Fixtures.content(generatedAt: clock.now, generation: generation)))
        }
    }

    nonisolated static func receipt(
        _ state: CompanionReceiptState, ids: [String], sourceID: String = hostSourceID,
        finishedGeneration: Int64? = nil
    ) throws -> CompanionReceipt {
        try CompanionReceipt(
            sourceID: sourceID, state: state, requestIDs: ids,
            finishedAt: state == .finished ? CompanionWireDate(date: MirroredFreshnessTests.t0) : nil,
            checkedAt: state == .cooldown ? CompanionWireDate(date: MirroredFreshnessTests.t0) : nil,
            total: state == .running ? 3 : nil, completed: state == .running ? 1 : nil,
            finishedGeneration: finishedGeneration)
    }

    /// Covers AE6. Another device's run on the host is not this Mac's refresh.
    @Test func aRunningReceiptWithNoPendingRequestLeavesRefreshIdle() throws {
        let rig = try Rig()
        #expect(!rig.store.isRefreshing)
        rig.deliver(try Self.receipt(.running, ids: [Self.otherDeviceRequest]))
        #expect(!rig.store.isRefreshing)
        rig.deliver(try Self.receipt(.accepted, ids: [Self.otherDeviceRequest]))
        #expect(!rig.store.isRefreshing)
    }

    @Test func aReceiptForAnotherRequestLeavesThePendingRequestUnchanged() throws {
        let rig = try Rig()
        let begin = rig.store.beginMirroredRefresh(requestID: Self.ownRequest)
        guard case .requested = begin else { Issue.record("expected a new request, got \(begin)"); return }
        let before = rig.store.mirrorRefreshRequest
        #expect(rig.store.isRefreshing)

        rig.deliver(try Self.receipt(.running, ids: [Self.otherDeviceRequest]))
        rig.deliver(try Self.receipt(.finished, ids: [Self.otherDeviceRequest], finishedGeneration: 7))
        #expect(rig.store.isRefreshing)
        #expect(rig.store.mirrorRefreshRequest == before)
    }

    /// The paired host's source ID only: a receipt from another Mac never names this request.
    @Test func aReceiptFromAnotherSourceIsIgnored() throws {
        let rig = try Rig()
        _ = rig.store.beginMirroredRefresh(requestID: Self.ownRequest)
        rig.deliver(try Self.receipt(
            .finished, ids: [Self.ownRequest], sourceID: "0b7d3c2a-1e4f-4a6b-8c9d-0e1f2a3b4c5d",
            finishedGeneration: 7))
        #expect(rig.store.isRefreshing)
        #expect(rig.store.mirrorRefreshRequest?.outcome == nil)
    }

    @Test func aFinishedReceiptEndsRefreshOnlyOnceItsGenerationIsAssembled() throws {
        let rig = try Rig(generation: 7)
        _ = rig.store.beginMirroredRefresh(requestID: Self.ownRequest)
        rig.deliver(try Self.receipt(.running, ids: [Self.ownRequest]))
        #expect(rig.store.isRefreshing)

        rig.deliver(try Self.receipt(.finished, ids: [Self.ownRequest], finishedGeneration: 8))
        #expect(rig.store.isRefreshing, "generation 8 is not assembled yet")

        try rig.deliver(generation: 8)
        #expect(!rig.store.isRefreshing)
        #expect(rig.store.mirrorRefreshRequest == nil)
    }

    @Test func aFinishedReceiptForAnAlreadyAssembledGenerationEndsRefreshAtOnce() throws {
        let rig = try Rig(generation: 7)
        _ = rig.store.beginMirroredRefresh(requestID: Self.ownRequest)
        try rig.deliver(generation: 8)
        #expect(rig.store.isRefreshing)
        rig.deliver(try Self.receipt(.finished, ids: [Self.ownRequest], finishedGeneration: 8))
        #expect(!rig.store.isRefreshing)
    }

    /// The host had just refreshed: Refresh settles with no error and no connection change.
    @Test func aCooldownAnswerSettlesRefreshQuietly() throws {
        let rig = try Rig(generation: 7)
        let connection = rig.store.mirroredConnectionState
        _ = rig.store.beginMirroredRefresh(requestID: Self.ownRequest)
        rig.store.mirroredRefreshSendDidReturn(
            DirectSyncCheckNowResponse(
                accepted: true,
                receipt: try Self.receipt(.cooldown, ids: [Self.ownRequest], finishedGeneration: 7)),
            requestID: Self.ownRequest)
        #expect(!rig.store.isRefreshing)
        #expect(rig.store.mirrorRefreshRequest == nil)
        #expect(rig.store.mirroredConnectionState == connection)
        #expect(rig.store.mirrorRevocationNotice == nil)
        #expect(rig.manager.lastErrorMessage == nil)
        #expect(rig.store.isMirroring)
    }

    @Test func aDeclinedRequestSettlesRefreshQuietly() throws {
        let rig = try Rig()
        _ = rig.store.beginMirroredRefresh(requestID: Self.ownRequest)
        rig.store.mirroredRefreshSendDidReturn(
            DirectSyncCheckNowResponse(accepted: false, receipt: nil), requestID: Self.ownRequest)
        #expect(!rig.store.isRefreshing)
        #expect(rig.store.mirrorRefreshRequest == nil)
        #expect(rig.store.isMirroring)
    }

    @Test func noReplyFromTheHostEndsRefreshAtOnce() throws {
        let rig = try Rig()
        _ = rig.store.beginMirroredRefresh(requestID: Self.ownRequest)
        rig.store.mirroredRefreshSendDidReturn(nil, requestID: Self.ownRequest)
        #expect(!rig.store.isRefreshing)
        #expect(rig.store.mirrorRefreshCeilingTask == nil)
        #expect(rig.store.isMirroring, "R9: an unreachable host never ends mirror mode")
    }

    @Test func anUnansweredRequestEndsAtTheCeiling() throws {
        let rig = try Rig()
        _ = rig.store.beginMirroredRefresh(requestID: Self.ownRequest)
        #expect(rig.store.mirrorRefreshCeilingTask != nil)

        rig.clock.advance(44)
        rig.deliver(try Self.receipt(.running, ids: [Self.ownRequest]))
        #expect(rig.store.isRefreshing)
        rig.store.mirrorRefreshCeilingDidFire(requestID: Self.otherDeviceRequest)
        #expect(rig.store.isRefreshing, "a ceiling armed for another request ends nothing")

        rig.clock.advance(1)
        rig.store.mirrorRefreshCeilingDidFire(requestID: Self.ownRequest)
        #expect(!rig.store.isRefreshing)
        #expect(rig.store.mirrorRefreshRequest == nil)
    }

    /// Evidence that arrives after the ceiling cannot hold Refresh open past it.
    @Test func evidencePastTheCeilingEndsRefresh() throws {
        let rig = try Rig()
        _ = rig.store.beginMirroredRefresh(requestID: Self.ownRequest)
        rig.clock.advance(MirrorRefreshTests.ceiling)
        rig.deliver(try Self.receipt(.running, ids: [Self.ownRequest]))
        #expect(!rig.store.isRefreshing)
    }

    /// KTD9: the local writer stays out while mirroring, in both directions.
    @Test func theLocalRecomputeDoesNotWriteRefreshWhileMirroring() throws {
        let rig = try Rig()
        _ = rig.store.beginMirroredRefresh(requestID: Self.ownRequest)
        rig.store.resumeLocalRefreshStateAfterMirrorExit()
        #expect(rig.store.isRefreshing, "local work is idle, but the mirror request is open")

        rig.store.mirroredRefreshSendDidReturn(nil, requestID: Self.ownRequest)
        rig.store.resumeLocalRefreshStateAfterMirrorExit()
        #expect(!rig.store.isRefreshing)
    }

    /// Single-request rule: a second ask while one is pending joins it (per-card retry).
    @Test func aSecondAskWhileARequestIsPendingJoinsIt() throws {
        let rig = try Rig()
        _ = rig.store.beginMirroredRefresh(requestID: Self.ownRequest)
        let second = rig.store.beginMirroredRefresh(requestID: Self.otherDeviceRequest)
        guard case .pending(let state) = second else { Issue.record("expected a join, got \(second)"); return }
        #expect(state.requestID == Self.ownRequest)
        #expect(rig.store.mirrorRefreshRequest?.requestID == Self.ownRequest)
    }

    /// With no host content there is no generation to finish against: re-read only.
    @Test func aRefreshWhileWaitingForTheHostOnlyReReads() {
        let base = MirroredFreshnessTests.Rig()
        let begin = base.store.beginMirroredRefresh(requestID: Self.ownRequest)
        #expect(begin == .rereadOnly)
        #expect(!base.store.isRefreshing)
    }

    @Test func aLateReceiptAfterExitChangesNothing() async throws {
        let rig = try Rig()
        _ = rig.store.beginMirroredRefresh(requestID: Self.ownRequest)
        let launch = rig.store.exitMirrorMode()
        await launch?.value
        #expect(!rig.store.isRefreshing)
        #expect(rig.store.mirrorRefreshRequest == nil)
        rig.deliver(try Self.receipt(.running, ids: [Self.ownRequest]))
        rig.store.mirroredRefreshSendDidReturn(
            DirectSyncCheckNowResponse(accepted: true, receipt: try Self.receipt(.running, ids: [Self.ownRequest])),
            requestID: Self.ownRequest)
        #expect(!rig.store.isRefreshing)
        #expect(rig.store.mirrorRefreshRequest == nil)
    }

    // MARK: Against a real host on loopback

    /// The store and manager of a travel Mac paired with a `DirectSyncServer` on loopback.
    @MainActor
    final class HostRig {
        let server: DirectSyncServer
        let store: UsageStore
        let manager: MacDirectSyncMirrorManager
        let hits = HitCounter()
        private let suite = "headroom.u6.host.\(UUID().uuidString)"
        private let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("headroom-u6-host-\(UUID().uuidString)", isDirectory: true)

        init() async throws {
            let auth = DirectSyncAuthStore()
            let grant = auth.mintPairingGrant()
            let hostSourceID = MirrorRefreshTests.hostSourceID
            let hits = hits
            let finishedAt = try #require(CompanionWireDate(date: Date()))
            server = DirectSyncServer(
                sourceID: hostSourceID, authStore: auth,
                policy: DirectSyncServer.Policy(
                    allowLAN: true, tailscaleInterfaceNames: [], hasTailscaleRoute: false,
                    advertisedEndpoints: [], serverName: "Main Mac", macAppVersion: "1.9 (53)"),
                onCheckNow: { request in
                    hits.increment()
                    let receipt = try? CompanionReceipt(
                        sourceID: hostSourceID, state: .finished, requestIDs: [request.requestID],
                        finishedAt: finishedAt, finishedGeneration: 7)
                    return DirectSyncCheckNowResponse(accepted: true, receipt: receipt)
                })
            let port = try await server.start(port: 0)
            server.publishSnapshot(try MirroredFreshnessTests.bundle(generatedAt: Date(), generation: 7))

            let defaults = try #require(UserDefaults(suiteName: suite))
            store = UsageStore(providers: [], preferences: Preferences(defaults: defaults))
            manager = MacDirectSyncMirrorManager(
                defaults: defaults, tokenStore: InMemoryTokenStore(), cacheDirectory: directory,
                deviceNameProvider: { "Travel Mac" })
            store.bindDirectSyncMirror(manager)
            try await manager.pair(linkOrHost: DirectSyncPairingURL.buildPairingURL(
                host: "http://127.0.0.1:\(port)", code: grant.formattedCode))
        }

        func tearDown() {
            manager.stopObserving()
            server.stop()
            UserDefaults().removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        func settle(_ condition: () -> Bool) async -> Bool {
            for _ in 0..<100 {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return condition()
        }
    }

    /// The PR kept per-card retry routed to a host refresh; under the single-request rule a
    /// retry while Refresh is pending joins it and sends nothing.
    @Test func aRetryWhileRefreshIsPendingSendsNoSecondRequest() async throws {
        let rig = try await HostRig()
        defer { rig.tearDown() }
        #expect(rig.store.isMirroring)
        rig.store.refreshNow()
        rig.store.refreshAccountNow(MirroredFreshnessTests.mainKey)
        rig.store.refreshProviderNow(.claude)
        #expect(await rig.settle { rig.hits.count > 0 && !rig.store.isRefreshing })
        #expect(rig.hits.count == 1)
        #expect(!rig.store.isRefreshing)
    }

    @Test func anUnreachableHostEndsRefreshAtOnceAndReadsOffline() async throws {
        let rig = try await HostRig()
        defer { rig.tearDown() }
        rig.manager.stopObserving()
        rig.server.stop()
        let started = Date()
        rig.store.refreshNow()
        #expect(rig.store.isRefreshing)
        #expect(await rig.settle { !rig.store.isRefreshing })
        #expect(Date().timeIntervalSince(started) < 10, "ended by the failed send, not the ceiling")
        #expect(rig.store.mirroredConnectionState == .offline)
        #expect(rig.store.isMirroring)
        #expect(rig.hits.count == 0)
    }

    final class HitCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func increment() { lock.withLock { value += 1 } }
    }

    final class InMemoryTokenStore: DirectSyncTokenStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var token: String?
        func loadToken() -> DirectSyncTokenLookup { lock.withLock { token.map { .found($0) } ?? .notFound } }
        func saveToken(_ token: String) -> Bool { lock.withLock { self.token = token }; return true }
        func deleteToken() -> Bool { lock.withLock { token = nil }; return true }
    }
}
#endif
