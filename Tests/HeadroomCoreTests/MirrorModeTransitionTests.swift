#if os(macOS)
import Foundation
import Testing
@testable import HeadroomCore

/// Mirror plan U2 (KTD2, KTD8, KTD10; R5, R6, R9): entering mirror mode leaves nothing local
/// running or waiting, and leaving it restores local operation at once.
@MainActor
@Suite
struct MirrorModeTransitionTests {
    private static let observed = Date(timeIntervalSince1970: 1_790_000_000)
    private let claudeMain = AccountKey(providerID: .claude, accountID: .primary)
    private let claudeExtra = AccountKey(providerID: .claude, accountID: AccountID("side"))
    private let codexMain = AccountKey(providerID: .codex, accountID: .primary)
    private let codexExtra = AccountKey(providerID: .codex, accountID: AccountID("work"))

    // MARK: Doubles

    /// Counts fetches; `gate.suspendNextFetch()` holds the next one open. Claude rows share
    /// one serial lane, so a request behind a held probe stays queued.
    private final class GatedProvider: UsageProvider, @unchecked Sendable {
        let id: ProviderID
        let accountID: AccountID
        let displayName: String
        let pollingLane: ProviderPollingLane
        let gate = FetchGate()
        private let lock = NSLock()
        private var _count = 0
        private let snapshot: UsageSnapshot

        init(id: ProviderID, accountID: AccountID = .primary, snapshot: UsageSnapshot) {
            self.id = id
            self.accountID = accountID
            self.displayName = id.displayName
            self.pollingLane = id == .claude ? .serial("claude-cli") : .concurrent
            self.snapshot = snapshot
        }

        var count: Int { lock.withLock { _count } }

        func fetchSnapshot() async -> UsageSnapshot {
            lock.withLock { _count += 1 }
            await gate.enter()
            return snapshot
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var _value = false
        var value: Bool { lock.withLock { _value } }
        func set() { lock.withLock { _value = true } }
    }

    @MainActor private final class KeyLog {
        var keys: [AccountKey] = []
    }

    private final class InMemoryTokenStore: DirectSyncTokenStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var token: String?

        func loadToken() -> DirectSyncTokenLookup {
            lock.withLock { token.map(DirectSyncTokenLookup.found) ?? .notFound }
        }

        @discardableResult
        func saveToken(_ token: String) -> Bool {
            lock.withLock { self.token = token }
            return true
        }

        @discardableResult
        func deleteToken() -> Bool {
            lock.withLock { token = nil }
            return true
        }
    }

    /// Records every scheduled setup timer without running it.
    private final class HeldSetupScheduler: SetupRetryScheduling {
        private final class Entry: SetupRetryCancellation {
            func cancel() {}
        }

        func schedule(after delay: Duration, operation: @escaping @MainActor @Sendable () -> Void) -> any SetupRetryCancellation {
            Entry()
        }
    }

    private func freshDefaults() -> UserDefaults {
        let suite = "headroom.mirror-transition.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private static func weekly(_ id: ProviderID, used: Double, resetIn: TimeInterval = 5 * 3_600) -> UsageSnapshot {
        UsageSnapshot(
            providerID: id,
            windows: [UsageWindow(kind: .weekly, utilization: used, resetsAt: observed.addingTimeInterval(resetIn))],
            planLabel: "plus", capturedAt: observed, freshness: .live)
    }

    private func hostState() -> MirroredUsageState {
        let hostMain = ProviderAccount(id: .primary, providerID: .codex, label: "Host Main", isBuiltIn: true)
        return MirroredUsageState(
            sourceID: "host-source",
            generation: 4,
            generatedAt: Self.observed,
            providerOrder: [.codex],
            projections: [
                .codex: DisplayAccountsProjection(
                    providerID: .codex,
                    rows: [DisplayAccount(account: hostMain, kind: .engine)],
                    primaryKey: codexMain, mergeMap: [:]),
            ],
            snapshots: [codexMain: Self.weekly(.codex, used: 90)],
            apiSpendProviderOrder: [],
            apiSpendSnapshots: [:],
            displayNames: [.codex: "Codex"],
            apiSpendDisplayNames: [:],
            capabilities: [:],
            colabNextRefillDays: [:],
            displayBlock: nil)
    }

    private struct Harness {
        let store: UsageStore
        let poster: RecordingNotificationPoster
        let notifications: NotificationCoordinator
    }

