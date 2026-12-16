#if os(macOS)
import Foundation
import Testing
@testable import HeadroomCore

/// Mirror KTD1, KTD2; R1, R4, R14, R22: one operating mode. Display readers follow
/// it, the engine list stays local, and local work cannot execute while mirroring.
@MainActor
@Suite
struct MirrorModeBoundaryTests {
    private let localCodex = AccountKey(providerID: .codex, accountID: .primary)
    private let hostCodexExtra = AccountKey(providerID: .codex, accountID: AccountID("host-work"))
    private let hostClaude = AccountKey(providerID: .claude, accountID: .primary)
    private let observed = Date(timeIntervalSince1970: 1_790_000_000)

    // MARK: Doubles

    /// Counts fetches; `gate.suspendNextFetch()` holds the next one open.
    private final class GatedCountingProvider: UsageProvider, @unchecked Sendable {
        let id: ProviderID
        let accountID: AccountID
        let displayName: String
        let gate = FetchGate()
        private let lock = NSLock()
        private var _count = 0
        private let snapshot: UsageSnapshot

        init(id: ProviderID, accountID: AccountID = .primary, snapshot: UsageSnapshot) {
            self.id = id
            self.accountID = accountID
            self.displayName = id.displayName
            self.snapshot = snapshot
        }

        var count: Int { lock.withLock { _count } }

        func fetchSnapshot() async -> UsageSnapshot {
            lock.withLock { _count += 1 }
            await gate.enter()
            return snapshot
        }
    }

    private func freshDefaults() -> UserDefaults {
        let suite = "headroom.mirror-boundary.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func weekly(_ id: ProviderID, used: Double, resetIn: TimeInterval = 5 * 24 * 3_600, at: Date? = nil) -> UsageSnapshot {
        let captured = at ?? observed
        return UsageSnapshot(
            providerID: id,
            windows: [UsageWindow(kind: .weekly, utilization: used, resetsAt: captured.addingTimeInterval(resetIn))],
            planLabel: "plus", capturedAt: captured, freshness: .live)
    }

    /// The host: Claude main, and Codex with an extra made main on the host, so the host's
    /// Codex display primary differs from this Mac's engine primary while `codex.primary`
    /// exists on both sides (the key collision KTD1 makes harmless). `codexPrimary` moves
    /// the host's Codex main back onto the colliding key.
    private func hostState(codexPrimary: AccountKey? = nil) -> MirroredUsageState {
        let hostCodexMain = ProviderAccount(id: .primary, providerID: .codex, label: "Host Main", isBuiltIn: true)
        let hostCodexWork = ProviderAccount(id: hostCodexExtra.accountID, providerID: .codex, label: "Host Work")
        let hostClaudeMain = ProviderAccount(id: .primary, providerID: .claude, label: "Host Claude", isBuiltIn: true)
        return MirroredUsageState(
            generatedAt: observed,
            providerOrder: [.claude, .codex],
            projections: [
                .codex: DisplayAccountsProjection(
                    providerID: .codex,
                    rows: [
                        DisplayAccount(account: hostCodexWork, kind: .engine),
                        DisplayAccount(account: hostCodexMain, kind: .engine),
                    ],
                    primaryKey: codexPrimary ?? hostCodexExtra, mergeMap: [:]),
                .claude: DisplayAccountsProjection(
                    providerID: .claude,
                    rows: [DisplayAccount(account: hostClaudeMain, kind: .engine)],
                    primaryKey: hostClaude, mergeMap: [:]),
            ],
            snapshots: [
                localCodex: weekly(.codex, used: 80),
                hostCodexExtra: weekly(.codex, used: 64),
                hostClaude: weekly(.claude, used: 25),
            ],
            apiSpendProviderOrder: [.claude],
            apiSpendSnapshots: [
                .claude: APISpendSnapshot(
                    providerID: .claude, displayName: "Anthropic API", amount: 7, currency: "usd",
                    periodLabel: APISpendPeriod.currentMonth.label, capturedAt: observed, freshness: .live),
            ],
            displayNames: [.claude: "Claude", .codex: "Codex"],
            apiSpendDisplayNames: [.claude: "Anthropic API"],
            capabilities: [.claude: ProviderCapabilityStatus(state: .available, observedAt: observed)],
            colabNextRefillDays: [:])
    }

    private func enterMirror(_ store: UsageStore, state: MirroredUsageState? = nil) {
        store.enterMirrorMode()
        store.mirroredState = state ?? hostState()
    }

