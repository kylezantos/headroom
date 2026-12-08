import Foundation

/// One Antigravity account, read through the official `agy` CLI's no-turn `/usage` and
/// `/credits` answers (`AntigravityUsageSource`). The built-in account is `agy`'s own Keychain
/// login; each extra account is a file login in its own Headroom-owned home. The provider only
/// turns a capture into a snapshot: it never spawns, reads a credential or calls Google itself.
public struct AntigravityProvider: UsageProvider {
    public let id = ProviderID.antigravity
    public let accountID: AccountID
    public let displayName = ProviderID.antigravity.displayName
    public let pollingLane: ProviderPollingLane = .serial("antigravity-cli")
    /// Extra accounts sign in with `agy`'s file token storage into their own home, so the
    /// Keychain login stays the built-in account's and Antigravity carries the tested envelope.
    public let accountCapacity = AccountRegistry.testedEnvelope
    /// A timer probe can answer from the source's sticky signed-out or stopped state, so a
    /// Check Now that lands during one gets its own fresh read, as Copilot does.
    public let reusesCachedStatusOnTimerProbes = true

    private let source: any AntigravityUsageSource
    private let home: AntigravityAccountHome
    private let gpuCreditsSource: (any AntigravityGPUCreditsSource)?
    private let showsColabCredits: @Sendable () -> Bool
    private let locale: Locale
    private let now: @Sendable () -> Date

    /// - Parameter home: required, with no default: an extra account must never fall back to
    ///   the built-in Keychain login and silently read another account.
    public init(
        source: any AntigravityUsageSource,
        accountID: AccountID = .primary,
        home: AntigravityAccountHome,
        gpuCreditsSource: (any AntigravityGPUCreditsSource)? = nil,
        showsColabCredits: @escaping @Sendable () -> Bool = { false },
        locale: Locale = .current,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.source = source
        self.accountID = accountID
        self.home = home
        self.gpuCreditsSource = gpuCreditsSource
        self.showsColabCredits = showsColabCredits
        self.locale = locale
        self.now = now
    }

    public func fetchSnapshot() async -> UsageSnapshot {
        switch await source.capture(home: home) {
        case .usage(let usage):
            let capturedAt = now()
            // Colab is read only after a live Antigravity read, and a Colab failure never
            // fails it: the card just shows no Colab line this time.
            var colab: AntigravityGPUCredits?
            if showsColabCredits(), let gpuCreditsSource,
               case .balance(let credits) = await gpuCreditsSource.capture() {
                colab = credits
            }
            return UsageSnapshot(
                providerID: id,
                windows: Self.windows(for: usage.buckets),
                planLabel: creditsLabel(usage.credits),
                accountEmail: usage.email,
                capturedAt: capturedAt,
                freshness: .live,
                colabComputeUnits: colab?.balanceUnits,
                // KTD2: the running report of the same read, for the Mac tooltip only.
                colabActiveRuntimes: colab?.activeAssignments,
                colabUnitsPerHour: colab?.usageRatePerHour
            )
        case .failed(let failure):
            return .stale(for: id, reason: failure.failureReason)
        }
    }

    /// The row a bucket becomes. These labels are stored window IDs and must never change.
    /// Both pools use `.other` so their IDs cannot collide, and the ` 5h`/` weekly` suffixes
    /// give them their display names and reminders. The Claude and GPT pool is "Other", as
    /// Cursor names its second pool, so the Standard card's "Other · Weekly" fits untruncated.
    public static func windowKind(_ pool: AntigravityPool, _ window: AntigravityWindow) -> WindowKind {
        let labelPool: AntigravityRowLabels.Pool = switch pool {
        case .gemini: .gemini
        case .claudeAndGPT: .other
        }
        let labelWindow: AntigravityRowLabels.Window = switch window {
        case .fiveHour: .fiveHour
        case .weekly: .weekly
        }
        return .other(AntigravityRowLabels.stored(labelPool, labelWindow))
    }

    /// Pools in the order the source first reports them, and within each pool the row with
    /// less left first, so a surface that shows one row per pool shows its tighter one. A tie
    /// keeps the source's order. A bucket the source omits has no row.
    static func windows(for buckets: [AntigravityBucket]) -> [UsageWindow] {
        var pools: [AntigravityPool] = []
        for bucket in buckets where !pools.contains(bucket.pool) { pools.append(bucket.pool) }
        return pools.flatMap { pool in
            buckets.enumerated()
                .filter { $0.element.pool == pool }
                .sorted { ($0.element.remainingFraction, $0.offset) < ($1.element.remainingFraction, $1.offset) }
                .map { window(for: $0.element) }
        }
    }

    private static func window(for bucket: AntigravityBucket) -> UsageWindow {
        UsageWindow(
            kind: windowKind(bucket.pool, bucket.window),
            utilization: min(100, max(0, (1 - bucket.remainingFraction) * 100)),
            resetSchedule: bucket.resetsAt.map(ResetSchedule.scheduled) ?? .unresolved(.absent)
        )
    }

    /// The AI-credits balance as a badge, only when above zero: zero or unavailable credits
    /// draw no badge.
    func creditsLabel(_ credits: Double?) -> String? {
        guard let credits, credits > 0 else { return nil }
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 2
        guard let number = formatter.string(from: NSNumber(value: credits)) else { return nil }
        return credits == 1 ? "\(number) credit" : "\(number) credits"
    }
}
