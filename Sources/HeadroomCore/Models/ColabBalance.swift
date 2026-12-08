import Foundation

/// The words and number the Colab line prints (`UsageSnapshot.colabComputeUnits`).
/// A balance with no limit and no reset, so it has no percentage or meter. Lives in `Models/`
/// so the Mac and both iOS targets compile one copy (KTD4).
public enum ColabBalanceText {
    public static let label = "Colab GPU"
    /// Printed after the number in the suffix column, where a meter prints "left".
    public static let term = "units"
    public static let help =
        "Your Google Colab compute-unit balance, read with the colab command-line tool. Colab reports no limit or reset, so there is no meter."

    /// Whole units, rounded down so the line never claims more than the account holds.
    public static func units(_ value: Double, locale: Locale = .current) -> String {
        wholeUnits(value).formatted(.number.precision(.fractionLength(0)).grouping(.automatic).locale(locale))
    }

    /// The balance the line prints: rounded down, never below zero. The phone carries the same
    /// number (`CompanionPhoneProjection.colabWholeUnits`).
    public static func wholeUnits(_ value: Double) -> Double {
        max(0, value.rounded(.down))
    }

    public static func spoken(_ value: Double, locale: Locale = .current) -> String {
        "\(label) balance, \(units(value, locale: locale)) compute units"
    }
}

/// When the next monthly Colab grant lands, from the billing day the user typed (R3). The only
/// source of a refill date: Colab reports none, so nothing here is ever a "reset".
public enum ColabRefillSchedule {
    public static let billingDays = 1...31

    /// Colab bills on a Gregorian day of the month, so the schedule counts in the Gregorian
    /// calendar whatever the system calendar is, in the current time zone (as
    /// `ResetClockFormatter` does). Month names still follow the locale.
    public static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    /// The day when it is in `billingDays`, otherwise nil.
    public static func validDay(_ day: Int?) -> Int? {
        day.flatMap { billingDays.contains($0) ? $0 : nil }
    }

