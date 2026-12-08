import Foundation
import Testing

@testable import HeadroomCore

/// The Colab line's one decision (KTD4): the balance number, the refill countdown in the
/// countdown slot, the Mac tooltip and the spoken text. Every value is Colab's own report or
/// a billing day the user typed (R2, R3, R4).
@Suite
struct ColabBalanceRecipeTests {
    private static let us = Locale(identifier: "en_US")
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12, _ minute: Int = 0) -> Date {
        Self.calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func refill(_ billingDay: Int, now: Date) -> Date? {
        ColabRefillSchedule.nextRefillDay(billingDay: billingDay, now: now, calendar: Self.calendar)
    }

    private func recipe(
        balance: Double = 2_349,
        runtimes: Int? = nil,
        rate: Double? = nil,
        billingDay: Int?,
        dimmed: Bool = false,
        now: Date,
        locale: Locale = ColabBalanceRecipeTests.us
    ) -> ColabBalanceRecipe {
        ColabBalanceRecipe(
            balance: balance,
            activeRuntimes: runtimes,
            unitsPerHour: rate,
            nextRefillDay: billingDay.flatMap { refill($0, now: now) },
            dimmed: dimmed,
            now: now,
            calendar: Self.calendar,
            locale: locale
        )
    }

    // MARK: - AE1

    @Test func theScheduleCountsInTheGregorianCalendarWhateverTheSystemUses() {
        // Colab bills on a Gregorian day; a Hebrew or Persian system calendar must not move it.
        #expect(ColabRefillSchedule.calendar.identifier == .gregorian)
        #expect(ColabRefillSchedule.calendar.timeZone == .current)
        var hebrew = Calendar(identifier: .hebrew)
        hebrew.timeZone = Self.calendar.timeZone
        let gregorian = ColabRefillSchedule.nextRefillDay(billingDay: 10, now: date(2026, 12, 7))
        let viaHebrew = ColabRefillSchedule.nextRefillDay(billingDay: 10, now: date(2026, 12, 7), calendar: hebrew)
        #expect(gregorian.map { ColabRefillSchedule.calendar.component(.day, from: $0) } == 10)
        #expect(gregorian != viaHebrew)
    }

    @Test func aBillingDayPutsTheDayCountdownInTheSlot() {
        let r = recipe(billingDay: 10, now: date(2026, 12, 7))
        #expect(r.numberText == "2,349")
        #expect(r.countdownText == "3d")
        #expect(r.tooltipText == "Refills Dec 10. Unused units carry over.")
    }

    @Test func noBillingDayLeavesTheSlotEmpty() {
        let r = recipe(billingDay: nil, now: date(2026, 12, 7))
        #expect(r.numberText == "2,349")
        #expect(r.countdownText == nil)
        #expect(r.tooltipText == nil)
        #expect(r.spokenText == "Colab GPU balance, 2,349 compute units")
    }

    // MARK: - AE2

    @Test func theCountdownRunsToTheNextBillingDayOnOrAfterToday() {
        #expect(recipe(billingDay: 5, now: date(2026, 11, 30)).countdownText == "5d")
        #expect(recipe(billingDay: 5, now: date(2026, 12, 5)).countdownText == "today")
        #expect(recipe(billingDay: 5, now: date(2026, 12, 6)).countdownText == "30d")
        #expect(refill(5, now: date(2026, 12, 6)) == Self.calendar.startOfDay(for: date(2027, 1, 5)))
    }

    // MARK: - AE3

    @Test func aBillingDayPastTheMonthsEndClampsToItsLastDay() {
        #expect(refill(31, now: date(2027, 2, 10)) == Self.calendar.startOfDay(for: date(2027, 2, 28)))
        #expect(refill(31, now: date(2028, 2, 10)) == Self.calendar.startOfDay(for: date(2028, 2, 29)))
        #expect(recipe(billingDay: 31, now: date(2027, 2, 28)).countdownText == "today")
        #expect(recipe(billingDay: 31, now: date(2027, 3, 1)).countdownText == "30d")
        #expect(refill(30, now: date(2027, 4, 30)) == Self.calendar.startOfDay(for: date(2027, 4, 30)))
        #expect(refill(31, now: date(2026, 12, 31)) == Self.calendar.startOfDay(for: date(2026, 12, 31)))
        #expect(refill(1, now: date(2026, 12, 31)) == Self.calendar.startOfDay(for: date(2027, 1, 1)))
    }

    @Test func theCountdownCountsCalendarDaysNotElapsedTime() {
        #expect(recipe(billingDay: 10, now: date(2026, 12, 9, 23, 59)).countdownText == "1d")
        #expect(recipe(billingDay: 10, now: date(2026, 12, 10, 0, 1)).countdownText == "today")
        #expect(recipe(billingDay: 10, now: date(2026, 12, 10, 23, 59)).countdownText == "today")
    }

    @Test func aRefillDayAlreadyBehindNowShowsNothing() {
        let r = ColabBalanceRecipe(
            balance: 10, activeRuntimes: nil, unitsPerHour: nil,
            nextRefillDay: date(2026, 12, 1), dimmed: false, now: date(2026, 12, 7),
            calendar: Self.calendar, locale: Self.us
        )
        #expect(r.countdownText == nil)
        #expect(r.tooltipText == nil)
    }

    @Test func outOfRangeBillingDaysHaveNoRefill() {
        #expect(refill(0, now: date(2026, 12, 7)) == nil)
        #expect(refill(32, now: date(2026, 12, 7)) == nil)
        #expect(refill(-1, now: date(2026, 12, 7)) == nil)
    }

    @Test func typedBillingDaysParseOnlyWholeDaysOneToThirtyOne() {
        #expect(ColabRefillSchedule.billingDay(from: " 10 ") == 10)
        #expect(ColabRefillSchedule.billingDay(from: "1") == 1)
        #expect(ColabRefillSchedule.billingDay(from: "31") == 31)
        #expect(ColabRefillSchedule.billingDay(from: "") == nil)
        #expect(ColabRefillSchedule.billingDay(from: "   ") == nil)
        #expect(ColabRefillSchedule.billingDay(from: "0") == nil)
        #expect(ColabRefillSchedule.billingDay(from: "32") == nil)
        #expect(ColabRefillSchedule.billingDay(from: "5.5") == nil)
        #expect(ColabRefillSchedule.billingDay(from: "tenth") == nil)
    }

    // MARK: - AE4 and the running report

    @Test func theTooltipAddsTheRunningReportAndTheCardStaysTheSame() {
        let r = recipe(runtimes: 1, rate: 13.1, billingDay: 10, now: date(2026, 12, 7))
        #expect(r.tooltipText == "Refills Dec 10. Unused units carry over. 1 runtime running, 13 units an hour.")
        #expect(r.countdownText == "3d")
        #expect(r.numberText == "2,349")
        #expect(r.spokenText
            == "Colab GPU balance, 2,349 compute units. Refills Dec 10. Unused units carry over. 1 runtime running, 13 units an hour.")
    }

    @Test func runningReportWording() {
        let now = date(2026, 12, 7)
        #expect(recipe(runtimes: 2, rate: 26.4, billingDay: nil, now: now).tooltipText
            == "2 runtimes running, 26 units an hour.")
        #expect(recipe(runtimes: 1, rate: 0.4, billingDay: nil, now: now).tooltipText
            == "1 runtime running, under 1 unit an hour.")
        #expect(recipe(runtimes: 1, rate: 1.2, billingDay: nil, now: now).tooltipText
            == "1 runtime running, 1 unit an hour.")
        #expect(recipe(runtimes: 1, rate: nil, billingDay: nil, now: now).tooltipText
            == "1 runtime running.")
        #expect(recipe(runtimes: 1, rate: 0, billingDay: nil, now: now).tooltipText
            == "1 runtime running.")
        #expect(recipe(runtimes: 0, rate: 0, billingDay: nil, now: now).tooltipText == nil)
        #expect(recipe(runtimes: nil, rate: 13, billingDay: nil, now: now).tooltipText == nil)
    }

    @Test func aKeptBalanceHasNoRunningReport() {
        let r = recipe(runtimes: 1, rate: 13.1, billingDay: 10, dimmed: true, now: date(2026, 12, 7))
        #expect(r.tooltipText == "Refills Dec 10. Unused units carry over.")
        #expect(r.countdownText == "3d")
        #expect(r.spokenText == "Colab GPU balance, 2,349 compute units. Refills Dec 10. Unused units carry over.")
        #expect(recipe(runtimes: 1, rate: 13.1, billingDay: nil, dimmed: true, now: date(2026, 12, 7)).tooltipText == nil)
    }

    @Test func theRefillDateFollowsTheLocale() {
        let german = Locale(identifier: "de_DE")
        let r = recipe(billingDay: 10, now: date(2026, 12, 7), locale: german)
        let expected = date(2026, 12, 10).formatted(
            Date.FormatStyle(locale: german, calendar: Self.calendar, timeZone: Self.calendar.timeZone)
                .month(.abbreviated).day()
        )
        #expect(expected != "Dec 10")
        #expect(r.tooltipText == "Refills \(expected). Unused units carry over.")
        #expect(r.numberText == "2.349")
    }

    // MARK: - From a snapshot

    @Test func theSnapshotFormReadsTheBalanceAndRunningFields() throws {
        let snapshot = UsageSnapshot(
            providerID: .antigravity, windows: [], planLabel: nil, capturedAt: date(2026, 12, 7),
            freshness: .live, colabComputeUnits: 2_349, colabActiveRuntimes: 1, colabUnitsPerHour: 13.1
        )
        let r = try #require(ColabBalanceRecipe(
            snapshot: snapshot, billingDay: 10, dimmed: false, now: date(2026, 12, 7),
            calendar: Self.calendar, locale: Self.us
        ))
        #expect(r.countdownText == "3d")
        #expect(r.tooltipText == "Refills Dec 10. Unused units carry over. 1 runtime running, 13 units an hour.")
        let none = UsageSnapshot(
            providerID: .antigravity, windows: [], planLabel: nil, capturedAt: date(2026, 12, 7), freshness: .live
        )
        #expect(ColabBalanceRecipe(snapshot: none, billingDay: 10, dimmed: false, now: date(2026, 12, 7)) == nil)
    }
}
