import Foundation
import Testing

@testable import HeadroomCore

/// B6: the Usage Left intent builds its context through `UsageAnswerContext.phone`, so Siri's
/// Spark rows follow the phone's own switch, resolved the way the app's cards resolve it.
@Suite
struct UsageLeftIntentSparkTests {
    /// Friday 25 Sep 2026, 10:00 AM in Los Angeles.
    private let now = Date(timeIntervalSince1970: 1_790_355_600)
    private let hour: TimeInterval = 60 * 60

    private func window(_ kind: WidgetWindowKind, label: String, left: Double, spark: Bool) -> CompanionResolvedWindow {
        let summary = WidgetWindowSummary(
            kind: kind, label: label, percentRemaining: left, utilization: 100 - left,
            resetSchedule: .scheduled(now.addingTimeInterval(47 * hour)), resetLabel: nil,
            observedAt: now.addingTimeInterval(-240),
            severity: WidgetUsageSeverity(UsageSeverity(percentRemaining: left)),
            freshness: .live, billingPeriodDuration: nil)
        return CompanionResolvedWindow(summary: summary, isSpark: spark)
    }

    /// Codex weekly has 60% left; its Spark weekly row has 5%, so the Spark switch decides
    /// which window Siri names.
    private func snapshot(macSpark: Bool) -> CompanionResolvedSnapshot {
        let account = CompanionResolvedAccount(
            accountID: "primary", title: "Personal", planName: nil, freshness: .live, attention: nil,
            bankedResets: nil, capturedAt: now.addingTimeInterval(-240),
            windows: [
                window(.weekly, label: "weekly", left: 60, spark: false),
                window(.other("Spark Weekly"), label: "Spark Weekly", left: 5, spark: true),
            ], isMain: true)
        let provider = CompanionResolvedProvider(
            id: ProviderID.codex.raw, displayName: "Codex", source: .v4(.manifestDigestMatched),
            capabilityAttention: nil, mainAccount: account, extraAccounts: [], omittedAccountCount: 0,
            lag: .current, payloadGeneration: 1, effectiveIntervalSeconds: 300)
        let generatedAt = now.addingTimeInterval(-240)
        return CompanionResolvedSnapshot(
            state: .content(
                CompanionResolvedContent(
                    origin: .v4, notice: nil, sourceID: nil, generation: 1, generatedAt: generatedAt,
                    chosenIntervalSeconds: 300, display: CompanionDisplayBlock(appSparkEnabled: macSpark),
                    widgetProviderSelection: nil, widgetSparkEnabled: false, reminderSummary: nil,
                    answeredRequests: [], ladder: .full, providers: [provider], apiSpend: [],
                    freshness: CompanionFreshnessInputs(
                        generatedAt: generatedAt, firstSeen: generatedAt,
                        largestEffectiveIntervalSeconds: 300, isV3Only: false))))
    }

    /// The phone's preferences as `PhoneDisplayPreferencesStore` holds them: the override
    /// carries the phone's own Spark switch.
    private func phone(matchesMac: Bool, phoneSpark: Bool) -> PhoneDisplayPreferences {
        PhoneDisplayPreferences(matchesMac: matchesMac, override: CompanionDisplayBlock(appSparkEnabled: phoneSpark))
    }

    @Test(arguments: [true, false], [true, false])
    func sirisSparkRowsFollowThePhonesResolvedSwitch(macSpark: Bool, phoneSpark: Bool) {
        let snapshot = snapshot(macSpark: macSpark)
        for matchesMac in [true, false] {
            let context = UsageAnswerContext.phone(
                now: now, isProtectedDataAvailable: true, isSampleData: false, snapshot: snapshot,
                display: phone(matchesMac: matchesMac, phoneSpark: phoneSpark))
            // What the app's cards show: the Mac's switch while matching, else the phone's.
            let expected = matchesMac ? macSpark : phoneSpark
            #expect(context.sparkEnabled == expected, "match \(matchesMac) mac \(macSpark) phone \(phoneSpark)")
            let answer = UsageAnswerComposer.answer(for: .codex, in: snapshot, context: context)
            #expect(answer.percentLeft == (expected ? 5 : 60), "match \(matchesMac) mac \(macSpark) phone \(phoneSpark)")
            #expect(answer.dialog.hasPrefix(expected
                ? "Codex has 5% left in the Spark weekly window"
                : "Codex has 60% left in the weekly window"))
        }
    }

    /// A v3-only Mac sends no display block: Match my Mac on resolves to the defaults (Spark
    /// off), Match off still follows the phone.
    @Test func aMacWithNoDisplayBlockResolvesLikeTheApp() {
        let base = snapshot(macSpark: true)
        let content = base.content!
        let noBlock = CompanionResolvedSnapshot(
            state: .content(
                CompanionResolvedContent(
                    origin: content.origin, notice: nil, sourceID: nil, generation: 1,
                    generatedAt: content.generatedAt, chosenIntervalSeconds: 300, display: nil,
                    widgetProviderSelection: nil, widgetSparkEnabled: false, reminderSummary: nil,
                    answeredRequests: [], ladder: .full, providers: content.providers, apiSpend: [],
                    freshness: content.freshness)))
        let matching = UsageAnswerContext.phone(
            now: now, isProtectedDataAvailable: true, isSampleData: false, snapshot: noBlock,
            display: .default)
        #expect(matching.sparkEnabled == false)
        let own = UsageAnswerContext.phone(
            now: now, isProtectedDataAvailable: true, isSampleData: false, snapshot: noBlock,
            display: phone(matchesMac: false, phoneSpark: true))
        #expect(own.sparkEnabled == true)
    }
}
