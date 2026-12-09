import Foundation

/// The stored labels of Antigravity's four rows ("Gemini 5h", "Gemini weekly", "Other 5h",
/// "Other weekly") and their compact short forms, in one platform-neutral place. The provider
/// builds the stored labels, and the compact recipe reads the pool and short form back off them,
/// so each spelling lives only here.
enum AntigravityRowLabels {
    enum Pool: String, CaseIterable {
        case gemini = "Gemini"
        case other = "Other"
    }

    enum Window: String, CaseIterable {
        case fiveHour = "5h"
        case weekly = "weekly"

        var shortName: String {
            switch self {
            case .fiveHour: "5h"
            case .weekly: "wk"
            }
        }
    }

    static func stored(_ pool: Pool, _ window: Window) -> String {
        "\(pool.rawValue) \(window.rawValue)"
    }

    static func short(_ pool: Pool, _ window: Window) -> String {
        "\(pool.rawValue) \(window.shortName)"
    }

    /// The pool and window a stored label names, or nil for any other label.
    static func parse(_ label: String) -> (pool: Pool, window: Window)? {
        for pool in Pool.allCases {
            for window in Window.allCases where label == stored(pool, window) {
                return (pool, window)
            }
        }
        return nil
    }
}

/// D4 (Kyle, 2026-12-08): the order a surface that lists every Antigravity row draws them in,
/// "5 hour, then weekly, then 5 hour, then weekly so it is easier to scan": the Gemini pool
/// first, then the Claude and GPT pool ("Other"), each pool's 5-hour row before its weekly row.
/// The provider's stored order (each pool's tighter row first) is left alone, because the
/// surfaces that show one row per pool or one row overall (Compact, the menu bar, widgets, the
/// Lock Screen, Siri) read the tightest row off it. Only the full lists call this: the Mac's
/// Standard card and the phone's provider card. Rows are matched by stored label and only on
/// Antigravity, like `AntigravityRowVisibility`; any other row keeps its slot.
public enum AntigravityRowOrder {
    public static func listed<Row>(
        _ rows: [Row], providerID: ProviderID, storedLabel: (Row) -> String?
    ) -> [Row] {
        guard providerID == .antigravity else { return rows }
        let ranks = rows.map { row in storedLabel(row).flatMap(AntigravityRowLabels.parse).map(rank) }
        let slots = ranks.indices.filter { ranks[$0] != nil }
        let sorted = slots.sorted { (ranks[$0]!, $0) < (ranks[$1]!, $1) }
        var ordered = rows
        for (slot, source) in zip(slots, sorted) { ordered[slot] = rows[source] }
        return ordered
    }

    public static func listed(_ windows: [UsageWindow], providerID: ProviderID) -> [UsageWindow] {
        listed(windows, providerID: providerID) { window in
            if case .other(let label) = window.kind { return label }
            return nil
        }
    }

    private static func rank(_ row: (pool: AntigravityRowLabels.Pool, window: AntigravityRowLabels.Window)) -> Int {
        let pool = row.pool == .gemini ? 0 : 1
        let window = row.window == .fiveHour ? 0 : 1
        return pool * 2 + window
    }
}

/// KTD1: Antigravity's two row switches as one value, "Show 5-hour windows"
/// (`UsageStore.showsAntigravityFiveHourWindows`) and "Show Claude & GPT weekly row"
/// (`UsageStore.showsAntigravityOtherWeeklyRow`). Every surface that filters Antigravity's rows
/// takes this one value, so a new switch is one more field here rather than a second Bool
/// through every site. Rows are matched by stored label ("Other weekly"), never display text,
/// and only on Antigravity's snapshot, so no other provider's row can be hidden by a label
/// that happens to match.
public struct AntigravityRowVisibility: Sendable, Equatable, Hashable {
    public var showsFiveHourWindows: Bool
    /// The Claude and GPT pool's weekly row (stored as "Other weekly").
    public var showsOtherWeeklyRow: Bool

    public init(showsFiveHourWindows: Bool = true, showsOtherWeeklyRow: Bool = true) {
        self.showsFiveHourWindows = showsFiveHourWindows
        self.showsOtherWeeklyRow = showsOtherWeeklyRow
    }

    /// Both switches on, the unset default: every row shows.
    public static let all = AntigravityRowVisibility()

    public var hidesAnyRow: Bool { !showsFiveHourWindows || !showsOtherWeeklyRow }

    /// Whether a switch hides this row. The fallback that keeps rows with a number on screen
    /// lives in `AntigravityFiveHourWindows.visibleWindows`, not here.
    public func hides(_ kind: WindowKind, providerID: ProviderID) -> Bool {
        guard providerID == .antigravity, case .other(let label) = kind,
              let row = AntigravityRowLabels.parse(label)
        else { return false }
        switch row.window {
        case .fiveHour: return !showsFiveHourWindows
        case .weekly: return row.pool == .other && !showsOtherWeeklyRow
        }
    }
}

/// Antigravity's row switches applied to a reading (`AntigravityRowVisibility`). Every surface
/// filters through `visibleWindows`, so the popover, Compact rows, the menu bar, widgets, the
/// phone and reminders agree on what is hidden.
public enum AntigravityFiveHourWindows {
    /// `windows` without the rows `visibility` hides. R7: rows are hidden only while some
    /// remaining row has a usable number: when every remaining row is unavailable or has no
    /// finite percentage (or there is none), every row stays.
    public static func visibleWindows(
        _ windows: [UsageWindow], providerID: ProviderID, visibility: AntigravityRowVisibility
    ) -> [UsageWindow] {
        guard providerID == .antigravity, visibility.hidesAnyRow else { return windows }
        let kept = windows.filter { !visibility.hides($0.kind, providerID: providerID) }
        return kept.contains(where: hasUsableNumber) ? kept : windows
    }

    static func hasUsableNumber(_ window: UsageWindow) -> Bool {
        !window.freshness.isUnavailable && window.utilization.isFinite
    }

    public static func visibleSnapshot(_ snapshot: UsageSnapshot, visibility: AntigravityRowVisibility) -> UsageSnapshot {
        guard snapshot.providerID == .antigravity, visibility.hidesAnyRow else { return snapshot }
        let windows = visibleWindows(snapshot.windows, providerID: snapshot.providerID, visibility: visibility)
        return windows.count == snapshot.windows.count ? snapshot : snapshot.replacingWindows(windows)
    }
}
