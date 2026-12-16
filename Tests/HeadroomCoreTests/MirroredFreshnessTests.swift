#if os(macOS)
import Foundation
import Testing
@testable import HeadroomCore

/// Mirror KTD6, R10–R12, AE4, AE5: host readings age on this Mac by the phone's
/// rule (`CompanionFreshnessRule`, app surface), with the host's `generatedAt` as the dim
/// clock and the Mac widget file stamped with it.
@MainActor
@Suite("Mirrored freshness")
struct MirroredFreshnessTests {
    nonisolated static let t0 = Date(timeIntervalSince1970: 2_000_000_000)
    /// max(15 min, 2 × 300 s): the app surface's threshold for the fixtures below.
    nonisolated static let threshold: TimeInterval = 15 * 60
    nonisolated static let hostSourceID = "8a0c7e6e-2f7b-4d2c-9a55-3f1f5a4b6c70"
    nonisolated static let mainKey = AccountKey(providerID: .claude, accountID: .primary)
    nonisolated static let extraKey = AccountKey(providerID: .claude, accountID: AccountID("work-2"))

    // MARK: Fixtures

    /// One Claude host: a live main account with a 5-hour window resetting `fiveHourResetIn`
    /// after publish and a weekly window three days out, plus an extra account whose weekly
    /// window the host already reports stale, observed `extraObservedAgo` before publish.
    static func content(
        generatedAt: Date = t0, firstSeen: Date? = nil, generation: Int64 = 7,
        fiveHourResetIn: TimeInterval = 4 * 3600, extraObservedAgo: TimeInterval = 20 * 60,
        spend: Bool = false
    ) throws -> CompanionResolvedContent {
        let bundle = try bundle(
            generatedAt: generatedAt, generation: generation, fiveHourResetIn: fiveHourResetIn,
            extraObservedAgo: extraObservedAgo, spend: spend)
        let resolution = CompanionSnapshotResolver.resolve(
            CompanionResolverInput(
                manifest: bundle.manifestData, providerKeys: bundle.providerPayloads, v3: nil,
                cache: .empty, now: firstSeen ?? generatedAt))
        return try #require(resolution.snapshot.content)
    }

    static func bundle(
        generatedAt: Date = t0, generation: Int64 = 7, fiveHourResetIn: TimeInterval = 4 * 3600,
        extraObservedAgo: TimeInterval = 20 * 60, spend: Bool = false
    ) throws -> DirectSyncSnapshotBundle {
        let wireNow = try #require(CompanionWireDate(date: generatedAt))
        let main = try CompanionAccountSummary(
            id: AccountID.primary.raw, title: "Main", planName: "Max", freshness: .live,
            capturedAt: wireNow,
            windows: [
                CompanionSlimWindow(
                    kind: .fiveHour, percentRemaining: 70, utilization: 30, resetKind: .scheduled,
                    resetDeadline: CompanionWireDate(date: generatedAt.addingTimeInterval(fiveHourResetIn))),
                CompanionSlimWindow(
                    kind: .weekly, percentRemaining: 40, utilization: 60, resetKind: .scheduled,
                    resetDeadline: CompanionWireDate(date: generatedAt.addingTimeInterval(3 * 86_400))),
            ])
        let extraObserved = try #require(CompanionWireDate(date: generatedAt.addingTimeInterval(-extraObservedAgo)))
        let extra = try CompanionAccountSummary(
            id: "work-2", title: "Work", planName: "Pro", freshness: .live, capturedAt: wireNow,
            windows: [
                CompanionSlimWindow(
                    kind: .weekly, percentRemaining: 12, utilization: 88, resetKind: .scheduled,
                    resetDeadline: CompanionWireDate(date: generatedAt.addingTimeInterval(2 * 86_400)),
                    freshness: .stale, observedAtOverride: extraObserved),
            ])
        let spendSummary = try spend
            ? CompanionSpendSummary(
                id: ProviderID.claude.raw, displayName: "Anthropic API", amount: 12, currency: "USD",
                periodLabel: "Dec", kind: .periodSpend, capturedAt: wireNow, freshness: .live)
            : nil
        let capture = CompanionPublishCapture(
            generation: generation, generatedAt: wireNow, status: .enabled,
            providers: [
                CompanionCapturedProvider(
                    providerID: ProviderID.claude.raw, mode: .subscription, mainAccount: main,
                    extraAccounts: [extra], apiSpend: spendSummary, effectiveIntervalSeconds: 300),
            ],
            providerOrder: [ProviderID.claude.raw], spendOrder: spend ? [ProviderID.claude.raw] : [],
            chosenIntervalSeconds: 300, display: CompanionDisplayBlock(),
            v3: WidgetSnapshotEnvelope.disabled(generatedAt: generatedAt))
        return try CompanionPublishImage.losslessDirectBundle(
            capture: capture, sourceID: hostSourceID, serverName: "Main Mac", macAppVersion: "1.9 (53)")
    }

