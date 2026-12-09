#if os(macOS)
import Foundation
import Network

/// Serial-queue-isolated HTTP/1.1 + SSE Direct Sync server on macOS (`NWListener` / `NWConnection`).
///
/// Security & hardening invariants (KTD4, P1-1..P1-9):
/// - Accepts connections only from loopback, verified Tailscale peers/interfaces, or opt-in LAN.
/// - Rejects any request carrying `Tailscale-Funnel-Request` with `403 Forbidden`.
/// - Caps headers (16 KB), bodies (4 KB), idle header reads (5 s), concurrent connections (32),
///   and SSE subscribers (8).
/// - Sends `Connection: close` on non-SSE responses and `Cache-Control: no-store` on auth routes.
/// - Emits `: keepalive\n\n` every 20 s and `id: <generation>` on SSE snapshot frames.
public final class DirectSyncServer: @unchecked Sendable {
    public static let maxHeaderBytes = 16 * 1024
    public static let maxBodyBytes = 4 * 1024
    public static let headerReadTimeoutSeconds: TimeInterval = 5.0
    public static let maxConcurrentConnections = 32
    public static let maxSSESubscribers = 8
    public static let sseKeepaliveIntervalSeconds: TimeInterval = 20.0

    public struct Policy: Equatable, Sendable {
        public var allowLAN: Bool
        public var tailscaleInterfaceNames: Set<String>
        public var hasTailscaleRoute: Bool
        public var advertisedEndpoints: [DirectSyncEndpoint]
        public var serverName: String
        public var macAppVersion: String?

        public init(
            allowLAN: Bool = false,
            tailscaleInterfaceNames: Set<String> = [],
            hasTailscaleRoute: Bool = false,
            advertisedEndpoints: [DirectSyncEndpoint] = [],
            serverName: String = "Mac",
            macAppVersion: String? = nil
        ) {
            self.allowLAN = allowLAN
            self.tailscaleInterfaceNames = tailscaleInterfaceNames
            self.hasTailscaleRoute = hasTailscaleRoute
            self.advertisedEndpoints = advertisedEndpoints
            self.serverName = serverName
            self.macAppVersion = macAppVersion
        }
    }

    public typealias CheckNowHandler = @Sendable (DirectSyncCheckNowRequest) async -> DirectSyncCheckNowResponse
    public typealias DevicesChangedHandler = @Sendable ([DirectSyncPairedDeviceSummary]) -> Void
    /// Runs before a snapshot read or a new event stream, so the owner can publish a current
    /// snapshot it skipped building while no stream was open.
    public typealias SnapshotNeededHandler = @Sendable () async -> Void
    /// The listener failed after it was ready (for example across sleep and wake) and has
    /// stopped; the owner decides whether to start another.
    public typealias ListenerFailedHandler = @Sendable () -> Void

    private struct SSESubscriber {
        let id: UUID
        let deviceID: String
        let routeKind: DirectSyncRouteKind?
        let connection: NWConnection
    }

    private let queue = DispatchQueue(label: "com.kylezantos.headroom.directSyncServer")
    private let sourceID: String
    private let authStore: DirectSyncAuthStore
    private let onCheckNow: CheckNowHandler
    private let onDevicesChanged: DevicesChangedHandler?
    private let onSnapshotNeeded: SnapshotNeededHandler?
    private let onListenerFailed: ListenerFailedHandler?

    private var listener: NWListener?
    private var listeningPort: UInt16?
    private var pendingStartResume: (@Sendable (Result<UInt16, Error>) -> Void)?
    private var policy: Policy
    private var latestSnapshot: DirectSyncSnapshotBundle?
    private var activeConnections: [UUID: NWConnection] = [:]
    private var sseSubscribers: [UUID: SSESubscriber] = [:] {
        didSet { streamCounts.withLock { $0.open = sseSubscribers.count } }
    }
    /// Mirrors the queue-isolated stream state for `hasLiveEventStream`, which the main actor
    /// reads on every store merge without waiting on the server queue.
    private let streamCounts = StreamCounts()
    private var keepaliveTimer: DispatchSourceTimer?

