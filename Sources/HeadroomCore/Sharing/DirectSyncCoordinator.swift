#if os(macOS)
import Foundation
import Network
import Observation

/// `@MainActor @Observable` coordinator for Headroom for Mac's Direct Sync (Tailscale & opt-in
/// LAN) server, endpoint discovery, pairing grants, and paired devices (R1-R5, KTD2, KTD4).
@MainActor
@Observable
public final class DirectSyncCoordinator {
    public enum ServerState: Equatable, Sendable {
        case stopped
        case starting
        case running(port: UInt16)
        case failed(ServerFailure)

        public var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    /// Why the listener could not start, as a closed set so Settings prints fixed copy and no
    /// system error text reaches the UI.
    public enum ServerFailure: Equatable, Sendable {
        case portInUse
        case couldNotStart

        public init(error: any Error) {
            switch error {
            case NWError.posix(.EADDRINUSE):
                self = .portInUse
            case let posix as POSIXError where posix.code == .EADDRINUSE:
                self = .portInUse
            default:
                self = .couldNotStart
            }
        }
    }

    public private(set) var serverState: ServerState = .stopped
    public private(set) var advertisedEndpoints: [DirectSyncEndpoint] = []
    public private(set) var tailscaleDiagnostic: TailscaleStderrDiagnostic?
    public private(set) var tailscaleStatus: TailscaleStatus?
    public private(set) var activeGrant: DirectSyncActivePairingGrant?
    public private(set) var pairedDevices: [DirectSyncPairedDeviceSummary] = []
    /// Monotonic counter bumped on every successful pairing exchange so the Mac sheet shows
    /// confirmation even when the same iPhone re-pairs (P2-6).
    public private(set) var pairSuccessCounter: Int = 0
    public private(set) var lastPublishedAt: Date?
    public private(set) var lastPublishedGeneration: Int64?

    public var isEnabled: Bool {
        didSet {
            preferences.directSyncEnabled = isEnabled
            Task { await applyDesiredState() }
        }
    }

    public var allowLAN: Bool {
        didSet {
            preferences.directSyncAllowLAN = allowLAN
            Task { await refreshNetworkPolicy() }
        }
    }

    public var tailscaleServeEnabled: Bool {
        didSet {
            preferences.directSyncTailscaleServeEnabled = tailscaleServeEnabled
            Task { await applyTailscaleServeState() }
        }
    }

    public let lineage: CompanionLineage
    public let authStore: DirectSyncAuthStore
    private let preferences: Preferences
    private let macAppVersion: String?
    private let serverName: String
    private var server: DirectSyncServer?
    private var managedServePort: UInt16?
    private var captureProvider: (@MainActor () -> CompanionPublishCapture?)?
    private var checkNowHandler: (@MainActor (DirectSyncCheckNowRequest) -> DirectSyncCheckNowResponse)?
    private let networkChanges: any DirectSyncNetworkChangeSource
    private let networkChangeDebounce: Duration
    private let networkPolicyRefreshOverride: (@MainActor () async -> Void)?
    private var isWatchingNetwork = false
    private var networkChangePending = false
    private var networkRefreshTask: Task<Void, Never>?

    /// `networkPolicyRefresh` replaces `refreshNetworkPolicy()` on network changes only, so
    /// tests can count refreshes without spawning `tailscale`.
    public init(
        preferences: Preferences,
        lineage: CompanionLineage,
        authStore: DirectSyncAuthStore = DirectSyncAuthStore(fileURL: DirectSyncAuthStore.defaultStorageURL()),
        macAppVersion: String? = nil,
        serverName: String = Host.current().localizedName ?? "Mac",
        networkChanges: any DirectSyncNetworkChangeSource = NWPathNetworkChangeSource(),
        networkChangeDebounce: Duration = .seconds(1),
        networkPolicyRefresh: (@MainActor () async -> Void)? = nil
    ) {
        self.preferences = preferences
        self.lineage = lineage
        self.authStore = authStore
        self.macAppVersion = macAppVersion
        self.serverName = serverName
        self.networkChanges = networkChanges
        self.networkChangeDebounce = networkChangeDebounce
        self.networkPolicyRefreshOverride = networkPolicyRefresh
        self.isEnabled = preferences.directSyncEnabled
        self.allowLAN = preferences.directSyncAllowLAN
        self.tailscaleServeEnabled = preferences.directSyncTailscaleServeEnabled
        self.pairedDevices = authStore.pairedDevices()
    }

    /// Binds the live `UsageStore` capture and `CheckNowCoordinator` request intake.
    public func bind(
        captureProvider: @escaping @MainActor () -> CompanionPublishCapture?,
        checkNowHandler: @escaping @MainActor (DirectSyncCheckNowRequest) -> DirectSyncCheckNowResponse
    ) {
        self.captureProvider = captureProvider
        self.checkNowHandler = checkNowHandler
    }

    /// Starts the server if the user preference is already enabled on launch.
    public func startIfEnabled() async {
        guard isEnabled else { return }
        await applyDesiredState()
    }

