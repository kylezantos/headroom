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
        let deadline = ContinuousClock.now + .seconds(15)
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
}
#endif
