import Foundation

/// One Devin CLI account, read through the official `devin` CLI's `auth status` and
/// read-only `/usage` panel (`DevinUsageSource`). The built-in account reads the default
/// home (`~/.local/share/devin`); each extra account uses its own XDG-isolated folder.
public struct DevinProvider: UsageProvider {
    public let id = ProviderID.devin
    public let accountID: AccountID
    public let displayName = ProviderID.devin.displayName
    public let pollingLane: ProviderPollingLane = .serial("devin-cli")
    public let accountCapacity = AccountRegistry.testedEnvelope

    public static let dailyKind = DevinUsageParser.dailyWindowKind

    private let source: any DevinUsageSource
    private let home: DevinAccountHome
    private let now: @Sendable () -> Date

    /// - Parameter home: required, with no default: an extra account must never fall back
    ///   to the built-in login and silently read another account.
    public init(
        source: any DevinUsageSource,
        accountID: AccountID = .primary,
        home: DevinAccountHome,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.source = source
        self.accountID = accountID
        self.home = home
        self.now = now
    }

    public func fetchSnapshot() async -> UsageSnapshot {
        switch await source.capture(home: home) {
        case .usage(let parsed, let authPlanLabel, let email):
            let capturedAt = now()
            let windows = parsed.windows.map { window in
                UsageWindow(
                    kind: window.kind,
                    utilization: window.percentUsed,
                    resetSchedule: window.resetsAt.map(ResetSchedule.scheduled) ?? .unresolved(.absent),
                    resetLabel: window.resetLabel,
                    // DV-KTD2: `DevinProvider` is stateless, so it only records that the
                    // deadline is a countdown estimate; `UsageContinuityPolicy` does the hold.
                    resetIsCountdownDerived: window.resetIsCountdownDerived
                )
            }
            return UsageSnapshot(
                providerID: id,
                windows: windows,
                planLabel: authPlanLabel ?? parsed.planLabel,
                accountEmail: email,
                capturedAt: capturedAt,
                freshness: .live,
                identity: AccountIdentity.devin(email: email).map(AccountIdentityOutcome.known) ?? .absent
            )
        case .noQuotaData(let authPlanLabel, let email):
            let capturedAt = now()
            let monthStart = CopilotLedgerCalculator.utcMonth(containing: capturedAt).lowerBound
            let placeholder = UsageWindow(
                kind: .weekly,
                utilization: 0,
                resetSchedule: .unresolved(.absent),
                freshness: .unavailable(since: monthStart)
            )
            return UsageSnapshot(
                providerID: id,
                windows: [placeholder],
                planLabel: authPlanLabel,
                accountEmail: email,
                capturedAt: capturedAt,
                freshness: .live,
                identity: AccountIdentity.devin(email: email).map(AccountIdentityOutcome.known) ?? .absent
            )
        case .failed(let failure):
            return .stale(for: id, reason: failure.failureReason)
        }
    }
}
