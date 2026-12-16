import Foundation
import Testing
@testable import HeadroomCore
@testable import Headroom

/// Mirror plan U10 (R6, R14, R21, R22, R26): what Settings offers and reads while this Mac
/// mirrors another. Driven through presentation seams; nothing renders.
@MainActor
@Suite(.sharedAppState, .serialized)
struct MirrorSettingsLimitsTests {
    private struct Fixture {
        let store: UsageStore
        let defaults: UserDefaults
        let suiteName: String

        func cleanup() {
            defaults.removePersistentDomain(forName: suiteName)
        }
    }

    private let claudeMain = AccountKey(providerID: .claude, accountID: .primary)
    private let observed = Date(timeIntervalSince1970: 1_790_000_000)

    private func makeFixture() -> Fixture {
        let suiteName = "co.zantos.headroom.mirror-settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let store = UsageStore(
            providers: [
                DemoUsageProvider(id: .claude, displayName: "Claude", snapshot: DemoFixture.claudeSnapshot),
                DemoUsageProvider(id: .codex, displayName: "Codex", snapshot: DemoFixture.codexSnapshot),
            ],
            preferences: Preferences(defaults: defaults)
        )
        return Fixture(store: store, defaults: defaults, suiteName: suiteName)
    }

    /// The host's Claude main shares the local main's key (`primary`) and is signed in to a
    /// different account, so any reader that pairs local accounts with display snapshots
    /// would read the host's email under the local row.
    private func hostState() -> MirroredUsageState {
        let hostClaude = ProviderAccount(id: .primary, providerID: .claude, label: "Host Claude", isBuiltIn: true)
        return MirroredUsageState(
            sourceID: "host-source",
            generation: 1,
            generatedAt: observed,
            providerOrder: [.claude],
            projections: [
                .claude: DisplayAccountsProjection(
                    providerID: .claude,
                    rows: [DisplayAccount(account: hostClaude, kind: .engine)],
                    primaryKey: claudeMain, mergeMap: [:]),
            ],
            snapshots: [claudeMain: DemoFixture.claudeSnapshot.withAccountEmail("host@example.com")],
            apiSpendProviderOrder: [],
            apiSpendSnapshots: [:],
            displayNames: [.claude: "Claude"],
            apiSpendDisplayNames: [:],
            capabilities: [:],
            colabNextRefillDays: [:],
            displayBlock: nil
        )
    }

    /// Exit runs the launch path; the engine it installs is stopped so no timer outlives the test.
    private func exitMirror(_ store: UsageStore, _ reason: MirrorExitReason = .stopMirroring) async {
        await store.exitMirrorMode(reason)?.value
        store.engine?.stop()
    }

    private func enterMirror(_ store: UsageStore, hostName: String? = "Studio") {
        store.enterMirrorMode()
        store.mirroredState = hostState()
        store.mirroredMacName = hostName
    }

    // MARK: R21: account management

    /// The Accounts pane swaps every account control (add, remove, rename, Make Main, the
    /// "…" menus, remembered rows, the provider switch) for one notice while mirroring.
    @Test func accountsPaneOffersNoAccountControlsWhileMirroring() async {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        #expect(AccountsPaneContent.resolve(fixture.store) == .accounts)

        enterMirror(fixture.store)

        #expect(AccountsPaneContent.resolve(fixture.store) == .mirroring(
            "Showing accounts from Studio over Tailscale. Manage accounts on that Mac, or stop mirroring in Widgets & iPhone."))
        let key = claudeMain
        #expect(!fixture.store.canAddAccount(for: .claude))
        #expect(!fixture.store.canPromoteAccount(key))
        #expect(!fixture.store.canStopTrackingBuiltInAccount(for: .claude))
        #expect(!fixture.store.renameRememberedAccount(key, to: "Renamed"))
        #expect(!fixture.store.removeRememberedAccount(key))

        await exitMirror(fixture.store)
        #expect(AccountsPaneContent.resolve(fixture.store) == .accounts)
    }

    @Test func showingFromCopyNamesTheHostOrTheMainMac() {
        #expect(SettingsCopy.mirroringAccounts(hostName: nil)
            == "Showing accounts from your main Mac over Tailscale. Manage accounts on that Mac, or stop mirroring in Widgets & iPhone.")
        #expect(SettingsCopy.mirroringAPISpend(hostName: "Studio")
            == "Showing API spend from Studio over Tailscale. Manage API keys on that Mac, or stop mirroring in Widgets & iPhone.")
        #expect(SettingsCopy.mirroringTileTitle == "Mirroring another Mac")
    }

    // MARK: Wrong-list readers

    /// The duplicate-login scan compares local accounts only. While mirroring it does not run
    /// and its fingerprint never reads the host's snapshot under the colliding `primary` key.
    @Test func duplicateLoginScanNeverReadsHostSnapshots() {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        fixture.store.snapshots[claudeMain] = DemoFixture.claudeSnapshot.withAccountEmail("local@example.com")
        #expect(ClaudeDuplicateLoginScan.fingerprint(fixture.store).contains("local@example.com"))
        #expect(ClaudeDuplicateLoginScan.scanInput(fixture.store)?.accounts.map(\.key) == [claudeMain])

        enterMirror(fixture.store)

        #expect(fixture.store.snapshot(for: claudeMain).accountEmail == "host@example.com")
        #expect(ClaudeDuplicateLoginScan.scanInput(fixture.store) == nil)
        let mirroringFingerprint = ClaudeDuplicateLoginScan.fingerprint(fixture.store)
        #expect(!mirroringFingerprint.contains("host@example.com"))
        #expect(!mirroringFingerprint.contains("local@example.com"))
    }

    /// The first-open pane does not judge local accounts by the host's readings. A mirroring
    /// Mac has nothing to set up here, so it never opens on Accounts.
    @Test func openingPaneIgnoresHostReadingsAndSkipsAccountsWhileMirroring() {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        #expect(!SettingsView.hasSignedInAccount(in: fixture.store))

        enterMirror(fixture.store)
        #expect(fixture.store.snapshot(for: claudeMain).freshness == .live)
        #expect(SettingsView.hasSignedInAccount(in: fixture.store))
    }

    // MARK: R6: revocation says why, once

    @Test func revocationShowsOneNoticeInsteadOfTheManagersError() {
        let managerError = "This Mac is no longer paired with the host Mac. Pair again to resume mirroring."
        let notice = MirrorRevocationNotice(hostName: "Studio")
        #expect(MirrorTileMessage.resolve(
            localError: nil, linkFailure: nil, managerError: managerError, managerState: .revoked, notice: notice)
            == .revocation("Studio unpaired this Mac. Headroom shows this Mac’s own usage again."))
        // Dismissed: the manager's copy of the same why does not come back.
        #expect(MirrorTileMessage.resolve(
            localError: nil, linkFailure: nil, managerError: managerError, managerState: .revoked, notice: nil)
            == MirrorTileMessage.none)
        // A newer pairing attempt's error wins over the notice.
        #expect(MirrorTileMessage.resolve(
            localError: "That pairing code expired.", linkFailure: nil, managerError: managerError,
            managerState: .revoked, notice: notice) == .error("That pairing code expired."))
        #expect(MirrorTileMessage.resolve(
            localError: nil, linkFailure: "Link failed.", managerError: nil, managerState: .unpaired, notice: nil)
            == .error("Link failed."))
        #expect(MirrorTileMessage.resolve(
            localError: nil, linkFailure: nil, managerError: "Offline.", managerState: .offline, notice: nil)
            == .error("Offline."))
        #expect(MirrorTileMessage.resolve(
            localError: nil, linkFailure: nil, managerError: "", managerState: .offline, notice: nil)
            == MirrorTileMessage.none)
    }

    @Test func revocationNoticeIsTheStoresAndDismisses() async {
        let fixture = makeFixture()
        defer { fixture.cleanup() }
        enterMirror(fixture.store)
        await exitMirror(fixture.store, .revoked(hostName: "Studio"))
        #expect(fixture.store.mirrorRevocationNotice == MirrorRevocationNotice(hostName: "Studio"))
        fixture.store.dismissMirrorRevocationNotice()
        #expect(fixture.store.mirrorRevocationNotice == nil)
    }
}