    /// A store whose Codex reading is due for a use-it-up reminder, so a merge that slipped
    /// through would post a banner.
    private func harness(providers: [GatedProvider], accounts: [ProviderAccount]? = nil) -> Harness {
        let defaults = freshDefaults()
        let preferences = Preferences(defaults: defaults)
        preferences.useItUpRemindersEnabled = true
        let poster = RecordingNotificationPoster()
        let notifications = NotificationCoordinator(
            poster: poster, useItUpLedger: UseItUpLedger(defaults: defaults),
            bankedResetBaseline: BankedResetNotificationBaseline(defaults: defaults))
        let clock = MutableDateSource(Self.observed)
        let store = UsageStore(
            providers: providers, preferences: preferences, accounts: accounts,
            notificationCoordinator: notifications, now: { clock.now() })
        return Harness(store: store, poster: poster, notifications: notifications)
    }

    /// Lets queued main-actor work run until `condition` holds or the bound passes. Used
    /// where the behaviour under test is "this waiter is released": a regression hangs
    /// the waiter forever, and the bound turns that into a failure instead.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    // MARK: Entry (KTD2)

    /// Covers AE1. A full refresh in flight when pairing completes: the refresh ends (it
    /// does not wait on work mirror mode will never serve), Refresh is idle at once and
    /// stays idle, nothing merges and no banner posts.
    @Test func aFullRefreshInFlightAtEntryCompletesIdleWithNothingMerged() async {
        let main = GatedProvider(id: .claude, snapshot: Self.weekly(.claude, used: 73))
        let side = GatedProvider(id: .claude, accountID: claudeExtra.accountID, snapshot: Self.weekly(.claude, used: 73))
        let h = harness(providers: [main, side], accounts: [
            ProviderAccount(id: .primary, providerID: .claude, label: "Main", isBuiltIn: true),
            ProviderAccount(id: claudeExtra.accountID, providerID: .claude, label: "Side"),
        ])
        main.gate.suspendNextFetch()
        let finished = Flag()
        let refresh = Task { await h.store.refreshAll(); finished.set() }
        await main.gate.waitUntilStarted()
        #expect(h.store.isRefreshing)
        #expect(h.store.userRefreshRun != nil)

        h.store.enterMirrorMode()
        #expect(!h.store.isRefreshing)
        #expect(h.store.userRefreshRun == nil)
        #expect(h.store.refreshProgress == nil)
        #expect(!h.store.visibleRefreshWork.isInFlight)

        main.gate.release()
        // A regression leaves the refresh waiting forever; never await it then.
        guard await eventually({ finished.value }) else {
            Issue.record("The full refresh never completed after entry")
            return
        }
        await refresh.value
        await h.notifications.waitForPendingPosts()

        #expect(!h.store.isRefreshing)
        #expect(h.store.userRefreshRun == nil)
        #expect(!h.store.visibleRefreshWork.isInFlight)
        #expect(main.count == 1)
        #expect(side.count == 0)
        #expect(h.store.snapshots[claudeMain]?.freshness == .pending)
        #expect(h.store.snapshots[claudeExtra]?.freshness == .pending)
        #expect(h.poster.posted.isEmpty)
    }

    /// KTD2: a Check Now queued for a local extra behind a probe still running is withdrawn
    /// on entry, so whoever awaits it is released without that probe ever finishing.
    @Test func entryReleasesTheWaiterOfQueuedPriorityWorkForALocalExtra() async {
        let main = GatedProvider(id: .claude, snapshot: Self.weekly(.claude, used: 20))
        let side = GatedProvider(id: .claude, accountID: claudeExtra.accountID, snapshot: Self.weekly(.claude, used: 20))
        let h = harness(providers: [main, side], accounts: [
            ProviderAccount(id: .primary, providerID: .claude, label: "Main", isBuiltIn: true),
            ProviderAccount(id: claudeExtra.accountID, providerID: .claude, label: "Side"),
        ])
        main.gate.suspendNextFetch()
        h.store.refreshAccountNow(claudeMain)
        await main.gate.waitUntilStarted()
        let released = Flag()
        let waiter = Task { await h.store.refreshAccount(claudeExtra); released.set() }
        await Task.yield()
        #expect(!released.value)

        h.store.enterMirrorMode()
        guard await eventually({ released.value }) else {
            Issue.record("The queued request's waiter was never released")
            main.gate.release()
            return
        }
        #expect(!h.store.isRefreshing)

        main.gate.release()
        await waiter.value
        await h.store.scheduler.waitUntilLanesIdle()
        #expect(side.count == 0)
        #expect(h.store.snapshots[claudeExtra]?.freshness == .pending)
    }