    static func resolved(_ content: CompanionResolvedContent) -> CompanionResolvedSnapshot {
        CompanionResolvedSnapshot(state: .content(content))
    }

    /// A mirroring store with no paired manager, a manual clock and a recording widget file.
    @MainActor
    final class Rig {
        let clock: ManualClock
        let widgets = SpyWidgetExporter()
        let store: UsageStore
        private let suite = "headroom.mirrored-freshness.\(UUID().uuidString)"

        init(at start: Date = MirroredFreshnessTests.t0, localProviders: [any UsageProvider] = [], entersMirror: Bool = true) {
            let clock = ManualClock(start)
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            self.clock = clock
            store = UsageStore(
                providers: localProviders, preferences: Preferences(defaults: defaults), now: { clock.now },
                widgetExporter: widgets)
            if entersMirror { store.enterMirrorMode() }
        }


        var main: UsageSnapshot { store.snapshot(for: MirroredFreshnessTests.mainKey) }
        var extra: UsageSnapshot { store.snapshot(for: MirroredFreshnessTests.extraKey) }
    }

    /// Whether `body` assigns `mirroredState`.
    static func writesMirroredState(_ store: UsageStore, during body: () -> Void) -> Bool {
        let flag = WriteFlag()
        withObservationTracking { _ = store.mirroredState } onChange: { flag.wrote = true }
        body()
        return flag.wrote
    }

    final class WriteFlag: @unchecked Sendable { var wrote = false }

    private struct ImmediateCacheCoordinator: CompanionCacheCoordinating {
        func coordinate<T>(_ work: () -> T) -> T? { work() }
    }

    private final class UnavailableTokenStore: DirectSyncTokenStoring, @unchecked Sendable {
        func loadToken() -> DirectSyncTokenLookup { .unavailable }
        func saveToken(_ token: String) -> Bool { true }
        func deleteToken() -> Bool { true }
    }

    private final class SavedTokenStore: DirectSyncTokenStoring, @unchecked Sendable {
        func loadToken() -> DirectSyncTokenLookup { .found("mirror-token") }
        func saveToken(_ token: String) -> Bool { true }
        func deleteToken() -> Bool { true }
    }

    // MARK: AE4, AE5

