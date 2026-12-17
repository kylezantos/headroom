#if os(macOS)
import Foundation
import Network
import Testing
@testable import HeadroomCore

extension MacDirectSyncMirrorManager {
    /// Pairs from a pasted link the way the Settings tile does (`MirrorPairingInput`): the
    /// link's host and code.
    func pair(link: String) async throws(MacMirrorPairingError) {
        let parsed = DirectSyncPairingURL.parse(link)
        try await pair(hostInput: parsed.host, code: parsed.code)
    }
}

@Suite("Mac Direct Sync mirror mode")
struct MacDirectSyncMirrorTests {
    private final class InMemoryTokenStore: DirectSyncTokenStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var token: String?
        private var unavailable = false

        /// A locked store: the token is there but cannot be read yet.
        var isUnavailable: Bool {
            get { lock.withLock { unavailable } }
            set { lock.withLock { unavailable = newValue } }
        }

        func loadToken() -> DirectSyncTokenLookup {
            lock.lock()
            defer { lock.unlock() }
            if unavailable { return .unavailable }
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

        // 3. The travel Mac is already running locally when it pairs: its
        // launch refresh probes once, then pairing ends local work.
        await store.start()
        #expect(!store.isMirroring)
        let localProbesBeforePairing = localProbeCounter.count
        #expect(localProbesBeforePairing == 1)

        let pairingLink = DirectSyncPairingURL.buildPairingURL(
            host: "http://127.0.0.1:\(port)",
            code: grant.formattedCode
        )
        try await mirrorManager.pair(link: pairingLink)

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

    // MARK: - Pairing lifecycle (mirror KTD11)

    /// A loopback host Mac: a real Direct Sync server with a Claude reading at `percent`.
    @MainActor
    private final class LoopbackHost {
        let sourceID: String
        let name: String
        let authStore = DirectSyncAuthStore()
        let server: DirectSyncServer
        let port: UInt16

        init(name: String, sourceID: String = UUID().uuidString.lowercased(), percent: Double?) async throws {
            self.name = name
            self.sourceID = sourceID
            let id = sourceID
            server = DirectSyncServer(
                sourceID: sourceID, authStore: authStore,
                policy: DirectSyncServer.Policy(allowLAN: true, serverName: name, macAppVersion: "1.9 (53)"),
                onCheckNow: { request in
                    let receipt = try? CompanionReceipt(
                        sourceID: id, state: .running, requestIDs: [request.requestID], total: 1, completed: 0)
                    return DirectSyncCheckNowResponse(accepted: true, receipt: receipt)
                })
            port = try await server.start(port: 0)
            if let percent { try publish(percent: percent, generation: 1) }
        }

        func publish(percent: Double, generation: Int64) throws {
            server.publishSnapshot(try MacDirectSyncMirrorTests.bundle(
                sourceID: sourceID, name: name, percent: percent, generation: generation))
        }

        /// Opens a pairing grant; `code` overrides the grant's own code (a wrong code), and
        /// `relayPort` sends the pairing, and so every later request, through a relay.
        func link(code: String? = nil, through relayPort: UInt16? = nil) -> String {
            let grant = authStore.mintPairingGrant()
            return DirectSyncPairingURL.buildPairingURL(
                host: "http://127.0.0.1:\(relayPort ?? port)", code: code ?? grant.formattedCode)
        }

        var pairedDeviceCount: Int { authStore.pairedDevices().count }
    }

    nonisolated static func bundle(
        sourceID: String, name: String, percent: Double, generation: Int64
    ) throws -> DirectSyncSnapshotBundle {
        let now = Date()
        let stamp = try #require(CompanionWireDate(date: now))
        let reset = try #require(CompanionWireDate(date: now.addingTimeInterval(7200)))
        let main = try CompanionAccountSummary(
            id: AccountID.primary.raw, title: "\(name) Claude", planName: "Max", freshness: .live,
            capturedAt: stamp,
            windows: [
                CompanionSlimWindow(
                    kind: .fiveHour, percentRemaining: percent, utilization: 100 - percent,
                    resetKind: .scheduled, resetDeadline: reset)
            ])
        let capture = CompanionPublishCapture(
            generation: generation, generatedAt: stamp, status: .enabled,
            providers: [
                CompanionCapturedProvider(
                    providerID: ProviderID.claude.raw, mode: .subscription, mainAccount: main,
                    extraAccounts: [], apiSpend: nil, effectiveIntervalSeconds: 300)
            ],
            providerOrder: [ProviderID.claude.raw], spendOrder: [], chosenIntervalSeconds: 300,
            display: CompanionDisplayBlock(), v3: WidgetSnapshotEnvelope.disabled(generatedAt: now))
        return try CompanionPublishImage.losslessDirectBundle(
            capture: capture, sourceID: sourceID, serverName: name, macAppVersion: "1.9 (53)")
    }

    /// A travel Mac: a store with no local providers bound to a real manager.
    @MainActor
    private final class TravelMac {
        let suite = "headroom.u7.travel.\(UUID().uuidString)"
        let defaults: UserDefaults
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("headroom-u7-\(UUID().uuidString)", isDirectory: true)
        let tokenStore = InMemoryTokenStore()
        let store: UsageStore
        let manager: MacDirectSyncMirrorManager

        init(ownSourceID: String? = nil, profile: DirectSyncPairedProfile? = nil, token: String? = nil) {
            defaults = UserDefaults(suiteName: suite)!
            if let profile { DirectSyncProfileStore(defaults: defaults).save(profile) }
            if let token { tokenStore.saveToken(token) }
            store = UsageStore(providers: [], preferences: Preferences(defaults: defaults))
            manager = MacDirectSyncMirrorManager(
                defaults: defaults, tokenStore: tokenStore, cacheDirectory: directory,
                deviceNameProvider: { "Travel Mac" }, ownSourceID: { ownSourceID })
            store.bindDirectSyncMirror(manager)
        }

        var percent: Double? { store.snapshot(for: .claude).windows.first?.percentRemaining }

        func tearDown() {
            manager.stopObserving()
            store.engine?.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @MainActor
    private static func settle(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    private final class ReceiptCount {
        var count = 0
    }

    private final class IngestProbe {
        var hostName: String?
        var hadPreviousRows = false
        var wasRefreshing = false
        var hadPendingRequest = false
        var recorded = false
    }

    /// The unit's Verification line: pair X, re-pair to Y, then Y revokes, against two real
    /// loopback servers. Nothing of X is on the store when Y's first snapshot arrives, and X
    /// is told this Mac left.
    @Test("Pair, re-pair to a second host and revoke, against two loopback servers")
    @MainActor
    func pairRePairAndRevokeAgainstTwoServers() async throws {
        let x = try await LoopbackHost(name: "Studio Mac", percent: 64)
        let y = try await LoopbackHost(name: "Office Mac", percent: 30)
        defer { x.server.stop(); y.server.stop() }
        let travel = TravelMac()
        defer { travel.tearDown() }

        try await travel.manager.pair(link: x.link())
        #expect(travel.store.isMirroring)
        #expect(travel.store.mirroredMacName == "Studio Mac")
        #expect(travel.percent == 64)
        #expect(x.pairedDeviceCount == 1)

        // X's receipt and a Refresh of this Mac's own waiting on X.
        let receipts = ReceiptCount()
        let forwardReceipt = travel.manager.onCheckNowReceipt
        travel.manager.onCheckNowReceipt = { receipt in
            receipts.count += 1
            forwardReceipt?(receipt)
        }
        _ = await travel.manager.triggerDirectCheckNow()
        #expect(receipts.count > 0)
        guard case .requested = travel.store.beginMirroredRefresh(requestID: UUID().uuidString.lowercased()) else {
            Issue.record("expected a new request"); return
        }
        #expect(travel.store.isRefreshing)

        let probe = IngestProbe()
        let forward = travel.manager.onSnapshotIngested
        travel.manager.onSnapshotIngested = { [store = travel.store] resolved in
            if !probe.recorded, resolved.content?.sourceID == y.sourceID {
                probe.recorded = true
                probe.hostName = store.mirroredMacName
                probe.hadPreviousRows = !store.mirroredState.snapshots.isEmpty
                probe.wasRefreshing = store.isRefreshing
                probe.hadPendingRequest = store.mirrorRefreshRequest != nil
            }
            forward?(resolved)
        }

        try await travel.manager.pair(link: y.link())
        #expect(probe.recorded)
        #expect(probe.hostName == "Office Mac")
        #expect(!probe.hadPreviousRows, "no row from the previous host before the new host's first snapshot")
        #expect(!probe.wasRefreshing)
        #expect(!probe.hadPendingRequest)
        #expect(travel.store.isMirroring)
        #expect(travel.store.mirroredMacName == "Office Mac")
        #expect(travel.percent == 30)
        #expect(travel.manager.profile?.sourceID == y.sourceID)
        #expect(await Self.settle { x.pairedDeviceCount == 0 }, "the previous host is told, best effort")
        #expect(y.pairedDeviceCount == 1)

        // A 401 on a route that proves Y's identity again ends mirror mode with a notice.
        let device = try #require(y.authStore.pairedDevices().first)
        y.authStore.revokeDevice(deviceID: device.deviceID)
        _ = await travel.manager.checkMacNow()
        #expect(!travel.store.isMirroring)
        #expect(travel.store.mirrorRevocationNotice == MirrorRevocationNotice(hostName: "Office Mac"))
        #expect(travel.tokenStore.loadToken() == .notFound)
    }

    /// Covers AE7. A failed pairing with Y leaves X's profile, token and live stream as they were.
    @Test("Mirroring X, a failed pairing with Y leaves X's profile, token and stream intact")
    @MainActor
    func aFailedPairingLeavesTheCurrentPairingIntact() async throws {
        let x = try await LoopbackHost(name: "Studio Mac", percent: 64)
        let y = try await LoopbackHost(name: "Office Mac", percent: 30)
        defer { x.server.stop(); y.server.stop() }
        let travel = TravelMac()
        defer { travel.tearDown() }

        try await travel.manager.pair(link: x.link())
        let profile = travel.manager.profile
        let token = travel.tokenStore.loadToken()
        #expect(travel.percent == 64)

        do {
            try await travel.manager.pair(link: y.link(code: "AAAA-BBBB"))
            Issue.record("expected the pairing to fail")
        } catch {
            #expect(error == .client(.invalidCode))
        }
        #expect(!travel.manager.isExchangingPairing)
        #expect(travel.manager.profile == profile)
        #expect(travel.tokenStore.loadToken() == token)
        #expect(travel.store.isMirroring)
        #expect(travel.store.mirroredMacName == "Studio Mac")
        #expect(travel.manager.lastErrorMessage == nil, "the failure is reported once, by the throw")

        // The stream to X still runs: a new reading on X reaches the store with no fetch.
        try x.publish(percent: 50, generation: 2)
        #expect(await Self.settle { travel.percent == 50 })
        #expect(x.pairedDeviceCount == 1)
    }

    /// R8: the exchange with this Mac's own server succeeds, so the session it issued is
    /// disconnected again and nothing changes here.
    @Test("Pairing with this Mac's own lineage is refused and the mode stays local")
    @MainActor
    func pairingWithItselfIsRefused() async throws {
        let ownSourceID = UUID().uuidString.lowercased()
        let me = try await LoopbackHost(name: "This Mac", sourceID: ownSourceID, percent: 64)
        defer { me.server.stop() }
        let travel = TravelMac(ownSourceID: ownSourceID)
        defer { travel.tearDown() }

        do {
            try await travel.manager.pair(link: me.link())
            Issue.record("expected a refusal")
        } catch {
            #expect(error == .thisMac)
            #expect(!error.userMessage.contains("iPhone"))
        }
        #expect(!travel.store.isMirroring)
        #expect(travel.store.operatingMode == .local)
        #expect(travel.manager.profile == nil)
        #expect(!travel.manager.isPaired)
        #expect(travel.tokenStore.loadToken() == .notFound)
        #expect(await Self.settle { me.pairedDeviceCount == 0 })
    }

    /// R19: an unbundled build shares the Application Support token file but not the
    /// defaults domain, so a token with no profile may be another build's live pairing.
    @Test("A mirror token with no stored pairing is still present after the manager starts")
    @MainActor
    func anOrphanTokenIsLeftAlone() async throws {
        let travel = TravelMac(token: "another-builds-token")
        defer { travel.tearDown() }
        travel.manager.startObserving()
        _ = await travel.manager.checkMacNow()
        _ = await travel.manager.fetchSnapshotNow()
        #expect(travel.tokenStore.loadToken() == .found("another-builds-token"))
        #expect(!travel.manager.isPaired)
        #expect(!travel.store.isMirroring)
    }

    nonisolated static let restoredHostSourceID = "6f1c2a3b-4d5e-4f60-8a7b-9c0d1e2f3a4b"

    private static func restoredProfile(port: UInt16) -> DirectSyncPairedProfile {
        DirectSyncPairedProfile(
            sourceID: restoredHostSourceID, deviceID: "travel-mac", serverName: "Studio Mac",
            endpoints: [DirectSyncEndpoint(kind: .lanIP, baseURL: "http://127.0.0.1:\(port)")],
            lastRouteKind: .lanIP)
    }

    /// R9, KTD11: the manager's state reaches the store through its one callback, with no
    /// snapshot carrying it.
    @Test("A connection-state change with no new snapshot reaches the store")
    @MainActor
    func aConnectionChangeWithNoSnapshotReachesTheStore() async throws {
        let travel = TravelMac(profile: Self.restoredProfile(port: 9), token: "mirror-token")
        defer { travel.tearDown() }
        #expect(travel.store.isMirroring)
        #expect(travel.store.mirroredConnectionState == .live(.lanIP))

        #expect(await travel.manager.checkMacNow() == false)
        #expect(travel.manager.state == .offline)
        #expect(travel.store.mirroredConnectionState == .offline)
        #expect(travel.store.mirroredMacName == "Studio Mac")
        #expect(travel.store.isMirroring, "an unreachable host never ends mirror mode")
    }

    @Test("A host whose source ID changed is reported as a different Mac and mirror mode stays")
    @MainActor
    func aDifferentMacAtTheAddressKeepsMirrorMode() async throws {
        let stranger = StubHost(environmentSourceIDs: ["0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"])
        let port = try await stranger.start()
        defer { stranger.stop() }
        let travel = TravelMac(profile: Self.restoredProfile(port: port), token: "mirror-token")
        defer { travel.tearDown() }

        #expect(await travel.manager.checkMacNow() == false)
        #expect(travel.manager.state == .differentMac)
        #expect(travel.store.mirroredConnectionState == .differentMac)
        #expect(travel.manager.lastErrorMessage?.contains("different Mac") == true)
        #expect(travel.store.isMirroring)
        #expect(travel.store.mirrorRevocationNotice == nil)
        #expect(travel.tokenStore.loadToken() == .found("mirror-token"))
        #expect(!stranger.sawAuthorization)
    }

    @Test("A 401 on an unverified plain-HTTP route does not end mirror mode")
    @MainActor
    func anUnverifiedUnauthorizedKeepsMirrorMode() async throws {
        // Proves the paired identity once, answers 401, then fails the re-check.
        let impostor = StubHost(environmentSourceIDs: [Self.restoredHostSourceID, "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"])
        let port = try await impostor.start()
        defer { impostor.stop() }
        let travel = TravelMac(profile: Self.restoredProfile(port: port), token: "mirror-token")
        defer { travel.tearDown() }

        #expect(await travel.manager.checkMacNow() == false)
        #expect(impostor.sawAuthorization)
        #expect(travel.store.isMirroring)
        #expect(travel.manager.isPaired)
        #expect(travel.store.mirrorRevocationNotice == nil)
        #expect(travel.tokenStore.loadToken() == .found("mirror-token"))
    }

    @Test("A 401 on a verified route ends mirror mode with a notice naming the host")
    @MainActor
    func aVerifiedUnauthorizedExits() async throws {
        let host = StubHost(environmentSourceIDs: [Self.restoredHostSourceID])
        let port = try await host.start()
        defer { host.stop() }
        let travel = TravelMac(profile: Self.restoredProfile(port: port), token: "mirror-token")
        defer { travel.tearDown() }

        #expect(await travel.manager.checkMacNow() == false)
        #expect(travel.manager.state == .revoked)
        #expect(!travel.store.isMirroring)
        #expect(travel.store.mirrorRevocationNotice == MirrorRevocationNotice(hostName: "Studio Mac"))
        #expect(travel.tokenStore.loadToken() == .notFound)
        #expect(travel.manager.lastErrorMessage?.contains("iPhone") == false)
    }

    @Test("Mac wording for Direct Sync errors never names the iPhone; the phone's is unchanged")
    func macErrorWordingNeverSaysIPhone() {
        let errors: [DirectSyncClientError] = [
            .invalidURL, .incompatibleProtocol(9), .unauthorized, .pairingClosed, .pairingExpired,
            .invalidCode, .rateLimited(retryAfterSeconds: 5), .rateLimited(retryAfterSeconds: nil),
            .funnelForbidden, .snapshotUnavailable, .httpError(statusCode: 503, code: "too_many_streams"),
            .httpError(statusCode: 400, code: "bad_request"), .httpError(statusCode: 500, code: nil),
            .pairingKeyNotSaved, .localNetworkDenied, .unreachable("x"),
        ]
        for error in errors {
            let mac = MirrorCopy.clientError(error)
            #expect(!mac.contains("iPhone"), "\(error): \(mac)")
            #expect(!mac.contains("iOS"), "\(error): \(mac)")
            #expect(!mac.contains("host Mac"), "\(error): \(mac)")
            #expect(MacMirrorPairingError.client(error).userMessage == mac)
        }
        #expect(!MirrorCopy.differentMac.contains("host Mac"))
        // The phone's wording, pinned character for character.
        #expect(errors.map(\.userMessage) == [
            "Enter a valid Tailscale or local address for your Mac.",
            "Update Headroom on your Mac and iPhone so both speak the same protocol.",
            "This iPhone is no longer paired with your Mac. Pair again to resume syncing.",
            "Open Pair iPhone in Headroom on your Mac to get a pairing code.",
            "That pairing code expired. Generate a new code on your Mac.",
            "That pairing code didn’t match. Check the code on your Mac and try again.",
            "Too many attempts. Try again in 5 seconds.",
            "Too many attempts. Try again in a minute.",
            "Headroom refuses Tailscale Funnel traffic. Use your private tailnet address instead.",
            "Your Mac hasn’t published a reading yet. Try again in a moment.",
            "Your Mac is sending to too many devices right now. Try again in a moment.",
            "Your Mac didn’t understand the request. Update Headroom on your Mac and iPhone.",
            "Your Mac returned an unexpected response.",
            "Couldn’t save the pairing key on this device.",
            "Local Network access is off for Headroom. Allow it in iOS Settings or use Tailscale.",
            "Couldn’t reach your Mac. Check that Headroom is open and Tailscale is running.",
        ])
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

    /// Mirror KTD11: a save that cannot complete leaves the current pairing's token as it was.
    @Test("A failed DirectSyncFileTokenStore save leaves the previous token in place")
    func fileTokenStoreFailureKeepsTheOldToken() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("headroom-token-test-\(UUID().uuidString)", isDirectory: true)
        let file = dir.appendingPathComponent("token.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DirectSyncFileTokenStore(fileURL: file)
        #expect(store.saveToken("current-token"))
        // An immutable folder refuses the staging file and the rename.
        #expect(chflags(dir.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(dir.path, 0) }

        #expect(!store.saveToken("replacement-token"))
        #expect(store.loadToken() == .found("current-token"))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(leftovers == ["token.json"])
        let perms = (try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)
    }

    // MARK: Pairing sessions and the stream task (mirror KTD11)

    /// Covers review #4: re-pairing the same host replaces its session, so an earlier
    /// request's 401 must not wipe the replacement token and profile.
    @Test("A late 401 for the replaced token leaves a same-host re-pairing in place")
    @MainActor
    func aLateUnauthorizedFromTheReplacedSessionKeepsTheNewPairing() async throws {
        let host = try await LoopbackHost(name: "Studio Mac", percent: 64)
        let relay = HoldingRelay(upstreamPort: host.port)
        let relayPort = try await relay.start()
        defer { relay.stop(); host.server.stop() }
        let travel = TravelMac()
        defer { travel.tearDown() }

        try await travel.manager.pair(link: host.link(through: relayPort))
        #expect(await Self.settle { relay.count(of: "/api/v1/events") == 1 })
        let oldToken = travel.tokenStore.loadToken()

        relay.holdNextSnapshot()
        let late = Task { await travel.manager.fetchSnapshotNow() }
        #expect(await Self.settle { relay.isHolding })

        try await travel.manager.pair(link: host.link(through: relayPort))
        let newToken = travel.tokenStore.loadToken()
        let newProfile = travel.manager.profile
        #expect(newToken != oldToken)
        #expect(host.pairedDeviceCount == 1, "the exchange replaced the old session")

        relay.release()
        #expect(await late.value == nil)
        #expect(relay.unauthorizedCount == 1, "the held request reached the host and was refused")

        #expect(travel.tokenStore.loadToken() == newToken)
        // The stream updates the profile's contact fields; the pairing itself is the new one.
        #expect(travel.manager.profile?.sourceID == host.sourceID)
        #expect(travel.manager.profile?.pairedAt == newProfile?.pairedAt)
        #expect(travel.manager.isPaired)
        #expect(travel.store.isMirroring)
        #expect(travel.store.mirrorRevocationNotice == nil)
        try host.publish(percent: 50, generation: 2)
        #expect(await Self.settle { travel.percent == 50 }, "the replacement's stream still runs")
    }

    /// Covers review #11: `UsageStore.start()` runs on every popover open.
    @Test("A second store start while mirroring leaves the stream and the verified routes alone")
    @MainActor
    func startingAgainWhileMirroringKeepsTheStream() async throws {
        let host = try await LoopbackHost(name: "Studio Mac", percent: 64)
        let relay = HoldingRelay(upstreamPort: host.port)
        let relayPort = try await relay.start()
        defer { relay.stop(); host.server.stop() }
        let travel = TravelMac()
        defer { travel.tearDown() }

        try await travel.manager.pair(link: host.link(through: relayPort))
        await travel.store.start()
        #expect(await Self.settle { relay.count(of: "/api/v1/events") == 1 })
        let requests = relay.requestCount

        await travel.store.start()
        await travel.store.start()
        try? await Task.sleep(for: .milliseconds(500))

        #expect(relay.requestCount == requests, "no new identity check, snapshot or stream")
        #expect(relay.count(of: "/api/v1/events") == 1)
        try host.publish(percent: 50, generation: 2)
        #expect(await Self.settle { travel.percent == 50 })
    }

    /// A stream loop that ends on its own must not leave a finished task that keeps a later
    /// successful check, or `startObserving()`, from starting a new one.
    @Test("A successful check after the stream loop ended on its own starts a new stream")
    @MainActor
    func aCheckAfterTheLoopEndedRestartsTheStream() async throws {
        let host = try await LoopbackHost(name: "Studio Mac", percent: 64)
        defer { host.server.stop() }
        let travel = TravelMac()
        defer { travel.tearDown() }

        try await travel.manager.pair(link: host.link())
        // A locked token store ends the restarted loop at once: it waits for the store.
        travel.tokenStore.isUnavailable = true
        travel.manager.handleSystemWake()
        #expect(await Self.settle { travel.manager.state == .offline })
        try? await Task.sleep(for: .milliseconds(200))

        travel.tokenStore.isUnavailable = false
        #expect(await travel.manager.checkMacNow())
        try host.publish(percent: 50, generation: 2)
        #expect(await Self.settle { travel.percent == 50 }, "the check started a new stream")
    }
}

/// A loopback relay in front of a host that passes every byte through both ways, except that
/// once armed it holds the next `/api/v1/snapshot` request until `release()`. Records each
/// relayed request's path and counts 401 answers.
final class HoldingRelay: @unchecked Sendable { // guarded by `lock`
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "MacDirectSyncMirrorTests.relay")
    private let upstreamPort: UInt16
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var armed = false
    private var held: (() -> Void)?
    private var paths: [String] = []
    private var unauthorized = 0

    init(upstreamPort: UInt16) {
        self.upstreamPort = upstreamPort
    }

    var isHolding: Bool { lock.withLock { held != nil } }
    var requestCount: Int { lock.withLock { paths.count } }
    var unauthorizedCount: Int { lock.withLock { unauthorized } }
    func count(of path: String) -> Int { lock.withLock { paths.filter { $0 == path }.count } }

    func holdNextSnapshot() { lock.withLock { armed = true } }

    func release() {
        let pending = lock.withLock { () -> (() -> Void)? in
            defer { held = nil }
            return held
        }
        if let pending { queue.async(execute: pending) }
    }

    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        lock.withLock { self.listener = listener }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.readHead(connection, buffer: Data())
        }
        return try await withCheckedThrowingContinuation { continuation in
            let resumed = ResumeOnce()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.claim() { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let error):
                    if resumed.claim() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        lock.withLock {
            listener?.cancel()
            connections.forEach { $0.cancel() }
            connections.removeAll()
            held = nil
        }
    }

    private func readHead(_ client: NWConnection, buffer: Data) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if error != nil || isComplete { client.cancel() } else { self.readHead(client, buffer: buffer) }
                return
            }
            let requestLine = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
                .components(separatedBy: "\r\n").first ?? ""
            let parts = requestLine.split(separator: " ")
            let path = parts.count > 1 ? String(parts[1]) : "/"
            let holds = self.lock.withLock { () -> Bool in
                self.paths.append(path)
                guard self.armed, path == "/api/v1/snapshot" else { return false }
                self.armed = false
                self.held = { [weak self] in self?.relay(client, head: buffer) }
                return true
            }
            if !holds { self.relay(client, head: buffer) }
        }
    }

    private func relay(_ client: NWConnection, head: Data) {
        let upstream = NWConnection(
            host: "127.0.0.1", port: NWEndpoint.Port(rawValue: upstreamPort)!, using: .tcp)
        lock.withLock { connections.append(contentsOf: [client, upstream]) }
        upstream.start(queue: queue)
        upstream.send(content: head, completion: .contentProcessed { _ in })
        pump(from: client, to: upstream, countsUnauthorized: false)
        pump(from: upstream, to: client, countsUnauthorized: true)
    }

    private func pump(from source: NWConnection, to destination: NWConnection, countsUnauthorized: Bool, first: Bool = true) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            if let data, !data.isEmpty {
                if countsUnauthorized, first, data.starts(with: Data("HTTP/1.1 401".utf8)) {
                    self?.lock.withLock { self?.unauthorized += 1 }
                }
                destination.send(content: data, completion: .contentProcessed { _ in })
            }
            if isComplete || error != nil {
                destination.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                return
            }
            self?.pump(from: source, to: destination, countsUnauthorized: countsUnauthorized, first: first && (data?.isEmpty ?? true))
        }
    }
}

