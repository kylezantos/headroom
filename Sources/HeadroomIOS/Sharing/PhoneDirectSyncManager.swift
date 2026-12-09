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

    @ObservationIgnored private let client: DirectSyncClient
    @ObservationIgnored private let tokenStore: any DirectSyncTokenStoring
    @ObservationIgnored private let profileStore = DirectSyncProfileStore.appGroup()
    @ObservationIgnored private let snapshotStore = DirectSyncSnapshotStore.appGroup()
    @ObservationIgnored private let networkConditions: NetworkConditionsBox
    @ObservationIgnored private let isDemoLaunch: Bool
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var isForeground = false
    @ObservationIgnored private var lastWidgetFingerprint: String?

    init(
        isDemoLaunch: Bool = CompanionDemoLaunchOptions.current.isDemoLaunch,
        tokenStore: any DirectSyncTokenStoring = DirectSyncKeychainStore.shared
    ) {
        self.isDemoLaunch = isDemoLaunch
        self.tokenStore = tokenStore
        let conditions = NetworkConditionsBox()
        self.networkConditions = conditions
        self.client = DirectSyncClient(networkConditions: { conditions.current })
        guard !isDemoLaunch else {
            // P2-6: never touch Keychain, App Group pairing state, or network under `--demo`.
            if let demoRoute = Self.demoDirectRouteArgument() {
                self.state = .live(demoRoute)
            }
            return
        }
        let loaded = profileStore?.load()
        switch DirectSyncPairingRestore.decide(hasProfile: loaded != nil, token: tokenStore.loadToken()) {
        case .restore:
            self.profile = loaded
            self.state = loaded?.lastRouteKind.map { .live($0) } ?? .offline
        case .waitForKeychain:
            self.profile = loaded
            self.state = .offline
        case .clearPairing:
            snapshotStore?.clearAll()
            self.state = .unpaired
        case .removeOrphanToken:
            // P2-4: Keychain items survive an uninstall; a token with no pairing is left over.
            tokenStore.deleteToken()
            self.state = .unpaired
        case .unpaired:
            self.state = .unpaired
        }
        installPathMonitorIfNeeded()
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
        // The path generation moves only once the monitor's callback has run, which can lag a
        // resume on another network with the same subnet.
        client.forgetVerifiedRoutes()
        installPathMonitorIfNeeded()
        // A Keychain that was unavailable (before first unlock) is read again on every
        // activation; nothing starts until it answers.
        guard isPaired, currentToken() != nil else { return }
        startStreamLoop()
    }

    func stopObserving() {
        isForeground = false
        streamTask?.cancel()
        streamTask = nil
        client.forgetVerifiedRoutes()
    }

    // MARK: - Pairing & Unpairing (R6, R7, P1-10)

    func pair(hostInput: String, code: String) async throws {
        guard !isDemoLaunch else {
            throw DirectSyncClientError.unreachable("Pairing is disabled in Demo Mode.")
        }
        // A stream to the previous Mac must not write its name and routes into the new profile.
        streamTask?.cancel()
        streamTask = nil
        let deviceID = resolvedDeviceID()
        let deviceName = UIDevice.current.name
        let deviceModel = UIDevice.current.model

        let (response, pairedEndpoint) = try await client.pair(
            hostInput: hostInput,
            code: code,
            deviceID: deviceID,
            deviceName: deviceName,
            deviceModel: deviceModel)

        guard tokenStore.saveToken(response.accessToken) else {
            throw DirectSyncClientError.pairingKeyNotSaved
        }

        var newProfile = DirectSyncPairedProfile(
            sourceID: response.sourceID,
            deviceID: response.deviceID,
            serverName: response.serverName,
            endpoints: [pairedEndpoint],
            preferredEndpointURL: pairedEndpoint.baseURL,
            pairedAt: Date(),
            lastSyncedAt: nil,
            lastRouteKind: pairedEndpoint.kind,
            pairingEndpoint: pairedEndpoint)
        newProfile.applyAdvertisedEndpoints(response.advertisedEndpoints, connectedThrough: pairedEndpoint)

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
        if let profile, let token = tokenStore.loadToken().token {
            await client.disconnect(
                endpoints: profile.orderedCandidateEndpoints, bearerToken: token, pairedSourceID: profile.sourceID)
        }
        wipeLocalPairing(nextState: .unpaired)
    }

    // MARK: - Manual Check & Live Check Now (R8, P0-5)

    /// Verifies reachability and pulls a fresh snapshot (Settings › Check Mac).
    @discardableResult
    func checkMacNow() async -> Bool {
        guard !isDemoLaunch, profile != nil, let token = currentToken(), let profile else { return false }
        isCheckingMac = true
        defer { isCheckingMac = false }
        do {
            let (health, winner) = try await client.fetchHealth(
                endpoints: profile.orderedCandidateEndpoints, bearerToken: token, pairedSourceID: profile.sourceID)
            guard updateProfileAfterContact(
                sourceID: health.sourceID, endpoint: winner, serverName: health.serverName,
                advertised: health.advertisedEndpoints)
            else { return false }
            state = .live(winner.kind)
            lastErrorMessage = nil
            _ = await fetchSnapshotNow()
            return true
        } catch let error as DirectSyncClientError {
            handleClientError(error, pairedWith: profile.sourceID)
            return false
        } catch {
            handleClientError(.unreachable(error.localizedDescription), pairedWith: profile.sourceID)
            return false
        }
    }

    @discardableResult
    func fetchSnapshotNow() async -> CompanionResolvedSnapshot? {
        await fetchSnapshotReachingRoute().snapshot
    }

    /// Also returns the route that answered, so the live stream opens where the fetch landed.
    private func fetchSnapshotReachingRoute() async -> (snapshot: CompanionResolvedSnapshot?, route: DirectSyncEndpoint?) {
        guard !isDemoLaunch, profile != nil, let token = currentToken(), let profile else { return (nil, nil) }
        do {
            let (bundle, winner) = try await client.fetchSnapshot(
                endpoints: profile.orderedCandidateEndpoints, bearerToken: token, pairedSourceID: profile.sourceID)
            guard updateProfileAfterContact(
                sourceID: bundle.sourceID, endpoint: winner, serverName: bundle.serverName,
                advertised: bundle.advertisedEndpoints)
            else { return (nil, nil) }
            state = .live(winner.kind)
            lastErrorMessage = nil
            return (adoptBundle(bundle), winner)
        } catch let error as DirectSyncClientError {
            handleClientError(error, pairedWith: profile.sourceID)
            return (nil, nil)
        } catch {
            handleClientError(.unreachable(error.localizedDescription), pairedWith: profile.sourceID)
            return (nil, nil)
        }
    }

    /// Triggers an immediate Check Now on the paired Mac via `POST /api/v1/check-now`.
    func triggerDirectCheckNow(requestID: String) async -> DirectSyncCheckNowResponse? {
        guard !isDemoLaunch, profile != nil, let token = currentToken(), let profile else { return nil }
        let stamp = CompanionWireDate(date: Date()) ?? CompanionWireDate(epochSeconds: 0)!
        let req = DirectSyncCheckNowRequest(requestID: requestID, deviceID: profile.deviceID, requestedAt: stamp)
        do {
            let (response, winner) = try await client.triggerCheckNow(
                endpoints: profile.orderedCandidateEndpoints, bearerToken: token,
                pairedSourceID: profile.sourceID, request: req)
            guard updateProfileAfterContact(
                sourceID: profile.sourceID, endpoint: winner, serverName: nil, advertised: nil)
            else { return nil }
            state = .live(winner.kind)
            lastErrorMessage = nil
            if let receipt = response.receipt {
                adoptReceipt(receipt)
            }
            return response
        } catch let error as DirectSyncClientError {
            handleClientError(error, pairedWith: profile.sourceID)
            return nil
        } catch {
            if self.profile?.sourceID == profile.sourceID { state = .offline }
            return nil
        }
    }

    // MARK: - SSE Stream Loop with Jittered Backoff (P1-8, P1-12)

    private func startStreamLoop() {
        streamTask?.cancel()
        streamTask = Task { [weak self] in
            guard let self else { return }
            var retry = DirectSyncStreamRetry()

            while !Task.isCancelled, self.isForeground, let loopProfile = self.profile, let token = self.currentToken() {
                // No saved route works on this path: show offline and let the path monitor
                // start the loop again when the network changes.
                guard DirectSyncRoutePolicy.hasUsableRoute(
                    loopProfile.orderedCandidateEndpoints, under: self.networkConditions.current)
                else {
                    self.state = .offline
                    break
                }
                // Always pull a fresh snapshot first so reconnects never miss updates (P1-8).
                let reached = await self.fetchSnapshotReachingRoute().route
                guard !Task.isCancelled, self.isForeground, let activeProfile = self.profile,
                    activeProfile.sourceID == loopProfile.sourceID
                else { break }

                if let endpoint = DirectSyncStreamRetry.streamRoute(
                    afterSnapshotReached: reached,
                    candidates: activeProfile.orderedCandidateEndpoints,
                    under: self.networkConditions.current)
                {
                    do {
                        let stream = self.client.streamEvents(
                            endpoint: endpoint, bearerToken: token, pairedSourceID: activeProfile.sourceID)
                        for try await message in stream {
                            if Task.isCancelled { break }
                            guard self.profile?.sourceID == activeProfile.sourceID else { break }
                            retry.streamDeliveredMessage()
                            self.state = .live(endpoint.kind)
                            self.lastErrorMessage = nil
                            switch message {
                            case .snapshot(let bundle):
                                guard self.updateProfileAfterContact(
                                    sourceID: bundle.sourceID, endpoint: endpoint, serverName: bundle.serverName,
                                    advertised: bundle.advertisedEndpoints)
                                else { continue }
                                _ = self.adoptBundle(bundle)
                            case .checkNowReceipt(let receipt):
                                self.adoptReceipt(receipt)
                            }
                        }
                    } catch let error as DirectSyncClientError {
                        self.handleClientError(error, pairedWith: activeProfile.sourceID)
                        if error == .unauthorized { break }
                    } catch {
                        if Task.isCancelled { break }
                    }
                }

                if Task.isCancelled || !self.isForeground || !self.isPaired { break }
                let base = retry.streamEnded()
                self.state = retry.showsOffline ? .offline : .reconnecting
                let jitter = Double.random(in: 0...(base * 0.25))
                try? await Task.sleep(for: .seconds(base + jitter))
            }
        }
    }

    // MARK: - Helpers

    /// A bundle or receipt from any Mac other than the paired one is ignored, never an unpair.
    private func adoptBundle(_ bundle: DirectSyncSnapshotBundle) -> CompanionResolvedSnapshot? {
        guard let profile, profile.accepts(sourceID: bundle.sourceID) else { return nil }
        guard let resolved = snapshotStore?.ingest(bundle) else { return nil }
        onSnapshotIngested?(resolved)
        if let receipt = bundle.checkNowReceipt, profile.accepts(sourceID: receipt.sourceID) {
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

    private func adoptReceipt(_ receipt: CompanionReceipt) {
        guard let profile, profile.accepts(sourceID: receipt.sourceID) else { return }
        snapshotStore?.writeReceipt(receipt)
        onCheckNowReceipt?(receipt)
    }

    /// `advertised` is nil when the response carries no endpoint list (check-now), so the
    /// saved routes stay as they are. Runs after an `await`, so it writes only while the saved
    /// profile is still the Mac that answered (pairing with another Mac can replace it), and
    /// returns false otherwise.
    @discardableResult
    private func updateProfileAfterContact(
        sourceID: String,
        endpoint: DirectSyncEndpoint,
        serverName: String?,
        advertised: [DirectSyncEndpoint]?
    ) -> Bool {
        guard var updated = profile, updated.accepts(sourceID: sourceID) else { return false }
        if let serverName, !serverName.isEmpty {
            updated.serverName = serverName
        }
        updated.preferredEndpointURL = endpoint.baseURL
        updated.lastRouteKind = endpoint.kind
        updated.lastSyncedAt = Date()
        if let advertised {
            updated.applyAdvertisedEndpoints(advertised, connectedThrough: endpoint)
        }
        profile = updated
        profileStore?.save(updated)
        return true
    }

    /// Ignored when the saved profile is no longer the Mac the failed request went to, so a
    /// 401 from the previous Mac never unpairs the new one.
    private func handleClientError(_ error: DirectSyncClientError, pairedWith sourceID: String) {
        guard profile?.sourceID == sourceID else { return }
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

    /// Reads the token and applies Core's decision: only a token that is truly gone clears the
    /// pairing; an unavailable Keychain keeps everything and shows offline.
    private func currentToken() -> String? {
        let lookup = tokenStore.loadToken()
        switch DirectSyncPairingRestore.decide(hasProfile: profile != nil, token: lookup) {
        case .restore:
            return lookup.token
        case .waitForKeychain:
            state = .offline
            return nil
        case .clearPairing:
            wipeLocalPairing(nextState: .unpaired)
            return nil
        case .removeOrphanToken:
            tokenStore.deleteToken()
            return nil
        case .unpaired:
            return nil
        }
    }

    private func wipeLocalPairing(nextState: SyncState) {
        tokenStore.deleteToken()
        snapshotStore?.clearAll()
        profile = nil
        state = nextState
        lastWidgetFingerprint = nil
        WidgetCenter.shared.reloadAllTimelines()
    }

    private func installPathMonitorIfNeeded() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        let conditions = networkConditions
        monitor.pathUpdateHandler = { [weak self] path in
            conditions.update(from: path)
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

/// The latest network path as Core's `DirectSyncNetworkConditions`, read by the client from any
/// thread. Until the first path update it stays unrestricted; the identity check still guards
/// the token on plain-HTTP routes.
private final class NetworkConditionsBox: @unchecked Sendable { // guarded by `lock`
    private let lock = NSLock()
    private var value = DirectSyncNetworkConditions.unrestricted

    var current: DirectSyncNetworkConditions {
        lock.withLock { value }
    }

    func update(from path: NWPath) {
        let interfaces: [(kind: DirectSyncNetworkConditions.InterfaceKind, name: String)] =
            path.status == .satisfied
            ? path.availableInterfaces.map { (Self.kind(of: $0.type), $0.name) }
            : []
        lock.withLock {
            value = DirectSyncNetworkConditions.from(interfaces: interfaces, generation: value.generation + 1)
        }
    }

    private static func kind(of type: NWInterface.InterfaceType) -> DirectSyncNetworkConditions.InterfaceKind {
        switch type {
        case .wifi: .wifi
        case .wiredEthernet: .wiredEthernet
        case .cellular: .cellular
        case .loopback: .loopback
        case .other: .other
        @unknown default: .other
        }
    }
}
