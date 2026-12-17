import Foundation
import Testing
@testable import HeadroomCore

/// DV-KTD2 / R1: a Devin countdown-derived deadline is held for the whole cycle through
/// `UsageContinuityPolicy.mergedSnapshot`, so it does not drift between polls or across a
/// relaunch, and an absolute reset is never held. Traces source → provider → continuity.
struct DevinContinuityTests {
    private static let anchor = Date(timeIntervalSince1970: 1_800_000_000)
    private static let key = AccountKey(providerID: .devin, accountID: .primary)

    private struct Stub: DevinUsageSource {
        let result: DevinCaptureResult
        func capture(home _: DevinAccountHome) async -> DevinCaptureResult { result }
    }

    /// A live Devin snapshot from a weekly `resets in <countdown>` panel, read at `at`.
    private func freshWeekly(countdown: String, used: Int, at: Date) async -> UsageSnapshot {
        let panel = """
        Usage
        Weekly \(used)% used · resets in \(countdown)
        No usage yet in this session.
        """
        guard case .usage(let parsed) = DevinUsageParser.parse(panel, now: at) else {
            fatalError("fixture panel did not parse")
        }
        let provider = DevinProvider(
            source: Stub(result: .usage(parsed, authPlanLabel: "Pro", email: nil)),
            home: .builtIn,
            now: { at }
        )
        return await provider.fetchSnapshot()
    }

    private func weeklyDeadline(_ snapshot: UsageSnapshot) -> Date? {
        snapshot.windows.first { $0.kind == .weekly }?.resetSchedule.deadline
    }

    private func merged(_ fresh: UsageSnapshot, prior: UsageSnapshot?, at: Date) -> UsageSnapshot {
        UsageContinuityPolicy.mergedSnapshot(fresh, with: prior, at: at)
    }

    // MARK: - KTD2 scenarios

    @Test func sameCountdownFiveMinutesLaterHoldsTheDeadline() async throws {
        let t0 = Self.anchor
        let first = await freshWeekly(countdown: "5d 10h", used: 20, at: t0)
        let prior = merged(first, prior: nil, at: t0)
        let d0 = try #require(weeklyDeadline(prior))

        let t1 = t0.addingTimeInterval(5 * 60)
        let second = await freshWeekly(countdown: "5d 10h", used: 20, at: t1)
        let held = merged(second, prior: prior, at: t1)
        #expect(weeklyDeadline(held) == d0)
    }

    @Test func oneHourLaterDecrementedCountdownHoldsTheDeadline() async throws {
        let t0 = Self.anchor
        let prior = merged(await freshWeekly(countdown: "5d 10h", used: 20, at: t0), prior: nil, at: t0)
        let d0 = try #require(weeklyDeadline(prior))

        let t1 = t0.addingTimeInterval(60 * 60)
        let next = await freshWeekly(countdown: "5d 9h", used: 20, at: t1)
        #expect(weeklyDeadline(merged(next, prior: prior, at: t1)) == d0)
    }

    @Test func dayToHourCrossoverHoldsTheDeadline() async throws {
        let t0 = Self.anchor
        let prior = merged(await freshWeekly(countdown: "1d 0h", used: 20, at: t0), prior: nil, at: t0)
        let d0 = try #require(weeklyDeadline(prior))

        let t1 = t0.addingTimeInterval(60) // one minute later: "23h 59m"
        let next = await freshWeekly(countdown: "23h 59m", used: 20, at: t1)
        #expect(weeklyDeadline(merged(next, prior: prior, at: t1)) == d0)
    }

    @Test func hourToMinuteCrossoverHoldsTheDeadline() async throws {
        let t0 = Self.anchor
        let prior = merged(await freshWeekly(countdown: "1h 0m", used: 20, at: t0), prior: nil, at: t0)
        let d0 = try #require(weeklyDeadline(prior))

        let t1 = t0.addingTimeInterval(60) // "59m"
        let next = await freshWeekly(countdown: "59m", used: 20, at: t1)
        #expect(weeklyDeadline(merged(next, prior: prior, at: t1)) == d0)
    }

    @Test func aLargeJumpStartsANewCycle() async throws {
        let t0 = Self.anchor
        let prior = merged(await freshWeekly(countdown: "2h 5m", used: 20, at: t0), prior: nil, at: t0)

        let t1 = t0.addingTimeInterval(5 * 60)
        let next = await freshWeekly(countdown: "6d 23h", used: 1, at: t1)
        let newEstimate = try #require(weeklyDeadline(next))
        #expect(weeklyDeadline(merged(next, prior: prior, at: t1)) == newEstimate)
    }

