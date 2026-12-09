#if os(macOS)
import Foundation
import Testing

@testable import HeadroomCore

/// Direct Sync publishing costs nothing while no phone holds the event stream, coalesces
/// bursts while one does, skips content it already sent, and sends check-now finishes at once.
@MainActor
@Suite
struct DirectSyncMacPublishTests {
    private typealias Fixture = CompanionPublisherTests

    @MainActor
    final class Rig {
        var liveStream = false
        var captureOffset: Int64 = 0
        var captureRemaining: Double = 63
        /// False models a capture the coordinator could not hand to the server.
        var deliveryWorks = true
        private(set) var failedDeliveries = 0
        private(set) var builds = 0
        private(set) var stamps = 0
        private(set) var delivered: [CompanionPublishCapture] = []
        private var nextGeneration: Int64 = 100
        var scheduler: DirectSyncPublishScheduler!

        init(delay: Duration = .milliseconds(40)) {
            scheduler = DirectSyncPublishScheduler(
                delay: delay,
                sourceID: CompanionFixtures.macA,
                hasLiveStream: { [unowned self] in self.liveStream },
                buildCapture: { [unowned self] in
                    self.builds += 1
                    return self.capture()
                },
                stamp: { [unowned self] in
                    self.stamps += 1
                    self.nextGeneration += 1
                    return self.nextGeneration
                },
                deliver: { [unowned self] in
                    guard self.deliveryWorks else {
                        self.failedDeliveries += 1
                        return false
                    }
                    self.delivered.append($0)
                    return true
                })
        }

        func capture(generation: Int64 = 0) -> CompanionPublishCapture {
            var capture = Fixture.capture(
                at: captureOffset,
                providers: [Fixture.provider(main: Fixture.account(captured: captureOffset, remaining: captureRemaining))])
            capture.generation = generation
            return capture
        }
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for condition")
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - No live stream

    @Test func withNoLiveStreamAMergeBuildsNothing() async throws {
        let rig = Rig()
        for _ in 0..<5 { rig.scheduler.submit(.fresh) }
        rig.scheduler.submit(.stamped(rig.capture(generation: 7)))
        try await Task.sleep(for: .milliseconds(120))
        #expect(rig.builds == 0)
        #expect(rig.stamps == 0)
        #expect(rig.delivered.isEmpty)
        #expect(rig.scheduler.isOutOfDate)
    }

    @Test func aPhoneReadingTheSnapshotGetsAFreshOneBuiltOnDemand() {
        let rig = Rig()
        rig.scheduler.submit(.fresh)
        rig.scheduler.prepareForClient()
        #expect(rig.builds == 1)
        #expect(rig.delivered.map(\.generation) == [101])
        #expect(!rig.scheduler.isOutOfDate)
        // Nothing changed since: the next read builds nothing.
        rig.scheduler.prepareForClient()
        #expect(rig.builds == 1)
        #expect(rig.delivered.count == 1)
    }

    // MARK: - Live stream

    @Test func aBurstWithAStreamOpenIsSentOnceWithTheLatestCapture() async {
        let rig = Rig()
        rig.liveStream = true
        for n in 0..<5 {
            rig.captureRemaining = Double(60 - n)
            rig.scheduler.submit(.fresh)
        }
        await waitUntil { !rig.scheduler.hasPendingPublish }
        #expect(rig.builds == 1)
        #expect(rig.stamps == 1)
        #expect(rig.delivered.count == 1)
        let remaining = rig.delivered.first?.providers.first?.mainAccount?.windows.first?.percentRemaining
        #expect(remaining == 56)
    }

    @Test func aStampedCaptureKeepsItsGeneration() async {
        let rig = Rig()
        rig.liveStream = true
        rig.scheduler.submit(.stamped(rig.capture(generation: 42)))
        await waitUntil { !rig.scheduler.hasPendingPublish }
        #expect(rig.stamps == 0)
        #expect(rig.delivered.map(\.generation) == [42])
    }

