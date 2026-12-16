#if os(macOS)
import Foundation

/// Projected macOS `UsageStore` view of a lossless v4 `CompanionResolvedContent` received from
/// another Mac over Direct Sync. Pure value type so projection rules are pinned in unit tests
/// without standing up a store or network server.
public struct MirroredUsageState: Equatable, Sendable {
    public let sourceID: String?
    public let generation: Int64?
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
    public let displayBlock: CompanionDisplayBlock?

    public init(
        sourceID: String?,
        generation: Int64?,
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
        displayBlock: CompanionDisplayBlock?
    ) {
        self.sourceID = sourceID
        self.generation = generation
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
        self.displayBlock = displayBlock
    }

    public static let empty = MirroredUsageState(
        sourceID: nil,
        generation: nil,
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
        displayBlock: nil
    )
}

/// Converts a resolved Direct Sync / Companion snapshot into macOS `UsageStore` domain models.
public enum CompanionMirrorProjector {
    public static func project(_ content: CompanionResolvedContent) -> MirroredUsageState {
        var providerOrder: [ProviderID] = []
        var projections: [ProviderID: DisplayAccountsProjection] = [:]
        var snapshots: [AccountKey: UsageSnapshot] = [:]
        var displayNames: [ProviderID: String] = [:]
        var capabilities: [ProviderID: ProviderCapabilityStatus] = [:]
        var colabNextRefillDays: [AccountKey: Date] = [:]

        for provider in content.providers {
            let providerID = ProviderID(provider.id)
            if !providerOrder.contains(providerID) {
                providerOrder.append(providerID)
            }
            displayNames[providerID] = provider.displayName

            if let capabilityAttention = provider.capabilityAttention {
                capabilities[providerID] = ProviderCapabilityStatus(
                    state: capabilityState(for: capabilityAttention),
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
                    fallbackCapturedAt: content.generatedAt
                )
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

        for spend in content.apiSpend {
            let providerID = ProviderID(spend.id)
            if !apiSpendOrder.contains(providerID) {
                apiSpendOrder.append(providerID)
            }
            apiSpendDisplayNames[providerID] = spend.displayName
            apiSpendSnapshots[providerID] = apiSpendSnapshot(from: spend, providerID: providerID)
        }

        return MirroredUsageState(
            sourceID: content.sourceID,
            generation: content.generation,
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
            displayBlock: content.display
        )
    }

    private static func usageSnapshot(
        from account: CompanionResolvedAccount,
        providerID: ProviderID,
        fallbackCapturedAt: Date
    ) -> UsageSnapshot {
        let windows = account.windows.map { usageWindow(from: $0) }
        let freshness: Freshness
        switch account.freshness {
        case .live:
            freshness = .live
        case .pending:
            freshness = .pending
        case .stale(let message, let needsAttention):
            if needsAttention {
                freshness = .stale(.needsReauth(message))
            } else {
                freshness = .stale(.transient(message))
            }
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

    private static func usageWindow(from resolved: CompanionResolvedWindow) -> UsageWindow {
        let summary = resolved.summary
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
        providerID: ProviderID
    ) -> APISpendSnapshot {
        let freshness: Freshness
        switch summary.freshness {
        case .live:
            freshness = .live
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
#endif