    // MARK: The two lists

    /// KTD1: every reader, classified. Engine readers keep answering for this Mac's own
    /// accounts; display readers answer for the host, including on a colliding key.
    @Test func theEngineListStaysLocalWhileEveryDisplayReaderFollowsTheHost() async throws {
        let rig = DefaultLoginRig(extraLabels: ["Side"])
        await rig.read(rig.weeklyOnly(used: 10))
        let store = rig.store!
        let localSide = AccountKey(providerID: .codex, accountID: AccountID("side"))
        let localEngine = [localCodex, localSide]

        enterMirror(store)
        #expect(store.operatingMode == .mirroring)
        #expect(store.isMirroring)

        // Engine readers: local.
        #expect(store.accounts(for: .codex).map(\.key) == localEngine)
        #expect(store.accounts(for: .claude).isEmpty)
        #expect(store.primaryAccount(for: .codex)?.key == localCodex)
        #expect(store.schedulerIsPrimary(localCodex))
        #expect(!store.schedulerIsPrimary(hostCodexExtra))
        #expect(store.schedulerFreshness(for: localCodex) == .live)
        #expect(store.snapshots[localCodex]?.windows.first?.utilization == 10)

        // Display readers: the host.
        #expect(store.displayAccounts(for: .codex).map(\.label) == ["Host Work", "Host Main"])
        #expect(store.displayProjection(for: .claude).rows.map(\.key) == [hostClaude])
        #expect(store.displayPrimaryKey(for: .codex) == hostCodexExtra)
        #expect(store.snapshot(for: localCodex).windows.first?.utilization == 80)
        #expect(store.snapshot(for: .codex).windows.first?.utilization == 64)
        #expect(store.appDisplaySnapshot(for: .claude).windows.first?.utilization == 25)
        #expect(store.providerOrder == [.claude, .codex])
        #expect(store.apiSpendProviderOrder == [.claude])
        #expect(store.apiSpendSnapshot(for: .claude).amount == 7)
        #expect(store.displayCapability(for: .claude)?.state == .available)
        #expect(store.displayCapability(for: .codex) == nil)
        #expect(store.menuBarMeters.first?.summary.providerID == .codex)
        #expect(store.menuBarSummary.providerID == .codex)
        #expect(store.desktopAccountName(for: store.displayAccounts(for: .codex)[0].account) == "Host Work")

        // Colab: the host applied its own switch before publishing, so its balance and refill
        // day show although this Mac's switch is off.
        let hostAntigravity = AccountKey(providerID: .antigravity, accountID: .primary)
        let refill = observed.addingTimeInterval(3 * 86_400)
        let host = hostState()
        var colabSnapshots = host.snapshots
        colabSnapshots[hostAntigravity] = weekly(.antigravity, used: 20).withColabComputeUnits(42)
        store.mirroredState = MirroredUsageState(
            generatedAt: host.generatedAt, providerOrder: host.providerOrder, projections: host.projections,
            snapshots: colabSnapshots, apiSpendProviderOrder: host.apiSpendProviderOrder,
            apiSpendSnapshots: host.apiSpendSnapshots, displayNames: host.displayNames,
            apiSpendDisplayNames: host.apiSpendDisplayNames, capabilities: host.capabilities,
            colabNextRefillDays: [hostAntigravity: refill])
        #expect(!store.showsAntigravityColabCredits)
        #expect(store.appDisplaySnapshot(for: hostAntigravity).colabComputeUnits == 42)
        #expect(store.nextColabRefillDay(for: .primary) == refill)

        // Leaving restores every display reader to this Mac's own data.
        store.exitMirrorMode()
        #expect(store.operatingMode == .local)
        #expect(store.displayAccounts(for: .codex).map(\.key) == localEngine)
        #expect(store.displayPrimaryKey(for: .codex) == localCodex)
        #expect(store.snapshot(for: localCodex).windows.first?.utilization == 10)
        #expect(store.providerOrder == [.codex])
        #expect(store.appDisplaySnapshot(for: hostAntigravity).colabComputeUnits == nil)
        #expect(store.nextColabRefillDay(for: .primary) == nil)
    }

    // MARK: Execution gate (KTD2)

