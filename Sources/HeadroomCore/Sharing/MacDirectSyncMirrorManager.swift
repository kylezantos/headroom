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
    /// Mirror KTD11: another Headroom Mac now answers at the host's address. The pairing stays,
    /// so mirror mode stays; it reconnects when the host answers again.
    case differentMac

    public var settingsLabel: String {
        switch self {
        case .unpaired: "Not paired"
        case .live(let route): "Live · \(route.shortLabel)"
        case .reconnecting: "Checking Mac…"
        case .offline: "Mac unreachable"
        case .revoked: "Unpaired on host Mac"
        case .differentMac: "A different Mac answered"
        }
    }

    public var popoverBadgeLabel: String? {
        switch self {
        case .live(let route): route.shortLabel
        case .reconnecting: "Reconnecting"
        case .offline: "Offline"
        case .revoked: "Unpaired"
        case .unpaired, .differentMac: nil
        }
    }
}

/// Mirror KTD11, R17: the one error a failed pairing reports. The current pairing, if any,
/// is untouched.
public enum MacMirrorPairingError: Error, Equatable, Sendable {
    /// Demo, harness and test sessions never pair.
    case unavailable
    /// Another exchange is still running.
    case exchangeInProgress
    /// R8: the link's host is this Mac.
    case thisMac
    case client(DirectSyncClientError)

    public var userMessage: String {
        switch self {
        case .unavailable: "Mirroring another Mac is inactive in demo or test sessions."
        case .exchangeInProgress: "Headroom is already pairing with a Mac. Try again when it finishes."
        case .thisMac: "That pairing link is for this Mac. Open Pair Device on the Mac you want to mirror."
        case .client(let error): error.userMessage(on: .mac)
        }
    }
}

/// Mirror KTD11: what the store shows about the pairing. The manager publishes it through
/// `onConnectionChanged` whenever it changes, snapshot or not.
public struct MacMirrorConnection: Equatable, Sendable {
    public var state: MacDirectSyncMirrorState
    public var hostSourceID: String?
    public var hostName: String?
    public var routeKind: DirectSyncRouteKind?

    public static let unpaired = MacMirrorConnection(state: .unpaired, hostSourceID: nil, hostName: nil, routeKind: nil)