/// Mirror KTD7, KTD8, R14, R15: mirrored cards and the Mac widget show the host's
/// state, typed, and nothing local.
@MainActor
@Suite("Mirror host state wins")
struct MirrorHostStateTests {
    nonisolated static let t0 = MirroredFreshnessTests.t0
    nonisolated static let claudeMain = AccountKey(providerID: .claude, accountID: .primary)
    nonisolated static let codexMain = AccountKey(providerID: .codex, accountID: .primary)

    /// One host publish. `claude` and `codex` are each main account's freshness on the wire:
    /// nil is live, otherwise stale with that typed attention and permanence.
    nonisolated static func content(
        claude: (attention: CompanionAttention?, needsAttention: Bool)? = nil,
        codex: (attention: CompanionAttention?, needsAttention: Bool)? = nil,
        claudeCapability: CompanionAttention? = nil,
        extraProviderIDs: [String] = [],
        spend: (freshness: CompanionContentFreshness, attention: CompanionSpendAttention?)? = nil
    ) throws -> CompanionResolvedContent {
        let wireNow = try #require(CompanionWireDate(date: t0))
        let spendSummary = try spend.map {
            try CompanionSpendSummary(
                id: ProviderID.claude.raw, displayName: "Anthropic API", amount: 12, currency: "USD",
                periodLabel: "Dec", kind: .periodSpend, capturedAt: wireNow, freshness: $0.freshness,
                attention: $0.attention,
                needsAttention: $0.freshness == .stale ? $0.attention != .retryable : nil)
        }
        func account(_ title: String, _ state: (attention: CompanionAttention?, needsAttention: Bool)?) throws
            -> CompanionAccountSummary
        {
            try CompanionAccountSummary(
                id: AccountID.primary.raw, title: title, planName: "Max",
                freshness: state == nil ? .live : .stale, capturedAt: wireNow,
                attention: state?.attention, needsAttention: state?.needsAttention,
                windows: [
                    CompanionSlimWindow(
                        kind: .weekly, percentRemaining: 40, utilization: 60, resetKind: .scheduled,
                        resetDeadline: CompanionWireDate(date: t0.addingTimeInterval(3 * 86_400)),
                        freshness: state == nil ? .live : .stale,
                        observedAtOverride: state == nil ? nil : wireNow),
                ])
        }
        var providers = [
            CompanionCapturedProvider(
                providerID: ProviderID.claude.raw, mode: .subscription, capabilityAttention: claudeCapability,
                mainAccount: try account("Personal", claude), apiSpend: spendSummary, effectiveIntervalSeconds: 300),
            CompanionCapturedProvider(
                providerID: ProviderID.codex.raw, mode: .subscription,
                mainAccount: try account("Work", codex), effectiveIntervalSeconds: 300),
        ]
        for id in extraProviderIDs {
            providers.append(CompanionCapturedProvider(
                providerID: id, mode: .subscription, mainAccount: try account("Future", nil),
                effectiveIntervalSeconds: 300))
        }
        let capture = CompanionPublishCapture(
            generation: 3, generatedAt: wireNow, status: .enabled, providers: providers,
            providerOrder: providers.map(\.providerID), spendOrder: spend == nil ? [] : [ProviderID.claude.raw],
            chosenIntervalSeconds: 300,
            display: CompanionDisplayBlock(), v3: WidgetSnapshotEnvelope.disabled(generatedAt: t0))
        let bundle = try CompanionPublishImage.losslessDirectBundle(
            capture: capture, sourceID: MirroredFreshnessTests.hostSourceID, serverName: "Main Mac",
            macAppVersion: "1.9 (53)")
        let resolution = CompanionSnapshotResolver.resolve(
            CompanionResolverInput(
                manifest: bundle.manifestData, providerKeys: bundle.providerPayloads, v3: nil,
                cache: .empty, now: t0))
        return try #require(resolution.snapshot.content)
    }

