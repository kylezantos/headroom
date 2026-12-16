#if os(macOS)
import Foundation

/// Projected macOS `UsageStore` view of a lossless v4 `CompanionResolvedContent` received from
/// another Mac over Direct Sync. Pure value type so projection rules are pinned in unit tests
/// without standing up a store or network server.
public struct MirroredUsageState: Equatable, Sendable {
    /// Mirror R12: the host's publish time. Nothing draws it, but it is part of equality: a
    /// host heartbeat with unchanged readings still differs here, so the store assigns it and
    /// re-exports the Mac widget file on the host's newer stamp.
    public let generatedAt: Date
    public let providerOrder: [ProviderID]
    public let projections: [ProviderID: DisplayAccountsProjection]
    public let snapshots: [AccountKey: UsageSnapshot]
    public let apiSpendProviderOrder: [ProviderID]
    public let apiSpendSnapshots: [ProviderID: APISpendSnapshot]
    public let displayNames: [ProviderID: String]
    public let apiSpendDisplayNames: [ProviderID: String]
    public let capabilities: [ProviderID: ProviderCapabilityStatus]
    public let colabNextRefillDays: [AccountKey: Date]
    /// Mirror KTD7: the host's typed attention for each account it reports stale (`.unknown`
    /// when the host named no category). Cards and the widget read this, never a category
    /// rebuilt from the snapshot's reason.
    public let accountAttention: [AccountKey: CompanionAttention]
    /// Mirror KTD7, KTD8: the host's provider-scope capability attention.
    public let capabilityAttention: [ProviderID: CompanionAttention]
    /// Mirror KTD7, R14: the host's typed attention for each spend row it reports stale
    /// (`.unknown` when the host named no category). A row with no entry is dimmed only
    /// because the host went quiet.
    public let apiSpendAttention: [ProviderID: CompanionSpendAttention]
    /// Mirror R11: false until the host's first content arrives. A paired Mac in that state
    /// shows one waiting state and never local readings.
    public let hasHostContent: Bool

    /// Mirror R11: paired, with no host content yet.
    public var isWaitingForHost: Bool { !hasHostContent }

    public init(
        generatedAt: Date,
        providerOrder: [ProviderID],
        projections: [ProviderID: DisplayAccountsProjection],
        snapshots: [AccountKey: UsageSnapshot],
        apiSpendProviderOrder: [ProviderID],
        apiSpendSnapshots: [ProviderID: APISpendSnapshot],
        displayNames: [ProviderID: String],
        apiSpendDisplayNames: [ProviderID: String],
        capabilities: [ProviderID: ProviderCapabilityStatus],
        colabNextRefillDays: [AccountKey: Date],
        accountAttention: [AccountKey: CompanionAttention] = [:],
        capabilityAttention: [ProviderID: CompanionAttention] = [:],
        apiSpendAttention: [ProviderID: CompanionSpendAttention] = [:],
        hasHostContent: Bool = true
    ) {
        self.generatedAt = generatedAt
        self.providerOrder = providerOrder
        self.projections = projections
        self.snapshots = snapshots
        self.apiSpendProviderOrder = apiSpendProviderOrder
        self.apiSpendSnapshots = apiSpendSnapshots
        self.displayNames = displayNames
        self.apiSpendDisplayNames = apiSpendDisplayNames
        self.capabilities = capabilities
        self.colabNextRefillDays = colabNextRefillDays
        self.accountAttention = accountAttention
        self.capabilityAttention = capabilityAttention
        self.apiSpendAttention = apiSpendAttention
        self.hasHostContent = hasHostContent
    }

    public static let empty = MirroredUsageState(
        generatedAt: .distantPast,
        providerOrder: [],
        projections: [:],
        snapshots: [:],
        apiSpendProviderOrder: [],
        apiSpendSnapshots: [:],
        displayNames: [:],
        apiSpendDisplayNames: [:],
        capabilities: [:],
        colabNextRefillDays: [:],
        hasHostContent: false
    )
}

/// Converts a resolved Direct Sync / Companion snapshot into macOS `UsageStore` domain models.
///
/// Mirror KTD6: freshness is applied here, as of `now`, by the phone's rule for the app
/// surface (`CompanionFreshnessRule`), so host readings age on this Mac exactly as they do on
/// the iPhone. The dim clock is the host's `generatedAt` (through the rule's `dimBase`); the
/// connection state never enters. Past the dim moment every live reading turns last-read with
/// the observation time the host gave it; a window past its reset (plus the grace, none for a
/// remembered row) with no newer reading turns unavailable since that reset. Windows the host
/// already sent stale or unavailable keep their own freshness and observation times.
public enum CompanionMirrorProjector {
    /// Mirror KTD6: the reason a dimmed host reading carries. The card says "Last read <age>"
    /// from its capture time; this is never shown as a sentence of its own.
    public static let hostSilentReason = FailureReason.transient("Last known usage")

