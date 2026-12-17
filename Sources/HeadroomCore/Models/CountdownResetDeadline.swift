import Foundation

/// DV-KTD2: holds a countdown-derived reset deadline fixed for one whole cycle.
///
/// A Devin window's reset comes from a relative countdown (`resets in 5d 10h`), so each poll
/// re-estimates it as `capture + countdown`. That estimate drifts by up to one hour between
/// polls even while the real reset is unchanged, which would make a window's deadline wander
/// (R1) and let a use-it-up reminder fire again when the ledger's 30-minute cycle tolerance is
/// crossed.
///
/// The rule: a new estimate **within the tolerance of the previous deadline is the same cycle**,
/// so the previous deadline is kept. One hour is the coarsest unit the countdown shows, so this
/// also holds across a text change from `1d 2h` to `23h 45m`. A larger jump is a new cycle —
/// Devin's windows are daily and weekly, so a real reset moves the deadline by at least a day.
///
/// Pure and stateless: the continuity merge supplies the previous deadline (including the one
/// restored at launch) and the fresh estimate. Only a countdown-derived estimate is ever passed
/// here; an absolute reset is never held (see `UsageWindow.resetIsCountdownDerived`).
public enum CountdownResetDeadline {
    /// One hour: the coarsest unit the Devin countdown prints (DV-KTD2).
    public static let defaultTolerance: TimeInterval = 60 * 60

    /// - Parameters:
    ///   - previous: the deadline the last reading held, or `nil` when there is none yet.
    ///   - estimate: this reading's `capture + countdown` estimate.
    ///   - tolerance: how far the estimate may sit from `previous` and still be the same cycle.
    /// - Returns: `previous` when the estimate is within `tolerance` of it (same cycle); the new
    ///   `estimate` when there is no previous deadline or the jump is larger (a new cycle).
    public static func held(
        previous: Date?,
        estimate: Date,
        tolerance: TimeInterval = defaultTolerance
    ) -> Date {
        guard let previous else { return estimate }
        return abs(estimate.timeIntervalSince(previous)) <= tolerance ? previous : estimate
    }
}
