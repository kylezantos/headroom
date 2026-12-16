#if os(macOS)
import Foundation
import Testing

@testable import HeadroomCore

/// The coordinator end to end with a fake Tailscale and a listener on an ephemeral port:
/// switches apply in order, the Mac's name is looked up only when Direct Sync turns on, and a
/// phone that reads the snapshot gets one built on demand.
@MainActor
@Suite(.serialized)
struct DirectSyncMacCoordinatorTests {

    /// A fake `tailscale` whose `serve off` can be held open, so a test can switch Direct Sync
    /// back on while the off pass is still inside its awaits.
    final class FakeTailscaleClient: @unchecked Sendable {
        private let lock = NSLock()
        private var held = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var disables = 0
        private var enables = 0

        var disableCount: Int { lock.withLock { disables } }
        var enableCount: Int { lock.withLock { enables } }
        var waitingCount: Int { lock.withLock { waiters.count } }

        func holdDisable() { lock.withLock { held = true } }

        func releaseDisable() {
            let resumed = lock.withLock {
                held = false
                defer { waiters = [] }
                return waiters
            }
            for waiter in resumed { waiter.resume() }
        }

        var client: TailscaleClient {
            TailscaleClient(
                readStatus: {
                    .success(TailscaleStatus(
                        running: true, backendState: "Running", dnsName: "studio.tail1234.ts.net",
                        tailnetIPv4Addresses: ["100.100.1.2"], tailnetIPv6Addresses: []))
                },
                readServeStatus: { _ in .success(TailscaleServePortStatus(hasFunnelEnabled: false, existingProxyTarget: nil)) },
                enableServe: { [self] _, _ in
                    lock.withLock { enables += 1 }
                    return .success(())
                },
                disableServe: { [self] _, _ in
                    let mustWait = lock.withLock {
                        disables += 1
                        return held
                    }
                    if mustWait {
                        await withCheckedContinuation { continuation in
                            let resumeNow = lock.withLock {
                                guard held else { return true }
                                waiters.append(continuation)
                                return false
                            }
                            if resumeNow { continuation.resume() }
                        }
                    }
                    return .success(())
                })
        }
    }

