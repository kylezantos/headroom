#if os(macOS)
import Foundation
import Testing
@testable import HeadroomCore

@Suite("Mac Direct Sync Pure Mirror Mode")
struct MacDirectSyncMirrorTests {
    private final class InMemoryTokenStore: DirectSyncTokenStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var token: String?

        func loadToken() -> DirectSyncTokenLookup {
            lock.lock()
            defer { lock.unlock() }
            if let token { return .found(token) }
            return .notFound
        }

        @discardableResult
        func saveToken(_ token: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            self.token = token
            return true
        }

        @discardableResult
        func deleteToken() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            token = nil
            return true
        }
    }

    private struct CountingUsageProvider: UsageProvider {
        let id: ProviderID
        let accountID: AccountID = .primary
        let displayName: String
        let counter: ProbeCounter

        func fetchSnapshot() async -> UsageSnapshot {
            counter.increment()
            return UsageSnapshot(
                providerID: id,
                windows: [],
                planLabel: "Local",
                capturedAt: Date(),
                freshness: .live
            )
        }
    }

    private final class ProbeCounter: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var count = 0
        func increment() {
            lock.lock()
            defer { lock.unlock() }
            count += 1
        }
    }

    @Test("CompanionMirrorProjector projects multi-account providers, remembered rows, Colab units, and API spend")
    func projectsResolvedContentLosslessly() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = now.addingTimeInterval(3600)
        let wireNow = try #require(CompanionWireDate(date: now))
        let wireReset = try #require(CompanionWireDate(date: reset))
        let refillDay = now.addingTimeInterval(86_400 * 5)
        let wireRefill = try #require(CompanionWireDate(date: refillDay))

        let mainClaude = try CompanionAccountSummary(
            id: AccountID.primary.raw,
            title: "matt@esper.io",
            planName: "Max",
            freshness: .live,
            capturedAt: wireNow,
            windows: [
                CompanionSlimWindow(
                    kind: .fiveHour,
                    percentRemaining: 72,
                    utilization: 28,
                    resetKind: .scheduled,
                    resetDeadline: wireReset
                ),
                CompanionSlimWindow(
                    kind: .weekly,
                    percentRemaining: 45,
                    utilization: 55,
                    resetKind: .scheduled,
                    resetDeadline: wireReset
                ),
            ]
        )
        let extraClaude = try CompanionAccountSummary(
            id: "work-2",
            title: "Work",
            planName: "Pro",
            freshness: .stale,
            capturedAt: wireNow,
            attention: .signInAgain,
            needsAttention: true,
            windows: [
                CompanionSlimWindow(
                    kind: .weekly,
                    percentRemaining: 12,
                    utilization: 88,
                    resetKind: .scheduled,
                    resetDeadline: wireReset,
                    freshness: .stale,
                    observedAtOverride: wireNow
                )
            ],
            isRemembered: true
        )
        let agyMain = try CompanionAccountSummary(
            id: AccountID.primary.raw,
            title: "Personal",
            planName: "Ultra",
            freshness: .live,
            capturedAt: wireNow,
            windows: [
                CompanionSlimWindow(
                    kind: .weekly,
                    percentRemaining: 80,
                    utilization: 20,
                    resetKind: .scheduled,
                    resetDeadline: wireReset
                )
            ],
            colabComputeUnits: 420,
            colabNextRefillDay: wireRefill
        )

        let spend = try CompanionSpendSummary(
            id: ProviderID.claude.raw,
            displayName: "Anthropic API",
            amount: 42.5,
            currency: "USD",
            periodLabel: "Dec",
            kind: .periodSpend,
            capturedAt: wireNow,
            freshness: .live
        )

        let capture = CompanionPublishCapture(
            generation: 7,
            generatedAt: wireNow,
            status: .enabled,
            providers: [
                CompanionCapturedProvider(
                    providerID: ProviderID.claude.raw,
                    mode: .subscription,
                    mainAccount: mainClaude,
                    extraAccounts: [extraClaude],
                    apiSpend: spend,
                    effectiveIntervalSeconds: 300
                ),
                CompanionCapturedProvider(
                    providerID: ProviderID.antigravity.raw,
                    mode: .subscription,
                    mainAccount: agyMain,
                    extraAccounts: [],
                    apiSpend: nil,
                    effectiveIntervalSeconds: 300
                ),
            ],
            providerOrder: [ProviderID.claude.raw, ProviderID.antigravity.raw],
            spendOrder: [ProviderID.claude.raw],
            chosenIntervalSeconds: 300,
            display: CompanionDisplayBlock(),
            v3: WidgetSnapshotEnvelope.disabled(generatedAt: now)
        )

        let bundle = try CompanionPublishImage.losslessDirectBundle(
            capture: capture,
            sourceID: UUID().uuidString.lowercased(),
            serverName: "Main Mac",
            macAppVersion: "1.9 (53)"
        )

        let resolution = CompanionSnapshotResolver.resolve(
            CompanionResolverInput(
                manifest: bundle.manifestData,
                providerKeys: bundle.providerPayloads,
                v3: nil,
                cache: .empty,
                now: now
            )
        )
        guard case .content(let content) = resolution.snapshot.state else {
            Issue.record("Expected resolved content, got \(String(describing: resolution.snapshot.state))")
            return
        }

        let projected = CompanionMirrorProjector.project(content, now: now)
        #expect(projected.providerOrder == [ProviderID.claude, .antigravity])
        #expect(projected.apiSpendProviderOrder == [ProviderID.claude])

        let claudeProjection = try #require(projected.projections[.claude])
        #expect(claudeProjection.rows.count == 2)
        #expect(claudeProjection.rows[0].kind == .engine)
        #expect(claudeProjection.rows[0].label == "matt@esper.io")
        #expect(claudeProjection.rows[1].kind == .remembered)
        #expect(claudeProjection.rows[1].label == "Work")
        #expect(claudeProjection.primaryKey == AccountKey(providerID: .claude, accountID: .primary))

        let mainSnap = try #require(projected.snapshots[AccountKey(providerID: .claude, accountID: .primary)])
        #expect(mainSnap.freshness == .live)
        #expect(mainSnap.planLabel == "Max")
        #expect(mainSnap.windows.count == 2)
        #expect(mainSnap.windows[0].percentRemaining == 72)

        let agyKey = AccountKey(providerID: .antigravity, accountID: .primary)
        let agySnap = try #require(projected.snapshots[agyKey])
        #expect(agySnap.colabComputeUnits == 420)
        #expect(projected.colabNextRefillDays[agyKey] == wireRefill.date)

        let apiSpend = try #require(projected.apiSpendSnapshots[.claude])
        #expect(apiSpend.amount == 42.5)
        #expect(apiSpend.currency == "USD")
        #expect(apiSpend.freshness == .live)
    }

    @Test("End-to-end Mac-to-Mac pairing, live snapshot mirror, remote Check Now, and zero local polling")
    @MainActor
    func endToEndMacToMacMirror() async throws {
        let hostSuite = "test.macMirror.host.\(UUID().uuidString)"
        let clientSuite = "test.macMirror.client.\(UUID().uuidString)"
        let hostDefaults = UserDefaults(suiteName: hostSuite)!
        let clientDefaults = UserDefaults(suiteName: clientSuite)!
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("headroom-mac-mirror-\(UUID().uuidString)", isDirectory: true)
        defer {
            hostDefaults.removePersistentDomain(forName: hostSuite)
            clientDefaults.removePersistentDomain(forName: clientSuite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        // 1. Stand up a real DirectSyncServer on loopback representing the host Mac.
        let authStore = DirectSyncAuthStore()
        let grant = authStore.mintPairingGrant()
        let checkNowCounter = ProbeCounter()
        let hostSourceID = UUID().uuidString.lowercased()
        let now = Date()
        let wireNow = try #require(CompanionWireDate(date: now))
        let wireReset = try #require(CompanionWireDate(date: now.addingTimeInterval(7200)))

        let server = DirectSyncServer(
            sourceID: hostSourceID,
            authStore: authStore,
            policy: DirectSyncServer.Policy(
                allowLAN: true,
                tailscaleInterfaceNames: [],
                hasTailscaleRoute: false,
                advertisedEndpoints: [],
                serverName: "Main Studio Mac",
                macAppVersion: "1.9 (53)"
            ),
            onCheckNow: { request in
                checkNowCounter.increment()
                let receipt = try? CompanionReceipt(
                    sourceID: hostSourceID,
                    state: .finished,
                    requestIDs: [request.requestID],
                    finishedAt: wireNow,
                    finishedGeneration: 1
                )
                return DirectSyncCheckNowResponse(accepted: true, receipt: receipt)
            }
        )
        let port = try await server.start(port: 0)
        defer { server.stop() }

        let claudeMain = try CompanionAccountSummary(
            id: AccountID.primary.raw,
            title: "Main Claude",
            planName: "Max",
            freshness: .live,
            capturedAt: wireNow,
            windows: [
                CompanionSlimWindow(
                    kind: .fiveHour,
                    percentRemaining: 64,
                    utilization: 36,
                    resetKind: .scheduled,
                    resetDeadline: wireReset
                )
            ]
        )
        let capture = CompanionPublishCapture(
            generation: 1,
            generatedAt: wireNow,
            status: .enabled,
            providers: [
                CompanionCapturedProvider(
                    providerID: ProviderID.claude.raw,
                    mode: .subscription,
                    mainAccount: claudeMain,
                    extraAccounts: [],
                    apiSpend: nil,
                    effectiveIntervalSeconds: 300
                )
            ],
            providerOrder: [ProviderID.claude.raw],
            spendOrder: [],
            chosenIntervalSeconds: 300,
            display: CompanionDisplayBlock(),
            v3: WidgetSnapshotEnvelope.disabled(generatedAt: now)
        )
        let bundle = try CompanionPublishImage.losslessDirectBundle(
            capture: capture,
            sourceID: hostSourceID,
            serverName: "Main Studio Mac",
            macAppVersion: "1.9 (53)",
            advertisedEndpoints: [DirectSyncEndpoint(kind: .lanIP, baseURL: "http://127.0.0.1:\(port)")]
        )
        server.publishSnapshot(bundle)

        // 2. Create travel Mac's UsageStore with a local probe counter (must not move in Mirror Mode).
        let localProbeCounter = ProbeCounter()
        let travelPrefs = Preferences(defaults: clientDefaults)
        let store = UsageStore(
            providers: [CountingUsageProvider(id: .claude, displayName: "Claude", counter: localProbeCounter)],
            preferences: travelPrefs
        )
        let tokenStore = InMemoryTokenStore()
        let mirrorManager = MacDirectSyncMirrorManager(
            defaults: clientDefaults,
            tokenStore: tokenStore,
            cacheDirectory: tempDir,
            deviceNameProvider: { "Travel MacBook Pro" }
        )
        store.bindDirectSyncMirror(mirrorManager)

        // 3. The travel Mac is already running locally when it pairs (mirror plan U1): its
        // launch refresh probes once, then pairing ends local work.
        await store.start()
        #expect(!store.isMirroring)
        let localProbesBeforePairing = localProbeCounter.count
        #expect(localProbesBeforePairing == 1)

        let pairingLink = DirectSyncPairingURL.buildPairingURL(
            host: "http://127.0.0.1:\(port)",
            code: grant.formattedCode
        )
        try await mirrorManager.pair(linkOrHost: pairingLink)

        #expect(store.isMirroring)
        #expect(store.mirroredMacName == "Main Studio Mac")
        #expect(store.providerOrder == [ProviderID.claude])
        #expect(store.snapshot(for: .claude).freshness == .live)
        #expect(store.snapshot(for: .claude).windows.first?.percentRemaining == 64)
        #expect(store.menuBarMeters.first?.summary.text == "64%")
        #expect(localProbeCounter.count == localProbesBeforePairing)

        // 4. Trigger Refresh on the travel Mac -> hits host Check Now, never local probes.
        store.refreshNow()
        for _ in 0..<40 {
            if checkNowCounter.count > 0 && !store.isRefreshing { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(checkNowCounter.count == 1)
        #expect(localProbeCounter.count == localProbesBeforePairing)
        #expect(!store.isRefreshing)

        // 4b. Card-level retries and due dispatches also stay remote-only and never probe locally.
        store.dispatchDueNow()
        store.dispatchDueNow(for: .claude)
        store.refreshProviderNow(.claude)
        for _ in 0..<40 {
            if checkNowCounter.count >= 2 && !store.isRefreshing { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(checkNowCounter.count == 2)
        #expect(localProbeCounter.count == localProbesBeforePairing)
        #expect(!store.isRefreshing)

        // 5. Unpair cleanly exits Mirror Mode and clears mirrored state.
        await mirrorManager.unpair()
        #expect(!store.isMirroring)
        #expect(!mirrorManager.isPaired)
        #expect(tokenStore.loadToken() == .notFound)
    }

    @Test("DirectSyncFileTokenStore persists and deletes with 0600 permissions")
    func fileTokenStoreRoundTrips() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("headroom-token-test-\(UUID().uuidString)", isDirectory: true)
        let file = dir.appendingPathComponent("token.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DirectSyncFileTokenStore(fileURL: file)
        #expect(store.loadToken() == .notFound)
        #expect(store.saveToken("secret-token-abc"))
        #expect(store.loadToken() == .found("secret-token-abc"))

        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        #expect(store.deleteToken())
        #expect(store.loadToken() == .notFound)
    }
}
#endif