    /// Clean shutdown on app termination (stops listener and turns off any Serve route we created).
    public func shutdown() async {
        stopWatchingNetwork()
        clearActiveGrant()
        server?.stop()
        server = nil
        serverState = .stopped
        if let port = managedServePort {
            _ = await TailscaleCLI.disableServe(httpsPort: port)
            managedServePort = nil
        }
    }

    // MARK: - Pairing Grants (active only while pairing sheet is open — P1-1)

    @discardableResult
    public func mintPairingGrant(ttl: TimeInterval = DirectSyncProtocol.defaultPairingTTLSeconds)
        -> DirectSyncActivePairingGrant
    {
        let grant = authStore.mintPairingGrant(ttl: ttl)
        activeGrant = grant
        return grant
    }

    public func clearActiveGrant() {
        authStore.clearActiveGrant()
        activeGrant = nil
    }

    /// Best pairing URL for QR and copy-link (pure getter — never mutates `@Observable` state
    /// during SwiftUI view body evaluation, P2-6).
    public func activePairingURL(for endpoint: DirectSyncEndpoint? = nil) -> String? {
        guard let grant = authStore.currentGrant else { return nil }
        guard let chosen = endpoint ?? advertisedEndpoints.first else { return nil }
        return DirectSyncPairingURL.buildPairingURL(host: chosen.baseURL, code: grant.formattedCode)
    }

    /// `headroom://pair?pairingUrl=...` QR payload for the active pairing grant.
    public func activeQRCodePayload(for endpoint: DirectSyncEndpoint? = nil) -> String? {
        guard let pairingURL = activePairingURL(for: endpoint) else { return nil }
        return DirectSyncPairingURL.buildAppDeepLink(pairingURL: pairingURL)
    }

    // MARK: - Paired Device Management

    public func revokeDevice(deviceID: String) {
        if authStore.revokeDevice(deviceID: deviceID) {
            server?.disconnectDevice(deviceID: deviceID)
            pairedDevices = authStore.pairedDevices()
        }
    }

    // MARK: - Snapshot & Check Now Publishing (shared sourceID & generation — P0-5, P0-6)

    /// Receives an already-stamped `CompanionPublishCapture` (from `CompanionPhoneSync` when
    /// iCloud is also on) and broadcasts it losslessly at ladder level 0.
    public func publishStampedCapture(_ capture: CompanionPublishCapture, receipt: CompanionReceipt? = nil) {
        guard isEnabled, let server else { return }
        guard let bundle = try? CompanionPublishImage.losslessDirectBundle(
            capture: capture,
            sourceID: lineage.sourceID,
            serverName: serverName,
            macAppVersion: macAppVersion,
            checkNowReceipt: receipt,
            advertisedEndpoints: advertisedEndpoints)
        else { return }
        server.publishSnapshot(bundle)
        lastPublishedAt = capture.generatedAt.date
        lastPublishedGeneration = capture.generation
    }

    /// Stamps a fresh capture from the shared `CompanionLineage` (used when iCloud sync is off
    /// and Direct Sync is the sole active channel) and publishes it over SSE + HTTP.
    public func publishUnstampedCapture(_ capture: CompanionPublishCapture, receipt: CompanionReceipt? = nil) {
        var stamped = capture
        stamped.generation = lineage.nextGeneration()
        publishStampedCapture(stamped, receipt: receipt)
    }

    /// Forced check-now publish when iCloud KVS is off (P0-5, P0-6). Stamps the next generation
    /// on the shared lineage, applies `answering`, publishes losslessly, and returns the generation.
    public func publishForced(
        _ capture: CompanionPublishCapture,
        answering: (Int64) -> [CompanionAnsweredRequest]
    ) -> Int64? {
        guard isEnabled, server != nil else { return nil }
        var stamped = capture
        stamped.generation = lineage.nextGeneration()
        stamped.answeredRequests = CompanionAnsweredRequest.terminalHistory(answering(stamped.generation))
        publishStampedCapture(stamped)
        return stamped.generation
    }

    /// Broadcasts a live `CheckNowCoordinator` receipt to all connected SSE devices.
    public func broadcastCheckNowReceipt(_ receipt: CompanionReceipt) {
        guard isEnabled else { return }
        server?.publishCheckNowReceipt(receipt)
    }

    // MARK: - Network & Lifecycle