    /// AE4 end to end: a paired Mac relaunches an hour after its last snapshot, with the host
    /// unreachable. The manager restores the snapshot cached on disk, and the bind that a
    /// launch runs projects it already aged, with the widget file on the host's stamp.
    @Test func aRelaunchFromTheDiskCacheWithTheHostUnreachableReadsAsLastRead() throws {
        let suite = "headroom.u5.relaunch.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("headroom-u5-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let profiles = DirectSyncProfileStore(defaults: defaults)
        profiles.save(DirectSyncPairedProfile(
            sourceID: Self.hostSourceID, deviceID: "travel-mac", serverName: "Main Mac",
            endpoints: [DirectSyncEndpoint(kind: .lanIP, baseURL: "http://127.0.0.1:9")]))
        let earlierLaunch = DirectSyncSnapshotStore(
            cache: CompanionSnapshotCache(
                storage: CompanionDirectoryCacheStorage(directory: directory),
                coordinator: ImmediateCacheCoordinator(),
                scope: DirectSyncAccountScope(profileStore: profiles)),
            profileStore: profiles, receiptDirectory: directory, now: { Self.t0 })
        let published = try #require(earlierLaunch.ingest(try Self.bundle())?.content)

        let relaunch = Self.t0.addingTimeInterval(60 * 60)
        let manager = MacDirectSyncMirrorManager(
            defaults: defaults, tokenStore: SavedTokenStore(), cacheDirectory: directory,
            deviceNameProvider: { "Travel Mac" }, now: { relaunch })
        #expect(manager.isPaired)
        #expect(manager.state == .offline)
        let rig = Rig(at: relaunch, entersMirror: false)
        rig.store.bindDirectSyncMirror(manager)

        #expect(rig.store.isMirroring)
        for snapshot in [rig.main, rig.extra] {
            guard case .stale = snapshot.freshness else {
                Issue.record("Expected a dimmed reading, got \(snapshot.freshness)")
                continue
            }
            #expect(Countdown.staleReadLabel(capturedAt: snapshot.capturedAt, now: relaunch) == "Last read 1 hr ago")
        }
        #expect(rig.widgets.exports.last?.generatedAt == published.generatedAt)
    }

    /// R12: a paired launch writes the Mac widget file once. Cached host content is that one
    /// write (never a waiting state first); with no cache the waiting state is. The launch
    /// path's `start()` re-entering mirror mode writes nothing more.
    @Test(arguments: [true, false])
    func aPairedLaunchExportsTheWidgetFileOnce(withCachedContent: Bool) async throws {
        let suite = "headroom.mirror.launch-export.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("headroom-launch-export-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let profiles = DirectSyncProfileStore(defaults: defaults)
        profiles.save(DirectSyncPairedProfile(
            sourceID: Self.hostSourceID, deviceID: "travel-mac", serverName: "Main Mac",
            endpoints: [DirectSyncEndpoint(kind: .lanIP, baseURL: "http://127.0.0.1:9")]))
        var published: CompanionResolvedContent?
        if withCachedContent {
            let earlierLaunch = DirectSyncSnapshotStore(
                cache: CompanionSnapshotCache(
                    storage: CompanionDirectoryCacheStorage(directory: directory),
                    coordinator: ImmediateCacheCoordinator(),
                    scope: DirectSyncAccountScope(profileStore: profiles)),
                profileStore: profiles, receiptDirectory: directory, now: { Self.t0 })
            published = try #require(earlierLaunch.ingest(try Self.bundle())?.content)
        }

        // An unreadable Keychain keeps the pairing and starts no stream, so `start()` stays
        // off the network.
        let manager = MacDirectSyncMirrorManager(
            defaults: defaults, tokenStore: UnavailableTokenStore(), cacheDirectory: directory,
            deviceNameProvider: { "Travel Mac" }, now: { Self.t0 })
        defer { manager.stopObserving() }
        #expect(manager.isPaired)
        let rig = Rig(at: Self.t0, entersMirror: false)
        rig.store.bindDirectSyncMirror(manager)

        #expect(rig.widgets.exports.count == 1)
        let launchExport = try #require(rig.widgets.exports.last)
        if let published {
            #expect(launchExport.generatedAt == published.generatedAt)
            #expect(!rig.store.isWaitingForMirroredContent)
        } else {
            #expect(rig.store.isWaitingForMirroredContent)
        }

        await rig.store.start()
        #expect(rig.store.isMirroring)
        #expect(rig.widgets.exports.count == 1)
    }

