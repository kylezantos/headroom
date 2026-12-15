import Foundation
import Testing
@testable import HeadroomCore

/// The iPhone Usage screen's pill strip: one pill per provider, from its main account's
/// tightest window that still shows a number on the card below.
struct PhoneMenuBarStripModelTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func aPillShowsTheMainAccountsTightestWindow() {
        let claude = provider("claude", windows: [
            window(.fiveHour, remaining: 80), window(.weekly, remaining: 42),
        ])
        let left = pill(claude, mode: .remaining)
        #expect(left.percentRemaining == 42)
        #expect(left.percentageText == "42%")
        #expect(left.severity == UsageSeverity(percentRemaining: 42))
        #expect(left.vesselLevel == 0.42)
        #expect(pill(claude, mode: .used).percentageText == "58%")
    }

    @Test func everyProviderGetsOnePillInOrder() {
        let content = [
            provider("claude", windows: [window(.fiveHour, remaining: 10)]),
            provider("codex", windows: [window(.weekly, remaining: 90)]),
        ]
        let pills = content.map { pill($0, mode: .remaining) }
        #expect(pills.map(\.providerID) == ["claude", "codex"])
    }

    /// The card hides a number ten minutes past its reset, so the pill must not show it.
    @Test func aWindowPastItsResetNeverFeedsThePill() {
        let passed = window(.fiveHour, remaining: 3, resetAt: now.addingTimeInterval(-3_600))
        let both = provider("claude", windows: [passed, window(.weekly, remaining: 60)])
        #expect(pill(both, mode: .remaining).percentRemaining == 60)

        let only = pill(provider("claude", windows: [passed]), mode: .remaining)
        #expect(only.percentRemaining == nil)
        #expect(only.percentageText == "—")
        #expect(only.vesselLevel == nil)
    }

    @Test func anUnavailableWindowNeverFeedsThePill() {
        let none = window(.weekly, remaining: 5, freshness: .unavailable(since: now))
        let result = pill(provider("copilot", windows: [none]), mode: .remaining)
        #expect(result.percentRemaining == nil)
        #expect(result.percentageText == "—")
    }

    @Test func aStaleAccountDimsItsPill() {
        let stale = provider("grok", windows: [window(.weekly, remaining: 50)], freshness: .stale(message: "", needsAttention: false))
        #expect(pill(stale, mode: .remaining).isStale)
        #expect(!pill(provider("grok", windows: [window(.weekly, remaining: 50)]), mode: .remaining).isStale)
    }

    @Test func theStripFollowsMacPillOrderWhileCardsKeepProviderOrder() throws {
        typealias F = CompanionFixtures
        let keys = Dictionary(uniqueKeysWithValues: ["claude", "codex", "grok"].map { ($0, F.bytes(F.payload($0))) })
        let entries = keys.mapValues { F.entry($0, generation: 1) }
        for order: [String]? in [nil, ["grok", "claude"], ["future", "codex", "codex"]] {
            let manifest = F.manifest(order: ["claude", "codex", "grok"], entries: entries,
                display: CompanionDisplayBlock(menuBarProviderOrder: order))
            let resolved = CompanionSnapshotResolver.resolve(CompanionResolverInput(
                manifest: F.bytes(manifest), providerKeys: keys, v3: nil, now: F.date(60).date))
            let content = try #require(resolved.snapshot.content)
            #expect(content.providers.map(\.id) == ["claude", "codex", "grok"])
            let pills = PhoneMenuBarStripModel.pills(from: content, percentageMode: .remaining,
                showsSparkWindows: false, surfaceDimmed: false, now: F.date(60).date)
            let expected = order == nil ? ["claude", "codex", "grok"]
                : order?.first == "grok" ? ["grok", "claude", "codex"] : ["codex", "claude", "grok"]
            #expect(pills.map(\.providerID) == expected)
        }
    }

    // MARK: Fixtures

    private func pill(_ provider: CompanionResolvedProvider, mode: UsagePercentageMode) -> PhoneMenuBarPill {
        PhoneMenuBarStripModel.pill(
            for: provider, percentageMode: mode, showsSparkWindows: true, surfaceDimmed: false, now: now)
    }

    private func window(
        _ kind: WidgetWindowKind, remaining: Double, resetAt: Date? = nil,
        freshness: WidgetWindowFreshness = .live
    ) -> WidgetWindowSummary {
        WidgetWindowSummary(
            kind: kind, label: kind.id, percentRemaining: remaining,
            resetSchedule: .scheduled(resetAt ?? now.addingTimeInterval(3_600)), resetLabel: nil,
            severity: WidgetUsageSeverity(UsageSeverity(percentRemaining: remaining)), freshness: freshness,
            billingPeriodDuration: nil)
    }

    private func provider(
        _ id: String, windows: [WidgetWindowSummary], freshness: WidgetProviderFreshness = .live
    ) -> CompanionResolvedProvider {
        let main = CompanionResolvedAccount(
            accountID: "primary", title: "Main", planName: nil, freshness: freshness, attention: nil,
            bankedResets: nil, capturedAt: now,
            windows: windows.map { CompanionResolvedWindow(summary: $0, isSpark: false) },
            isMain: true)
        return CompanionResolvedProvider(
            id: id, displayName: ProviderID(id).displayName, source: .v4(.manifestDigestMatched),
            capabilityAttention: nil, mainAccount: main, extraAccounts: [], omittedAccountCount: 0,
            lag: .current, payloadGeneration: 1, effectiveIntervalSeconds: 300)
    }
}
