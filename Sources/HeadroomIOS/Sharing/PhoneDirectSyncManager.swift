import Foundation
import Network
import Observation
import UIKit
import WidgetKit

/// `@MainActor @Observable` lifecycle controller for Direct Sync on iOS (R6, R7, R8, P1-10, P1-12).
///
/// Manages pairing, multi-endpoint failover (`tailscaleHTTPS` > `tailscaleIP` > `lanIP`), live
/// raw-byte SSE streaming while foregrounded, `NWPathMonitor` network-change recovery, coalesced
/// App Group widget updates, and instant direct Check Now. Completely inert under `--demo`.
@MainActor
@Observable
final class PhoneDirectSyncManager {
    enum SyncState: Equatable, Sendable {
        case unpaired
        case live(DirectSyncRouteKind)
        case reconnecting
        case offline
        case revoked

        /// Neutral status label for Settings (zero banned words — P0-2).
        var settingsLabel: String {
            switch self {
            case .unpaired: "Not paired"
            case .live(let route): "Live · \(route.shortLabel)"
            case .reconnecting: "Checking Mac…"
            case .offline: "Mac unreachable"
            case .revoked: "Unpaired on Mac"
            }
        }

        /// Short route tag folded into `CheckNowStatusLine`'s resting text (P1-13, P1-14).
        var routeSuffix: String? {
            switch self {
            case .live(let route): route.shortLabel
            case .offline: "Offline"
            case .revoked: "Unpaired"
            case .unpaired, .reconnecting: nil
            }
        }
    }

    private(set) var profile: DirectSyncPairedProfile?
    private(set) var state: SyncState = .unpaired
    private(set) var lastErrorMessage: String?
    private(set) var isCheckingMac = false

    /// Called whenever a fresh snapshot is ingested into the scoped App Group cache.
    @ObservationIgnored var onSnapshotIngested: ((CompanionResolvedSnapshot) -> Void)?
    /// Called whenever a live check-now receipt arrives over HTTP or SSE.
    @ObservationIgnored var onCheckNowReceipt: ((CompanionReceipt) -> Void)?

    @ObservationIgnored private let client = DirectSyncClient()
    @ObservationIgnored private let keychain = DirectSyncKeychainStore.shared
    @ObservationIgnored private let profileStore = DirectSyncProfileStore.appGroup()
    @ObservationIgnored private let snapshotStore = DirectSyncSnapshotStore.appGroup()
    @ObservationIgnored private let isDemoLaunch: Bool
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var isForeground = false
    @ObservationIgnored private var lastWidgetFingerprint: String?

    init(isDemoLaunch: Bool = CompanionDemoLaunchOptions.current.isDemoLaunch) {
        self.isDemoLaunch = isDemoLaunch
        guard !isDemoLaunch else {
            // P2-6: never touch Keychain, App Group pairing state, or network under `--demo`.
            if let demoRoute = Self.demoDirectRouteArgument() {
                self.state = .live(demoRoute)
            }
            return
        }
        let loaded = profileStore?.load()
        keychain.wipeIfOrphaned(hasPairedProfile: loaded != nil)
        if let loaded, keychain.loadToken() != nil {
            self.profile = loaded
            self.state = loaded.lastRouteKind.map { .live($0) } ?? .offline
        } else {
            if loaded != nil {
                snapshotStore?.clearAll()
            }
            self.profile = nil
            self.state = .unpaired
        }
    }

    var isPaired: Bool {
        profile != nil && state != .unpaired && state != .revoked
    }

    var pairedMacName: String? {
        profile?.serverName
    }

    var activeRouteLabel: String? {
        if case .live(let kind) = state { return kind.detailedLabel }
        return profile?.lastRouteKind?.detailedLabel
    }

    // MARK: - Foreground / Background Lifecycle (P1-12)

    func startObserving() {
        guard !isDemoLaunch else { return }
        isForeground = true
        installPathMonitorIfNeeded()
        if isPaired {
            startStreamLoop()
        }
    }

    func stopObserving() {
        isForeground = false
        streamTask?.cancel()
        streamTask = nil
    }

    // MARK: - Pairing & Unpairing (R6, R7, P1-10)