    @Test func noPriorUsesTheFreshEstimate() async throws {
        let fresh = await freshWeekly(countdown: "5d 10h", used: 20, at: Self.anchor)
        let estimate = try #require(weeklyDeadline(fresh))
        #expect(weeklyDeadline(merged(fresh, prior: nil, at: Self.anchor)) == estimate)
    }

    @Test func anAbsoluteResetIsNeverHeld() async throws {
        // Prior carries a countdown deadline; the fresh reading is an absolute UTC reset that
        // happens to sit within one hour of it. It must pass through unchanged, not be held.
        let t0 = Self.anchor
        let prior = merged(await freshWeekly(countdown: "5d 10h", used: 20, at: t0), prior: nil, at: t0)

        let absolutePanel = """
        Usage
        Weekly 20% used · resets Nov 8, 8:00 AM UTC
        No usage yet in this session.
        """
        guard case .usage(let parsed) = DevinUsageParser.parse(absolutePanel, now: t0) else {
            Issue.record("absolute panel did not parse"); return
        }
        #expect(parsed.windows.first?.resetIsCountdownDerived == false)
        let provider = DevinProvider(source: Stub(result: .usage(parsed, authPlanLabel: nil, email: nil)), home: .builtIn, now: { t0 })
        let fresh = await provider.fetchSnapshot()
        let absoluteDeadline = try #require(weeklyDeadline(fresh))
        let nearbyPrior = prior.replacingWindows(prior.windows.map {
            $0.withResetSchedule(.scheduled(absoluteDeadline.addingTimeInterval(-30 * 60)))
        })
        #expect(weeklyDeadline(merged(fresh, prior: nearbyPrior, at: t0)) == absoluteDeadline)
    }

    @Test func aRestoredPriorFirstLivePollHoldsTheRestoredDeadline() async throws {
        let t0 = Self.anchor
        let defaults = UserDefaults(suiteName: "devin-continuity-\(UUID().uuidString)")!
        let cache = UsageContinuityCache(defaults: defaults)

        let firstMerge = merged(await freshWeekly(countdown: "5d 10h", used: 20, at: t0), prior: nil, at: t0)
        let d0 = try #require(weeklyDeadline(firstMerge))
        cache.save(firstMerge, for: Self.key)

        // Relaunch: restore from the cache, then take the first live poll.
        let relaunch = t0.addingTimeInterval(30 * 60)
        let restored = UsageContinuityPolicy.restoredSnapshot(cache.load()[Self.key], for: .devin, at: relaunch)
        #expect(weeklyDeadline(restored) == d0) // the date survives persistence
        let live = await freshWeekly(countdown: "5d 9h", used: 20, at: relaunch)
        #expect(weeklyDeadline(merged(live, prior: restored, at: relaunch)) == d0)
    }

    // MARK: - Integration: a day of polls, one relaunch, one reminder, stable fingerprint