    @Test func unchangedContentIsSkippedUntilTheIntervalPasses() async {
        let rig = Rig()
        rig.liveStream = true
        rig.scheduler.submit(.fresh)
        await waitUntil { !rig.scheduler.hasPendingPublish }
        #expect(rig.delivered.count == 1)

        // Same content, newer timestamps, inside the chosen interval: skipped, no generation used.
        rig.captureOffset = 30
        rig.scheduler.submit(.fresh)
        await waitUntil { !rig.scheduler.hasPendingPublish }
        #expect(rig.delivered.count == 1)
        #expect(rig.stamps == 1)

        // A content change is sent.
        rig.captureRemaining = 20
        rig.scheduler.submit(.fresh)
        await waitUntil { !rig.scheduler.hasPendingPublish }
        #expect(rig.delivered.count == 2)

        // Unchanged again but past the interval: sent so the phone's "Updated" moves.
        rig.captureOffset = 30 + 121
        rig.scheduler.submit(.fresh)
        await waitUntil { !rig.scheduler.hasPendingPublish }
        #expect(rig.delivered.count == 3)
    }

    @Test func aForcedPublishIsSentAtOnceAndDropsThePendingOne() async throws {
        let rig = Rig(delay: .milliseconds(80))
        rig.liveStream = true
        rig.scheduler.submit(.fresh)
        rig.scheduler.publishForced(rig.capture(generation: 500))
        #expect(rig.delivered.map(\.generation) == [500])
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.delivered.map(\.generation) == [500])
        #expect(rig.builds == 0)
    }

    @Test func aForcedPublishIsSentEvenWithNoStreamOpen() {
        let rig = Rig()
        rig.scheduler.publishForced(rig.capture(generation: 9))
        #expect(rig.delivered.map(\.generation) == [9])
        #expect(!rig.scheduler.isOutOfDate)
    }

    @Test func aStreamThatClosesBeforeTheFlushLeavesTheSnapshotOutOfDate() async {
        let rig = Rig()
        rig.liveStream = true
        rig.scheduler.submit(.fresh)
        rig.liveStream = false
        await waitUntil { !rig.scheduler.hasPendingPublish }
        #expect(rig.delivered.isEmpty)
        #expect(rig.builds == 0)
        #expect(rig.scheduler.isOutOfDate)
    }

    // MARK: - Delivery failures and heartbeat tolerance

    @Test func aCaptureThatWasNotDeliveredLeavesTheSnapshotOutOfDateForTheNextRead() {
        let rig = Rig()
        rig.deliveryWorks = false
        rig.scheduler.prepareForClient()
        #expect(rig.failedDeliveries == 1)
        #expect(rig.scheduler.isOutOfDate)

        // The next phone read builds and sends it again.
        rig.deliveryWorks = true
        rig.scheduler.prepareForClient()
        #expect(rig.delivered.count == 1)
        #expect(!rig.scheduler.isOutOfDate)
    }

    @Test func anUndeliveredMergeIsRetriedEvenWhenTheContentMatchesTheLastSent() async {
        let rig = Rig()
        rig.liveStream = true
        rig.scheduler.submit(.fresh)
        await waitUntil { !rig.scheduler.hasPendingPublish }
        #expect(rig.delivered.count == 1)

        rig.deliveryWorks = false
        rig.captureRemaining = 20
        rig.scheduler.submit(.fresh)
        await waitUntil { !rig.scheduler.hasPendingPublish }
        #expect(rig.failedDeliveries == 1)

        // Same content as the failed one, inside the interval: still sent, as nothing reached
        // the server.
        rig.deliveryWorks = true
        rig.captureOffset = 10
        rig.scheduler.submit(.fresh)
        await waitUntil { !rig.scheduler.hasPendingPublish }
        #expect(rig.delivered.count == 2)
    }

    @Test func aForcedPublishThatWasNotDeliveredReportsIt() {
        let rig = Rig()
        rig.deliveryWorks = false
        #expect(rig.scheduler.publishForced(rig.capture(generation: 9)) == false)
        #expect(rig.scheduler.isOutOfDate)
        rig.deliveryWorks = true
        #expect(rig.scheduler.publishForced(rig.capture(generation: 10)) == true)
    }

    @Test func unchangedContentIsSentOncePollJitterBringsItNearTheInterval() async {
        let rig = Rig()
        rig.liveStream = true
        rig.scheduler.submit(.fresh)
        await waitUntil { !rig.scheduler.hasPendingPublish }
        #expect(rig.delivered.count == 1)

        // A poll landing a few seconds short of the 120 s interval still sends.
        rig.captureOffset = 110
        rig.scheduler.submit(.fresh)
        await waitUntil { !rig.scheduler.hasPendingPublish }
        #expect(rig.delivered.count == 2)
    }
}
#endif
