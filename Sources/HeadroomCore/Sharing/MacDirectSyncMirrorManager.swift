#if os(macOS)
import Foundation
import Network
import Observation

/// Live connection state for a Mac mirroring another Mac over Direct Sync.
public enum MacDirectSyncMirrorState: Equatable, Sendable {
    case unpaired
    case live(DirectSyncRouteKind)
    case reconnecting
    case offline
    case revoked

    public var settingsLabel: String {
        switch self {
        case .unpaired: "Not paired"
        case .live(let route): "Live · \(route.shortLabel)"
        case .reconnecting: "Checking Mac…"
        case .offline: "Mac unreachable"
        case .revoked: "Unpaired on host Mac"
        }
    }

    public var popoverBadgeLabel: String? {
        switch self {
        case .live(let route): route.shortLabel
        case .reconnecting: "Reconnecting"
        case .offline: "Offline"
        case .revoked: "Unpaired"
        case .unpaired: nil
        }
    }
}

/// `@MainActor @Observable` client lifecycle controller for Pure Mirror Mode on macOS.
///
/// Mirrors `PhoneDirectSyncManager`'s hardened security and failover model (`tailscaleHTTPS` >
/// `tailscaleIP` > `lanIP`, plain-HTTP sourceID identity verification, untrusted route list
/// validation, jittered SSE backoff, revocation wipe), adapted for a persistent macOS menu bar
/// app that stays connected while running and reconnects on wake or network changes.
@MainActor
@Observable
public final class MacDirectSyncMirrorManager {
    public private(set) var profile: DirectSyncPairedProfile?
    public private(set) var state: MacDirectSyncMirrorState = .unpaired
    public private(set) var lastErrorMessage: String?
    public private(set) var isCheckingMac = false
    public private(set) var lastSnapshot: CompanionResolvedSnapshot?
    public private(set) var lastCheckNowReceipt: CompanionReceipt?

    /// Called whenever a fresh mirrored snapshot is ingested or restored from cache.
    @ObservationIgnored public var onSnapshotIngested: ((CompanionResolvedSnapshot) -> Void)?
    /// Called whenever a live check-now receipt arrives over HTTP or SSE.
    @ObservationIgnored public var onCheckNowReceipt: ((CompanionReceipt) -> Void)?
    /// Called whenever mirror pairing is established or cleared (including 401 revocation).
    @ObservationIgnored public var onPairingChanged: ((Bool) -> Void)?

    @ObservationIgnored private let client: DirectSyncClient
    @ObservationIgnored private let tokenStore: any DirectSyncTokenStoring
    @ObservationIgnored private let profileStore: DirectSyncProfileStore
    @ObservationIgnored private let snapshotStore: DirectSyncSnapshotStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let deviceNameProvider: @Sendable () -> String
    @ObservationIgnored private let networkConditions: MacNetworkConditionsBox
    @ObservationIgnored private let isInert: Bool
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var isObserving = false

    public init(
        defaults: UserDefaults,
        tokenStore: any DirectSyncTokenStoring = DirectSyncFileTokenStore(),
        cacheDirectory: URL = MacDirectSyncMirrorManager.defaultCacheDirectory(),
        deviceNameProvider: @escaping @Sendable () -> String = { DirectSyncCoordinator.systemComputerName() ?? "Mac" },
        isInert: Bool = false,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.tokenStore = tokenStore
        self.deviceNameProvider = deviceNameProvider
        self.isInert = isInert

        let profileStore = DirectSyncProfileStore(defaults: defaults)
        self.profileStore = profileStore
        let cache = CompanionSnapshotCache(
            storage: CompanionDirectoryCacheStorage(directory: cacheDirectory),
            coordinator: MacMirrorLockCoordinator(),
            scope: DirectSyncAccountScope(profileStore: profileStore))
        self.snapshotStore = DirectSyncSnapshotStore(
            cache: cache,
            profileStore: profileStore,
            receiptDirectory: cacheDirectory,
            now: now)

        let conditions = MacNetworkConditionsBox()
        self.networkConditions = conditions
        self.client = DirectSyncClient(networkConditions: { conditions.current })

        guard !isInert else { return }

        let loaded = profileStore.load()
        switch DirectSyncPairingRestore.decide(hasProfile: loaded != nil, token: tokenStore.loadToken()) {
        case .restore:
            self.profile = loaded
            self.state = loaded?.lastRouteKind.map { .live($0) } ?? .offline
            self.lastSnapshot = snapshotStore.loadCached()
        case .waitForKeychain:
            self.profile = loaded
            self.state = .offline
            self.lastSnapshot = snapshotStore.loadCached()
        case .clearPairing:
            snapshotStore.clearAll()
            self.state = .unpaired
        case .removeOrphanToken:
            tokenStore.deleteToken()
            self.state = .unpaired
        case .unpaired:
            self.state = .unpaired
        }
        installPathMonitorIfNeeded()
    }