    public static func project(_ content: CompanionResolvedContent, now: Date) -> MirroredUsageState {
        let dimmed = CompanionFreshnessRule.isDimmed(content.freshness, surface: .app, at: now)
        var providerOrder: [ProviderID] = []
        var projections: [ProviderID: DisplayAccountsProjection] = [:]
        var snapshots: [AccountKey: UsageSnapshot] = [:]
        var displayNames: [ProviderID: String] = [:]
        var capabilities: [ProviderID: ProviderCapabilityStatus] = [:]
        var colabNextRefillDays: [AccountKey: Date] = [:]
        var accountAttention: [AccountKey: CompanionAttention] = [:]
        var capabilityAttention: [ProviderID: CompanionAttention] = [:]

        for provider in content.providers {
            let providerID = ProviderID(provider.id)
            if !providerOrder.contains(providerID) {
                providerOrder.append(providerID)
            }
            displayNames[providerID] = provider.displayName

            if let attention = provider.capabilityAttention {
                capabilityAttention[providerID] = attention
                capabilities[providerID] = ProviderCapabilityStatus(
                    state: capabilityState(for: attention),
                    observedAt: content.generatedAt
                )
            } else {
                capabilities[providerID] = ProviderCapabilityStatus(
                    state: .available,
                    observedAt: content.generatedAt
                )
            }

            var rows: [DisplayAccount] = []
            var primaryKey: AccountKey?
            var seenKeys = Set<AccountKey>()

            for resolvedAccount in provider.accounts {
                let rawID = resolvedAccount.accountID ?? AccountID.primary.raw
                let accountID = AccountID(rawID)
                let key = AccountKey(providerID: providerID, accountID: accountID)
                guard seenKeys.insert(key).inserted else { continue }

                let account = ProviderAccount(
                    id: accountID,
                    providerID: providerID,
                    label: resolvedAccount.title.isEmpty ? "Account" : resolvedAccount.title,
                    isBuiltIn: accountID == .primary && !resolvedAccount.isRemembered
                )
                let kind: DisplayAccountKind = resolvedAccount.isRemembered ? .remembered : .engine
                rows.append(DisplayAccount(account: account, kind: kind))
                if primaryKey == nil, kind == .engine {
                    primaryKey = key
                }

                snapshots[key] = usageSnapshot(
                    from: resolvedAccount,
                    providerID: providerID,
                    fallbackCapturedAt: content.generatedAt,
                    dimmed: dimmed,
                    now: now
                )
                if case .stale = resolvedAccount.freshness {
                    accountAttention[key] = resolvedAccount.attention ?? .unknown
                }
                if let refillDay = resolvedAccount.colabNextRefillDay {
                    colabNextRefillDays[key] = refillDay
                }
            }

            projections[providerID] = DisplayAccountsProjection(
                providerID: providerID,
                rows: rows,
                primaryKey: primaryKey,
                mergeMap: [:]
            )
        }

        var apiSpendOrder: [ProviderID] = []
        var apiSpendSnapshots: [ProviderID: APISpendSnapshot] = [:]
        var apiSpendDisplayNames: [ProviderID: String] = [:]
        var apiSpendAttention: [ProviderID: CompanionSpendAttention] = [:]

        for spend in content.apiSpend {
            let providerID = ProviderID(spend.id)
            if !apiSpendOrder.contains(providerID) {
                apiSpendOrder.append(providerID)
            }
            apiSpendDisplayNames[providerID] = spend.displayName
            apiSpendSnapshots[providerID] = apiSpendSnapshot(from: spend, providerID: providerID, dimmed: dimmed)
            if case .stale = spend.freshness {
                apiSpendAttention[providerID] = spend.attention.map(CompanionSpendAttention.init) ?? .unknown
            }
        }

        return MirroredUsageState(
            generatedAt: content.generatedAt,
            providerOrder: providerOrder,
            projections: projections,
            snapshots: snapshots,
            apiSpendProviderOrder: apiSpendOrder,
            apiSpendSnapshots: apiSpendSnapshots,
            displayNames: displayNames,
            apiSpendDisplayNames: apiSpendDisplayNames,
            capabilities: capabilities,
            colabNextRefillDays: colabNextRefillDays,
            accountAttention: accountAttention,
            capabilityAttention: capabilityAttention,
            apiSpendAttention: apiSpendAttention
        )
    }

