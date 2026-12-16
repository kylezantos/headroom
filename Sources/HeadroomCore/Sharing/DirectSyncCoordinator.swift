#if os(macOS)
import Foundation
import Network
import Observation
import SystemConfiguration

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

    private struct ManagedServe: Equatable {
        let httpsPort: UInt16
        let localPort: UInt16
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

    // Every switch goes through one serialized apply, so a quick off→on can never interleave
    // a shutdown's awaits with the next start: the last value set always wins.
    public var isEnabled: Bool {
        didSet {
            preferences.directSyncEnabled = isEnabled
            requestApply()
        }
    }

    /// Mirror KTD5 (R3): while this Mac mirrors another, it hosts nothing. Runtime only:
    /// never persisted, and `isEnabled` (the saved "Share over Tailscale" choice) is never
    /// written for it, so the choice takes effect again on exit, relaunches included.
    public var isHostingSuspended = false {
        didSet {
            guard isHostingSuspended != oldValue else { return }
            requestApply()
        }
    }

    /// The saved choice, unless mirroring suspends it (mirror KTD5).
    private var hostsServer: Bool { isEnabled && !isHostingSuspended }

    public var allowLAN: Bool {
        didSet {
            preferences.directSyncAllowLAN = allowLAN
            requestApply()
        }
    }

    public var tailscaleServeEnabled: Bool {
        didSet {
            preferences.directSyncTailscaleServeEnabled = tailscaleServeEnabled
            requestApply()
        }
    }

    public var tailscaleServePort: UInt16 {
        didSet {
            guard tailscaleServePort != oldValue else { return }
            preferences.directSyncTailscaleServePort = tailscaleServePort
            requestApply()
        }
    }

    public let lineage: CompanionLineage
    public let authStore: DirectSyncAuthStore
    private let preferences: Preferences
    private let macAppVersion: String?
    /// Resolved only once Direct Sync is first turned on, off the main actor.
    private var serverName: String
    private var serverNameResolved: Bool
    private let computerName: @Sendable () -> String?
    private let tailscale: TailscaleClient
    private let listenPortOverride: UInt16?
    private var server: DirectSyncServer?
    private var managedServe: ManagedServe?
    /// The last Serve enable failure, kept apart so a status refresh does not erase it.
    private var serveDiagnostic: TailscaleStderrDiagnostic?
    private var captureProvider: (@MainActor () -> CompanionPublishCapture?)?
    private var checkNowHandler: (@MainActor (DirectSyncCheckNowRequest) -> DirectSyncCheckNowResponse)?
    private let networkChanges: any DirectSyncNetworkChangeSource
    private let networkChangeDebounce: Duration
    private let networkPolicyRefreshOverride: (@MainActor () async -> Void)?
    private var isWatchingNetwork = false
    private var networkChangePending = false
    private var networkRefreshTask: Task<Void, Never>?
    private var applyPending = false
    private var applyTask: Task<Void, Never>?
    /// Applies, network-change recoveries and shutdown each wait for the one before.
    private var serialTail: Task<Void, Never>?
    /// Set by `shutdown()`; after it no apply or recovery does anything.
    private var isShuttingDown = false
    /// Only the most recently started policy refresh may write its result.
    private var refreshSequence = 0
    /// Names the running listener, so a failure reported by an older one is ignored.
    private var serverToken: UUID?
    @ObservationIgnored private var publisher: DirectSyncPublishScheduler!

    /// `networkPolicyRefresh` replaces `refreshNetworkPolicy()` on network changes only, so
    /// tests can count refreshes without spawning `tailscale`. `tailscale` and `listenPort`
    /// (tests pass 0) keep a full apply from spawning `tailscale` or binding the fixed port.
    public init(
        preferences: Preferences,
        lineage: CompanionLineage,
        authStore: DirectSyncAuthStore = DirectSyncAuthStore(fileURL: DirectSyncAuthStore.defaultStorageURL()),
        macAppVersion: String? = nil,
        serverName: String? = nil,
        computerName: @escaping @Sendable () -> String? = DirectSyncCoordinator.systemComputerName,
        networkChanges: any DirectSyncNetworkChangeSource = NWPathNetworkChangeSource(),
        networkChangeDebounce: Duration = .seconds(1),
        networkPolicyRefresh: (@MainActor () async -> Void)? = nil,
        tailscale: TailscaleClient = .live,
        listenPort: UInt16? = nil,
        publishDelay: Duration = .seconds(1)
    ) {
        self.preferences = preferences
        self.lineage = lineage
        self.authStore = authStore
        self.macAppVersion = macAppVersion
        self.serverName = serverName ?? "Mac"
        self.serverNameResolved = serverName != nil
        self.computerName = computerName
        self.networkChanges = networkChanges
        self.networkChangeDebounce = networkChangeDebounce
        self.networkPolicyRefreshOverride = networkPolicyRefresh
        self.tailscale = tailscale
        self.listenPortOverride = listenPort
        self.isEnabled = preferences.directSyncEnabled
        self.allowLAN = preferences.directSyncAllowLAN
        self.tailscaleServeEnabled = preferences.directSyncTailscaleServeEnabled
        self.tailscaleServePort = preferences.directSyncTailscaleServePort
        self.pairedDevices = authStore.pairedDevices()
        self.publisher = DirectSyncPublishScheduler(
            delay: publishDelay,
            sourceID: lineage.sourceID,
            hasLiveStream: { [weak self] in self?.server?.hasLiveEventStream ?? false },
            buildCapture: { [weak self] in self?.captureProvider?() },
            stamp: { [weak self] in self?.lineage.nextGeneration() ?? 0 },
            deliver: { [weak self] capture in self?.deliver(capture) ?? false })
    }

    /// The Mac's user-facing computer name from System Settings › Sharing. Never
    /// `Host.current()`, which can block for seconds on a slow network.
    public nonisolated static func systemComputerName() -> String? {
        guard let name = SCDynamicStoreCopyComputerName(nil, nil) as String? else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Binds the live `UsageStore` capture and `CheckNowCoordinator` request intake.
    public func bind(
        captureProvider: @escaping @MainActor () -> CompanionPublishCapture?,
        checkNowHandler: @escaping @MainActor (DirectSyncCheckNowRequest) -> DirectSyncCheckNowResponse
    ) {
        self.captureProvider = captureProvider
        self.checkNowHandler = checkNowHandler
    }

    /// Starts the server if the user preference is already enabled on launch and hosting is
    /// not suspended (a paired mirror launch suspends it before this runs).
    public func startIfEnabled() async {
        guard hostsServer else { return }
        requestApply()
        await applyTask?.value
    }

    /// Clean shutdown on app termination (stops listener and turns off any Serve route we
    /// created). It waits for an apply already running, so a Serve route that apply adds is
    /// still removed, and nothing starts after it.
    public func shutdown() async {
        isShuttingDown = true
        stopWatchingNetwork()
        await serialized { [weak self] in await self?.tearDown() }
    }

    private func tearDown() async {
        stopWatchingNetwork()
        clearActiveGrant()
        server?.stop()
        server = nil
        serverToken = nil
        serverState = .stopped
        publisher.reset()
        if let managed = managedServe {
            _ = await tailscale.disableServe(managed.httpsPort, managed.localPort)
            managedServe = nil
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
    /// iCloud is also on). Sent losslessly at ladder level 0 once the burst settles, and only
    /// while a phone holds the event stream open.
    public func publishStampedCapture(_ capture: CompanionPublishCapture) {
        guard hostsServer, server != nil else { return }
        publisher.submit(.stamped(capture))
    }

    /// The store changed and iCloud sync is off, so Direct Sync stamps its own generation
    /// from the shared `CompanionLineage`. Nothing is captured until it is sent.
    public func captureDidChange() {
        guard hostsServer, server != nil else { return }
        publisher.submit(.fresh)
    }

    /// The iCloud facade's check-now finish: sent at once, ahead of its receipt (KTD14.5).
    public func publishForcedStampedCapture(_ capture: CompanionPublishCapture) {
        guard hostsServer, server != nil else { return }
        _ = publisher.publishForced(capture)
    }

    /// Forced check-now publish when iCloud KVS is off (P0-5, P0-6). Stamps the next generation
    /// on the shared lineage, applies `answering`, publishes losslessly, and returns the generation.
    public func publishForced(
        _ capture: CompanionPublishCapture,
        answering: (Int64) -> [CompanionAnsweredRequest]
    ) -> Int64? {
        guard hostsServer, server != nil else { return nil }
        var stamped = capture
        stamped.generation = lineage.nextGeneration()
        stamped.answeredRequests = CompanionAnsweredRequest.terminalHistory(answering(stamped.generation))
        // A receipt must never name a generation the phone cannot fetch.
        guard publisher.publishForced(stamped) else { return nil }
        return stamped.generation
    }

    /// Broadcasts a live `CheckNowCoordinator` receipt to all connected SSE devices.
    public func broadcastCheckNowReceipt(_ receipt: CompanionReceipt) {
        guard hostsServer else { return }
        server?.publishCheckNowReceipt(receipt)
    }

    /// A phone is about to read the snapshot (see `DirectSyncServer.onSnapshotNeeded`).
    func prepareSnapshotForClient() {
        guard hostsServer, server != nil else { return }
        publisher.prepareForClient()
    }

    var hasPendingPublish: Bool { publisher.hasPendingPublish }

    /// A switch change is still being applied (tests settle on it).
    var isApplying: Bool { applyTask != nil }

    private func deliver(_ capture: CompanionPublishCapture) -> Bool {
        guard let server,
            let bundle = try? CompanionPublishImage.losslessDirectBundle(
                capture: capture,
                sourceID: lineage.sourceID,
                serverName: serverName,
                macAppVersion: macAppVersion,
                advertisedEndpoints: advertisedEndpoints)
        else { return false }
        server.publishSnapshot(bundle)
        lastPublishedAt = capture.generatedAt.date
        lastPublishedGeneration = capture.generation
        return true
    }

    // MARK: - Network & Lifecycle

    public func refreshNetworkPolicy() async {
        refreshSequence += 1
        let sequence = refreshSequence
        let serverAtStart = server
        let localPort = resolvedLocalPort()
        let servePort = preferences.directSyncTailscaleServePort
        let statusResult = await tailscale.readStatus()
        var currentStatus: TailscaleStatus?
        var diagnostic: TailscaleStderrDiagnostic?
        switch statusResult {
        case .success(let status):
            currentStatus = status
            if status.running, let stale = serveDiagnostic, Self.tailscaleUpClears.contains(stale) {
                serveDiagnostic = nil
            }
        case .failure(let diag):
            currentStatus = nil
            diagnostic = diag
        }

        var serveStatus: TailscaleServePortStatus?
        if tailscaleServeEnabled, currentStatus != nil {
            if case .success(let parsed) = await tailscale.readServeStatus(servePort) {
                serveStatus = parsed
                if parsed.hasFunnelEnabled {
                    diagnostic = .funnelEnabled
                }
            }
        }
        // A pass that outlived its server (turned off, or restarted) must not overwrite the
        // newer state with routes for a listener that is gone, and a slow pass (a `tailscale`
        // timeout) must not overwrite one started after it.
        guard server === serverAtStart, sequence == refreshSequence else { return }
        tailscaleStatus = currentStatus
        tailscaleDiagnostic = diagnostic ?? (tailscaleServeEnabled ? serveDiagnostic : nil)

        let resolved = DirectSyncEndpointResolver.resolve(
            interfaces: DirectSyncEndpointResolver.currentInterfaces(),
            tailscaleStatus: currentStatus,
            serveEnabled: tailscaleServeEnabled && managedServe != nil,
            serveStatus: serveStatus,
            localPort: localPort,
            servePort: servePort,
            allowLAN: allowLAN)
        advertisedEndpoints = server == nil ? [] : resolved.endpoints

        server?.updatePolicy(DirectSyncServer.Policy(
            allowLAN: allowLAN,
            tailscaleInterfaceNames: resolved.tailscaleInterfaceNames,
            hasTailscaleRoute: resolved.hasTailscaleRoute,
            advertisedEndpoints: resolved.endpoints,
            serverName: serverName,
            macAppVersion: macAppVersion))
    }

    /// At most one apply runs; a change while it runs schedules exactly one more, which reads
    /// the switches afresh.
    private func requestApply() {
        applyPending = true
        guard applyTask == nil else { return }
        applyTask = Task { [weak self] in
            await self?.drainApplies()
        }
    }

    private func drainApplies() async {
        while applyPending, !isShuttingDown {
            applyPending = false
            await serialized { [weak self] in await self?.applyDesiredState() }
        }
        applyTask = nil
    }

    private func serialized(_ work: @escaping @MainActor () async -> Void) async {
        let previous = serialTail
        let task = Task { @MainActor in
            await previous?.value
            await work()
        }
        serialTail = task
        await task.value
    }

    private func applyDesiredState() async {
        guard !isShuttingDown else { return }
        guard hostsServer else {
            if server != nil || managedServe != nil || isWatchingNetwork {
                await tearDown()
            }
            advertisedEndpoints = []
            return
        }
        // Watched even when the listener fails to start: a network change is the retry.
        startWatchingNetwork()
        if server == nil {
            guard await startServer() else { return }
        }
        guard !isShuttingDown else { return }
        await reconcileServe()
        guard !isShuttingDown else { return }
        await refreshNetworkPolicy()
    }

    /// Status failures that a successful, running `tailscale status` read shows are over.
    private static let tailscaleUpClears: Set<TailscaleStderrDiagnostic> = [
        .notRunning, .notInstalled, .notLoggedIn, .timedOut,
    ]

    /// A listener that was serving failed (sleep and wake can do this): drop it and apply
    /// again. If that start fails too, only a network change retries it, so a port that
    /// stays busy does not loop.
    private func listenerFailed(token: UUID) {
        guard !isShuttingDown, token == serverToken else { return }
        server = nil
        serverToken = nil
        serverState = .failed(.couldNotStart)
        advertisedEndpoints = []
        publisher.reset()
        requestApply()
    }

    /// The running listener, for tests that simulate its failure.
    var serverForTesting: DirectSyncServer? { server }

    private func startServer() async -> Bool {
        if !serverNameResolved {
            let lookup = computerName
            serverName = await Task.detached { lookup() ?? "Mac" }.value
            serverNameResolved = true
        }
        serverState = .starting
        let port = listenPortOverride ?? preferences.directSyncPort
        let token = UUID()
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
            },
            onSnapshotNeeded: { [weak self] in
                await MainActor.run { self?.prepareSnapshotForClient() }
            },
            onListenerFailed: { [weak self] in
                Task { @MainActor [weak self] in self?.listenerFailed(token: token) }
            })
        server = newServer
        serverToken = token
        publisher.reset()
        do {
            let bound = try await newServer.start(port: port)
            guard server === newServer else { return false }
            serverState = .running(port: bound)
            return true
        } catch {
            guard server === newServer else { return false }
            server = nil
            serverToken = nil
            serverState = .failed(ServerFailure(error: error))
            return false
        }
    }

    /// Brings Tailscale Serve in line with the switch: removes a route Headroom made when the
    /// switch is off or its ports changed, and adds one when it is on and none is held.
    private func reconcileServe() async {
        let wanted = ManagedServe(
            httpsPort: preferences.directSyncTailscaleServePort, localPort: resolvedLocalPort())
        if let managed = managedServe, !(tailscaleServeEnabled && managed == wanted) {
            _ = await tailscale.disableServe(managed.httpsPort, managed.localPort)
            managedServe = nil
        }
        guard tailscaleServeEnabled else {
            serveDiagnostic = nil
            return
        }
        guard managedServe == nil else { return }
        switch await tailscale.enableServe(wanted.httpsPort, wanted.localPort) {
        case .success:
            managedServe = wanted
            serveDiagnostic = nil
        case .failure(let diagnostic):
            serveDiagnostic = diagnostic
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
            await serialized { [weak self] in await self?.applyNetworkChange() }
        }
        if !Task.isCancelled { networkRefreshTask = nil }
    }

    /// A network change can be the first moment Tailscale or the port is usable, so it also
    /// retries what an earlier apply could not do: start the listener, add the Serve route.
    private func applyNetworkChange() async {
        guard !isShuttingDown, isWatchingNetwork else { return }
        if hostsServer {
            if server == nil {
                guard await startServer() else { return }
            }
            if tailscaleServeEnabled, managedServe == nil {
                await reconcileServe()
            }
        }
        guard !isShuttingDown else { return }
        if let networkPolicyRefreshOverride {
            await networkPolicyRefreshOverride()
        } else {
            await refreshNetworkPolicy()
        }
    }

    private func resolvedLocalPort() -> UInt16 {
        if case .running(let port) = serverState { return port }
        return preferences.directSyncPort
    }
}
#endif