    func pair(hostInput: String, code: String) async throws {
        guard !isDemoLaunch else {
            throw DirectSyncClientError.unreachable("Pairing is disabled in Demo Mode.")
        }
        let deviceID = resolvedDeviceID()
        let deviceName = UIDevice.current.name
        let deviceModel = UIDevice.current.model

        let (response, pairedEndpoint) = try await client.pair(
            hostInput: hostInput,
            code: code,
            deviceID: deviceID,
            deviceName: deviceName,
            deviceModel: deviceModel)

        guard keychain.saveToken(response.accessToken) else {
            throw DirectSyncClientError.httpError(statusCode: 0, message: "Couldn’t save pairing key to Keychain.")
        }

        var endpoints = response.advertisedEndpoints
        if !endpoints.contains(where: { $0.baseURL == pairedEndpoint.baseURL }) {
            endpoints.append(pairedEndpoint)
        }
        let newProfile = DirectSyncPairedProfile(
            sourceID: response.sourceID,
            deviceID: response.deviceID,
            serverName: response.serverName,
            endpoints: endpoints,
            preferredEndpointURL: pairedEndpoint.baseURL,
            pairedAt: Date(),
            lastSyncedAt: nil,
            lastRouteKind: pairedEndpoint.kind)

        profileStore?.save(newProfile)
        profile = newProfile
        lastErrorMessage = nil
        state = .live(pairedEndpoint.kind)

        // Immediately pull the first lossless snapshot into the scoped App Group cache.
        _ = await fetchSnapshotNow()
        if isForeground {
            startStreamLoop()
        }
    }

    func unpair() async {
        guard !isDemoLaunch else { return }
        streamTask?.cancel()
        streamTask = nil
        if let profile, let token = keychain.loadToken() {
            await client.disconnect(endpoints: profile.orderedCandidateEndpoints, bearerToken: token)
        }
        wipeLocalPairing(nextState: .unpaired)
    }

    // MARK: - Manual Check & Live Check Now (R8, P0-5)

    /// Verifies reachability and pulls a fresh snapshot (Settings › Check Mac).
    @discardableResult
    func checkMacNow() async -> Bool {
        guard !isDemoLaunch, let profile, let token = keychain.loadToken() else { return false }
        isCheckingMac = true
        defer { isCheckingMac = false }
        do {
            let (health, winner) = try await client.fetchHealth(
                endpoints: profile.orderedCandidateEndpoints, bearerToken: token)
            updateProfileAfterContact(
                endpoint: winner, serverName: health.serverName, advertised: health.advertisedEndpoints)
            state = .live(winner.kind)
            lastErrorMessage = nil
            _ = await fetchSnapshotNow()
            return true
        } catch let error as DirectSyncClientError {
            handleClientError(error)
            return false
        } catch {
            state = .offline
            lastErrorMessage = DirectSyncClientError.unreachable(error.localizedDescription).userMessage
            return false
        }
    }

    @discardableResult
    func fetchSnapshotNow() async -> CompanionResolvedSnapshot? {
        guard !isDemoLaunch, let profile, let token = keychain.loadToken() else { return nil }
        do {
            let (bundle, winner) = try await client.fetchSnapshot(
                endpoints: profile.orderedCandidateEndpoints, bearerToken: token)
            updateProfileAfterContact(
                endpoint: winner, serverName: bundle.serverName, advertised: bundle.advertisedEndpoints)
            state = .live(winner.kind)
            lastErrorMessage = nil
            return adoptBundle(bundle)
        } catch let error as DirectSyncClientError {
            handleClientError(error)
            return nil
        } catch {
            state = .offline
            lastErrorMessage = DirectSyncClientError.unreachable(error.localizedDescription).userMessage
            return nil
        }
    }

    /// Triggers an immediate Check Now on the paired Mac via `POST /api/v1/check-now`.
    func triggerDirectCheckNow(requestID: String) async -> DirectSyncCheckNowResponse? {
        guard !isDemoLaunch, let profile, let token = keychain.loadToken() else { return nil }
        let stamp = CompanionWireDate(date: Date()) ?? CompanionWireDate(epochSeconds: 0)!
        let req = DirectSyncCheckNowRequest(requestID: requestID, deviceID: profile.deviceID, requestedAt: stamp)
        do {
            let (response, winner) = try await client.triggerCheckNow(
                endpoints: profile.orderedCandidateEndpoints, bearerToken: token, request: req)
            updateProfileAfterContact(endpoint: winner, serverName: nil, advertised: [])
            state = .live(winner.kind)
            lastErrorMessage = nil
            if let receipt = response.receipt {
                snapshotStore?.writeReceipt(receipt)
                onCheckNowReceipt?(receipt)
            }
            return response
        } catch let error as DirectSyncClientError {
            handleClientError(error)
            return nil
        } catch {
            state = .offline
            return nil
        }
    }

    // MARK: - SSE Stream Loop with Jittered Backoff (P1-8, P1-12)