    /// Mirror KTD6: the next moment `project(_:now:)` would return something different with
    /// no new snapshot: the app surface's dim moment, or a shown window's reset plus the grace
    /// (`CompanionTimelineSchedule`'s crossings, on every account). Nil when nothing is left to
    /// cross after `now`.
    public static func nextTransition(in content: CompanionResolvedContent, after now: Date) -> Date? {
        var moments: [Date] = [CompanionFreshnessRule.dimsAt(content.freshness, surface: .app)]
        for account in content.providers.flatMap(\.accounts) {
            let grace = account.isRemembered ? 0 : CompanionFreshnessRule.pastResetGrace
            for window in account.widgetWindows where window.hasDisplayValue {
                guard let deadline = window.resetSchedule.deadline else { continue }
                if let observed = window.observedAt ?? window.freshness.observedAt, !(observed < deadline) { continue }
                moments.append(deadline.addingTimeInterval(grace))
            }
        }
        return moments.filter { $0 > now }.min()
    }

    private static func usageSnapshot(
        from account: CompanionResolvedAccount,
        providerID: ProviderID,
        fallbackCapturedAt: Date,
        dimmed: Bool,
        now: Date
    ) -> UsageSnapshot {
        let capturedFallback = account.capturedAt ?? fallbackCapturedAt
        let windows = account.windows.map {
            agedWindow(
                $0.summary, isRemembered: account.isRemembered, dimmed: dimmed,
                observedFallback: capturedFallback, now: now)
        }
        let freshness: Freshness
        switch account.freshness {
        case .live:
            freshness = dimmed ? .stale(hostSilentReason) : .live
        case .pending:
            freshness = .pending
        case .stale(_, let needsAttention):
            // Mirror KTD7: the reason keeps only the host's permanence; its sentence comes
            // from the typed attention, pointed at the host, never from the wire's text.
            // Cards and the widget read `accountAttention` itself.
            let message = CompanionAttentionCopy.account(
                account.attention, title: account.title, audience: .mirroringMac)
            freshness = .stale(needsAttention ? .needsReauth(message) : .transient(message))
        }
        let capturedAt: Date? = freshness == .pending ? nil : (account.capturedAt ?? fallbackCapturedAt)
        return UsageSnapshot(
            providerID: providerID,
            windows: windows,
            planLabel: account.planName,
            accountEmail: nil,
            bankedResets: account.bankedResets,
            capturedAt: capturedAt,
            freshness: freshness,
            colabComputeUnits: account.colabComputeUnits.map(Double.init)
        )
    }

    /// The phone's per-row rule (`CompanionCardPresentation.meterRows`) followed by its
    /// surface dimming: a window past its reset is unavailable since that reset, otherwise a
    /// live window on a dimmed surface is last-read at the host's own observation time.
    private static func agedWindow(
        _ summary: WidgetWindowSummary, isRemembered: Bool, dimmed: Bool, observedFallback: Date, now: Date
    ) -> UsageWindow {
        if summary.hasDisplayValue,
           let resetAt = CompanionFreshnessRule.pastResetTime(summary, at: now, isRemembered: isRemembered)
        {
            return usageWindow(from: summary.madeUnavailable(since: resetAt))
        }
        let window = usageWindow(from: summary)
        guard dimmed, window.freshness.isLive else { return window }
        return window.withFreshness(.stale(observedAt: summary.observedAt ?? observedFallback))
    }

    private static func usageWindow(from summary: WidgetWindowSummary) -> UsageWindow {
        let kind: WindowKind
        switch summary.kind {
        case .fiveHour:
            kind = .fiveHour
        case .weekly:
            kind = .weekly
        case .other(let name):
            if let duration = summary.billingPeriodDuration, duration > 0 {
                kind = .billingPeriod(label: name, duration: duration)
            } else {
                kind = .other(name)
            }
        }
        let freshness: UsageWindowFreshness
        switch summary.freshness {
        case .live:
            freshness = .live
        case .stale(let observedAt):
            freshness = .stale(observedAt: observedAt)
        case .unavailable(let since):
            freshness = .unavailable(since: since)
        }
        let utilization = summary.utilization ?? (100 - summary.percentRemaining)
        return UsageWindow(
            kind: kind,
            utilization: utilization,
            resetSchedule: summary.resetSchedule,
            resetLabel: summary.resetLabel,
            resetTimeZoneIdentifier: summary.resetTimeZoneIdentifier,
            freshness: freshness,
            observedAt: summary.observedAt
        )
    }