    // MARK: Entry stops every open handoff (KTD8)

    /// An open sign-in handoff is stopped on entry: the coordinator slot is free again and
    /// the Terminal window's later exit asks for no check, so neither a local probe nor a
    /// host request follows. The app's Stop Waiting is used when it is wired.
    @Test func entryStopsEveryOpenHandoffAndItsLaterExitChecksNothing() async {
        let main = GatedProvider(id: .codex, snapshot: Self.weekly(.codex, used: 20))
        let work = GatedProvider(id: .codex, accountID: codexExtra.accountID, snapshot: Self.weekly(.codex, used: 20))
        let accounts = [
            ProviderAccount(id: .primary, providerID: .codex, label: "Main", isBuiltIn: true),
            ProviderAccount(id: codexExtra.accountID, providerID: .codex, label: "Work"),
        ]
        let h = harness(providers: [main, work], accounts: accounts)
        let refreshRequests = KeyLog()
        let store = h.store
        let coordinator = SetupSessionCoordinator(
            scheduler: HeldSetupScheduler(),
            prepare: { account, mode, purpose in
                .success(PreparedSetupHandoff(accountKey: account.key, mode: mode, purpose: purpose))
            },
            open: { _ in .success(()) },
            accountExists: { _ in true },
            requestRefresh: { key in
                refreshRequests.keys.append(key)
                store.refreshAccountNow(key, origin: .setupCheck)
            })
        store.attachSetupCoordinator(coordinator)
        let stoppedByApp = KeyLog()
        store.setupHandoffStopper = { account in
            stoppedByApp.keys.append(account.key)
            coordinator.forceCancel(account.key)
        }
        coordinator.restoreActiveHandoff(codexExtra, policy: .polled)
        #expect(coordinator.hasActiveHandoff(for: codexExtra))
        #expect(coordinator.accountsWithOpenSessions == [codexExtra])

        store.enterMirrorMode()

        #expect(stoppedByApp.keys == [codexExtra])
        #expect(!coordinator.hasActiveHandoff(for: codexExtra))
        #expect(coordinator.state(for: codexExtra) == .cancelled)
        #expect(coordinator.accountsWithOpenSessions.isEmpty)
        // The provider's exclusive login slot is free: another account's start is not blocked.
        coordinator.begin(for: accounts[0])
        #expect(coordinator.state(for: codexMain) != .blockedByProviderLogin(providerID: .codex, active: codexExtra))
        coordinator.forceCancel(codexMain)

        coordinator.handoffDidEnd(codexExtra, completion: .succeeded)
        await store.scheduler.waitUntilLanesIdle()
        #expect(refreshRequests.keys.isEmpty)
        #expect(work.count == 0)
        #expect(!store.isRefreshing)
    }

    /// Without the app's Stop Waiting wired (tests, harnesses), the coordinator is still
    /// stopped directly, and a setup check that reaches the store while mirroring is not
    /// turned into a request to the host.
    @Test func withoutTheAppHookEntryStillCancelsAndASetupCheckIsNotSentToTheHost() {
        let main = GatedProvider(id: .codex, snapshot: Self.weekly(.codex, used: 20))
        let h = harness(providers: [main])
        let coordinator = SetupSessionCoordinator(
            scheduler: HeldSetupScheduler(),
            prepare: { account, mode, purpose in
                .success(PreparedSetupHandoff(accountKey: account.key, mode: mode, purpose: purpose))
            },
            open: { _ in .success(()) },
            accountExists: { _ in true },
            requestRefresh: { _ in })
        h.store.attachSetupCoordinator(coordinator)
        coordinator.restoreActiveHandoff(codexMain, policy: .polled)

        h.store.enterMirrorMode()
        #expect(coordinator.state(for: codexMain) == .cancelled)
        #expect(!coordinator.hasActiveHandoff(for: codexMain))

        h.store.refreshAccountNow(codexMain, origin: .setupCheck)
        #expect(!h.store.isRefreshing)
        #expect(h.store.mirrorRefreshRequest == nil)
    }

    // MARK: Exit (KTD10)