    final class NameLookups: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        private var onMain: [Bool] = []
        var count: Int { lock.withLock { calls } }
        var ranOnMain: [Bool] { lock.withLock { onMain } }
        func record() {
            let main = Thread.isMainThread
            lock.withLock {
                calls += 1
                onMain.append(main)
            }
        }
    }

    @MainActor
    final class QuietNetwork: DirectSyncNetworkChangeSource {
        func start(onChange: @escaping @Sendable () -> Void) {}
        func stop() {}
    }

    private func makeCoordinator(
        tailscale: FakeTailscaleClient, serverName: String? = "Test Mac",
        lookups: NameLookups? = nil
    ) -> (DirectSyncCoordinator, UserDefaults, String) {
        let suite = "test.directSync.coordinator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let coordinator = DirectSyncCoordinator(
            preferences: Preferences(defaults: defaults),
            lineage: CompanionLineage(defaults: defaults),
            authStore: DirectSyncAuthStore(),
            serverName: serverName,
            computerName: {
                lookups?.record()
                return "Studio"
            },
            networkChanges: QuietNetwork(),
            networkChangeDebounce: .zero,
            tailscale: tailscale.client,
            listenPort: 0,
            publishDelay: .milliseconds(20))
        return (coordinator, defaults, suite)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for condition")
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - Serialized apply

    @Test func offThenOnQuicklyEndsRunningWithRoutes() async {
        let tailscale = FakeTailscaleClient()
        let (coordinator, defaults, suite) = makeCoordinator(tailscale: tailscale)
        defer { defaults.removePersistentDomain(forName: suite) }

        coordinator.tailscaleServeEnabled = true
        coordinator.isEnabled = true
        await waitUntil { coordinator.serverState.isRunning && !coordinator.isApplying }
        #expect(!coordinator.advertisedEndpoints.isEmpty)
        #expect(tailscale.enableCount == 1)

        tailscale.holdDisable()
        coordinator.isEnabled = false
        await waitUntil { tailscale.waitingCount == 1 }
        coordinator.isEnabled = true
        tailscale.releaseDisable()
        await waitUntil { !coordinator.isApplying }

        #expect(coordinator.isEnabled)
        #expect(coordinator.serverState.isRunning)
        #expect(!coordinator.advertisedEndpoints.isEmpty)
        #expect(coordinator.advertisedEndpoints.contains { $0.kind == .tailscaleHTTPS })
        #expect(tailscale.enableCount == 2)
        await coordinator.shutdown()
    }

    @Test func onThenOffQuicklyEndsStopped() async {
        let tailscale = FakeTailscaleClient()
        let (coordinator, defaults, suite) = makeCoordinator(tailscale: tailscale)
        defer { defaults.removePersistentDomain(forName: suite) }

        coordinator.isEnabled = true
        coordinator.isEnabled = false
        await waitUntil { !coordinator.isApplying }
        #expect(coordinator.serverState == .stopped)
        #expect(coordinator.advertisedEndpoints.isEmpty)
    }

    // MARK: - Server name

    @Test func theMacsNameIsLookedUpOnlyWhenDirectSyncTurnsOnAndOffTheMainThread() async {
        let tailscale = FakeTailscaleClient()
        let lookups = NameLookups()
        let (coordinator, defaults, suite) = makeCoordinator(
            tailscale: tailscale, serverName: nil, lookups: lookups)
        defer { defaults.removePersistentDomain(forName: suite) }

        await coordinator.startIfEnabled()
        #expect(lookups.count == 0)

        coordinator.isEnabled = true
        await waitUntil { coordinator.serverState.isRunning && !coordinator.isApplying }
        #expect(lookups.count == 1)
        #expect(lookups.ranOnMain == [false])

        coordinator.isEnabled = false
        await waitUntil { !coordinator.isApplying }
        coordinator.isEnabled = true
        await waitUntil { coordinator.serverState.isRunning && !coordinator.isApplying }
        #expect(lookups.count == 1)
        await coordinator.shutdown()
    }

    // MARK: - On-demand snapshot

    @Test func aSnapshotReadBuildsTheCaptureThatMergesSkipped() async throws {
        let tailscale = FakeTailscaleClient()
        let (coordinator, defaults, suite) = makeCoordinator(tailscale: tailscale)
        defer { defaults.removePersistentDomain(forName: suite) }
        let builds = NameLookups()
        coordinator.bind(
            captureProvider: {
                builds.record()
                return CompanionPublisherTests.capture()
            },
            checkNowHandler: { _ in DirectSyncCheckNowResponse(accepted: false, receipt: nil) })

        coordinator.isEnabled = true
        await waitUntil { coordinator.serverState.isRunning && !coordinator.isApplying }
        guard case .running(let port) = coordinator.serverState else { return }

        for _ in 0..<5 { coordinator.captureDidChange() }
        try await Task.sleep(for: .milliseconds(80))
        #expect(builds.count == 0)

        let grant = coordinator.mintPairingGrant()
        guard case .success(let token, _) = coordinator.authStore.exchange(
            code: grant.code, peerKey: "127.0.0.1", deviceID: "iphone-1",
            deviceName: "iPhone", deviceModel: "iPhone")
        else {
            Issue.record("Expected pairing to succeed")
            return
        }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/snapshot")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let bundle = try JSONDecoder().decode(DirectSyncSnapshotBundle.self, from: data)
        #expect(bundle.generation > 0)
        #expect(bundle.providerPayloads["claude"] != nil)
        #expect(builds.count == 1)
        #expect(coordinator.lastPublishedGeneration == bundle.generation)
        await coordinator.shutdown()
    }

    // MARK: - Recovery without a switch flip

    /// A `tailscale` that is down until `bringUp()`, whose next status read can be held (then
    /// answers a timeout), and whose `serve` enable can be held.
    final class ScriptedTailscale: @unchecked Sendable {
        private let lock = NSLock()
        private var up: Bool
        private var holdNextStatus = false
        private var statusWaiters: [CheckedContinuation<Void, Never>] = []
        private var holdEnable = false
        private var enableWaiters: [CheckedContinuation<Void, Never>] = []
        private var enables = 0
        private var disables = 0

        init(up: Bool) { self.up = up }

        var enableCount: Int { lock.withLock { enables } }
        var disableCount: Int { lock.withLock { disables } }
        var heldStatusCount: Int { lock.withLock { statusWaiters.count } }
        var heldEnableCount: Int { lock.withLock { enableWaiters.count } }

        func bringUp() { lock.withLock { up = true } }
        func holdTheNextStatusRead() { lock.withLock { holdNextStatus = true } }
        func holdEnables() { lock.withLock { holdEnable = true } }

        func releaseStatus() {
            let waiters = lock.withLock { defer { statusWaiters = [] }; return statusWaiters }
            for waiter in waiters { waiter.resume() }
        }

        func releaseEnables() {
            let waiters = lock.withLock {
                holdEnable = false
                defer { enableWaiters = [] }
                return enableWaiters
            }
            for waiter in waiters { waiter.resume() }
        }

        private func wait(_ append: @escaping (CheckedContinuation<Void, Never>) -> Void) async {
            await withCheckedContinuation { continuation in
                lock.withLock { append(continuation) }
            }
        }

        var client: TailscaleClient {
            TailscaleClient(
                readStatus: { [self] in
                    let held = lock.withLock {
                        defer { holdNextStatus = false }
                        return holdNextStatus
                    }
                    if held {
                        await wait { self.statusWaiters.append($0) }
                        return .failure(.timedOut)
                    }
                    guard lock.withLock({ up }) else { return .failure(.notRunning) }
                    return .success(TailscaleStatus(
                        running: true, backendState: "Running", dnsName: "studio.tail1234.ts.net",
                        tailnetIPv4Addresses: ["100.100.1.2"], tailnetIPv6Addresses: []))
                },
                readServeStatus: { _ in .success(TailscaleServePortStatus(hasFunnelEnabled: false, existingProxyTarget: nil)) },
                enableServe: { [self] _, _ in
                    let held = lock.withLock {
                        enables += 1
                        return holdEnable
                    }
                    if held { await wait { self.enableWaiters.append($0) } }
                    return lock.withLock { up } ? .success(()) : .failure(.notRunning)
                },
                disableServe: { [self] _, _ in
                    lock.withLock { disables += 1 }
                    return .success(())
                })
        }
    }

    @MainActor
    final class ManualNetwork: DirectSyncNetworkChangeSource {
        private var onChange: (@Sendable () -> Void)?
        func start(onChange: @escaping @Sendable () -> Void) { self.onChange = onChange }
        func stop() { onChange = nil }
        func fire() { onChange?() }
    }

    private func makeRecoveryCoordinator(
        tailscale: ScriptedTailscale, network: ManualNetwork, listenPort: UInt16 = 0
    ) -> (DirectSyncCoordinator, UserDefaults, String) {
        let suite = "test.directSync.recovery.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let coordinator = DirectSyncCoordinator(
            preferences: Preferences(defaults: defaults),
            lineage: CompanionLineage(defaults: defaults),
            authStore: DirectSyncAuthStore(),
            serverName: "Test Mac",
            networkChanges: network,
            networkChangeDebounce: .zero,
            tailscale: tailscale.client,
            listenPort: listenPort,
            publishDelay: .milliseconds(20))
        return (coordinator, defaults, suite)
    }

    @Test func serveThatFailedAtLoginIsRetriedOnANetworkChange() async {
        let tailscale = ScriptedTailscale(up: false)
        let network = ManualNetwork()
        let (coordinator, defaults, suite) = makeRecoveryCoordinator(tailscale: tailscale, network: network)
        defer { defaults.removePersistentDomain(forName: suite) }

        coordinator.tailscaleServeEnabled = true
        coordinator.isEnabled = true
        await waitUntil { coordinator.serverState.isRunning && !coordinator.isApplying }
        #expect(coordinator.tailscaleDiagnostic == .notRunning)
        #expect(!coordinator.advertisedEndpoints.contains { $0.kind == .tailscaleHTTPS })

        tailscale.bringUp()
        network.fire()
        await waitUntil { coordinator.advertisedEndpoints.contains { $0.kind == .tailscaleHTTPS } }
        #expect(tailscale.enableCount == 2)
        #expect(coordinator.tailscaleDiagnostic == nil)
        await coordinator.shutdown()
        #expect(tailscale.disableCount == 1)
    }

    @Test func aSuccessfulStatusReadClearsAStaleTailscaleIsNotRunning() async {
        let tailscale = ScriptedTailscale(up: false)
        let network = ManualNetwork()
        let (coordinator, defaults, suite) = makeRecoveryCoordinator(tailscale: tailscale, network: network)
        defer { defaults.removePersistentDomain(forName: suite) }

        coordinator.tailscaleServeEnabled = true
        coordinator.isEnabled = true
        await waitUntil { coordinator.serverState.isRunning && !coordinator.isApplying }
        #expect(coordinator.tailscaleDiagnostic == .notRunning)

        // Settings' refresh: Tailscale answers now, so "isn't running" must go.
        tailscale.bringUp()
        await coordinator.refreshNetworkPolicy()
        #expect(coordinator.tailscaleDiagnostic == nil)
        #expect(coordinator.tailscaleStatus?.running == true)
        await coordinator.shutdown()
    }

    @Test func aSlowRefreshNeverOverwritesOneStartedAfterIt() async {
        let tailscale = ScriptedTailscale(up: true)
        let network = ManualNetwork()
        let (coordinator, defaults, suite) = makeRecoveryCoordinator(tailscale: tailscale, network: network)
        defer { defaults.removePersistentDomain(forName: suite) }

        coordinator.isEnabled = true
        await waitUntil { coordinator.serverState.isRunning && !coordinator.isApplying }
        #expect(coordinator.advertisedEndpoints.contains { $0.kind == .tailscaleIP })

        tailscale.holdTheNextStatusRead()
        let slow = Task { await coordinator.refreshNetworkPolicy() }
        await waitUntil { tailscale.heldStatusCount == 1 }
        await coordinator.refreshNetworkPolicy()
        tailscale.releaseStatus()
        await slow.value

        #expect(coordinator.tailscaleStatus?.running == true)
        #expect(coordinator.tailscaleDiagnostic == nil)
        #expect(coordinator.advertisedEndpoints.contains { $0.kind == .tailscaleIP })
        await coordinator.shutdown()
    }

    @Test func aListenerThatFailsAfterItWasReadyIsStartedAgain() async {
        let tailscale = ScriptedTailscale(up: true)
        let network = ManualNetwork()
        let (coordinator, defaults, suite) = makeRecoveryCoordinator(tailscale: tailscale, network: network)
        defer { defaults.removePersistentDomain(forName: suite) }

        coordinator.isEnabled = true
        await waitUntil { coordinator.serverState.isRunning && !coordinator.isApplying }
        let first = coordinator.serverForTesting
        first?.simulateListenerFailureForTesting()

        await waitUntil {
            coordinator.serverState.isRunning && !coordinator.isApplying
                && coordinator.serverForTesting != nil && coordinator.serverForTesting !== first
        }
        #expect(first?.boundPort == nil)
        #expect(!coordinator.advertisedEndpoints.isEmpty)
        await coordinator.shutdown()
    }

    @Test func aStartThatFailedOnABusyPortIsRetriedOnlyOnANetworkChange() async throws {
        let blocker = try PortBlocker()
        let tailscale = ScriptedTailscale(up: true)
        let network = ManualNetwork()
        let (coordinator, defaults, suite) = makeRecoveryCoordinator(
            tailscale: tailscale, network: network, listenPort: blocker.port)
        defer { defaults.removePersistentDomain(forName: suite) }

        coordinator.isEnabled = true
        await waitUntil { !coordinator.isApplying }
        #expect(coordinator.serverState == .failed(.portInUse))

        // No timer retries it.
        try await Task.sleep(for: .milliseconds(100))
        #expect(coordinator.serverState == .failed(.portInUse))

        blocker.close()
        // Each change is one retry. Under a parallel test run another listener can briefly
        // take the freed port, so keep changing the network until a retry lands.
        let deadline = ContinuousClock.now + .seconds(60)
        while !coordinator.serverState.isRunning, ContinuousClock.now < deadline {
            network.fire()
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(coordinator.serverState.isRunning)
        await coordinator.shutdown()
    }

    @Test func shutdownDuringServeEnableRemovesTheRouteAndNothingStartsAfter() async {
        let tailscale = ScriptedTailscale(up: true)
        let network = ManualNetwork()
        let (coordinator, defaults, suite) = makeRecoveryCoordinator(tailscale: tailscale, network: network)
        defer { defaults.removePersistentDomain(forName: suite) }

        tailscale.holdEnables()
        coordinator.tailscaleServeEnabled = true
        coordinator.isEnabled = true
        await waitUntil { tailscale.heldEnableCount == 1 }

        let shutdown = Task { await coordinator.shutdown() }
        try? await Task.sleep(for: .milliseconds(30))
        tailscale.releaseEnables()
        await shutdown.value

        #expect(tailscale.enableCount == 1)
        #expect(tailscale.disableCount == 1)
        #expect(coordinator.serverState == .stopped)
        #expect(coordinator.serverForTesting == nil)

        coordinator.isEnabled = false
        coordinator.isEnabled = true
        network.fire()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(coordinator.serverState == .stopped)
        #expect(coordinator.serverForTesting == nil)
        #expect(tailscale.enableCount == 1)
    }
}