    public init(
        sourceID: String,
        authStore: DirectSyncAuthStore,
        policy: Policy = Policy(),
        onCheckNow: @escaping CheckNowHandler = { _ in DirectSyncCheckNowResponse(accepted: false, receipt: nil) },
        onDevicesChanged: DevicesChangedHandler? = nil,
        onSnapshotNeeded: SnapshotNeededHandler? = nil,
        onListenerFailed: ListenerFailedHandler? = nil
    ) {
        self.sourceID = sourceID
        self.authStore = authStore
        self.policy = policy
        self.onCheckNow = onCheckNow
        self.onDevicesChanged = onDevicesChanged
        self.onSnapshotNeeded = onSnapshotNeeded
        self.onListenerFailed = onListenerFailed
    }

    /// True while a paired phone holds the event stream open or is opening one.
    public var hasLiveEventStream: Bool {
        streamCounts.withLock { $0.open + $0.opening > 0 }
    }

    deinit {
        // P2-4: cancel directly without `queue.sync` to avoid deadlocking if deallocated on `queue`.
        keepaliveTimer?.cancel()
        listener?.cancel()
        for (_, conn) in activeConnections { conn.cancel() }
    }

    /// Starts the TCP listener on `port` (`0` picks an ephemeral port for deterministic tests) and
    /// returns the actual bound port.
    public func start(port: UInt16 = DirectSyncProtocol.defaultPort) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.stopLocked()