    public static func defaultCacheDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Headroom", isDirectory: true)
            .appendingPathComponent("direct-sync-mirror", isDirectory: true)
    }

    public var isPaired: Bool {
        profile != nil && state != .unpaired && state != .revoked
    }

    public var pairedMacName: String? {
        profile?.serverName
    }

    public var activeRouteLabel: String? {
        if case .live(let kind) = state { return kind.detailedLabel }
        return profile?.lastRouteKind?.detailedLabel
    }

    public var activeRouteKind: DirectSyncRouteKind? {
        if case .live(let kind) = state { return kind }
        return profile?.lastRouteKind
    }

    // MARK: - Lifecycle

    public func startObserving() {
        guard !isInert else { return }
        isObserving = true
        client.forgetVerifiedRoutes()
        installPathMonitorIfNeeded()
        if let cached = lastSnapshot ?? snapshotStore.loadCached() {
            lastSnapshot = cached
            onSnapshotIngested?(cached)
        }
        guard isPaired, currentToken() != nil else { return }
        startStreamLoop()
    }

    public func stopObserving() {
        isObserving = false
        streamTask?.cancel()
        streamTask = nil
        client.forgetVerifiedRoutes()
    }

    /// Re-verifies routes and restarts the stream after macOS wakes from sleep.
    public func handleSystemWake() {
        guard !isInert, isObserving, isPaired else { return }
        client.forgetVerifiedRoutes()
        startStreamLoop()
    }

    /// Gently kicks a snapshot fetch / reconnect when the user opens the menu bar popover.
    public func refreshOnPopoverOpen() {
        guard !isInert, isPaired else { return }
        if state == .offline || state == .reconnecting || streamTask == nil {
            startStreamLoop()
        }
    }

    // MARK: - Pairing & Unpairing

    /// Pairs from either a pasted pairing link (`headroom://pair?...`, `https://...#token=...`)
    /// or separate host + code inputs.
    public func pair(linkOrHost: String, code: String = "") async throws {
        let parsed = DirectSyncPairingURL.parse(linkOrHost)
        let effectiveHost = parsed.host.isEmpty ? linkOrHost.trimmingCharacters(in: .whitespacesAndNewlines) : parsed.host
        let effectiveCode = code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? parsed.code : code
        try await pair(hostInput: effectiveHost, code: effectiveCode)
    }

    public func pair(hostInput: String, code: String) async throws {
        guard !isInert else {
            throw DirectSyncClientError.unreachable("Pairing is disabled in demo or test sessions.")
        }
        streamTask?.cancel()
        streamTask = nil

        let deviceID = CheckNowDeviceIdentity.deviceUUID(in: defaults)
        let deviceName = deviceNameProvider()

        let (response, pairedEndpoint) = try await client.pair(
            hostInput: hostInput,
            code: code,
            deviceID: deviceID,
            deviceName: deviceName,
            deviceModel: "Mac")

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

        profileStore.save(newProfile)
        profile = newProfile
        lastErrorMessage = nil
        state = .live(pairedEndpoint.kind)
        isObserving = true
        onPairingChanged?(true)

        _ = await fetchSnapshotNow()
        startStreamLoop()
    }

    public func unpair() async {
        guard !isInert else { return }
        streamTask?.cancel()
        streamTask = nil
        isObserving = false
        let previous = profile
        let token = tokenStore.loadToken().token
        wipeLocalPairing(nextState: .unpaired)
        onPairingChanged?(false)
        // Mirror KTD10: the Mac is local before the host is told, best effort.
        if let previous, let token {
            await client.disconnect(
                endpoints: previous.orderedCandidateEndpoints, bearerToken: token, pairedSourceID: previous.sourceID)
        }
    }

    // MARK: - Manual Check & Live Check Now

    @discardableResult
    public func checkMacNow() async -> Bool {
        guard !isInert, profile != nil, let token = currentToken(), let profile else { return false }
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
            if isObserving && streamTask == nil {
                startStreamLoop()
            }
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
    public func fetchSnapshotNow() async -> CompanionResolvedSnapshot? {
        await fetchSnapshotReachingRoute().snapshot
    }

    private func fetchSnapshotReachingRoute() async -> (snapshot: CompanionResolvedSnapshot?, route: DirectSyncEndpoint?) {
        guard !isInert, profile != nil, let token = currentToken(), let profile else { return (nil, nil) }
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

    /// Triggers an immediate Check Now on the host Mac via `POST /api/v1/check-now`.
    public func triggerDirectCheckNow(requestID: String = UUID().uuidString.lowercased()) async -> DirectSyncCheckNowResponse? {
        guard !isInert, profile != nil, let token = currentToken(), let profile else { return nil }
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

    // MARK: - SSE Stream Loop

    private func startStreamLoop() {
        streamTask?.cancel()
        streamTask = Task { [weak self] in
            guard let self else { return }
            var retry = DirectSyncStreamRetry()

            while !Task.isCancelled, self.isObserving, let loopProfile = self.profile, let token = self.currentToken() {
                guard DirectSyncRoutePolicy.hasUsableRoute(
                    loopProfile.orderedCandidateEndpoints, under: self.networkConditions.current)
                else {
                    self.state = .offline
                    break
                }

                let reached = await self.fetchSnapshotReachingRoute().route
                guard !Task.isCancelled, self.isObserving, let activeProfile = self.profile,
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

                if Task.isCancelled || !self.isObserving || !self.isPaired { break }
                let base = retry.streamEnded()
                self.state = retry.showsOffline ? .offline : .reconnecting
                let jitter = Double.random(in: 0...(base * 0.25))
                try? await Task.sleep(for: .seconds(base + jitter))
            }
        }
    }

    // MARK: - Helpers

    private func adoptBundle(_ bundle: DirectSyncSnapshotBundle) -> CompanionResolvedSnapshot? {
        guard let profile, profile.accepts(sourceID: bundle.sourceID) else { return nil }
        guard let resolved = snapshotStore.ingest(bundle) else { return nil }
        lastSnapshot = resolved
        onSnapshotIngested?(resolved)
        if let receipt = bundle.checkNowReceipt, profile.accepts(sourceID: receipt.sourceID) {
            lastCheckNowReceipt = receipt
            onCheckNowReceipt?(receipt)
        }
        return resolved
    }

    private func adoptReceipt(_ receipt: CompanionReceipt) {
        guard let profile, profile.accepts(sourceID: receipt.sourceID) else { return }
        snapshotStore.writeReceipt(receipt)
        lastCheckNowReceipt = receipt
        onCheckNowReceipt?(receipt)
    }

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
        profileStore.save(updated)
        return true
    }

    private func handleClientError(_ error: DirectSyncClientError, pairedWith sourceID: String) {
        guard profile?.sourceID == sourceID else { return }
        switch error {
        case .unauthorized:
            wipeLocalPairing(nextState: .revoked)
            lastErrorMessage = "This Mac is no longer paired with the host Mac. Pair again to resume mirroring."
            onPairingChanged?(false)
        default:
            state = .offline
            lastErrorMessage = error.userMessage
        }
    }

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
            onPairingChanged?(false)
            return nil
        case .removeOrphanToken:
            tokenStore.deleteToken()
            return nil
        case .unpaired:
            return nil
        }
    }

    private func wipeLocalPairing(nextState: MacDirectSyncMirrorState) {
        tokenStore.deleteToken()
        snapshotStore.clearAll()
        profile = nil
        lastSnapshot = nil
        lastCheckNowReceipt = nil
        state = nextState
    }

    private func installPathMonitorIfNeeded() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        let conditions = networkConditions
        monitor.pathUpdateHandler = { [weak self] path in
            conditions.update(from: path)
            guard path.status == .satisfied else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isObserving, self.isPaired else { return }
                if self.state == .offline || self.state == .reconnecting {
                    self.startStreamLoop()
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.kylezantos.headroom.mac.mirrorPathMonitor"))
        pathMonitor = monitor
    }
}

private final class MacMirrorLockCoordinator: CompanionCacheCoordinating, @unchecked Sendable {
    private let lock = NSLock()

    func coordinate<T>(_ body: () -> T) -> T? {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

private final class MacNetworkConditionsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var conditions: DirectSyncNetworkConditions = .unrestricted
    private var generation = 0

    var current: DirectSyncNetworkConditions {
        lock.lock()
        defer { lock.unlock() }
        return conditions
    }

    func update(from path: NWPath) {
        let interfaces: [(kind: DirectSyncNetworkConditions.InterfaceKind, name: String)] =
            path.status == .satisfied
            ? path.availableInterfaces.map { (Self.kind(of: $0.type), $0.name) }
            : []
        lock.lock()
        generation += 1
        conditions = DirectSyncNetworkConditions.from(interfaces: interfaces, generation: generation)
        lock.unlock()
    }

    private static func kind(of type: NWInterface.InterfaceType) -> DirectSyncNetworkConditions.InterfaceKind {
        switch type {
        case .wifi: .wifi
        case .wiredEthernet: .wiredEthernet
        case .cellular: .cellular
        case .loopback: .loopback
        default: .other
        }
    }
}
#endif