// MARK: - Mirror mode suspends hosting (mirror plan U4: KTD5, R3, AE2)

/// Counts writes to the saved "Share over Tailscale" choice. `set(Bool)` may route through
/// `set(Any?)`, so a nested call is counted once.
final class SharingWriteRecordingDefaults: UserDefaults {
    private let lock = NSLock()
    private var writes = 0
    private var depth = 0

    var directSyncEnabledWrites: Int { lock.withLock { writes } }

    private func record(_ key: String, _ body: () -> Void) {
        lock.withLock {
            if depth == 0, key == "directSyncEnabled" { writes += 1 }
            depth += 1
        }
        body()
        lock.withLock { depth -= 1 }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        record(defaultName) { super.set(value, forKey: defaultName) }
    }

    override func set(_ value: Bool, forKey defaultName: String) {
        record(defaultName) { super.set(value, forKey: defaultName) }
    }

    override func removeObject(forKey defaultName: String) {
        record(defaultName) { super.removeObject(forKey: defaultName) }
    }
}

@MainActor
@Suite(.serialized)
struct DirectSyncMirrorSuspensionTests {
    /// One launch: a store and a coordinator on shared defaults and a shared session file, so
    /// a second `Launch` on the same `defaults` and `sessionsURL` poses a relaunch.
    @MainActor
    struct Launch {
        let coordinator: DirectSyncCoordinator
        let store: UsageStore

