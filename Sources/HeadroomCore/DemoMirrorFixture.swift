#if os(macOS)
import Foundation

/// Mirror U11 (KTD13, R25): the mirrored scenarios' host side. Each pose is a connection
/// state plus the content a host would serve, built the way a real host builds it (the
/// phone projection of its snapshots, a lossless Direct Sync bundle, the resolver), so the
/// mirroring store projects, ages and attends to it exactly as it does real host content.
extension DemoFixture {
    /// What a mirrored scenario applies to its store, through the KTD13 seam only.
    public struct MirrorPose: Sendable {
        public let connection: MacMirrorConnection
        /// Nil poses a paired Mac still waiting for its host's first content (R11).
        public let content: CompanionResolvedContent?
        /// The host then revokes this Mac, which runs the real exit and leaves its notice.
        public let endsRevoked: Bool

        @MainActor
        public func apply(to store: UsageStore) {
            store.poseMirror(connection: connection, content: content)
            guard endsRevoked else { return }
            store.poseMirror(
                connection: MacMirrorConnection(
                    state: .revoked, hostSourceID: connection.hostSourceID,
                    hostName: connection.hostName, routeKind: nil),
                content: nil)
        }
    }

    public static let mirrorHostName = "Studio Mac"
    public static let mirrorHostSourceID = "5f0d2c1e-8b7a-4e43-9c1d-2a6b3e4f5a60"
    /// The host's chosen interval. The app surface dims past max(15 min, 2 × 300 s).
    static let mirrorHostIntervalSeconds = 300

    /// The pose for a mirrored scenario, relative to `now`; nil for every other scenario.
    public static func mirrorPose(for scenario: MultiAccountScenario, now: Date = Date()) -> MirrorPose? {
        let live = MacDirectSyncMirrorState.live(.tailscaleHTTPS)
        func pose(_ state: MacDirectSyncMirrorState, _ shape: MirrorHostShape?, publishedAgo: TimeInterval = 60,
                  endsRevoked: Bool = false) -> MirrorPose {
            let routeKind: DirectSyncRouteKind? = if case .live(let route) = state { route } else { nil }
            return MirrorPose(
                connection: MacMirrorConnection(
                    state: state, hostSourceID: mirrorHostSourceID, hostName: mirrorHostName, routeKind: routeKind),
                content: shape.flatMap { mirrorHostContent($0, generatedAt: now.addingTimeInterval(-publishedAgo)) },
                endsRevoked: endsRevoked)
        }
        return switch scenario {
        case .mirrored: pose(live, .healthy)
        case .mirroredDimmed: pose(.offline, .healthy, publishedAgo: 40 * 60)
        // The 5-hour reset falls 30 minutes after publish, 20 minutes before now: past the
        // 10-minute grace, so the number hides.
        case .mirroredPastReset: pose(.offline, .healthy(fiveHourResetAfterPublish: 30 * 60), publishedAgo: 50 * 60)
        case .mirroredWaiting: pose(.reconnecting, nil)
        case .mirroredUnreachable: pose(.offline, .healthy, publishedAgo: 5 * 60)
        case .mirroredRevoked: pose(live, .healthy, endsRevoked: true)
        case .mirroredAttention: pose(live, .attention)
        case .mirroredDifferentMac: pose(.differentMac, .healthy, publishedAgo: 3 * 60)
        default: nil
        }
    }

    enum MirrorHostShape {
        case healthy(fiveHourResetAfterPublish: TimeInterval)
        case attention

        static let healthy = MirrorHostShape.healthy(fiveHourResetAfterPublish: 2.5 * 3600)
    }