    /// R1: no route runs a local probe or spend fetch while mirroring, including calls that
    /// reach the scheduler directly and bypass the store's public entry points.
    @Test func noRouteStartsALocalProbeOrSpendFetchWhileMirroring() async {
        let preferences = Preferences(defaults: freshDefaults())
        let provider = GatedCountingProvider(id: .claude, snapshot: weekly(.claude, used: 10))
        let spend = CountingSpendProvider(id: .claude)
        let store = UsageStore(providers: [provider], apiSpendProviders: [spend], preferences: preferences)
        store.setSurfaceEnabled(true, for: .anthropicAPI)

        enterMirror(store)
        await store.refreshAll()
        await store.refreshAll(origin: .setupCheck)
        await store.refreshAPISpendOnly()
        store.dispatchDueNow()
        store.dispatchDueNow(for: .claude)
        store.setSurfaceEnabled(false, for: .claudeSubscription)
        store.setSurfaceEnabled(true, for: .claudeSubscription)
        store.scheduler.dispatchDue()
        store.scheduler.requestPriority(hostClaude)
        store.scheduler.markAllDue()
        store.scheduler.dispatchDue()
        await store.scheduler.waitUntilLanesIdle()

        #expect(provider.count == 0)
        #expect(spend.fetchCount == 0)
        #expect(!store.isRefreshing)

        // Control: the same calls run once the Mac is local again.
        store.exitMirrorMode()
        await store.refreshAll()
        await store.refreshAPISpendOnly()
        #expect(provider.count == 1)
        #expect(spend.fetchCount == 2)
    }

    private struct NotifyingHarness {
        let store: UsageStore
        let provider: GatedCountingProvider
        let poster: RecordingNotificationPoster
        let coordinator: NotificationCoordinator
        let widgets: SpyWidgetExporter
    }

    /// A Codex built-in whose next read is due for a use-it-up reminder.
    private func notifyingHarness() -> NotifyingHarness {
        let defaults = freshDefaults()
        let preferences = Preferences(defaults: defaults)
        preferences.useItUpRemindersEnabled = true
        let poster = RecordingNotificationPoster()
        let coordinator = NotificationCoordinator(
            poster: poster, useItUpLedger: UseItUpLedger(defaults: defaults),
            bankedResetBaseline: BankedResetNotificationBaseline(defaults: defaults))
        let clock = MutableDateSource(observed)
        let provider = GatedCountingProvider(id: .codex, snapshot: weekly(.codex, used: 73, resetIn: 5 * 3_600))
        let widgets = SpyWidgetExporter()
        let store = UsageStore(
            providers: [provider], preferences: preferences, notificationCoordinator: coordinator,
            now: { clock.now() }, widgetExporter: widgets)
        return NotifyingHarness(store: store, provider: provider, poster: poster, coordinator: coordinator, widgets: widgets)
    }

    /// AE1 at the boundary: a probe in flight when the mode changes is not killed; it
    /// finishes, its result does not merge, no reminder is evaluated, and nothing it
    /// produced is exported. The pill does not slosh for a host row while it runs.
    @Test func aProbeInFlightWhenMirroringBeginsFinishesUnmerged() async {
        let h = notifyingHarness()
        h.provider.gate.suspendNextFetch()
        let refresh = Task { await h.store.refreshAll() }
        await h.provider.gate.waitUntilStarted()
        #expect(h.store.probingAccounts.contains(localCodex))

        enterMirror(h.store, state: hostState(codexPrimary: localCodex))
        #expect(h.store.probingAccounts.contains(localCodex))
        #expect(h.store.menuBarUpdatingProviders.isEmpty)
        let exportsAtEntry = h.widgets.exports.count
        h.provider.gate.release()
        await refresh.value
        await h.coordinator.waitForPendingPosts()

        #expect(h.provider.count == 1)
        #expect(h.store.snapshots[localCodex]?.freshness == .pending)
        #expect(h.poster.posted.isEmpty)
        #expect(h.widgets.exports.count == exportsAtEntry)
    }

    /// The mode generation, not only the current mode, rejects the result: a probe that
    /// started before a mirror session that has already ended still does not merge.
    @Test func aProbeStartedBeforeAMirrorSessionThatEndedStillDoesNotMerge() async {
        let h = notifyingHarness()
        h.provider.gate.suspendNextFetch()
        let refresh = Task { await h.store.refreshAll() }
        await h.provider.gate.waitUntilStarted()
        let startedGeneration = h.store.modeGeneration

        enterMirror(h.store)
        // Mirror KTD10: exit runs its own launch-path refresh. Its read is held, so the
        // overtaken result is seen alone.
        let resume = h.store.exitMirrorMode()
        defer { h.store.engine?.stop() }
        #expect(h.store.modeGeneration != startedGeneration)
        h.provider.gate.release()
        h.provider.gate.suspendNextFetch()
        await refresh.value
        await h.coordinator.waitForPendingPosts()

        #expect(h.store.snapshots[localCodex]?.freshness == .pending)
        #expect(h.poster.posted.isEmpty)

        // The next local read, the exit's own, merges normally.
        await h.provider.gate.waitUntilStarted()
        h.provider.gate.release()
        await resume?.value
        await h.coordinator.waitForPendingPosts()
        #expect(h.provider.count == 2)
        #expect(h.store.snapshots[localCodex]?.freshness == .live)
        #expect(h.poster.posted.count == 1)
    }