    /// AE4: a cached snapshot past the dim threshold, the app launching with the host
    /// unreachable: every account reads "Last read <age>" with its own capture time, and the
    /// widget file carries the host's own timestamp.
    @Test func cachedContentPastTheThresholdReadsAsLastReadAndTheWidgetFileCarriesTheHostStamp() throws {
        let cached = try Self.content()
        let rig = Rig(at: Self.t0.addingTimeInterval(60 * 60))
        rig.store.applyMirroredSnapshot(Self.resolved(cached))

        for snapshot in [rig.main, rig.extra] {
            guard case .stale = snapshot.freshness else {
                Issue.record("Expected a dimmed reading, got \(snapshot.freshness)")
                continue
            }
            #expect(snapshot.capturedAt == cached.generatedAt)
            #expect(Countdown.staleReadLabel(capturedAt: snapshot.capturedAt, now: rig.clock.now) == "Last read 1 hr ago")
            #expect(snapshot.windows.allSatisfy { !$0.freshness.isLive })
        }
        let envelope = try #require(rig.widgets.exports.last)
        #expect(envelope.generatedAt == cached.generatedAt)
        #expect(envelope.providers.first?.freshness != .live)
    }

    /// AE5: a window whose reset passed more than ten minutes ago with no newer reading is
    /// unavailable since its reset and shows no number.
    @Test func aWindowPastItsResetAndGraceIsUnavailableWithNoNumber() throws {
        let cached = try Self.content(fiveHourResetIn: 5 * 60)
        let rig = Rig(at: Self.t0.addingTimeInterval(5 * 60 + 11 * 60))
        rig.store.applyMirroredSnapshot(Self.resolved(cached))

        let fiveHour = try #require(rig.main.windows.first { $0.kind == .fiveHour })
        #expect(fiveHour.freshness == .unavailable(since: cached.generatedAt.addingTimeInterval(5 * 60)))
        #expect(fiveHour.freshness.isUnavailable)
        #expect(Countdown.unavailableLabel(for: fiveHour) == Countdown.noCurrentReading)
        let weekly = try #require(rig.main.windows.first { $0.kind == .weekly })
        #expect(!weekly.freshness.isUnavailable)
    }

    /// Inside the grace the number still shows.
    @Test func aWindowInsideThePastResetGraceKeepsItsNumber() throws {
        let cached = try Self.content(fiveHourResetIn: 5 * 60)
        let rig = Rig(at: Self.t0.addingTimeInterval(5 * 60 + 9 * 60))
        rig.store.applyMirroredSnapshot(Self.resolved(cached))
        let fiveHour = try #require(rig.main.windows.first { $0.kind == .fiveHour })
        #expect(fiveHour.freshness == .live)
    }

    // MARK: Connection state never dims

    /// R10, KTD6: content inside the threshold stays live while the host is unreachable; the
    /// connection state is shown separately.
    @Test func contentInsideTheThresholdStaysLiveWhileTheHostIsOffline() throws {
        let rig = Rig(at: Self.t0.addingTimeInterval(Self.threshold - 60))
        rig.store.mirroredConnectionState = .offline
        rig.store.applyMirroredSnapshot(Self.resolved(try Self.content()))
        #expect(rig.main.freshness == .live)
        #expect(rig.main.windows.allSatisfy { $0.freshness == .live })
    }

    // MARK: Host-reported freshness is preserved

    /// claude-partial-usage-window-freshness: a window the host already sent as stale keeps
    /// the observation time the host gave it, live or dimmed.
    @Test func aHostReportedStaleWindowKeepsItsOriginalObservationTime() throws {
        let cached = try Self.content(extraObservedAgo: 20 * 60)
        let observed = cached.generatedAt.addingTimeInterval(-20 * 60)
        for offset: TimeInterval in [60, 60 * 60] {
            let rig = Rig(at: Self.t0.addingTimeInterval(offset))
            rig.store.applyMirroredSnapshot(Self.resolved(cached))
            let weekly = try #require(rig.extra.windows.first)
            #expect(weekly.freshness == .stale(observedAt: observed))
            #expect(rig.extra.capturedAt == cached.generatedAt)
        }
    }

    // MARK: Non-content snapshots (KTD11)