    /// The host's content, resolved as this Mac first saw it at `generatedAt`.
    static func mirrorHostContent(_ shape: MirrorHostShape, generatedAt: Date) -> CompanionResolvedContent? {
        guard let stamp = CompanionWireDate(date: generatedAt) else { return nil }
        let fiveHourReset: TimeInterval
        let attention: Bool
        switch shape {
        case .healthy(let reset):
            fiveHourReset = reset
            attention = false
        case .attention:
            fiveHourReset = 2.5 * 3600
            attention = true
        }
        func windows(fiveHour: Double, weekly: Double) -> [UsageWindow] {
            [
                UsageWindow(kind: .fiveHour, utilization: fiveHour, resetsAt: generatedAt.addingTimeInterval(fiveHourReset)),
                UsageWindow(kind: .weekly, utilization: weekly, resetsAt: generatedAt.addingTimeInterval(3 * 86_400 + 4 * 3600)),
            ]
        }
        func account(_ id: AccountID, _ title: String, _ snapshot: UsageSnapshot,
                     isBuiltIn: Bool, session: CompanionSessionInput? = nil) -> CompanionAccountSummary? {
            CompanionPhoneProjection.account(
                id: id, title: title, snapshot: snapshot,
                attention: CompanionAttentionMapping.accountAttention(
                    freshness: snapshot.freshness, isBuiltIn: isBuiltIn, session: session))
        }

        // Host attention: Personal's read failed transiently with nothing kept to show (the
        // card says the host will try again), Work waits on a workspace approval.
        let personal = attention
            ? UsageSnapshot(providerID: .claude, windows: [], planLabel: "Max", capturedAt: generatedAt,
                            freshness: .stale(.transient("Usage read failed")))
            : UsageSnapshot(providerID: .claude, windows: windows(fiveHour: 34, weekly: 58),
                            planLabel: "Max", capturedAt: generatedAt, freshness: .live)
        let work = attention
            ? UsageSnapshot(providerID: .claude, windows: [], planLabel: "Team", capturedAt: generatedAt,
                            freshness: .stale(.providerSetup(.claudeTrustRequired)))
            : UsageSnapshot(providerID: .claude, windows: windows(fiveHour: 71, weekly: 47),
                            planLabel: "Team", capturedAt: generatedAt, freshness: .live)
        // A missing CLI withholds the account's reading (capability scope), so the host's
        // Codex main carries only its last known windows.
        let codexObserved = generatedAt.addingTimeInterval(-2 * 3600)
        let codex = attention
            ? UsageSnapshot(
                providerID: .codex,
                windows: [UsageWindow(kind: .weekly, utilization: 36,
                                      resetsAt: generatedAt.addingTimeInterval(5 * 86_400),
                                      freshness: .stale(observedAt: codexObserved), observedAt: codexObserved)],
                planLabel: "Plus", capturedAt: codexObserved, freshness: .stale(.transient("Usage read failed")))
            : UsageSnapshot(
                providerID: .codex,
                windows: [UsageWindow(kind: .weekly, utilization: 36, resetsAt: generatedAt.addingTimeInterval(5 * 86_400))],
                planLabel: "Plus", capturedAt: generatedAt, freshness: .live)
        let spend = APISpendSnapshot(
            providerID: .claude, displayName: "Anthropic API", amount: 142.67, currency: "usd",
            periodLabel: APISpendPeriod.currentMonth.label, capturedAt: generatedAt, freshness: .live)

        guard let claudeMain = account(.primary, "Personal", personal, isBuiltIn: true),
              let claudeWork = account(AccountID("studio-work"), "Work", work, isBuiltIn: false),
              let codexMain = account(.primary, "Personal", codex, isBuiltIn: true)
        else { return nil }
        let interval = Double(mirrorHostIntervalSeconds)
        let capture = CompanionPublishCapture(
            generation: 12, generatedAt: stamp, status: .enabled,
            providers: [
                CompanionCapturedProvider(
                    providerID: ProviderID.claude.raw, mode: .subscription, mainAccount: claudeMain,
                    extraAccounts: [claudeWork], apiSpend: CompanionPhoneProjection.spend(spend),
                    effectiveIntervalSeconds: interval),
                CompanionCapturedProvider(
                    providerID: ProviderID.codex.raw, mode: .subscription,
                    capabilityAttention: attention
                        ? CompanionAttentionMapping.providerAttention(capability: .confirmedAbsent, sessions: [])
                        : nil,
                    mainAccount: codexMain, effectiveIntervalSeconds: interval),
            ],
            providerOrder: [ProviderID.claude.raw, ProviderID.codex.raw],
            spendOrder: [ProviderID.claude.raw],
            chosenIntervalSeconds: mirrorHostIntervalSeconds, display: CompanionDisplayBlock(),
            v3: WidgetSnapshotEnvelope.disabled(generatedAt: generatedAt))
        guard let bundle = try? CompanionPublishImage.losslessDirectBundle(
            capture: capture, sourceID: mirrorHostSourceID, serverName: mirrorHostName, macAppVersion: "1.9 (53)")
        else { return nil }
        return CompanionSnapshotResolver.resolve(
            CompanionResolverInput(
                manifest: bundle.manifestData, providerKeys: bundle.providerPayloads, v3: nil,
                cache: .empty, now: generatedAt)
        ).snapshot.content
    }
}
#endif
