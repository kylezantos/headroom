import Foundation
import Testing
@testable import HeadroomCore

/// "Show 5-hour windows" off hides Antigravity's 5-hour rows only while a weekly row still has
/// a number to show; "Show Claude & GPT weekly row" off hides Other weekly under the same rule.
struct AntigravityFiveHourWindowsTests {
    private let now = Date(timeIntervalSince1970: 1_790_355_600)

    private func row(_ label: String, used: Double, freshness: UsageWindowFreshness = .live) -> UsageWindow {
        UsageWindow(kind: .other(label), utilization: used, resetsAt: now.addingTimeInterval(3_600), freshness: freshness)
    }

    private func visible(
        _ windows: [UsageWindow],
        _ visibility: AntigravityRowVisibility = AntigravityRowVisibility(showsFiveHourWindows: false),
        providerID: ProviderID = .antigravity
    ) -> [WindowKind] {
        AntigravityFiveHourWindows.visibleWindows(windows, providerID: providerID, visibility: visibility)
            .map(\.kind)
    }

    private var fourRows: [UsageWindow] {
        [row("Gemini 5h", used: 10), row("Gemini weekly", used: 20), row("Other 5h", used: 5), row("Other weekly", used: 30)]
    }

    private let otherWeeklyOff = AntigravityRowVisibility(showsOtherWeeklyRow: false)
    private let bothOff = AntigravityRowVisibility(showsFiveHourWindows: false, showsOtherWeeklyRow: false)

    @Test func aUsableWeeklyRowHidesTheFiveHourRows() {
        let windows = [row("Gemini 5h", used: 10), row("Gemini weekly", used: 20), row("Other 5h", used: 5)]
        #expect(visible(windows) == [.other("Gemini weekly")])
    }

    @Test func unavailableWeeklyRowsKeepTheFiveHourRows() {
        let windows = [
            row("Gemini 5h", used: 10),
            row("Gemini weekly", used: 20, freshness: .unavailable(since: now)),
            row("Other weekly", used: .nan),
        ]
        #expect(visible(windows) == windows.map(\.kind))
    }

    @Test func oneUsableWeeklyRowIsEnough() {
        let windows = [
            row("Gemini 5h", used: 10),
            row("Gemini weekly", used: 20, freshness: .unavailable(since: now)),
            row("Other weekly", used: 30, freshness: .stale(observedAt: now)),
        ]
        #expect(visible(windows) == [.other("Gemini weekly"), .other("Other weekly")])
    }

    @Test func aFiveHourOnlyReadingKeepsItsRows() {
        let windows = [row("Gemini 5h", used: 10), row("Other 5h", used: 5)]
        #expect(visible(windows) == windows.map(\.kind))
    }

    @Test func theSwitchOnOrAnotherProviderChangesNothing() {
        let windows = [row("Gemini 5h", used: 10), row("Gemini weekly", used: 20)]
        #expect(AntigravityFiveHourWindows.visibleWindows(windows, providerID: .antigravity, visibility: .all)
            .count == 2)
        #expect(AntigravityFiveHourWindows.visibleWindows(
            windows, providerID: .cursor, visibility: AntigravityRowVisibility(showsFiveHourWindows: false))
            .count == 2)
    }

    // MARK: - "Show Claude & GPT weekly row" (R6, R7, AE6)

    @Test func theClaudeAndGPTWeeklySwitchHidesOnlyOtherWeekly() {
        #expect(visible(fourRows, otherWeeklyOff) == [.other("Gemini 5h"), .other("Gemini weekly"), .other("Other 5h")])
    }

    @Test func unsetHidesNothing() {
        #expect(!AntigravityRowVisibility.all.hidesAnyRow)
        #expect(visible(fourRows, .all) == fourRows.map(\.kind))
    }

    @Test func bothSwitchesOffLeaveGeminiWeeklyAlone() {
        #expect(visible(fourRows, bothOff) == [.other("Gemini weekly")])
    }

    /// AE6: both switches off and Gemini weekly unavailable leaves no row with a number, so
    /// every row shows.
    @Test func bothSwitchesOffWithGeminiWeeklyUnavailableShowEveryRow() {
        let windows = [
            row("Gemini 5h", used: 10),
            row("Gemini weekly", used: 20, freshness: .unavailable(since: now)),
            row("Other 5h", used: 5),
            row("Other weekly", used: 30),
        ]
        #expect(visible(windows, bothOff) == windows.map(\.kind))
    }

    /// R7 for the weekly switch alone: Other weekly is the only row with a number left.
    @Test func otherWeeklyStaysWhenItIsTheOnlyRowWithANumber() {
        let windows = [row("Gemini weekly", used: .nan), row("Other weekly", used: 30)]
        #expect(visible(windows, otherWeeklyOff) == windows.map(\.kind))
    }

    /// Rows are matched by stored ID on Antigravity's snapshot only, never by display text.
    @Test func anotherProvidersOtherWeeklyLabelIsNeverHidden() {
        let windows = [row("Other weekly", used: 30), row("Weekly", used: 10)]
        for provider in [ProviderID.cursor, .grok, .codex, .claude] {
            #expect(visible(windows, bothOff, providerID: provider) == windows.map(\.kind), "\(provider)")
        }
        #expect(!bothOff.hides(.other("Other weekly"), providerID: .cursor))
        #expect(bothOff.hides(.other("Other weekly"), providerID: .antigravity))
        #expect(!bothOff.hides(.other("Gemini weekly"), providerID: .antigravity))
        #expect(!bothOff.hides(.weekly, providerID: .antigravity))
        // A display-text spelling is not the stored ID.
        #expect(!bothOff.hides(.other("Claude & GPT weekly"), providerID: .antigravity))
    }

    @Test func visibleSnapshotDropsOtherWeekly() {
        let snapshot = UsageSnapshot.live(.antigravity, windows: fourRows, at: now)
        #expect(AntigravityFiveHourWindows.visibleSnapshot(snapshot, visibility: otherWeeklyOff).windows.map(\.kind)
            == [.other("Gemini 5h"), .other("Gemini weekly"), .other("Other 5h")])
        #expect(AntigravityFiveHourWindows.visibleSnapshot(snapshot, visibility: .all) == snapshot)
    }
}