    /// KTD11: a paused or unreadable snapshot keeps the previous content, aged by the clock.
    @Test(arguments: [CompanionResolvedState.paused, .unreadable, .waiting(nil), .accountScopeUnavailable])
    func aNonContentSnapshotKeepsThePreviousContentAged(_ state: CompanionResolvedState) throws {
        let cached = try Self.content()
        let rig = Rig()
        rig.store.applyMirroredSnapshot(Self.resolved(cached))
        #expect(rig.main.freshness == .live)

        rig.clock.advance(60 * 60)
        rig.store.applyMirroredSnapshot(CompanionResolvedSnapshot(state: state))
        #expect(rig.store.providerOrder == [.claude])
        guard case .stale = rig.main.freshness else {
            Issue.record("Expected the kept content aged, got \(rig.main.freshness)")
            return
        }
        #expect(rig.main.capturedAt == cached.generatedAt)
        #expect(rig.widgets.exports.last?.generatedAt == cached.generatedAt)
    }

    // MARK: Assign and export only on change

    /// KTD6: two identical snapshots are one store assignment and one widget export.
    @Test func twoIdenticalSnapshotsAssignOnceAndExportOnce() throws {
        let cached = try Self.content()
        let rig = Rig()
        let exportsBefore = rig.widgets.exports.count
        #expect(Self.writesMirroredState(rig.store) { rig.store.applyMirroredSnapshot(Self.resolved(cached)) })
        #expect(!Self.writesMirroredState(rig.store) { rig.store.applyMirroredSnapshot(Self.resolved(cached)) })
        #expect(rig.widgets.exports.count == exportsBefore + 1)
    }

    // MARK: The clock trigger

    /// KTD6: one task is armed for the dim moment; crossing it changes the projection once
    /// with no new snapshot, then the clock re-arms for the next moment (the 5-hour reset).
    @Test func crossingTheDimMomentChangesTheProjectionOnceWithNoNewSnapshot() throws {
        let cached = try Self.content()
        let rig = Rig()
        rig.store.applyMirroredSnapshot(Self.resolved(cached))
        let dimsAt = CompanionFreshnessRule.dimsAt(cached.freshness, surface: .app)
        #expect(rig.store.mirrorFreshnessDeadline == dimsAt)
        #expect(rig.store.mirrorFreshnessTask != nil)
        #expect(rig.main.freshness == .live)
        let exports = rig.widgets.exports.count

        rig.clock.advance(Self.threshold + 60)
        #expect(Self.writesMirroredState(rig.store) { rig.store.mirrorFreshnessClockDidFire() })
        #expect(!Self.writesMirroredState(rig.store) { rig.store.mirrorFreshnessClockDidFire() })
        guard case .stale = rig.main.freshness else {
            Issue.record("Expected the dimmed reading, got \(rig.main.freshness)")
            return
        }
        #expect(rig.widgets.exports.count == exports + 1)
        #expect(rig.widgets.exports.last?.generatedAt == cached.generatedAt)
        let reset = cached.generatedAt.addingTimeInterval(4 * 3600 + CompanionFreshnessRule.pastResetGrace)
        #expect(rig.store.mirrorFreshnessDeadline == reset)
    }

