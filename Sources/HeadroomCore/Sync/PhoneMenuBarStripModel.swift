import Foundation

/// Pure model for the iOS Usage screen's Menu Bar Vessel Strip (`PhoneMenuBarStrip`).
///
/// Derives one compact pill per provider directly from `CompanionResolvedContent` (P0-1, KTD1)
/// so no second wire model exists and every provider follows the exact same rule: each pill
/// reflects its provider's main account closest-to-limit shown window (or an unavailable/stale
/// vessel when no live window is available).
public struct PhoneMenuBarPill: Equatable, Identifiable, Sendable {
    public let providerID: String
    public let displayName: String
    /// Remaining percentage (0...100), nil when pending or unavailable.
    public let percentRemaining: Double?
    /// Formatted percentage string respecting the resolved `UsagePercentageMode` (Left vs Used).
    public let percentageText: String
    /// Severity for meter tinting (only used when healthy/low/critical and not dimmed).
    public let severity: UsageSeverity?
    public let isStale: Bool
    public let isPending: Bool
    /// Fill fraction for `HalftoneVesselView` (0...1), nil for skeleton/pending.
    public let vesselLevel: Double?

    public var id: String { providerID }

    public init(
        providerID: String,
        displayName: String,
        percentRemaining: Double?,
        percentageText: String,
        severity: UsageSeverity?,
        isStale: Bool,
        isPending: Bool,
        vesselLevel: Double?
    ) {
        self.providerID = providerID
        self.displayName = displayName
        self.percentRemaining = percentRemaining
        self.percentageText = percentageText
        self.severity = severity
        self.isStale = isStale
        self.isPending = isPending
        self.vesselLevel = vesselLevel
    }
}

public enum PhoneMenuBarStripModel {
    /// Builds ordered menu bar pills for every subscription provider in `content.providers`.
    /// Follows `AGENTS.md` provider parity: every provider uses its main account and selects
    /// the lowest remaining non-expired shown window (`Closest to limit`).
    public static func pills(
        from content: CompanionResolvedContent,
        percentageMode: UsagePercentageMode,
        showsSparkWindows: Bool,
        surfaceDimmed: Bool,
        now: Date
    ) -> [PhoneMenuBarPill] {
        // PO1/PO10: cards retain provider order; only the strip follows Mac pill order.
        let order = content.display?.menuBarProviderOrder ?? content.providers.map(\.id)
        let ordered = order.compactMap { id in content.providers.first { $0.id == id } }
            + content.providers.filter { !order.contains($0.id) }
        return ordered.map { provider in
            pill(
                for: provider,
                percentageMode: percentageMode,
                showsSparkWindows: showsSparkWindows,
                surfaceDimmed: surfaceDimmed,
                now: now)
        }
    }

    public static func pill(
        for provider: CompanionResolvedProvider,
        percentageMode: UsagePercentageMode,
        showsSparkWindows: Bool,
        surfaceDimmed: Bool,
        now: Date
    ) -> PhoneMenuBarPill {
        guard let main = provider.mainAccount else {
            return PhoneMenuBarPill(
                providerID: provider.id,
                displayName: provider.displayName,
                percentRemaining: nil,
                percentageText: "—",
                severity: nil,
                isStale: surfaceDimmed,
                isPending: true,
                vesselLevel: nil)
        }

        // The card's own rows, so a window ten minutes past its reset has no number here either
        // (`CompanionFreshnessRule`): the pill never shows a figure the card below it hides.
        let visibleWindows = CompanionCardPresentation
            .meterRows(main.windows.filter { showsSparkWindows || !$0.isSpark }, now: now)
            .map(\.window)

        // Pick the closest-to-limit (lowest remaining %) live window, matching Headroom Mac's
        // Closest to limit menu-bar rule across every provider equally.
        let usable = visibleWindows.filter { window in
            if case .unavailable = window.freshness { return false }
            return true
        }
        let chosen = usable.min { lhs, rhs in
            if lhs.percentRemaining != rhs.percentRemaining {
                return lhs.percentRemaining < rhs.percentRemaining
            }
            return lhs.id < rhs.id
        }

        let mainIsStale: Bool = {
            if case .stale = main.freshness { return true }
            return false
        }()

        guard let chosen else {
            let isPending = main.freshness == .pending && !surfaceDimmed
            return PhoneMenuBarPill(
                providerID: provider.id,
                displayName: provider.displayName,
                percentRemaining: nil,
                percentageText: "—",
                severity: nil,
                isStale: surfaceDimmed || mainIsStale,
                isPending: isPending,
                vesselLevel: nil)
        }

        let chosenIsStale: Bool = {
            if case .stale = chosen.freshness { return true }
            return false
        }()

        let remaining = min(100, max(0, chosen.percentRemaining))
        let displayValue = percentageMode == .used ? (100 - remaining) : remaining
        let text = "\(Int(displayValue.rounded()))%"
        let isStale = surfaceDimmed || provider.lag.showsLastKnown || mainIsStale || chosenIsStale
        let severity = UsageSeverity(percentRemaining: remaining)
        // Vessel fills proportionally to remaining room (mirroring Mac's MenuBarLabel vessel).
        let level = remaining / 100.0

        return PhoneMenuBarPill(
            providerID: provider.id,
            displayName: provider.displayName,
            percentRemaining: remaining,
            percentageText: text,
            severity: severity,
            isStale: isStale,
            isPending: false,
            vesselLevel: level)
    }
}