    public var isPaired: Bool {
        hostSourceID != nil && state != .unpaired && state != .revoked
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
    public private(set) var profile: DirectSyncPairedProfile? {
        didSet { connectionDidChange() }
    }
    public private(set) var state: MacDirectSyncMirrorState = .unpaired {
        didSet { connectionDidChange() }
    }
    public private(set) var lastErrorMessage: String?
    public private(set) var isCheckingMac = false
    /// Mirror KTD11: a pairing exchange is running. The current pairing and its stream stay
    /// as they are until it succeeds.
    public private(set) var isExchangingPairing = false
    public private(set) var lastSnapshot: CompanionResolvedSnapshot?
    public private(set) var lastCheckNowReceipt: CompanionReceipt?

    /// Called whenever a fresh mirrored snapshot is ingested or restored from cache.
    @ObservationIgnored public var onSnapshotIngested: ((CompanionResolvedSnapshot) -> Void)?
    /// Called whenever a live check-now receipt arrives over HTTP or SSE.
    @ObservationIgnored public var onCheckNowReceipt: ((CompanionReceipt) -> Void)?
    /// Mirror KTD11: the one channel for pairing and connection changes (paired, host
    /// switched, unpaired, revoked, reachability), each published once with its final value.
    @ObservationIgnored public var onConnectionChanged: ((MacMirrorConnection) -> Void)?

    @ObservationIgnored private let client: DirectSyncClient
    @ObservationIgnored private let tokenStore: any DirectSyncTokenStoring
    @ObservationIgnored private let profileStore: DirectSyncProfileStore
    @ObservationIgnored private let snapshotStore: DirectSyncSnapshotStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let deviceNameProvider: @Sendable () -> String
    @ObservationIgnored private let networkConditions: MacNetworkConditionsBox
    @ObservationIgnored private let isInert: Bool
    @ObservationIgnored private let ownSourceID: @Sendable () -> String?
    @ObservationIgnored private var connectionBatchDepth = 0
    @ObservationIgnored private var publishedConnection: MacMirrorConnection?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var isObserving = false

    public init(
        defaults: UserDefaults,
        tokenStore: any DirectSyncTokenStoring = DirectSyncFileTokenStore(),
        cacheDirectory: URL = MacDirectSyncMirrorManager.defaultCacheDirectory(),
        deviceNameProvider: @escaping @Sendable () -> String = { DirectSyncCoordinator.systemComputerName() ?? "Mac" },
        isInert: Bool = false,
        ownSourceID: @escaping @Sendable () -> String? = { nil },
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.tokenStore = tokenStore
        self.deviceNameProvider = deviceNameProvider
        self.isInert = isInert
        self.ownSourceID = ownSourceID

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
        case .removeOrphanToken, .unpaired:
            // Mirror R19: a token with no profile is left alone. An unbundled build shares
            // the Application Support token file but not this defaults domain, so it may be
            // another build's live pairing.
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

    public var connection: MacMirrorConnection {
        MacMirrorConnection(
            state: state, hostSourceID: profile?.sourceID, hostName: profile?.serverName,
            routeKind: activeRouteKind)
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
        if state == .offline || state == .reconnecting || state == .differentMac || streamTask == nil {
            startStreamLoop()
        }
    }

    // MARK: - Pairing & Unpairing

    /// Pairs from either a pasted pairing link (`headroom://pair?...`, `https://...#token=...`)
    /// or separate host + code inputs.
    public func pair(linkOrHost: String, code: String = "") async throws(MacMirrorPairingError) {
        let parsed = DirectSyncPairingURL.parse(linkOrHost)
        let effectiveHost = parsed.host.isEmpty ? linkOrHost.trimmingCharacters(in: .whitespacesAndNewlines) : parsed.host
        let effectiveCode = code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? parsed.code : code
        try await pair(hostInput: effectiveHost, code: effectiveCode)
    }

    /// Mirror KTD11: a new pairing does not disturb the current one until it succeeds. The
    /// exchange runs beside the live stream; a failure throws one error and leaves the
    /// profile, token and stream as they were. On success with a different host, everything
    /// of the previous host is cleared before the new host's first snapshot, then the
    /// previous host is told best effort.
    public func pair(hostInput: String, code: String) async throws(MacMirrorPairingError) {
        guard !isInert else { throw .unavailable }
        guard !isExchangingPairing else { throw .exchangeInProgress }
        isExchangingPairing = true
        defer { isExchangingPairing = false }

        let response: DirectSyncPairExchangeResponse
        let pairedEndpoint: DirectSyncEndpoint
        do {
            (response, pairedEndpoint) = try await client.pair(
                hostInput: hostInput,
                code: code,
                deviceID: CheckNowDeviceIdentity.deviceUUID(in: defaults),
                deviceName: deviceNameProvider(),
                deviceModel: "Mac")
        } catch let error as DirectSyncClientError {
            throw .client(error)
        } catch {
            throw .client(.unreachable(error.localizedDescription))
        }

        // R8: this Mac's own server issued the session; hand it back and change nothing.
        if let own = ownSourceID(), response.sourceID == own {
            await client.disconnect(
                endpoints: [pairedEndpoint], bearerToken: response.accessToken, pairedSourceID: response.sourceID)
            throw .thisMac
        }

        let previous = profile
        let previousToken = tokenStore.loadToken().token
        guard tokenStore.saveToken(response.accessToken) else {
            throw .client(.pairingKeyNotSaved)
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

        // The previous host's stream must not write its name or routes into the new profile.
        streamTask?.cancel()
        streamTask = nil
        // Re-pairing the same host replaced its session in the exchange; only a different
        // host leaves content and a session behind.
        let leftHost = previous.flatMap { $0.sourceID == response.sourceID ? nil : $0 }
        changingConnection {
            if leftHost != nil {
                snapshotStore.clearAll()
                lastSnapshot = nil
                lastCheckNowReceipt = nil
            }
            profileStore.save(newProfile)
            profile = newProfile
            lastErrorMessage = nil
            state = .live(pairedEndpoint.kind)
        }
        isObserving = true

        _ = await fetchSnapshotNow()
        startStreamLoop()

        if let leftHost, let previousToken {
            let client = client
            Task {
                await client.disconnect(
                    endpoints: leftHost.orderedCandidateEndpoints, bearerToken: previousToken,
                    pairedSourceID: leftHost.sourceID)
            }
        }
    }

    public func unpair() async {
        guard !isInert else { return }
        streamTask?.cancel()
        streamTask = nil
        isObserving = false
        let previous = profile
        let token = tokenStore.loadToken().token
        wipeLocalPairing(nextState: .unpaired)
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
                // A different Mac at the address stays named until the host answers again.
                if self.state != .differentMac {
                    self.state = retry.showsOffline ? .offline : .reconnecting
                }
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
            // The client confirmed the 401 on a route that proved the host's identity.
            lastErrorMessage = error.userMessage(on: .mac)
            wipeLocalPairing(nextState: .revoked)
        case DirectSyncClient.otherMacAnswered:
            lastErrorMessage = Self.differentMacMessage
            state = .differentMac
        default:
            lastErrorMessage = error.userMessage(on: .mac)
            state = .offline
        }
    }

    static let differentMacMessage =
        "A different Mac answered at the host Mac’s address. Headroom keeps the last reading and reconnects when the host Mac answers."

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
        case .removeOrphanToken, .unpaired:
            // Mirror R19: never delete a token this manager has no profile for.
            return nil
        }
    }

    private func wipeLocalPairing(nextState: MacDirectSyncMirrorState) {
        changingConnection {
            tokenStore.deleteToken()
            snapshotStore.clearAll()
            profile = nil
            lastSnapshot = nil
            lastCheckNowReceipt = nil
            state = nextState
        }
    }

    /// Mirror KTD11: several fields of one change publish once, with their final value, so the
    /// store never sees a half-made pairing (a profile gone while the state still reads live).
    private func changingConnection(_ body: () -> Void) {
        connectionBatchDepth += 1
        body()
        connectionBatchDepth -= 1
        connectionDidChange()
    }

    private func connectionDidChange() {
        guard connectionBatchDepth == 0 else { return }
        let current = connection
        guard current != publishedConnection else { return }
        publishedConnection = current
        onConnectionChanged?(current)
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
                if self.state == .offline || self.state == .reconnecting || self.state == .differentMac {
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