    /// R6: Stop Mirroring runs the launch path at once: one full refresh, then the engine,
    /// with no popover call. Until the refresh lands, the kept local reading reads as last
    /// known rather than live. Afterwards every reader is local again.
    @Test func exitRunsOneFullRefreshThenInstallsTheEngineWithoutAPopoverCall() async throws {
        let main = GatedProvider(id: .codex, snapshot: Self.weekly(.codex, used: 20))
        let h = harness(providers: [main])
        await h.store.refreshAll()
        #expect(main.count == 1)
        #expect(h.store.snapshots[codexMain]?.freshness == .live)

        h.store.enterMirrorMode()
        h.store.mirroredState = hostState()
        #expect(h.store.snapshot(for: .codex).windows.first?.utilization == 90)

        main.gate.suspendNextFetch()
        let resume = try #require(h.store.exitMirrorMode())
        defer { h.store.engine?.stop() }
        await main.gate.waitUntilStarted()

        // Verification: readers are local, and due work is in flight.
        #expect(h.store.operatingMode == .local)
        #expect(h.store.mirroredState == .empty)
        #expect(h.store.probingAccounts.contains(codexMain))
        #expect(h.store.isRefreshing)
        #expect(h.store.displayAccounts(for: .codex).map(\.label) == ["Main"])
        let kept = h.store.snapshot(for: .codex)
        #expect(kept.windows.first?.utilization == 20)
        #expect(kept.freshness != .live)

        main.gate.release()
        await resume.value
        #expect(main.count == 2)
        #expect(h.store.engine != nil)
        #expect(h.store.snapshots[codexMain]?.freshness == .live)
        #expect(!h.store.isRefreshing)
    }

    /// The exit refresh is a new one. A local refresh the entry overtook may still be
    /// waiting on its probe; exit does not settle for joining that stale refresh, whose
    /// results are discarded.
    @Test func exitDoesNotJoinARefreshStartedBeforeEntry() async throws {
        let main = GatedProvider(id: .codex, snapshot: Self.weekly(.codex, used: 20))
        let h = harness(providers: [main])
        main.gate.suspendNextFetch()
        let stale = Task { await h.store.refreshAll() }
        await main.gate.waitUntilStarted()

        h.store.enterMirrorMode()
        let resume = try #require(h.store.exitMirrorMode())
        defer { h.store.engine?.stop() }
        main.gate.release()
        await stale.value
        await resume.value

        #expect(main.count == 2)
        #expect(h.store.snapshots[codexMain]?.freshness == .live)
        #expect(h.store.engine != nil)
    }

    /// Exit while this Mac's Refresh waits on the host: the request is dropped, Refresh
    /// settles with the local refresh, and a receipt or snapshot arriving late changes
    /// nothing.
    @Test func exitWithAMirroredRefreshPendingLeavesRefreshIdleAndIgnoresALateReceipt() async throws {
        let main = GatedProvider(id: .codex, snapshot: Self.weekly(.codex, used: 20))
        let h = harness(providers: [main])
        let manager = MacDirectSyncMirrorManager(defaults: freshDefaults(), isInert: true)
        h.store.bindDirectSyncMirror(manager)
        h.store.enterMirrorMode()
        let requestID = UUID().uuidString.lowercased()
        h.store.mirrorRefreshRequest = CheckNowRequestState(
            requestID: requestID, sourceID: UUID().uuidString.lowercased(), askedAt: Date(),
            largestLaneAccountCount: 1)
        h.store.isRefreshing = true

        let resume = try #require(h.store.exitMirrorMode())
        defer { h.store.engine?.stop() }
        #expect(h.store.mirrorRefreshRequest == nil)
        await resume.value
        #expect(!h.store.isRefreshing)

        let receipt = try CompanionReceipt(
            sourceID: UUID().uuidString.lowercased(), state: .running, requestIDs: [requestID],
            total: 1, completed: 0)
        manager.onCheckNowReceipt?(receipt)
        #expect(!h.store.isRefreshing)
        #expect(h.store.operatingMode == .local)
    }

    // MARK: Revocation notice (R6)

    @Test func revocationSetsANoticeNamingTheHostAndStopMirroringSetsNone() async throws {
        let main = GatedProvider(id: .codex, snapshot: Self.weekly(.codex, used: 20))
        let h = harness(providers: [main])
        defer { h.store.engine?.stop() }

        h.store.enterMirrorMode()
        await h.store.exitMirrorMode(.revoked(hostName: "Studio Mac"))?.value
        #expect(h.store.mirrorRevocationNotice == MirrorRevocationNotice(hostName: "Studio Mac"))
        h.store.dismissMirrorRevocationNotice()
        #expect(h.store.mirrorRevocationNotice == nil)

        h.store.enterMirrorMode()
        await h.store.exitMirrorMode(.revoked(hostName: "Studio Mac"))?.value
        #expect(h.store.mirrorRevocationNotice != nil)
        // Pairing again clears an old notice; stopping by hand sets none.
        h.store.enterMirrorMode()
        #expect(h.store.mirrorRevocationNotice == nil)
        await h.store.exitMirrorMode(.stopMirroring)?.value
        #expect(h.store.mirrorRevocationNotice == nil)
    }