    /// A typed billing day, or nil for blank, non-numeric or out-of-range text.
    public static func billingDay(from text: String) -> Int? {
        validDay(Int(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    /// The start of the next refill day on or after the start of today, with the billing day
    /// clamped to each month's length (31 is Feb 28, or 29 in a leap year). Nil for a day
    /// outside 1...31.
    public static func nextRefillDay(billingDay: Int, now: Date, calendar: Calendar = ColabRefillSchedule.calendar) -> Date? {
        guard billingDays.contains(billingDay) else { return nil }
        let today = calendar.startOfDay(for: now)
        guard let thisMonth = clampedDay(billingDay, inMonthOf: today, calendar: calendar) else { return nil }
        if !(thisMonth < today) { return thisMonth }
        guard let firstOfThisMonth = calendar.dateInterval(of: .month, for: today)?.start,
              let firstOfNextMonth = calendar.date(byAdding: .month, value: 1, to: firstOfThisMonth)
        else { return nil }
        return clampedDay(billingDay, inMonthOf: firstOfNextMonth, calendar: calendar)
    }

    private static func clampedDay(_ billingDay: Int, inMonthOf date: Date, calendar: Calendar) -> Date? {
        guard let days = calendar.range(of: .day, in: .month, for: date) else { return nil }
        var components = calendar.dateComponents([.era, .year, .month], from: date)
        components.day = min(billingDay, days.upperBound - 1)
        return calendar.date(from: components).map(calendar.startOfDay(for:))
    }
}

/// The Colab line's one decision, shared by the Mac card and the phone (KTD4): the balance
/// number, the refill countdown that fills the countdown slot, the tooltip and the spoken
/// text. Every value is Colab's own report or a date the user typed.
///
/// - The countdown is the refill only (R2): "Nd" like a meter's day countdown, "today" on
///   the day, nil without a billing day. It counts calendar days, not elapsed time.
/// - The tooltip explains the refill and carry-over (R4). Colab's running report (active
///   runtimes and their burn rate) joins it only for a live balance: a dimmed, kept balance
///   describes an earlier moment, so its running report is never shown.
/// - Nil tooltip when there is neither a refill day nor a running report: the card already
///   says everything.
public struct ColabBalanceRecipe: Sendable, Equatable {
    public let numberText: String
    public let countdownText: String?
    public let tooltipText: String?
    public let spokenText: String

    public init(
        balance: Double,
        activeRuntimes: Int?,
        unitsPerHour: Double?,
        nextRefillDay: Date?,
        dimmed: Bool,
        now: Date,
        calendar: Calendar = ColabRefillSchedule.calendar,
        locale: Locale = .current
    ) {
        numberText = ColabBalanceText.units(balance, locale: locale)

        let refill = nextRefillDay.flatMap {
            Self.refill($0, now: now, calendar: calendar, locale: locale)
        }
        countdownText = refill?.countdown

        let running = dimmed ? nil : Self.runningSentence(
            activeRuntimes: activeRuntimes, unitsPerHour: unitsPerHour, locale: locale
        )
        let parts = [refill?.sentence, running].compactMap { $0 }
        tooltipText = parts.isEmpty ? nil : parts.joined(separator: " ")

        // Same words as `ColabBalanceText.spoken`, from the number already formatted.
        let balanceSpoken = "\(ColabBalanceText.label) balance, \(numberText) compute units"
        spokenText = tooltipText.map { "\(balanceSpoken). \($0)" } ?? balanceSpoken
    }

    /// The countdown ("Nd", or "today" on the day) and the refill sentence, or nil for a refill
    /// day before today.
    private static func refill(
        _ refillDay: Date, now: Date, calendar: Calendar, locale: Locale
    ) -> (countdown: String, sentence: String)? {
        let days = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: refillDay)
        ).day
        guard let days, !(days < 0) else { return nil }
        // One formatter per recipe (snappiness), only when a refill day exists.
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            .month(.abbreviated).day()
        return (
            countdown: days == 0 ? "today" : "\(days)d",
            sentence: "Refills \(refillDay.formatted(style)). Unused units carry over."
        )
    }

    /// The recipe for a snapshot's Colab balance, or nil when the reading carries none.
    public init?(
        snapshot: UsageSnapshot,
        billingDay: Int?,
        dimmed: Bool,
        now: Date,
        calendar: Calendar = ColabRefillSchedule.calendar,
        locale: Locale = .current
    ) {
        guard let balance = snapshot.colabComputeUnits else { return nil }
        self.init(
            balance: balance,
            activeRuntimes: snapshot.colabActiveRuntimes,
            unitsPerHour: snapshot.colabUnitsPerHour,
            nextRefillDay: billingDay.flatMap {
                ColabRefillSchedule.nextRefillDay(billingDay: $0, now: now, calendar: calendar)
            },
            dimmed: dimmed,
            now: now,
            calendar: calendar,
            locale: locale
        )
    }

    /// "1 runtime running, 13 units an hour." Whole units rounded to nearest, "under 1" for a
    /// positive rate below one, and the count alone when Colab reports no positive rate.
    static func runningSentence(activeRuntimes: Int?, unitsPerHour: Double?, locale: Locale) -> String? {
        guard let count = activeRuntimes, count > 0 else { return nil }
        let runtimes = count == 1 ? "1 runtime running" : "\(count) runtimes running"
        guard let rate = unitsPerHour, rate.isFinite, rate > 0 else { return "\(runtimes)." }
        if rate < 1 { return "\(runtimes), under 1 unit an hour." }
        let whole = rate.rounded()
        // `whole` is at least 1 here, so the balance formatter's round-down changes nothing.
        let text = ColabBalanceText.units(whole, locale: locale)
        return "\(runtimes), \(text) \(whole == 1 ? "unit" : "units") an hour."
    }
}