    private func startStreamLoop() {
        streamTask?.cancel()
        streamTask = Task { [weak self] in
            guard let self else { return }
            var attempt = 0
            let baseDelays: [Double] = [1, 2, 5, 10, 20, 30]

            while !Task.isCancelled, self.isForeground, let currentProfile = self.profile,
                let token = self.keychain.loadToken()
            {
                // Always pull a fresh snapshot first so reconnects never miss updates (P1-8).
                if let snap = await self.fetchSnapshotNow(), snap.content != nil {
                    attempt = 0
                }
                guard !Task.isCancelled, self.isForeground, let activeProfile = self.profile else { break }
                let candidates = activeProfile.orderedCandidateEndpoints
                guard let endpoint = candidates.first else {
                    self.state = .offline
                    break
                }

                do {
                    let stream = self.client.streamEvents(endpoint: endpoint, bearerToken: token)
                    for try await message in stream {
                        if Task.isCancelled { break }
                        attempt = 0
                        self.state = .live(endpoint.kind)
                        self.lastErrorMessage = nil
                        switch message {
                        case .snapshot(let bundle):
                            self.updateProfileAfterContact(
                                endpoint: endpoint, serverName: bundle.serverName,
                                advertised: bundle.advertisedEndpoints)
                            _ = self.adoptBundle(bundle)
                        case .checkNowReceipt(let receipt):
                            self.snapshotStore?.writeReceipt(receipt)
                            self.onCheckNowReceipt?(receipt)
                        }
                    }
                } catch let error as DirectSyncClientError {
                    if error == .unauthorized {
                        self.handleClientError(error)
                        break
                    }
                    self.handleClientError(error)
                } catch {
                    if Task.isCancelled { break }
                }

                if Task.isCancelled || !self.isForeground || !self.isPaired { break }
                attempt += 1
                self.state = attempt >= 3 ? .offline : .reconnecting
                let base = baseDelays[min(attempt - 1, baseDelays.count - 1)]
                let jitter = Double.random(in: 0...(base * 0.25))
                try? await Task.sleep(for: .seconds(base + jitter))
            }
        }
    }

    // MARK: - Helpers

    private func adoptBundle(_ bundle: DirectSyncSnapshotBundle) -> CompanionResolvedSnapshot? {
        guard let resolved = snapshotStore?.ingest(bundle) else { return nil }
        onSnapshotIngested?(resolved)
        if let receipt = bundle.checkNowReceipt {
            onCheckNowReceipt?(receipt)
        }
        // P2-3: coalesce WidgetKit reloads on content fingerprint change only.
        let fingerprint = "\(bundle.sourceID)|\(bundle.generation)|\(CompanionSyncCodec.digest(bundle.manifestData))"
        if fingerprint != lastWidgetFingerprint {
            lastWidgetFingerprint = fingerprint
            WidgetCenter.shared.reloadAllTimelines()
        }
        return resolved
    }

    private func updateProfileAfterContact(
        endpoint: DirectSyncEndpoint,
        serverName: String?,
        advertised: [DirectSyncEndpoint]
    ) {
        guard var updated = profile else { return }
        if let serverName, !serverName.isEmpty {
            updated.serverName = serverName
        }
        updated.preferredEndpointURL = endpoint.baseURL
        updated.lastRouteKind = endpoint.kind
        updated.lastSyncedAt = Date()
        updated.mergeAdvertisedEndpoints(advertised)
        profile = updated
        profileStore?.save(updated)
    }

    private func handleClientError(_ error: DirectSyncClientError) {
        switch error {
        case .unauthorized:
            // P1-10: a revoked phone must delete cached data & Keychain item immediately.
            wipeLocalPairing(nextState: .revoked)
            lastErrorMessage = error.userMessage
        default:
            state = .offline
            lastErrorMessage = error.userMessage
        }
    }

    private func wipeLocalPairing(nextState: SyncState) {
        keychain.deleteToken()
        snapshotStore?.clearAll()
        profile = nil
        state = nextState
        lastWidgetFingerprint = nil
        WidgetCenter.shared.reloadAllTimelines()
    }

    private func installPathMonitorIfNeeded() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isForeground, self.isPaired else { return }
                if self.state == .offline || self.state == .reconnecting {
                    self.startStreamLoop()
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.kylezantos.headroom.ios.pathMonitor"))
        pathMonitor = monitor
    }

    private func resolvedDeviceID() -> String {
        if let defaults = UserDefaults(suiteName: WidgetSnapshotCache.appGroupSuiteName) {
            return CheckNowDeviceIdentity.deviceUUID(in: defaults)
        }
        return CheckNowDeviceIdentity.deviceUUID(in: .standard)
    }

    /// P2-6: DEBUG/UI-test launch argument (`--demo-direct-route tailscale|lan`) to verify the
    /// header route indicator without touching Keychain or network.
    private static func demoDirectRouteArgument() -> DirectSyncRouteKind? {
        let args = CommandLine.arguments
        guard let idx = args.lastIndex(of: "--demo-direct-route"), args.indices.contains(idx + 1) else {
            return nil
        }
        switch args[idx + 1].lowercased() {
        case "tailscale", "tailscale-https": return .tailscaleHTTPS
        case "tailscale-ip": return .tailscaleIP
        case "lan": return .lanIP
        default: return nil
        }
    }
}