    // MARK: Manager-driven transitions (R6, R9)

    private struct LoopbackHost {
        let server: DirectSyncServer
        let authStore: DirectSyncAuthStore
        let manager: MacDirectSyncMirrorManager
        let clock: MutableDateSource
        let cleanup: () -> Void
    }

    private func pairedLoopbackHost(store: UsageStore) async throws -> LoopbackHost {
        let suite = "headroom.mirror-transition.host.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("headroom-mirror-transition-\(UUID().uuidString)", isDirectory: true)
        let authStore = DirectSyncAuthStore()
        let grant = authStore.mintPairingGrant()
        let server = DirectSyncServer(
            sourceID: UUID().uuidString.lowercased(),
            authStore: authStore,
            policy: DirectSyncServer.Policy(
                allowLAN: true, tailscaleInterfaceNames: [], hasTailscaleRoute: false,
                advertisedEndpoints: [], serverName: "Main Studio Mac", macAppVersion: "1.9 (53)"),
            onCheckNow: { _ in DirectSyncCheckNowResponse(accepted: false, receipt: nil) })
        let port = try await server.start(port: 0)
        let clock = MutableDateSource(Self.observed)
        let manager = MacDirectSyncMirrorManager(
            defaults: defaults, tokenStore: InMemoryTokenStore(), cacheDirectory: directory,
            deviceNameProvider: { "Travel Mac" }, now: { clock.now() })
        store.bindDirectSyncMirror(manager)
        try await manager.pair(linkOrHost: DirectSyncPairingURL.buildPairingURL(
            host: "http://127.0.0.1:\(port)", code: grant.formattedCode))
        return LoopbackHost(server: server, authStore: authStore, manager: manager, clock: clock) {
            manager.stopObserving()
            server.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// R6: the host removing this device exits through the same local-first path and
    /// names the host in a notice.
    @Test func hostRevocationExitsAndNamesTheHost() async throws {
        let main = GatedProvider(id: .codex, snapshot: Self.weekly(.codex, used: 20))
        let h = harness(providers: [main])
        let host = try await pairedLoopbackHost(store: h.store)
        defer { host.cleanup(); h.store.engine?.stop() }
        #expect(h.store.isMirroring)
        #expect(main.count == 0)

        host.authStore.revokeAllDevices()
        _ = await host.manager.fetchSnapshotNow()

        #expect(!h.store.isMirroring)
        #expect(h.store.mirrorRevocationNotice == MirrorRevocationNotice(hostName: "Main Studio Mac"))
        #expect(await eventually { main.count == 1 })
    }

    /// R9: a host that stops answering leaves the Mac mirroring, however long it stays
    /// silent; only a pairing change ends mirror mode.
    @Test func anUnreachableHostNeverEndsMirrorMode() async throws {
        let main = GatedProvider(id: .codex, snapshot: Self.weekly(.codex, used: 20))
        let h = harness(providers: [main])
        let host = try await pairedLoopbackHost(store: h.store)
        defer { host.cleanup() }
        #expect(h.store.isMirroring)

        host.server.stop()
        for _ in 0..<3 {
            host.clock.set(host.clock.now().addingTimeInterval(30 * 24 * 3_600))
            _ = await host.manager.fetchSnapshotNow()
            _ = await host.manager.checkMacNow()
        }

        #expect(host.manager.state == .offline)
        #expect(h.store.isMirroring)
        #expect(h.store.mirrorRevocationNotice == nil)
        #expect(h.store.engine == nil)
        #expect(main.count == 0)
    }

    /// R6: Stop Mirroring through the manager exits with no notice.
    @Test func stopMirroringThroughTheManagerExitsWithNoNotice() async throws {
        let main = GatedProvider(id: .codex, snapshot: Self.weekly(.codex, used: 20))
        let h = harness(providers: [main])
        let host = try await pairedLoopbackHost(store: h.store)
        defer { host.cleanup(); h.store.engine?.stop() }

        await host.manager.unpair()

        #expect(!h.store.isMirroring)
        #expect(h.store.mirrorRevocationNotice == nil)
        #expect(await eventually { main.count == 1 })
    }
}
#endif