    private func mirror(
        _ content: CompanionResolvedContent, localProviders: [any UsageProvider] = []
    ) -> MirroredFreshnessTests.Rig {
        let rig = MirroredFreshnessTests.Rig(localProviders: localProviders)
        rig.store.applyMirroredSnapshot(MirroredFreshnessTests.resolved(content))
        return rig
    }

    private func widgetFreshness(_ rig: MirroredFreshnessTests.Rig, _ id: ProviderID) -> WidgetProviderFreshness? {
        rig.widgets.exports.last?.providers.first { $0.id == id.raw }?.freshness
    }

    /// Host reports workspace approval on an account: the store and the widget carry that
    /// attention, never the "sign in again" a rebuilt `needsReauth` used to map to.
    @Test func workspaceApprovalReachesTheCardAndTheWidgetTyped() throws {
        let rig = mirror(try Self.content(claude: (.workspaceApproval, true)))
        #expect(rig.store.displayAttention(for: Self.claudeMain) == .workspaceApproval)
        let snapshot = rig.store.snapshot(for: Self.claudeMain)
        let body = MirroredCardRecipe.accountBody(
            snapshot: snapshot, attention: rig.store.displayAttention(for: Self.claudeMain),
            title: "Personal", isRemembered: false)
        #expect(body == .hostStatus("Approve Headroom’s folder on your main Mac", keepsMeters: true))
        #expect(widgetFreshness(rig, .claude)
            == .stale(message: "Approve Headroom’s folder on your main Mac", needsAttention: true))
        let printed = [CompanionAttentionCopy.account(.signInAgain), CompanionAttentionCopy.account(
            .signInAgain, audience: .mirroringMac)]
        guard case .hostStatus(let text, _) = body else { return }
        #expect(!printed.contains(text))
    }

    /// A transient host problem keeps its dimmed meters, as on the phone, and its widget line
    /// is the host's typed retry sentence pointed at the main Mac.
    @Test func aTransientHostProblemKeepsDimmedMetersAndTypedWidgetCopy() throws {
        let rig = mirror(try Self.content(codex: (.retrying, false)))
        #expect(MirroredCardRecipe.accountBody(
            snapshot: rig.store.snapshot(for: Self.codexMain), attention: rig.store.displayAttention(for: Self.codexMain),
            title: "Work", isRemembered: false) == .meters(dimmed: true))
        #expect(widgetFreshness(rig, .codex)
            == .stale(message: "Couldn’t read usage. Your main Mac will try again.", needsAttention: false))
        #expect(widgetFreshness(rig, .claude) == .live)
    }

    /// Host reports a missing CLI: the card's notice is the host's state, with no local
    /// install or sign-in recovery behind it.
    @Test func aMissingCLIOnTheHostIsStatusOnly() throws {
        let rig = mirror(try Self.content(claudeCapability: .cliMissing))
        #expect(rig.store.displayCapabilityAttention(for: .claude) == .cliMissing)
        #expect(rig.store.displayCapabilityAttention(for: .codex) == nil)
        #expect(MirroredCardRecipe.providerStatus(rig.store.displayCapabilityAttention(for: .claude))
            == "Install the official CLI on your main Mac")
        #expect(MirroredCardRecipe.providerStatus(nil) == nil)
    }

    /// Local capability says Claude is missing and the host's Claude is live: the mirrored card
    /// reads the host's capability and shows live meters.
    @Test func localCapabilityNeverReachesAMirroredCard() async throws {
        let rig = MirroredFreshnessTests.Rig(
            localProviders: [
                CapabilityStubProvider(
                    id: .claude, accountID: .primary, displayName: "Claude",
                    result: UsageProviderFetchResult(
                        snapshot: .stale(for: .claude, reason: .transient("x")), capability: .confirmedAbsent)),
            ],
            entersMirror: false)
        await rig.store.refreshAll()
        #expect(rig.store.providerCapabilities[.claude]?.state == .confirmedAbsent)
        rig.store.enterMirrorMode()
        rig.store.applyMirroredSnapshot(MirroredFreshnessTests.resolved(try Self.content()))
        #expect(rig.store.displayCapability(for: .claude)?.state == .available)
        #expect(rig.store.displayCapabilityAttention(for: .claude) == nil)
        #expect(MirroredCardRecipe.accountBody(
            snapshot: rig.store.snapshot(for: Self.claudeMain), attention: rig.store.displayAttention(for: Self.claudeMain),
            title: "Personal", isRemembered: false) == .meters(dimmed: false))
    }

    /// A mirrored snapshot naming a provider this build does not know decodes, and that
    /// provider is dropped from every surface.
    @Test func anUnknownProviderDecodesAndIsDropped() throws {
        let content = try Self.content(extraProviderIDs: ["futurebot"])
        #expect(!content.providers.contains { $0.id == "futurebot" })
        let rig = mirror(content)
        #expect(rig.store.providerOrder == [.claude, .codex])
        #expect(rig.store.displayAccounts(for: ProviderID("futurebot")).isEmpty)
        #expect(rig.widgets.exports.last?.providers.map(\.id) == [ProviderID.claude.raw, ProviderID.codex.raw])
    }

    /// Leaving the mirror drops the host's attention with its content.
    @Test func exitDropsTheHostAttention() throws {
        let rig = mirror(try Self.content(claude: (.workspaceApproval, true), claudeCapability: .cliMissing))
        rig.store.exitMirrorMode()
        #expect(rig.store.displayAttention(for: Self.claudeMain) == nil)
        #expect(rig.store.displayCapabilityAttention(for: .claude) == nil)
    }

    /// The row status a mirrored spend row draws, as of `now`.
    private func spendStatus(_ rig: MirroredFreshnessTests.Rig, now: Date) -> APISpendRowStatus {
        MirroredCardRecipe.spendStatus(
            rig.store.apiSpendSnapshot(for: .claude),
            attention: rig.store.displayAPISpendAttention(for: .claude), now: now)
    }

    /// R14: a spend row dimmed only because the host went quiet shows its age and no
    /// sentence. This Mac fetches no spend, so "Headroom tries again" would be false.
    @Test func spendDimmedByHostSilenceShowsItsAgeAndNoSentence() throws {
        let rig = mirror(try Self.content(spend: (.live, nil)))
        rig.clock.advance(60 * 60)
        rig.store.handleSystemWake()
        #expect(rig.store.displayAPISpendAttention(for: .claude) == nil)
        let status = spendStatus(rig, now: rig.clock.now)
        #expect(status.badge == Countdown.staleReadLabel(capturedAt: Self.t0, now: rig.clock.now))
        #expect(status.shortBadge == "1h ago")
        #expect(status.message == nil)
        #expect(status.callToAction == nil)
    }

    /// R14: a retry the host reported is the host's, so the sentence says the main Mac
    /// tries again, never this one.
    @Test func aRetryTheHostReportedPointsAtTheMainMac() throws {
        let rig = mirror(try Self.content(spend: (.stale, .retryable)))
        #expect(rig.store.displayAPISpendAttention(for: .claude) == .retryable)
        let status = spendStatus(rig, now: Self.t0)
        #expect(status.message == "Couldn’t read the amount. Your main Mac will try again.")
        #expect(status.badge == Countdown.staleReadLabel(capturedAt: Self.t0, now: Self.t0))
        #expect(status.callToAction == nil)
    }

    /// R14, R15: the host's typed key problem reaches the row as itself (a missing key was
    /// read as "Key rejected" when only the permanence flag crossed), pointed at the main
    /// Mac, with no local Add Key or Replace Key button.
    @Test func aKeyProblemTheHostReportedIsTypedWithNoLocalAction() throws {
        let missing = spendStatus(mirror(try Self.content(spend: (.stale, .missingKey))), now: Self.t0)
        #expect(missing.badge == "Needs setup")
        #expect(missing.message == "Set up API spend on your main Mac")
        #expect(missing.callToAction == nil)
        #expect(!missing.showsCTA(hasAmount: false))

        let rejected = spendStatus(mirror(try Self.content(spend: (.stale, .keyRejected))), now: Self.t0)
        #expect(rejected.badge == "Key rejected")
        #expect(rejected.message == "Replace the rejected key on your main Mac")
        #expect(rejected.callToAction == nil)
        #expect(rejected.keyNeedsAttention)

        let unnamed = spendStatus(mirror(try Self.content(spend: (.stale, nil))), now: Self.t0)
        #expect(unnamed.message == "Needs attention on your main Mac")
    }

    /// A live or pending mirrored spend row is the local row's status, unchanged.
    @Test func liveMirroredSpendMatchesTheLocalStatus() throws {
        let rig = mirror(try Self.content(spend: (.live, nil)))
        let snapshot = rig.store.apiSpendSnapshot(for: .claude)
        #expect(spendStatus(rig, now: Self.t0) == APISpendPresentation.rowStatus(
            freshness: snapshot.freshness, providerID: .claude, displayName: snapshot.displayName,
            kind: snapshot.kind, readAt: (snapshot.capturedAt, Self.t0)))
    }

    /// The phone's spend sentences are unchanged by the mirror audience.
    @Test func phoneSpendCopyIsUnchanged() {
        #expect(CompanionAttentionCopy.spend(.retryable) == "Couldn’t read the amount. Your Mac will try again.")
        #expect(CompanionAttentionCopy.spend(.keyRejected) == "Replace the rejected key on your Mac")
        #expect(CompanionAttentionCopy.spend(nil) == "Needs attention on your Mac")
    }

    /// Local mode has no host spend attention.
    @Test func localModeHasNoHostSpendAttention() throws {
        let rig = mirror(try Self.content(spend: (.stale, .keyRejected)))
        rig.store.exitMirrorMode()
        #expect(rig.store.displayAPISpendAttention(for: .claude) == nil)
    }

    /// The recipe's rule, case by case (the phone's `MirrorPresentation.body`).
    @Test func accountBodyFollowsThePhoneRule() {
        let window = UsageWindow(kind: .weekly, utilization: 40, resetsAt: Self.t0.addingTimeInterval(3600))
        func snapshot(_ freshness: Freshness, windows: [UsageWindow] = [window]) -> UsageSnapshot {
            UsageSnapshot(
                providerID: .claude, windows: freshness == .pending ? [] : windows, planLabel: nil,
                capturedAt: freshness == .pending ? nil : Self.t0, freshness: freshness)
        }
        let body = MirroredCardRecipe.accountBody
        #expect(body(snapshot(.pending), nil, nil, false) == .pending)
        #expect(body(snapshot(.live), nil, nil, false) == .meters(dimmed: false))
        #expect(body(snapshot(.stale(.transient("t"))), .retrying, nil, false) == .meters(dimmed: true))
        #expect(body(snapshot(.stale(.transient("t")), windows: []), nil, nil, false)
            == .hostStatus("Needs attention on your main Mac", keepsMeters: false))
        #expect(body(snapshot(.stale(.needsReauth("x"))), .signInAgain, "Work", false)
            == .hostStatus("Sign in to Work again on your main Mac", keepsMeters: true))
        // A remembered row is its dimmed last reading, never a typed problem.
        #expect(body(snapshot(.stale(.needsReauth("x"))), .signInAgain, "Work", true) == .meters(dimmed: true))
    }
}
#endif