        init(
            defaults: SharingWriteRecordingDefaults, sessionsURL: URL,
            tailscale: DirectSyncMacCoordinatorTests.FakeTailscaleClient
        ) {
            let preferences = Preferences(defaults: defaults)
            coordinator = DirectSyncCoordinator(
                preferences: preferences,
                lineage: CompanionLineage(defaults: defaults),
                authStore: DirectSyncAuthStore(fileURL: sessionsURL),
                serverName: "Test Mac",
                networkChanges: DirectSyncMacCoordinatorTests.QuietNetwork(),
                networkChangeDebounce: .zero,
                tailscale: tailscale.client,
                listenPort: 0,
                publishDelay: .milliseconds(20))
            store = UsageStore(providers: [CountingProvider(id: .claude, displayName: "Claude")], preferences: preferences)
            store.directSyncCoordinator = coordinator
        }

        func settle() async {
            await waitUntil { !coordinator.isApplying }
        }

        /// What `bindDirectSyncMirror` and the launch in `AppComposition` do on a paired Mac.
        func launchPaired() async {
            store.enterMirrorMode()
            await coordinator.startIfEnabled()
            await settle()
        }

        func exitMirror() async {
            let resume = store.exitMirrorMode()
            await resume?.value
            store.engine?.stop()
            await settle()
        }