    /// KTD2: `start()` rechecks the mode after its launch refresh and installs no engine.
    @Test func startSuspendedInItsLaunchRefreshInstallsNoEngineOnceMirroring() async {
        let h = notifyingHarness()
        h.provider.gate.suspendNextFetch()
        let start = Task { await h.store.start() }
        await h.provider.gate.waitUntilStarted()

        enterMirror(h.store)
        h.provider.gate.release()
        await start.value
        defer { h.store.engine?.stop() }

        #expect(h.store.engine == nil)
        #expect(h.store.snapshots[localCodex]?.freshness == .pending)
    }

    /// Mirror KTD10: a pairing that begins and ends inside the launch refresh discards what
    /// it read, and the exit's own `start()` returns at once because a start is running, so
    /// the running start reads again for the Mac that is local now and installs the engine.
    @Test func startReadsAgainWhenAMirrorSessionBeganAndEndedInsideItsLaunchRefresh() async {
        let h = notifyingHarness()
        h.provider.gate.suspendNextFetch()
        let start = Task { await h.store.start() }
        await h.provider.gate.waitUntilStarted()

        enterMirror(h.store)
        let resume = h.store.exitMirrorMode()
        h.provider.gate.release()
        await start.value
        await resume?.value
        defer { h.store.engine?.stop() }

        #expect(h.provider.count == 2)
        #expect(h.store.snapshots[localCodex]?.freshness == .live)
        #expect(h.store.engine != nil)
    }

    /// KTD2: a refused reading inside a user refresh is queued again only while local work
    /// runs. Mirror mode entered while it is held leaves no second read.
    @Test func anIdentityRefusalHeldWhileMirroringBeginsIsNotReadAgain() async {
        let probe = LaneProbe(
            id: .codex, accountID: .primary, lane: .concurrent, order: ProbeOrder(),
            result: { .identityUnreadable(for: .codex) })
        let store = UsageStore(
            providers: [probe], preferences: Preferences(defaults: freshDefaults()),
            accounts: [.builtIn(for: .codex)])
        probe.suspendNextFetch()
        let refresh = Task { await store.refreshAccount(localCodex) }
        await probe.waitUntilStarted()

        enterMirror(store)
        probe.release()
        await refresh.value
        await store.scheduler.waitUntilLanesIdle()

        #expect(probe.fetchCount == 1)
        #expect(store.scheduler.identityRefusalTotals[localCodex] == 1)
    }

    // MARK: Account mutators (R4, R21)

    @Test func everyAccountMutatorIsANoOpWhileMirroring() async throws {
        let rig = DefaultLoginRig(extraLabels: ["Side"])
        let side = AccountKey(providerID: .codex, accountID: AccountID("side"))
        await rig.read(rig.reading("aaaaaaaa"))
        rig.advance(120)
        rig.primary.set(rig.reading("bbbbbbbb"))
        await rig.store.refreshAccount(rig.key)
        let store = rig.store!
        let remembered = try #require(store.rememberedAccounts(for: .codex).first)
        let registryBefore = rig.registry.accounts(for: .codex)
        let engineBefore = store.accounts(for: .codex)
        let rememberedBefore = store.rememberedAccounts(for: .codex, includingHidden: true)

        enterMirror(store)
        #expect(!store.canAddAccount(for: .codex))
        #expect(!store.canPromoteAccount(side))
        #expect(!store.canStopTrackingBuiltInAccount(for: .codex))
        #expect(!store.canResetBuiltInAccount(for: .codex))
        #expect(store.addAccount(for: .codex, label: "New") == nil)
        store.renameAccount(side, to: "Renamed")
        #expect(!store.promoteAccount(side))
        #expect(await store.removeAccount(side) == .notAllowed)
        #expect(await store.stopTrackingBuiltInAccount(for: .codex) == .notAllowed)
        #expect(!store.renameRememberedAccount(remembered.key, to: "Renamed"))
        #expect(!store.removeRememberedAccount(remembered.key))

        #expect(rig.registry.accounts(for: .codex) == registryBefore)
        #expect(!rig.registry.isBuiltInHidden(for: .codex))
        #expect(store.accounts(for: .codex) == engineBefore)
        #expect(store.rememberedAccounts(for: .codex, includingHidden: true) == rememberedBefore)

        // Resume is a mutator too: a built-in stopped while local stays stopped.
        store.exitMirrorMode()
        #expect(await store.stopTrackingBuiltInAccount(for: .codex) == .removed)
        let stoppedRegistry = rig.registry.accounts(for: .codex)
        enterMirror(store)
        #expect(store.resumeTrackingBuiltInAccount(for: .codex) == nil)
        #expect(rig.registry.isBuiltInHidden(for: .codex))
        #expect(rig.registry.accounts(for: .codex) == stoppedRegistry)
    }