                let parameters = NWParameters.tcp
                parameters.allowLocalEndpointReuse = true
                let nwPort: NWEndpoint.Port = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)

                do {
                    let listener = try NWListener(using: parameters, on: nwPort)
                    self.listener = listener
                    let resumeBox = StartResumeBox()
                    let finishStart: @Sendable (Result<UInt16, Error>) -> Void = { [weak self] result in
                        guard resumeBox.claim() else { return }
                        self?.pendingStartResume = nil
                        continuation.resume(with: result)
                    }
                    self.pendingStartResume = finishStart

                    listener.stateUpdateHandler = { [weak self] state in
                        guard let self else { return }
                        switch state {
                        case .ready:
                            let boundPort = listener.port?.rawValue ?? port
                            self.listeningPort = boundPort
                            self.startKeepaliveTimerLocked()
                            finishStart(.success(boundPort))
                        case .failed(let error):
                            let wasReady = self.listeningPort != nil
                            // Resumed before `stopLocked()`, which would answer a waiting
                            // start with a cancellation and hide a busy port.
                            finishStart(.failure(error))
                            self.stopLocked()
                            if wasReady { self.onListenerFailed?() }
                        case .cancelled:
                            finishStart(.failure(CancellationError()))
                        default:
                            break
                        }
                    }

                    listener.newConnectionHandler = { [weak self] connection in
                        self?.acceptConnectionLocked(connection)
                    }

                    listener.start(queue: self.queue)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func stop() {
        queue.sync { stopLocked() }
    }

    /// Takes the same path as a listener that fails after it was ready.
    func simulateListenerFailureForTesting() {
        queue.async { [weak self] in
            guard let self, self.listeningPort != nil else { return }
            self.stopLocked()
            self.onListenerFailed?()
        }
    }

    public var boundPort: UInt16? {
        queue.sync { listeningPort }
    }

    public func updatePolicy(_ newPolicy: Policy) {
        queue.async { [weak self] in
            guard let self else { return }
            self.policy = newPolicy
            // P2-5: turning off LAN sharing immediately disconnects open LAN SSE streams.
            if !newPolicy.allowLAN {
                let lanStreams = self.sseSubscribers.values.filter { $0.routeKind == .lanIP }
                for sub in lanStreams {
                    self.removeConnectionLocked(id: sub.id)
                }
            }
        }
    }

    /// Publishes a freshly stamped lossless snapshot bundle and pushes it to all live SSE clients.
    public func publishSnapshot(_ bundle: DirectSyncSnapshotBundle) {
        queue.async { [weak self] in
            guard let self else { return }
            self.latestSnapshot = bundle
            let stamped = self.stampedLocked(bundle)
            self.broadcastSSELocked(
                event: "snapshot",
                id: String(stamped.generation),
                payload: stamped)
        }
    }

    /// Broadcasts a live check-now receipt to all SSE subscribers.
    public func publishCheckNowReceipt(_ receipt: CompanionReceipt) {
        queue.async { [weak self] in
            guard let self else { return }
            if let current = self.latestSnapshot {
                self.latestSnapshot = DirectSyncSnapshotBundle(
                    protocolVersion: current.protocolVersion,
                    sourceID: current.sourceID,
                    serverName: current.serverName,
                    generation: current.generation,
                    generatedAt: current.generatedAt,
                    manifestData: current.manifestData,
                    providerPayloads: current.providerPayloads,
                    checkNowReceipt: receipt,
                    advertisedEndpoints: current.advertisedEndpoints)
            }
            self.broadcastSSELocked(event: "check-now", id: nil, payload: receipt)
        }
    }

    /// Closes any active SSE streams belonging to a revoked device immediately.
    public func disconnectDevice(deviceID: String) {
        queue.async { [weak self] in
            guard let self else { return }
            let victims = self.sseSubscribers.values.filter { $0.deviceID == deviceID }
            for victim in victims {
                self.sseSubscribers.removeValue(forKey: victim.id)
                self.activeConnections.removeValue(forKey: victim.id)
                victim.connection.cancel()
            }
        }
    }

    // MARK: - Listener Lifecycle (queue-isolated)

    private func stopLocked() {
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        listeningPort = nil
        // P2-4: if stopped while `.starting`, resume any waiting `start()` call cleanly.
        let pending = pendingStartResume
        pendingStartResume = nil
        pending?(.failure(CancellationError()))
        for (_, conn) in activeConnections { conn.cancel() }
        activeConnections.removeAll()
        sseSubscribers.removeAll()
    }

    private func startKeepaliveTimerLocked() {
        keepaliveTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + Self.sseKeepaliveIntervalSeconds,
            repeating: Self.sseKeepaliveIntervalSeconds)
        timer.setEventHandler { [weak self] in
            guard let self, !self.sseSubscribers.isEmpty else { return }
            let data = Data(": keepalive\n\n".utf8)
            for (id, sub) in self.sseSubscribers {
                sub.connection.send(content: data, completion: .contentProcessed { [weak self] error in
                    if error != nil {
                        self?.removeConnectionLocked(id: id)
                    }
                })
            }
        }
        timer.resume()
        keepaliveTimer = timer
    }

    // MARK: - Connection Intake & Peer Gate

    private func acceptConnectionLocked(_ connection: NWConnection) {
        guard activeConnections.count < Self.maxConcurrentConnections else {
            connection.cancel()
            return
        }

        let id = UUID()
        activeConnections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                // P2-1: evaluate peer IP + local interface once NWConnection is `.ready` so
                // `connection.currentPath` carries the real inbound interface name.
                let peerInfo = self.extractPeerInfo(connection)
                let allowed = TailscaleHostClassification.isPeerAllowed(
                    peerInfo.ip,
                    interfaceName: peerInfo.interfaceName,
                    tailscaleInterfaceNames: self.policy.tailscaleInterfaceNames,
                    knownTailscaleHostActive: self.policy.hasTailscaleRoute,
                    allowLAN: self.policy.allowLAN)
                guard allowed else {
                    self.removeConnectionLocked(id: id)
                    return
                }
                self.readHTTPRequestLocked(id: id, connection: connection, peerInfo: peerInfo)
            case .failed, .cancelled:
                self.removeConnectionLocked(id: id)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func removeConnectionLocked(id: UUID) {
        sseSubscribers.removeValue(forKey: id)
        if let conn = activeConnections.removeValue(forKey: id) {
            conn.cancel()
        }
    }

    private struct PeerInfo: Sendable {
        let ip: String
        let interfaceName: String?
        let routeKind: DirectSyncRouteKind?
    }

    private func extractPeerInfo(_ connection: NWConnection) -> PeerInfo {
        var ip = ""
        if case .hostPort(let host, _) = connection.endpoint {
            switch host {
            case .ipv4(let addr): ip = addr.debugDescription
            case .ipv6(let addr): ip = addr.debugDescription
            case .name(let name, _): ip = name
            @unknown default: ip = ""
            }
        }
        let normalized = TailscaleHostClassification.normalizedIPAddress(ip)
        let interfaceName = connection.currentPath?.availableInterfaces.first?.name
        let routeKind: DirectSyncRouteKind?
        switch TailscaleHostClassification.classifyPeer(normalized) {
        case .tailscaleIPv4, .tailscaleIPv6: routeKind = .tailscaleIP
        case .lanPrivateIPv4, .lanUniqueLocalIPv6, .linkLocalIPv6: routeKind = .lanIP
        case .loopback: routeKind = policy.hasTailscaleRoute ? .tailscaleHTTPS : nil
        case .publicOrUnknown: routeKind = nil
        }
        return PeerInfo(ip: normalized, interfaceName: interfaceName, routeKind: routeKind)
    }

    // MARK: - Bounded HTTP/1.1 Parser

    private final class StreamCounts: @unchecked Sendable {
        struct Counts {
            var open = 0
            var opening = 0
        }
        private let lock = NSLock()
        private var counts = Counts()

        func withLock<T>(_ body: (inout Counts) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&counts)
        }
    }

    private final class StartResumeBox: @unchecked Sendable {
        private var resumed = false
        func claim() -> Bool {
            guard !resumed else { return false }
            resumed = true
            return true
        }
    }

    private final class ConnectionReadState: @unchecked Sendable {
        var buffer = Data()
        var finished = false
    }

    private struct ParsedHTTPRequest {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private func readHTTPRequestLocked(id: UUID, connection: NWConnection, peerInfo: PeerInfo) {
        let state = ConnectionReadState()

        let timeoutTimer = DispatchSource.makeTimerSource(queue: queue)
        timeoutTimer.schedule(deadline: .now() + Self.headerReadTimeoutSeconds)
        timeoutTimer.setEventHandler { [weak self] in
            guard !state.finished else { return }
            state.finished = true
            self?.removeConnectionLocked(id: id)
        }
        timeoutTimer.resume()

        @Sendable func receiveNext() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
                guard let self, !state.finished else { return }
                if error != nil {
                    state.finished = true
                    timeoutTimer.cancel()
                    self.removeConnectionLocked(id: id)
                    return
                }
                if let data { state.buffer.append(data) }

                let separator = Data("\r\n\r\n".utf8)
                if let headerEnd = state.buffer.range(of: separator) {
                    if headerEnd.lowerBound > Self.maxHeaderBytes {
                        state.finished = true
                        timeoutTimer.cancel()
                        self.sendJSONErrorLocked(id: id, connection: connection, status: 431,
                                                 code: "headers_too_large", message: "Request headers exceed limit.")
                        return
                    }
                    let headerData = state.buffer[..<headerEnd.lowerBound]
                    let bodyStart = headerEnd.upperBound
                    guard let headerString = String(data: headerData, encoding: .utf8) else {
                        state.finished = true
                        timeoutTimer.cancel()
                        self.sendJSONErrorLocked(id: id, connection: connection, status: 400,
                                                 code: "bad_request", message: "Malformed HTTP headers.")
                        return
                    }
                    let lines = headerString.components(separatedBy: "\r\n")
                    guard let requestLine = lines.first else {
                        state.finished = true
                        timeoutTimer.cancel()
                        self.removeConnectionLocked(id: id)
                        return
                    }
                    let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
                    guard parts.count >= 2 else {
                        state.finished = true
                        timeoutTimer.cancel()
                        self.sendJSONErrorLocked(id: id, connection: connection, status: 400,
                                                 code: "bad_request", message: "Malformed request line.")
                        return
                    }
                    let method = String(parts[0]).uppercased()
                    let rawTarget = String(parts[1])
                    let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

                    var headers: [String: String] = [:]
                    for line in lines.dropFirst() {
                        if let colon = line.firstIndex(of: ":") {
                            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                            headers[name] = value
                        }
                    }

                    let contentLength = Int(headers["content-length"] ?? "0") ?? 0
                    if contentLength < 0 || contentLength > Self.maxBodyBytes {
                        state.finished = true
                        timeoutTimer.cancel()
                        self.sendJSONErrorLocked(id: id, connection: connection, status: 413,
                                                 code: "payload_too_large", message: "Request body exceeds limit.")
                        return
                    }

                    let availableBodyBytes = state.buffer.count - bodyStart
                    if availableBodyBytes >= contentLength {
                        state.finished = true
                        timeoutTimer.cancel()
                        let body = contentLength > 0 ? Data(state.buffer[bodyStart..<(bodyStart + contentLength)]) : Data()
                        let request = ParsedHTTPRequest(method: method, path: path, headers: headers, body: body)
                        self.handleRequestLocked(id: id, connection: connection, request: request, peerInfo: peerInfo)
                        return
                    }
                } else if state.buffer.count > Self.maxHeaderBytes {
                    state.finished = true
                    timeoutTimer.cancel()
                    self.sendJSONErrorLocked(id: id, connection: connection, status: 431,
                                             code: "headers_too_large", message: "Request headers exceed limit.")
                    return
                }

                if isComplete {
                    state.finished = true
                    timeoutTimer.cancel()
                    self.removeConnectionLocked(id: id)
                    return
                }
                receiveNext()
            }
        }

        receiveNext()
    }

    // MARK: - Route Dispatch

    private func handleRequestLocked(
        id: UUID,
        connection: NWConnection,
        request: ParsedHTTPRequest,
        peerInfo: PeerInfo
    ) {
        // P1-4: Never serve public Internet traffic forwarded via Tailscale Funnel.
        if request.headers["tailscale-funnel-request"] != nil {
            sendJSONErrorLocked(
                id: id, connection: connection, status: 403,
                code: "funnel_forbidden",
                message: "Tailscale Funnel traffic is not permitted.")
            return
        }

        // Unauthenticated well-known discovery (P1-11: random sourceID & protocol only, no hostname).
        if request.method == "GET" && request.path == "/.well-known/headroom/environment" {
            let descriptor = DirectSyncEnvironmentDescriptor(sourceID: sourceID)
            sendJSONLocked(id: id, connection: connection, status: 200, body: descriptor)
            return
        }

        // Pairing code exchange (no-store, active grant required, rate-limited).
        if request.method == "POST" && request.path == "/api/v1/pair/exchange" {
            handlePairExchangeLocked(id: id, connection: connection, request: request, peerInfo: peerInfo)
            return
        }

        // All remaining /api/v1/* endpoints require a valid bearer token.
        guard let token = bearerToken(from: request.headers["authorization"]),
            let device = authStore.authenticate(bearerToken: token, routeKind: peerInfo.routeKind)
        else {
            sendJSONErrorLocked(
                id: id, connection: connection, status: 401,
                code: "unauthorized",
                message: "Valid bearer token required.",
                extraHeaders: ["Cache-Control": "no-store"])
            return
        }

        switch (request.method, request.path) {
        case ("GET", "/api/v1/health"):
            let response = DirectSyncHealthResponse(
                sourceID: sourceID,
                serverName: policy.serverName,
                generation: latestSnapshot?.generation ?? 0,
                serverTime: CompanionWireDate(date: Date()) ?? CompanionWireDate(epochSeconds: 0)!,
                advertisedEndpoints: policy.advertisedEndpoints)
            sendJSONLocked(id: id, connection: connection, status: 200, body: response)

        case ("GET", "/api/v1/snapshot"):
            guard let onSnapshotNeeded else {
                sendSnapshotLocked(id: id, connection: connection)
                return
            }
            Task { [weak self] in
                await onSnapshotNeeded()
                self?.queue.async { [weak self] in
                    guard let self, self.activeConnections[id] != nil else { return }
                    self.sendSnapshotLocked(id: id, connection: connection)
                }
            }

        case ("GET", "/api/v1/events"):
            guard let onSnapshotNeeded else {
                handleSSELocked(id: id, connection: connection, deviceID: device.deviceID, routeKind: peerInfo.routeKind)
                return
            }
            // Counted as open from here, so a merge during the build is not skipped.
            streamCounts.withLock { $0.opening += 1 }
            let deviceID = device.deviceID
            let routeKind = peerInfo.routeKind
            Task { [weak self] in
                await onSnapshotNeeded()
                guard let self else { return }
                self.queue.async { [weak self] in
                    guard let self else { return }
                    self.streamCounts.withLock { $0.opening -= 1 }
                    guard self.activeConnections[id] != nil else { return }
                    self.handleSSELocked(id: id, connection: connection, deviceID: deviceID, routeKind: routeKind)
                }
            }

        case ("POST", "/api/v1/check-now"):
            handleCheckNowLocked(id: id, connection: connection, request: request, deviceID: device.deviceID)

        case ("POST", "/api/v1/disconnect"):
            _ = authStore.revokeDevice(deviceID: device.deviceID)
            let updatedDevices = authStore.pairedDevices()
            let callback = onDevicesChanged
            // Close any other SSE streams for this device (not this response connection yet).
            let otherStreams = sseSubscribers.values.filter { $0.deviceID == device.deviceID && $0.id != id }
            for stream in otherStreams {
                sseSubscribers.removeValue(forKey: stream.id)
                activeConnections.removeValue(forKey: stream.id)
                stream.connection.cancel()
            }
            sendJSONLocked(
                id: id, connection: connection, status: 200,
                body: ["ok": true],
                extraHeaders: ["Cache-Control": "no-store"])
            callback?(updatedDevices)

        default:
            sendJSONErrorLocked(id: id, connection: connection, status: 404, code: "not_found", message: "Unknown route.")
        }
    }

    private func sendSnapshotLocked(id: UUID, connection: NWConnection) {
        guard let snapshot = latestSnapshot else {
            sendJSONErrorLocked(
                id: id, connection: connection, status: 503,
                code: "snapshot_unavailable",
                message: "Waiting for the first usage reading from Headroom.")
            return
        }
        sendJSONLocked(id: id, connection: connection, status: 200, body: stampedLocked(snapshot))
    }

    /// Every snapshot that leaves the server carries the name and route list of the policy in
    /// force when it is sent, never the ones from when it was published.
    private func stampedLocked(_ bundle: DirectSyncSnapshotBundle) -> DirectSyncSnapshotBundle {
        DirectSyncSnapshotBundle(
            protocolVersion: bundle.protocolVersion,
            sourceID: bundle.sourceID,
            serverName: policy.serverName,
            generation: bundle.generation,
            generatedAt: bundle.generatedAt,
            manifestData: bundle.manifestData,
            providerPayloads: bundle.providerPayloads,
            checkNowReceipt: bundle.checkNowReceipt,
            advertisedEndpoints: policy.advertisedEndpoints)
    }

    private func handlePairExchangeLocked(
        id: UUID,
        connection: NWConnection,
        request: ParsedHTTPRequest,
        peerInfo: PeerInfo
    ) {
        guard let payload = try? JSONDecoder().decode(DirectSyncPairExchangeRequest.self, from: request.body) else {
            sendJSONErrorLocked(
                id: id, connection: connection, status: 400,
                code: "invalid_request", message: "Malformed pairing payload.",
                extraHeaders: ["Cache-Control": "no-store"])
            return
        }

        let result = authStore.exchange(
            code: payload.code,
            peerKey: peerInfo.ip,
            deviceID: payload.deviceID,
            deviceName: payload.deviceName,
            deviceModel: payload.deviceModel,
            routeKind: peerInfo.routeKind)

        switch result {
        case .success(let token, let device):
            let response = DirectSyncPairExchangeResponse(
                accessToken: token,
                deviceID: device.deviceID,
                sourceID: sourceID,
                serverName: policy.serverName,
                macAppVersion: policy.macAppVersion,
                advertisedEndpoints: policy.advertisedEndpoints)
            sendJSONLocked(
                id: id, connection: connection, status: 200, body: response,
                extraHeaders: ["Cache-Control": "no-store", "Pragma": "no-cache"])
            onDevicesChanged?(authStore.pairedDevices())

        case .rateLimited(let retryAfter):
            sendJSONErrorLocked(
                id: id, connection: connection, status: 429,
                code: "rate_limited",
                message: "Too many invalid pairing attempts. Try again shortly.",
                retryAfterSeconds: retryAfter,
                extraHeaders: ["Cache-Control": "no-store", "Retry-After": "\(retryAfter)"])

        case .noActiveGrant:
            sendJSONErrorLocked(
                id: id, connection: connection, status: 401,
                code: "pairing_closed",
                message: "Open the Pair iPhone sheet on your Mac to get a pairing code.",
                extraHeaders: ["Cache-Control": "no-store"])

        case .expired:
            sendJSONErrorLocked(
                id: id, connection: connection, status: 401,
                code: "pairing_expired",
                message: "This pairing code expired. Generate a new code on your Mac.",
                extraHeaders: ["Cache-Control": "no-store"])

        case .invalidCode:
            sendJSONErrorLocked(
                id: id, connection: connection, status: 401,
                code: "invalid_code",
                message: "That pairing code didn’t match.",
                extraHeaders: ["Cache-Control": "no-store"])
        }
    }

    private func handleCheckNowLocked(
        id: UUID,
        connection: NWConnection,
        request: ParsedHTTPRequest,
        deviceID: String
    ) {
        let decoded = (try? JSONDecoder().decode(DirectSyncCheckNowRequest.self, from: request.body))
            ?? DirectSyncCheckNowRequest(
                requestID: UUID().uuidString.lowercased(),
                deviceID: deviceID,
                requestedAt: CompanionWireDate(date: Date()) ?? CompanionWireDate(epochSeconds: 0)!)
        let sanitized = DirectSyncCheckNowRequest(
            requestID: decoded.requestID,
            deviceID: deviceID,
            requestedAt: decoded.requestedAt)
        let handler = onCheckNow
        Task { [weak self] in
            let response = await handler(sanitized)
            self?.queue.async { [weak self] in
                guard let self, self.activeConnections[id] != nil else { return }
                self.sendJSONLocked(id: id, connection: connection, status: 200, body: response)
            }
        }
    }

    private func handleSSELocked(
        id: UUID,
        connection: NWConnection,
        deviceID: String,
        routeKind: DirectSyncRouteKind?
    ) {
        guard sseSubscribers.count < Self.maxSSESubscribers else {
            sendJSONErrorLocked(
                id: id, connection: connection, status: 503,
                code: "too_many_streams",
                message: "Too many live streams are open.")
            return
        }

        let headers = [
            "HTTP/1.1 200 OK",
            "Content-Type: text/event-stream",
            "Cache-Control: no-cache, no-store",
            "Connection: keep-alive",
            "X-Accel-Buffering: no",
            "X-Headroom-Direct-Sync: 1",
            "",
            "",
        ].joined(separator: "\r\n")

        var initialPayload = Data(headers.utf8)
        if let snapshot = latestSnapshot,
            let frame = makeSSEFrame(event: "snapshot", id: String(snapshot.generation), payload: stampedLocked(snapshot))
        {
            initialPayload.append(frame)
        } else {
            initialPayload.append(Data(": connected\n\n".utf8))
        }

        sseSubscribers[id] = SSESubscriber(id: id, deviceID: deviceID, routeKind: routeKind, connection: connection)
        connection.send(content: initialPayload, completion: .contentProcessed { [weak self] error in
            if error != nil {
                self?.removeConnectionLocked(id: id)
            }
        })
    }

    private func broadcastSSELocked<T: Encodable>(event: String, id: String?, payload: T) {
        guard !sseSubscribers.isEmpty, let frame = makeSSEFrame(event: event, id: id, payload: payload) else {
            return
        }
        for (subID, subscriber) in sseSubscribers {
            subscriber.connection.send(content: frame, completion: .contentProcessed { [weak self] error in
                if error != nil {
                    self?.removeConnectionLocked(id: subID)
                }
            })
        }
    }

    private func makeSSEFrame<T: Encodable>(event: String, id: String?, payload: T) -> Data? {
        guard let jsonData = try? JSONEncoder().encode(payload),
            let jsonText = String(data: jsonData, encoding: .utf8)
        else { return nil }
        var lines: [String] = []
        if let id { lines.append("id: \(id)") }
        lines.append("event: \(event)")
        lines.append("data: \(jsonText)")
        return Data((lines.joined(separator: "\n") + "\n\n").utf8)
    }

    // MARK: - HTTP Response Helpers

    private func bearerToken(from header: String?) -> String? {
        guard let header else { return nil }
        let parts = header.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        return String(parts[1])
    }

    private func sendJSONLocked<T: Encodable>(
        id: UUID,
        connection: NWConnection,
        status: Int,
        body: T,
        extraHeaders: [String: String] = [:]
    ) {
        let data = (try? JSONEncoder().encode(body)) ?? Data("{}".utf8)
        var headerLines = [
            "HTTP/1.1 \(status) \(Self.reasonPhrase(for: status))",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: \(data.count)",
            "X-Headroom-Direct-Sync: 1",
            "Connection: close",
        ]
        for (key, value) in extraHeaders.sorted(by: { $0.key < $1.key }) {
            headerLines.append("\(key): \(value)")
        }
        headerLines.append("")
        headerLines.append("")

        var response = Data(headerLines.joined(separator: "\r\n").utf8)
        response.append(data)
        connection.send(content: response, completion: .contentProcessed { [weak self] _ in
            self?.removeConnectionLocked(id: id)
        })
    }

    private func sendJSONErrorLocked(
        id: UUID,
        connection: NWConnection,
        status: Int,
        code: String,
        message: String,
        retryAfterSeconds: Int? = nil,
        extraHeaders: [String: String] = [:]
    ) {
        sendJSONLocked(
            id: id,
            connection: connection,
            status: status,
            body: DirectSyncErrorResponse(code: code, message: message, retryAfterSeconds: retryAfterSeconds),
            extraHeaders: extraHeaders)
    }

    private static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: "OK"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 413: "Payload Too Large"
        case 429: "Too Many Requests"
        case 431: "Request Header Fields Too Large"
        case 503: "Service Unavailable"
        default: "Error"
        }
    }
}
#endif