    /// KTD6: the armed task really fires at its moment (floored at one second).
    @Test func theArmedTaskFiresAtItsMoment() async throws {
        let cached = try Self.content()
        let dimsAt = CompanionFreshnessRule.dimsAt(cached.freshness, surface: .app)
        let rig = Rig(at: dimsAt.addingTimeInterval(-0.5))
        rig.store.applyMirroredSnapshot(Self.resolved(cached))
        #expect(rig.main.freshness == .live)
        rig.clock.advance(1)
        for _ in 0..<60 where rig.main.freshness == .live {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard case .stale = rig.main.freshness else {
            Issue.record("Expected the armed task to dim the reading, got \(rig.main.freshness)")
            return
        }
    }

    /// KTD6: a window the host sent with no reset and a dim moment already passed leave
    /// nothing to arm.
    @Test func nothingLeftToCrossArmsNoTask() throws {
        let cached = try Self.content(fiveHourResetIn: 5 * 60)
        let rig = Rig(at: Self.t0.addingTimeInterval(5 * 86_400))
        rig.store.applyMirroredSnapshot(Self.resolved(cached))
        #expect(rig.store.mirrorFreshnessDeadline == nil)
        #expect(rig.store.mirrorFreshnessTask == nil)
    }

    // MARK: Wake and popover open

    /// KTD6, R10: wake re-projects before any network result.
    @Test func wakeReprojectsBeforeAnyNetworkResult() throws {
        let cached = try Self.content()
        let rig = Rig()
        let manager = MacDirectSyncMirrorManager(defaults: UserDefaults(suiteName: "headroom.u5.wake.\(UUID())")!, isInert: true)
        rig.store.directSyncMirrorManager = manager
        rig.store.applyMirroredSnapshot(Self.resolved(cached))
        rig.clock.advance(60 * 60)
        #expect(rig.main.freshness == .live)

        rig.store.handleSystemWake()
        guard case .stale = rig.main.freshness else {
            Issue.record("Expected wake to age the reading, got \(rig.main.freshness)")
            return
        }
        #expect(rig.main.capturedAt == cached.generatedAt)
    }

    /// KTD6: the popover shows the reading's age as of this open.
    @Test func popoverOpenReprojects() throws {
        let rig = Rig()
        rig.store.applyMirroredSnapshot(Self.resolved(try Self.content()))
        rig.clock.advance(60 * 60)
        rig.store.refreshOnPopoverOpen()
        guard case .stale = rig.main.freshness else {
            Issue.record("Expected popover open to age the reading, got \(rig.main.freshness)")
            return
        }
    }

    // MARK: Waiting state (R11)

    /// R11: a paired Mac with no host content reports the waiting state and never a local
    /// reading, even one it holds live.
    @Test func aPairedStoreWithNoContentWaitsAndShowsNoLocalReading() async throws {
        let local = StubProvider(
            id: .claude, displayName: "Claude",
            snapshot: .live(.claude, windows: [UsageWindow(kind: .weekly, utilization: 10, resetsAt: Self.t0.addingTimeInterval(86_400))], at: Self.t0))
        let rig = Rig(localProviders: [local], entersMirror: false)
        await rig.store.refreshAll()
        #expect(rig.store.snapshot(for: .claude).freshness == .live)
        #expect(!rig.store.isWaitingForMirroredContent)

        rig.store.enterMirrorMode()
        #expect(rig.store.isWaitingForMirroredContent)
        #expect(rig.store.providerOrder.isEmpty)
        #expect(rig.store.snapshot(for: .claude).freshness == .pending)
        #expect(rig.store.snapshot(for: Self.mainKey).windows.isEmpty)

        rig.store.applyMirroredSnapshot(CompanionResolvedSnapshot(state: .paused))
        #expect(rig.store.isWaitingForMirroredContent)
        #expect(rig.store.providerOrder.isEmpty)

        rig.store.applyMirroredSnapshot(Self.resolved(try Self.content()))
        #expect(!rig.store.isWaitingForMirroredContent)
        #expect(rig.main.planLabel == "Max")
    }

    // MARK: Exit, re-entry, spend

    /// KTD10: exit drops the kept content and stops its clock.
    @Test func exitDropsTheContentAndStopsTheClock() throws {
        let rig = Rig()
        rig.store.applyMirroredSnapshot(Self.resolved(try Self.content()))
        let task = try #require(rig.store.mirrorFreshnessTask)
        rig.store.exitMirrorMode()?.cancel()
        rig.store.engine?.stop()
        #expect(task.isCancelled)
        #expect(rig.store.mirrorFreshnessTask == nil)
        #expect(rig.store.mirroredContent == nil)
        #expect(rig.store.mirroredState == .empty)
    }

    /// R12: re-entering mirror mode (the launch path does) never stamps the widget file with
    /// this Mac's clock.
    @Test func reenteringMirrorModeKeepsTheHostStampOnTheWidgetFile() throws {
        let cached = try Self.content()
        let rig = Rig(at: Self.t0.addingTimeInterval(30 * 60))
        rig.store.applyMirroredSnapshot(Self.resolved(cached))
        rig.store.enterMirrorMode()
        #expect(rig.widgets.exports.last?.generatedAt == cached.generatedAt)
    }

    /// KTD6: a dimmed host's API spend reads as last read too, with its own capture time.
    @Test func dimmedSpendReadsAsLastRead() throws {
        let cached = try Self.content(spend: true)
        let rig = Rig()
        rig.store.applyMirroredSnapshot(Self.resolved(cached))
        #expect(rig.store.apiSpendSnapshot(for: .claude).freshness == .live)
        rig.clock.advance(60 * 60)
        rig.store.handleSystemWake()
        let spend = rig.store.apiSpendSnapshot(for: .claude)
        guard case .stale = spend.freshness else {
            Issue.record("Expected dimmed spend, got \(spend.freshness)")
            return
        }
        #expect(spend.capturedAt == cached.generatedAt)
    }

    // MARK: Projector

    /// The phone's rule for a remembered row: its window hides at the reset, with no grace.
    @Test func aRememberedWindowHidesAtItsResetWithNoGrace() throws {
        let wire = try #require(CompanionWireDate(date: Self.t0))
        let remembered = try CompanionAccountSummary(
            id: "old", title: "Old", freshness: .stale, capturedAt: wire, needsAttention: false,
            windows: [
                CompanionSlimWindow(
                    kind: .weekly, percentRemaining: 50, resetKind: .scheduled,
                    resetDeadline: CompanionWireDate(date: Self.t0.addingTimeInterval(60)),
                    freshness: .stale, observedAtOverride: wire),
            ],
            isRemembered: true)
        let main = try CompanionAccountSummary(
            id: AccountID.primary.raw, title: "Main", freshness: .live, capturedAt: wire,
            windows: [CompanionSlimWindow(kind: .weekly, percentRemaining: 40, resetKind: .scheduled,
                resetDeadline: CompanionWireDate(date: Self.t0.addingTimeInterval(86_400)))])
        let capture = CompanionPublishCapture(
            generation: 1, generatedAt: wire, status: .enabled,
            providers: [CompanionCapturedProvider(
                providerID: ProviderID.claude.raw, mode: .subscription, mainAccount: main,
                extraAccounts: [remembered], apiSpend: nil, effectiveIntervalSeconds: 300)],
            providerOrder: [ProviderID.claude.raw], spendOrder: [], chosenIntervalSeconds: 300,
            display: CompanionDisplayBlock(), v3: WidgetSnapshotEnvelope.disabled(generatedAt: Self.t0))
        let bundle = try CompanionPublishImage.losslessDirectBundle(
            capture: capture, sourceID: Self.hostSourceID, serverName: "Main Mac")
        let content = try #require(CompanionSnapshotResolver.resolve(CompanionResolverInput(
            manifest: bundle.manifestData, providerKeys: bundle.providerPayloads, v3: nil,
            cache: .empty, now: Self.t0)).snapshot.content)

        #expect(CompanionMirrorProjector.nextTransition(in: content, after: Self.t0) == Self.t0.addingTimeInterval(60))
        let projected = CompanionMirrorProjector.project(content, now: Self.t0.addingTimeInterval(61))
        let key = AccountKey(providerID: .claude, accountID: AccountID("old"))
        let window = try #require(projected.snapshots[key]?.windows.first)
        #expect(window.freshness == .unavailable(since: Self.t0.addingTimeInterval(60)))
    }

    /// The dim clock is the host's: content first seen long after it was published dims at
    /// once (min(first seen, generatedAt + 10 min)), whatever the connection does.
    @Test func contentFirstSeenLateDimsOnTheHostClock() throws {
        let cached = try Self.content(firstSeen: Self.t0.addingTimeInterval(2 * 3600))
        let projected = CompanionMirrorProjector.project(cached, now: Self.t0.addingTimeInterval(2 * 3600))
        guard case .stale = projected.snapshots[Self.mainKey]?.freshness else {
            Issue.record("Expected a dimmed reading")
            return
        }
    }
}
#endif