    @MainActor
    @Test func aDayOfDriftingPollsHoldsOneDeadlineFiresOnceAndKeepsTheFingerprintStable() async throws {
        let suite = "devin-day-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.setSurfaceEnabled(true, for: .devinSubscription)
        preferences.useItUpRemindersEnabled = true
        let rule = ReminderRule(amount: 6, unit: .days, threshold: 40)
        preferences.reminderRules = [rule]
        let cache = UsageContinuityCache(defaults: defaults)
        let ledger = UseItUpLedger(defaults: defaults)
        let poster = RecordingNotificationPoster()
        let clock = MutableDateSource(Self.anchor)
        let provider = MutableStubProvider(id: .devin, displayName: "Devin", snapshot: .pending(for: .devin))

        func launch() -> (store: UsageStore, notifications: NotificationCoordinator) {
            let coordinator = NotificationCoordinator(
                poster: poster, useItUpLedger: ledger,
                bankedResetBaseline: BankedResetNotificationBaseline(defaults: defaults))
            let store = UsageStore(
                providers: [provider], preferences: preferences, accountStorage: DemoAccountStorage(),
                continuityCache: cache, notificationCoordinator: coordinator, now: { clock.now() })
            return (store, coordinator)
        }
        var app = launch()
        // The real deadline is 50 minutes past an hour. The CLI truncates to whole hours;
        // estimates drift by 45 minutes between these quarter-hour polls of the same cycle.
        let actualReset = Self.anchor.addingTimeInterval(5 * 86_400 + 50 * 60)
        var heldDeadlines: [Date] = []
        var rawDeadlines: [Date] = []
        var heldFingerprints: [String] = []
        var rawFingerprints: [String] = []
        for index in 0...96 {
            let time = Self.anchor.addingTimeInterval(Double(index) * 15 * 60)
            clock.set(time)
            if index == 48 { app = launch() }
            let hours = Int(actualReset.timeIntervalSince(time) / 3_600)
            let fresh = await freshWeekly(countdown: "\(hours / 24)d \(hours % 24)h", used: 50, at: time)
            rawDeadlines.append(try #require(weeklyDeadline(fresh)))
            rawFingerprints.append(try fingerprint(fresh))
            provider.set(fresh)
            await app.store.refreshAll()
            await app.notifications.waitForPendingPosts()
            let merged = app.store.snapshot(for: Self.key)
            #expect(merged.freshness == .live)
            heldDeadlines.append(try #require(weeklyDeadline(merged)))
            heldFingerprints.append(try fingerprint(merged))
        }
        #expect(clock.now().timeIntervalSince(Self.anchor) == 86_400)
        #expect(heldDeadlines.count == 97)
        #expect(Set(heldDeadlines).count == 1)
        #expect(Set(heldFingerprints).count == 1)
        #expect(Set(rawFingerprints).count > 1)
        let rawSpread = rawDeadlines.map { abs($0.timeIntervalSince(rawDeadlines[0])) }.max() ?? 0
        #expect(rawSpread > UseItUpLedger.cycleTolerance)
        #expect(poster.posted.count == 1)
        let entry = try #require(ledger.entry(for: Self.key, windowID: "weekly"))
        #expect(entry.firedKeys == [rule.firingKey])
    }

    @MainActor
    @Test(arguments: [false, true])
    func aRelaunchOrFailurePastTheHeldResetKeepsTheCycleAnchor(_ failsInsteadOfRelaunching: Bool) async throws {
        let suite = "devin-reset-grace-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.setSurfaceEnabled(true, for: .devinSubscription)
        preferences.useItUpRemindersEnabled = true
        preferences.reminderRules = [ReminderRule(amount: 2, unit: .days, threshold: 40)]
        let cache = UsageContinuityCache(defaults: defaults)
        let ledger = UseItUpLedger(defaults: defaults)
        let poster = RecordingNotificationPoster()
        let clock = MutableDateSource(Self.anchor)
        let first = await freshWeekly(countdown: "1d 0h", used: 50, at: clock.now())
        let provider = MutableStubProvider(id: .devin, displayName: "Devin", snapshot: first)
        func launch() -> (store: UsageStore, notifications: NotificationCoordinator) {
            let coordinator = NotificationCoordinator(
                poster: poster, useItUpLedger: ledger,
                bankedResetBaseline: BankedResetNotificationBaseline(defaults: defaults))
            return (UsageStore(
                providers: [provider], preferences: preferences, accountStorage: DemoAccountStorage(),
                continuityCache: cache, notificationCoordinator: coordinator, now: { clock.now() }), coordinator)
        }
        var app = launch()
        await app.store.refreshAll()
        await app.notifications.waitForPendingPosts()
        #expect(poster.posted.count == 1)
        let held = try #require(weeklyDeadline(app.store.snapshot(for: Self.key)))
        // The coarse held estimate is 50 minutes before the real reset.
        clock.set(held.addingTimeInterval(10 * 60))
        if failsInsteadOfRelaunching {
            provider.set(.stale(for: .devin, reason: .transient("offline")))
            await app.store.refreshAll()
        } else { app = launch() }
        let retained = app.store.snapshot(for: Self.key)
        #expect(weeklyDeadline(retained) == held)
        #expect(retained.windows.first?.freshness.isUnavailable == true)
        provider.set(await freshWeekly(countdown: "40m", used: 50, at: clock.now()))
        await app.store.refreshAll()
        await app.notifications.waitForPendingPosts()
        #expect(weeklyDeadline(app.store.snapshot(for: Self.key)) == held)
        #expect(poster.posted.count == 1)
        // Unavailable anchors have a bounded grace, not another window lifetime.
        let late = UsageContinuityPolicy.restoredSnapshot(
            retained, for: .devin, at: held.addingTimeInterval(3_601))
        #expect(late.windows.isEmpty)
    }

    private func fingerprint(_ snapshot: UsageSnapshot) throws -> String {
        let account = try #require(CompanionPhoneProjection.account(
            id: .primary, title: "Devin", snapshot: snapshot, attention: nil))
        let payload = try CompanionProviderPayload(
            sourceID: "6f1c2c1e-1b7a-4d6b-9d55-8f6f3b8f2a01", providerID: "devin",
            payloadGeneration: 1, mode: .subscription, mainAccount: account)
        return CompanionPublishImage.fingerprint(payload)
    }
}