    public func refreshNetworkPolicy() async {
        let localPort = resolvedLocalPort()
        let servePort = preferences.directSyncTailscaleServePort
        let statusResult = await TailscaleCLI.readStatus()
        var currentStatus: TailscaleStatus?
        switch statusResult {
        case .success(let status):
            currentStatus = status
            tailscaleDiagnostic = nil
        case .failure(let diag):
            currentStatus = nil
            tailscaleDiagnostic = diag
        }
        tailscaleStatus = currentStatus

        var serveStatus: TailscaleServePortStatus?
        if tailscaleServeEnabled, currentStatus != nil {
            if case .success(let parsed) = await TailscaleCLI.readServeStatus(httpsPort: servePort) {
                serveStatus = parsed
                if parsed.hasFunnelEnabled {
                    tailscaleDiagnostic = .funnelEnabled
                }
            }
        }

        let resolved = DirectSyncEndpointResolver.resolve(
            interfaces: DirectSyncEndpointResolver.currentInterfaces(),
            tailscaleStatus: currentStatus,
            serveEnabled: tailscaleServeEnabled && managedServePort != nil,
            serveStatus: serveStatus,
            localPort: localPort,
            servePort: servePort,
            allowLAN: allowLAN)
        advertisedEndpoints = resolved.endpoints

        server?.updatePolicy(DirectSyncServer.Policy(
            allowLAN: allowLAN,
            tailscaleInterfaceNames: resolved.tailscaleInterfaceNames,
            hasTailscaleRoute: resolved.hasTailscaleRoute,
            advertisedEndpoints: resolved.endpoints,
            serverName: serverName,
            macAppVersion: macAppVersion))
    }

    private func applyDesiredState() async {
        guard isEnabled else {
            await shutdown()
            advertisedEndpoints = []
            return
        }
        guard server == nil else {
            await refreshNetworkPolicy()
            return
        }
        serverState = .starting
        let port = preferences.directSyncPort
        let newServer = DirectSyncServer(
            sourceID: lineage.sourceID,
            authStore: authStore,
            policy: DirectSyncServer.Policy(
                allowLAN: allowLAN,
                serverName: serverName,
                macAppVersion: macAppVersion),
            onCheckNow: { [weak self] request in
                await MainActor.run {
                    guard let self, let handler = self.checkNowHandler else {
                        return DirectSyncCheckNowResponse(accepted: false, receipt: nil)
                    }
                    return handler(request)
                }
            },
            onDevicesChanged: { [weak self] devices in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let hadGrant = self.activeGrant != nil
                    let nowGrant = self.authStore.currentGrant
                    self.pairedDevices = devices
                    self.activeGrant = nowGrant
                    if hadGrant && nowGrant == nil {
                        self.pairSuccessCounter += 1
                    }
                }
            })
        server = newServer
        do {
            let bound = try await newServer.start(port: port)
            serverState = .running(port: bound)
            startWatchingNetwork()
            if tailscaleServeEnabled {
                await applyTailscaleServeState()
            } else {
                await refreshNetworkPolicy()
            }
            if let capture = captureProvider?() {
                publishUnstampedCapture(capture)
            }
        } catch {
            server = nil
            serverState = .failed(ServerFailure(error: error))
        }
    }

    // MARK: - Network Changes

    // Tailscale-IPv4 peers are accepted only on `policy.tailscaleInterfaceNames` (a `utunN` on
    // macOS). Headroom usually launches before Tailscale connects at login, so without this the
    // set stays empty and the paired phone is refused until the user flips a switch.
    func startWatchingNetwork() {
        guard !isWatchingNetwork else { return }
        isWatchingNetwork = true
        networkChanges.start { [weak self] in
            Task { @MainActor [weak self] in self?.networkPathChanged() }
        }
    }

    func stopWatchingNetwork() {
        guard isWatchingNetwork else { return }
        isWatchingNetwork = false
        networkChanges.stop()
        networkRefreshTask?.cancel()
        networkRefreshTask = nil
        networkChangePending = false
    }

    /// At most one refresh runs; changes during the debounce join it, and changes during the
    /// refresh schedule exactly one more.
    private func networkPathChanged() {
        guard isWatchingNetwork else { return }
        networkChangePending = true
        guard networkRefreshTask == nil else { return }
        networkRefreshTask = Task { [weak self] in
            await self?.drainNetworkChanges()
        }
    }

    private func drainNetworkChanges() async {
        while networkChangePending {
            if networkChangeDebounce > .zero {
                try? await Task.sleep(for: networkChangeDebounce)
            }
            guard !Task.isCancelled, isWatchingNetwork else { return }
            networkChangePending = false
            if let networkPolicyRefreshOverride {
                await networkPolicyRefreshOverride()
            } else {
                await refreshNetworkPolicy()
            }
        }
        if !Task.isCancelled { networkRefreshTask = nil }
    }

    private func applyTailscaleServeState() async {
        let servePort = preferences.directSyncTailscaleServePort
        guard isEnabled, tailscaleServeEnabled else {
            if let existing = managedServePort {
                _ = await TailscaleCLI.disableServe(httpsPort: existing)
                managedServePort = nil
            }
            await refreshNetworkPolicy()
            return
        }
        let localPort = resolvedLocalPort()
        switch await TailscaleCLI.enableServe(httpsPort: servePort, localPort: localPort) {
        case .success:
            managedServePort = servePort
            tailscaleDiagnostic = nil
        case .failure(let diagnostic):
            managedServePort = nil
            tailscaleDiagnostic = diagnostic
        }
        await refreshNetworkPolicy()
    }

    private func resolvedLocalPort() -> UInt16 {
        if case .running(let port) = serverState { return port }
        return preferences.directSyncPort
    }
}
#endif