    // MARK: Local per-account preferences (R4)

    /// A renewal date typed on this Mac belongs to this Mac's account; the host's row with
    /// the same key never carries it into the Mac widget file.
    @Test func aLocalRenewalDateNeverReachesTheHostsRowWithTheSameKey() async throws {
        let rig = DefaultLoginRig()
        await rig.read(rig.weeklyOnly(used: 10))
        let renewal = Date(timeIntervalSince1970: 1_800_000_000)
        Preferences(defaults: rig.defaults).setRenewalDate(renewal, for: .codex)

        rig.store.exportWidgetSnapshot()
        let local = try #require(rig.widgets.exports.last?.providers.first { $0.id == "codex" })
        #expect(local.renewalDate == renewal)

        enterMirror(rig.store)
        rig.store.exportWidgetSnapshot()
        let mirrored = try #require(rig.widgets.exports.last?.providers.first { $0.id == "codex" })
        #expect(mirrored.renewalDate == nil)
        #expect(mirrored.windows.first?.percentRemaining == 36)
    }

    // MARK: Mirror's own display settings (R22)

    /// The host decides which providers exist; the mirror's saved pills are kept. A saved
    /// pill for a provider the host lacks is skipped and is still saved after exit.
    @Test func aSavedPillForAProviderTheHostLacksIsSkippedAndKept() {
        let preferences = Preferences(defaults: freshDefaults())
        let store = UsageStore(
            providers: [
                StubProvider(id: .claude, displayName: "Claude", snapshot: weekly(.claude, used: 10)),
                StubProvider(id: .codex, displayName: "Codex", snapshot: weekly(.codex, used: 10)),
            ],
            preferences: preferences)
        store.setMenuBarFillSource(.providers([.claude, .codex]))
        store.moveMenuBarProvider(.codex, before: .claude)
        let savedSource = preferences.menuBarFillSource
        let savedOrder = preferences.menuBarProviderOrder

        var hostOnlyCodex = hostState()
        hostOnlyCodex = MirroredUsageState(
            generatedAt: hostOnlyCodex.generatedAt, providerOrder: [.codex],
            projections: hostOnlyCodex.projections.filter { $0.key == .codex },
            snapshots: hostOnlyCodex.snapshots.filter { $0.key.providerID == .codex },
            apiSpendProviderOrder: [], apiSpendSnapshots: [:], displayNames: hostOnlyCodex.displayNames,
            apiSpendDisplayNames: [:], capabilities: [:], colabNextRefillDays: [:])
        enterMirror(store, state: hostOnlyCodex)

        #expect(store.selectedMenuBarProviders == [.codex])
        #expect(store.menuBarMeters.map(\.summary.providerID) == [.codex])
        #expect(store.menuBarMeters.first?.summary.text == "36%")

        store.exitMirrorMode()
        #expect(preferences.menuBarFillSource == savedSource)
        #expect(preferences.menuBarProviderOrder == savedOrder)
        #expect(store.selectedMenuBarProviders == [.codex, .claude])
    }
}

private extension DefaultLoginRig {
    /// A live Codex reading with one weekly window and no identity outcome.
    func weeklyOnly(used: Double) -> UsageSnapshot {
        UsageSnapshot(
            providerID: providerID,
            windows: [UsageWindow(kind: .weekly, utilization: used, resetsAt: Self.start.addingTimeInterval(5 * 24 * 3_600))],
            planLabel: "plus", capturedAt: clock.now(), freshness: .live)
    }
}
#endif
