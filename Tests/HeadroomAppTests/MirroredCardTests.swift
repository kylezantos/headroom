import Foundation
import HeadroomCore
import Testing
@testable import Headroom

/// Mirror plan U8 (KTD7, KTD8, R14, R15): a mirrored card shows the host's state and nothing
/// local. These pin the decisions that pick a card's body (capability notice, setup shells,
/// Compact fallback) without rendering; the `mirrored` render scenario arrives with U11.
@MainActor
@Suite(.sharedAppState, .serialized)
struct MirroredCardTests {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)
    private let claude = ProviderAccount.builtIn(for: .claude)

    private func entry(_ freshness: Freshness, account: ProviderAccount? = nil) -> ProviderAccountEntry {
        let account = account ?? claude
        let window = UsageWindow(kind: .weekly, utilization: 60, resetsAt: now.addingTimeInterval(86_400))
        return ProviderAccountEntry(account: account, snapshot: UsageSnapshot(
            providerID: account.providerID, windows: freshness == .pending ? [] : [window], planLabel: "Max",
            capturedAt: freshness == .pending ? nil : now, freshness: freshness))
    }

    private let localMissing = ProviderCapabilityStatus(state: .confirmedAbsent, observedAt: Date())

    /// Host reports workspace approval on an account: the card says so, typed and pointed at
    /// the host, never "sign in again", and no setup shell or local recovery is chosen.
    @Test func workspaceApprovalIsTheHostsSentence() {
        let approval = entry(.stale(.needsReauth("Approve Headroom’s folder on your main Mac")))
        let body = MirroredCardRecipe.accountBody(
            snapshot: approval.snapshot, attention: .workspaceApproval, title: "Personal", isRemembered: false)
        #expect(body == .hostStatus("Approve Headroom’s folder on your main Mac", keepsMeters: true))
        guard case .hostStatus(let text, _) = body else { return }
        #expect(!text.localizedCaseInsensitiveContains("sign in"))
        #expect(ProviderCardView.notice(
            providerID: .claude, entries: [approval], capabilityStatus: nil, isMirrored: true) == nil)
        // The same snapshot on a local card would take the sign-in route.
        #expect(AccountSectionContent(freshness: approval.snapshot.freshness, kind: .engine) == .signIn(
            .needsReauth("Approve Headroom’s folder on your main Mac")))
    }

    /// Host reports a missing CLI: the card shows the host's state as status. It is never the
    /// local install or sign-in recovery, even when this Mac's own CLI is missing too.
    @Test func aMissingCLIOnTheHostIsStatusWithNoLocalRecovery() {
        let entries = [entry(.pending)]
        let mirrored = ProviderCardView.notice(
            providerID: .claude, entries: entries, capabilityStatus: localMissing,
            isMirrored: true, hostCapabilityAttention: .cliMissing)
        #expect(mirrored == .hostStatus("Install the official CLI on your main Mac"))
        // Control: the local card offers its recovery for the same verdict.
        guard case .recovery = ProviderCardView.notice(
            providerID: .claude, entries: entries, capabilityStatus: localMissing) else {
            Issue.record("expected the local recovery notice")
            return
        }
    }

    /// Local capability says Claude is missing and the host's Claude is live: the mirrored card
    /// has no notice, draws one whole card and shows live meters.
    @Test func localCapabilityNeverReachesAMirroredCard() {
        let live = [entry(.live)]
        #expect(ProviderCardView.notice(
            providerID: .claude, entries: live, capabilityStatus: localMissing, isMirrored: true) == nil)
        let slots = ProviderCardView.columnSlots(
            providerID: .claude, entries: live, capabilityStatus: localMissing, isMirrored: true)
        #expect(slots.map(\.id) == [ProviderCardView.wholeCardSlotID(.claude)])
        #expect(slots.allSatisfy { $0.headerID == nil })
        #expect(MirroredCardRecipe.accountBody(
            snapshot: live[0].snapshot, attention: nil, title: "Personal", isRemembered: false)
            == .meters(dimmed: false))
    }

    /// A local setup session exists for `claude.primary` and the host's `claude.primary` is
    /// live: the card's session reads are bypassed at its entry, so no setup shell, Stop
    /// Waiting or Compact fallback is chosen, and the body is live meters.
    @Test func aLocalSetupSessionNeverReachesAMirroredCard() async {
        let suite = "headroom.mirrored-card.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UsageStore(providers: [], preferences: Preferences(defaults: defaults))
        let coordinator = SetupSessionCoordinator(
            retryDelays: [.seconds(60)],
            prepare: { account, mode in .success(PreparedSetupHandoff(accountKey: account.key, mode: mode)) },
            open: { _ in .success(()) },
            accountExists: { [claude] in $0 == claude.key },
            requestRefresh: { _ in }
        )
        SetupSessions.configureDemo(
            store: store, coordinator: coordinator, now: { Date() }, cancellationCleanup: { _, _ in })
        defer { SetupSessions.tearDownDemo(coordinator: coordinator, keys: [claude.key]) }
        coordinator.beginReset(for: claude)
        for _ in 0..<20 { await Task.yield() }

        let local = CardSetupSessions(isBypassed: false)
        #expect(local.state(for: claude) == .waiting(attempt: 0))
        #expect(local.isWaiting(for: claude))
        #expect(local.offersStopWaiting(for: claude))
        #expect(local.needsStandardSection(claude))

        let mirrored = CardSetupSessions(isBypassed: true)
        #expect(mirrored.state(for: claude) == .idle)
        #expect(!mirrored.isWaiting(for: claude))
        #expect(!mirrored.hasActiveHandoff(for: claude))
        #expect(mirrored.waitingPhase(for: claude) == nil)
        #expect(mirrored.failureMessage(for: claude) == nil)
        #expect(mirrored.claimConnectedPayoff(for: claude) == nil)
        #expect(!mirrored.needsStandardSection(claude))

        let live = [entry(.live)]
        #expect(providerCardStopWaitingAccount(entries: live, offersStopWaiting: mirrored.offersStopWaiting(for:)) == nil)
        #expect(providerCardStopWaitingAccount(entries: live, offersStopWaiting: local.offersStopWaiting(for:)) == claude)
        // KTD12's Claude shell takes the card whenever the session owns the surface; a bypassed
        // read never does.
        #expect(!setupSessionOwnsSurface(for: mirrored.state(for: claude)))
        #expect(setupSessionOwnsSurface(for: local.state(for: claude)))
        #expect(ProviderCardView.compactColumns(
            entries: live, showsCodexSparkCounters: false, isMirrored: true) == [.weekly])
        #expect(ProviderCardView.compactColumns(entries: live, showsCodexSparkCounters: false) == nil)
        #expect(MirroredCardRecipe.accountBody(
            snapshot: live[0].snapshot, attention: nil, title: claude.label, isRemembered: false)
            == .meters(dimmed: false))
    }
}