    private static func apiSpendSnapshot(
        from summary: WidgetAPISpendSummary,
        providerID: ProviderID,
        dimmed: Bool
    ) -> APISpendSnapshot {
        let freshness: Freshness
        switch summary.freshness {
        case .live:
            freshness = dimmed ? .stale(hostSilentReason) : .live
        case .pending:
            freshness = .pending
        case .stale(let message, let needsAttention):
            if needsAttention {
                freshness = .stale(.needsReauth(message))
            } else {
                freshness = .stale(.transient(message))
            }
        }
        return APISpendSnapshot(
            providerID: providerID,
            displayName: summary.displayName,
            amount: summary.amount,
            currency: summary.currency,
            periodLabel: summary.periodLabel,
            kind: summary.kind ?? .periodSpend,
            capturedAt: summary.capturedAt,
            freshness: freshness
        )
    }

    private static func capabilityState(for attention: CompanionAttention) -> ProviderCapabilityState {
        switch attention {
        case .cliMissing:
            return .confirmedAbsent
        default:
            return .available
        }
    }
}

/// Mirror KTD8: what a mirrored account draws. The phone's rule
/// (`MirrorPresentation.body(for:title:)`) over the projected snapshot and the host's typed
/// attention: a permanent problem, or a stale account with nothing to show, is one sentence
/// pointed at the host; transient staleness keeps its dimmed meters.
public enum MirroredAccountBody: Equatable, Sendable {
    case pending
    case meters(dimmed: Bool)
    case hostStatus(String, keepsMeters: Bool)
}

/// Mirror KTD7, KTD8: the mirrored card's decisions. Nothing here reads local setup or local
/// capability state, and nothing offers a local recovery action.
public enum MirroredCardRecipe {
    public static func accountBody(
        snapshot: UsageSnapshot, attention: CompanionAttention?, title: String?, isRemembered: Bool
    ) -> MirroredAccountBody {
        if isRemembered { return .meters(dimmed: true) }
        switch snapshot.freshness {
        case .pending:
            return .pending
        case .live:
            return .meters(dimmed: false)
        case .stale(let reason):
            let hasRows = !snapshot.windows.isEmpty
            guard reason.isPermanent || !hasRows else { return .meters(dimmed: true) }
            return .hostStatus(
                CompanionAttentionCopy.account(attention, title: title, audience: .mirroringMac),
                keepsMeters: hasRows)
        }
    }

    /// The host's provider-scope state as one sentence, or nil when the host reports none.
    public static func providerStatus(_ attention: CompanionAttention?) -> String? {
        attention.map { CompanionAttentionCopy.account($0, audience: .mirroringMac) }
    }

    /// Mirror R14: a mirrored spend row's status. This Mac fetches no spend, so the local
    /// row's retry sentence ("Headroom tries again on its next check") and its Add Key or
    /// Replace Key button never appear. A row dimmed only because the host went quiet
    /// (`attention` nil) keeps its age tag and has no sentence; a row the host reported
    /// stale takes the host's typed category for its tag and a sentence pointed at the main
    /// Mac. Live and pending rows are the local row's status.
    public static func spendStatus(
        _ snapshot: APISpendSnapshot, attention: CompanionSpendAttention?, now: Date
    ) -> APISpendRowStatus {
        let readAt = (capturedAt: snapshot.capturedAt, now: now)
        guard case .stale(let reason) = snapshot.freshness else {
            return APISpendPresentation.rowStatus(
                freshness: snapshot.freshness, providerID: snapshot.providerID,
                displayName: snapshot.displayName, kind: snapshot.kind, readAt: readAt)
        }
        let typed = attention?.apiSpendAttention ?? (reason.isPermanent ? .setupRequired : .retryable)
        let tag = APISpendPresentation.rowStatus(
            freshness: .stale(message: "", needsAttention: reason.isPermanent), attention: typed,
            providerID: snapshot.providerID, displayName: snapshot.displayName, kind: snapshot.kind,
            readAt: readAt)
        return APISpendRowStatus(
            badge: tag.badge,
            shortBadge: tag.shortBadge,
            tone: tag.tone,
            message: attention.map { CompanionAttentionCopy.spend($0, audience: .mirroringMac) },
            callToAction: nil,
            remoteHint: nil,
            keyNeedsAttention: tag.keyNeedsAttention)
    }
}
#endif