        func tearDown() async {
            store.engine?.stop()
            await coordinator.shutdown()
        }
    }

    private static func waitUntil(_ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for condition")
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        await Self.waitUntil(condition)
    }

    private func makeEnvironment() -> (SharingWriteRecordingDefaults, URL, () -> Void) {
        let suite = "test.directSync.mirrorSuspension.\(UUID().uuidString)"
        let defaults = SharingWriteRecordingDefaults(suiteName: suite)!
        let sessionsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("direct-sync-sessions-\(UUID().uuidString).json")
        return (defaults, sessionsURL, {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: sessionsURL)
        })
    }

    /// AE2: sharing on, enter, relaunch, exit. The saved choice is never written during the
    /// session (the plan's Verification line) and the server starts on exit.
    @Test func sharingOnSurvivesEnterRelaunchAndExitAndTheServerStartsOnExit() async {
        let tailscale = DirectSyncMacCoordinatorTests.FakeTailscaleClient()
        let (defaults, sessionsURL, cleanUp) = makeEnvironment()
        defer { cleanUp() }

        let first = Launch(defaults: defaults, sessionsURL: sessionsURL, tailscale: tailscale)
        first.coordinator.isEnabled = true
        await waitUntil { first.coordinator.serverState.isRunning && !first.coordinator.isApplying }
        let writesBeforeSession = defaults.directSyncEnabledWrites

        first.store.enterMirrorMode()
        await first.settle()
        #expect(first.coordinator.serverState == .stopped)
        #expect(first.coordinator.isEnabled)
        await first.tearDown()

        let second = Launch(defaults: defaults, sessionsURL: sessionsURL, tailscale: tailscale)
        #expect(second.coordinator.isEnabled)
        await second.launchPaired()
        #expect(second.coordinator.serverState == .stopped)
        #expect(second.coordinator.isHostingSuspended)

        await second.exitMirror()
        await waitUntil { second.coordinator.serverState.isRunning && !second.coordinator.isApplying }
        #expect(second.coordinator.isEnabled)
        #expect(!second.coordinator.isHostingSuspended)
        #expect(Preferences(defaults: defaults).directSyncEnabled)
        #expect(defaults.directSyncEnabledWrites == writesBeforeSession)
        await second.tearDown()
    }

    @Test func sharingOffEnterThenExitNeverStartsTheServer() async {
        let tailscale = DirectSyncMacCoordinatorTests.FakeTailscaleClient()
        let (defaults, sessionsURL, cleanUp) = makeEnvironment()
        defer { cleanUp() }

        let launch = Launch(defaults: defaults, sessionsURL: sessionsURL, tailscale: tailscale)
        await launch.launchPaired()
        #expect(launch.coordinator.serverState == .stopped)
        await launch.exitMirror()
        try? await Task.sleep(for: .milliseconds(50))
        await launch.settle()

        #expect(launch.coordinator.serverState == .stopped)
        #expect(launch.coordinator.serverForTesting == nil)
        #expect(!launch.coordinator.isEnabled)
        #expect(tailscale.enableCount == 0)
        #expect(defaults.directSyncEnabledWrites == 0)
        await launch.tearDown()
    }

    /// R3: nothing is served while mirroring, from the moment of entry: no forced publish, no
    /// receipt, no listener, no endpoints, and Headroom's own Serve route is removed.
    @Test func enteringMirrorModeServesNothingAndRemovesHeadroomsServeRoute() async {
        let tailscale = DirectSyncMacCoordinatorTests.FakeTailscaleClient()
        let (defaults, sessionsURL, cleanUp) = makeEnvironment()
        defer { cleanUp() }

        let launch = Launch(defaults: defaults, sessionsURL: sessionsURL, tailscale: tailscale)
        launch.coordinator.bind(
            captureProvider: { CompanionPublisherTests.capture() },
            checkNowHandler: { _ in DirectSyncCheckNowResponse(accepted: false, receipt: nil) })
        launch.coordinator.tailscaleServeEnabled = true
        launch.coordinator.isEnabled = true
        await waitUntil { launch.coordinator.serverState.isRunning && !launch.coordinator.isApplying }
        #expect(tailscale.enableCount == 1)

        launch.store.enterMirrorMode()
        #expect(launch.coordinator.publishForced(CompanionPublisherTests.capture(), answering: { _ in [] }) == nil)
        await launch.settle()

        #expect(launch.coordinator.serverState == .stopped)
        #expect(launch.coordinator.serverForTesting == nil)
        #expect(launch.coordinator.advertisedEndpoints.isEmpty)
        #expect(tailscale.disableCount == 1)
        #expect(launch.coordinator.tailscaleServeEnabled)
        await launch.tearDown()
    }

    @Test func aPairedDevicesStoredSessionSurvivesAMirrorSession() async {
        let tailscale = DirectSyncMacCoordinatorTests.FakeTailscaleClient()
        let (defaults, sessionsURL, cleanUp) = makeEnvironment()
        defer { cleanUp() }

        let first = Launch(defaults: defaults, sessionsURL: sessionsURL, tailscale: tailscale)
        first.coordinator.isEnabled = true
        await waitUntil { first.coordinator.serverState.isRunning && !first.coordinator.isApplying }
        let grant = first.coordinator.mintPairingGrant()
        guard case .success(let token, _) = first.coordinator.authStore.exchange(
            code: grant.code, peerKey: "127.0.0.1", deviceID: "iphone-1",
            deviceName: "iPhone", deviceModel: "iPhone")
        else {
            Issue.record("Expected pairing to succeed")
            return
        }

        first.store.enterMirrorMode()
        await first.settle()
        #expect(first.coordinator.authStore.pairedDevices().map(\.deviceID) == ["iphone-1"])
        await first.tearDown()

        let second = Launch(defaults: defaults, sessionsURL: sessionsURL, tailscale: tailscale)
        await second.launchPaired()
        await second.exitMirror()
        await waitUntil { second.coordinator.serverState.isRunning && !second.coordinator.isApplying }

        #expect(second.coordinator.pairedDevices.map(\.deviceID) == ["iphone-1"])
        #expect(second.coordinator.authStore.authenticate(bearerToken: token)?.deviceID == "iphone-1")
        await second.tearDown()
    }

    /// One serialized apply: whatever the order of quick changes, the last state wins and the
    /// Serve route count matches it.
    @Test func aQuickEnterThenExitLeavesOneConsistentServerState() async {
        let tailscale = DirectSyncMacCoordinatorTests.FakeTailscaleClient()
        let (defaults, sessionsURL, cleanUp) = makeEnvironment()
        defer { cleanUp() }

        let launch = Launch(defaults: defaults, sessionsURL: sessionsURL, tailscale: tailscale)
        launch.coordinator.tailscaleServeEnabled = true
        launch.coordinator.isEnabled = true
        await waitUntil { launch.coordinator.serverState.isRunning && !launch.coordinator.isApplying }
        let firstServer = launch.coordinator.serverForTesting

        tailscale.holdDisable()
        launch.store.enterMirrorMode()
        await waitUntil { tailscale.waitingCount == 1 }
        let resume = launch.store.exitMirrorMode()
        tailscale.releaseDisable()
        await resume?.value
        launch.store.engine?.stop()
        await launch.settle()

        #expect(launch.coordinator.serverState.isRunning)
        #expect(launch.coordinator.serverForTesting != nil)
        #expect(launch.coordinator.serverForTesting !== firstServer)
        #expect(!launch.coordinator.advertisedEndpoints.isEmpty)
        #expect(tailscale.enableCount - tailscale.disableCount == 1)

        launch.store.enterMirrorMode()
        _ = launch.store.exitMirrorMode()
        launch.store.engine?.stop()
        launch.store.enterMirrorMode()
        await launch.settle()
        #expect(launch.coordinator.serverState == .stopped)
        #expect(launch.coordinator.serverForTesting == nil)
        #expect(tailscale.enableCount == tailscale.disableCount)
        #expect(defaults.directSyncEnabledWrites == 1)
        await launch.tearDown()
    }
}

/// Holds a loopback TCP port with a plain BSD socket (no address reuse), so a listener asked
/// for the same port fails to start.
private final class PortBlocker {
    private var fd: Int32
    let port: UInt16

    init() throws {
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFD >= 0 else { throw POSIXError(.EBADF) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(socketFD, 1) == 0 else {
            Darwin.close(socketFD)
            throw POSIXError(.EADDRINUSE)
        }
        var out = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &out) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketFD, $0, &length) }
        }
        fd = socketFD
        port = UInt16(bigEndian: out.sin_port)
    }

    func close() {
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }

    deinit { close() }
}
#endif
