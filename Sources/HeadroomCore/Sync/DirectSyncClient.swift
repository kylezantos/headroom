import Foundation
import Network

/// Which device prints a Direct Sync failure. The phone pairs with "your Mac"; a Mac mirroring
/// another Mac pairs with "the host Mac" and must never read "iPhone" (mirror plan U7).
public enum DirectSyncClientAudience: Sendable {
    case phone
    case mac
}

/// Typed failures from `DirectSyncClient` (P0-2: zero occurrences of banned phone words).
public enum DirectSyncClientError: Error, Equatable, Sendable {
    case invalidURL
    case incompatibleProtocol(Int)
    case unauthorized
    case pairingClosed
    case pairingExpired
    case invalidCode
    case rateLimited(retryAfterSeconds: Int?)
    case funnelForbidden
    case snapshotUnavailable
    /// Any other error response. `code` is the server's stable error category, used only to
    /// pick fixed phone copy; the server's `message` is never kept or shown.
    case httpError(statusCode: Int, code: String?)
    /// The pairing key could not be written to this device's Keychain.
    case pairingKeyNotSaved
    case localNetworkDenied
    case unreachable(String)

    /// The phone's wording.
    public var userMessage: String { userMessage(on: .phone) }

    public func userMessage(on audience: DirectSyncClientAudience) -> String {
        switch audience {
        case .phone: phoneMessage
        case .mac: macMessage
        }
    }

    private var phoneMessage: String {
        switch self {
        case .invalidURL:
            "Enter a valid Tailscale or local address for your Mac."
        case .incompatibleProtocol:
            "Update Headroom on your Mac and iPhone so both speak the same protocol."
        case .unauthorized:
            "This iPhone is no longer paired with your Mac. Pair again to resume syncing."
        case .pairingClosed:
            "Open Pair iPhone in Headroom on your Mac to get a pairing code."
        case .pairingExpired:
            "That pairing code expired. Generate a new code on your Mac."
        case .invalidCode:
            "That pairing code didn’t match. Check the code on your Mac and try again."
        case .rateLimited(let seconds):
            if let seconds {
                "Too many attempts. Try again in \(seconds) seconds."
            } else {
                "Too many attempts. Try again in a minute."
            }
        case .funnelForbidden:
            "Headroom refuses Tailscale Funnel traffic. Use your private tailnet address instead."
        case .snapshotUnavailable:
            "Your Mac hasn’t published a reading yet. Try again in a moment."
        case .httpError(_, let code):
            switch code {
            case "too_many_streams":
                "Your Mac is sending to too many devices right now. Try again in a moment."
            case "bad_request", "invalid_request", "not_found", "payload_too_large", "headers_too_large":
                "Your Mac didn’t understand the request. Update Headroom on your Mac and iPhone."
            default:
                "Your Mac returned an unexpected response."
            }
        case .pairingKeyNotSaved:
            "Couldn’t save the pairing key on this device."
        case .localNetworkDenied:
            "Local Network access is off for Headroom. Allow it in iOS Settings or use Tailscale."
        case .unreachable:
            "Couldn’t reach your Mac. Check that Headroom is open and Tailscale is running."
        }
    }

    private var macMessage: String {
        switch self {
        case .invalidURL:
            "Enter a valid Tailscale or local address for the host Mac."
        case .incompatibleProtocol:
            "Update Headroom on both Macs so they speak the same protocol."
        case .unauthorized:
            "This Mac is no longer paired with the host Mac. Pair again to resume mirroring."
        case .pairingClosed:
            "Open Pair Device in Headroom on the host Mac to get a pairing code."
        case .pairingExpired:
            "That pairing code expired. Generate a new code on the host Mac."
        case .invalidCode:
            "That pairing code didn’t match. Check the code on the host Mac and try again."
        case .rateLimited, .funnelForbidden, .pairingKeyNotSaved:
            // The phone's wording for these names no device.
            phoneMessage
        case .snapshotUnavailable:
            "The host Mac hasn’t published a reading yet. Try again in a moment."
        case .httpError(_, let code):
            switch code {
            case "too_many_streams":
                "The host Mac is sending to too many devices right now. Try again in a moment."
            case "bad_request", "invalid_request", "not_found", "payload_too_large", "headers_too_large":
                "The host Mac didn’t understand the request. Update Headroom on both Macs."
            default:
                "The host Mac returned an unexpected response."
            }
        case .localNetworkDenied:
            "Local Network access is off for Headroom. Allow it in System Settings or use Tailscale."
        case .unreachable:
            "Couldn’t reach the host Mac. Check that Headroom is open there and Tailscale is running."
        }
    }
}

/// Messages delivered over `GET /api/v1/events` (SSE).
public enum DirectSyncSSEMessage: Equatable, Sendable {
    case snapshot(DirectSyncSnapshotBundle)
    case checkNowReceipt(CompanionReceipt)
}

/// Incremental RFC 8895 / WHATWG SSE frame parser over raw bytes (P1-8).
/// Preserves empty lines as event delimiters (unlike `URLSession.AsyncBytes.lines` which drops them).
public struct DirectSyncSSEParser: Sendable {
    private var lineBuffer: [UInt8] = []
    private var currentEvent: String = "message"
    private var currentID: String?
    private var dataLines: [String] = []

    public init() {}

    public struct RawEvent: Equatable, Sendable {
        public let event: String
        public let id: String?
        public let data: String
    }

    /// Feeds one byte and returns a completed `RawEvent` when a blank delimiter line arrives.
    public mutating func feed(byte: UInt8) -> RawEvent? {
        if byte == 0x0A { // '\n'
            if lineBuffer.last == 0x0D { // strip trailing '\r'
                lineBuffer.removeLast()
            }
            let line = String(decoding: lineBuffer, as: UTF8.self)
            lineBuffer.removeAll(keepingCapacity: true)
            return processLine(line)
        }
        lineBuffer.append(byte)
        return nil
    }

    public mutating func feed(data: Data) -> [RawEvent] {
        var events: [RawEvent] = []
        for byte in data {
            if let event = feed(byte: byte) {
                events.append(event)
            }
        }
        return events
    }

    private mutating func processLine(_ line: String) -> RawEvent? {
        if line.isEmpty {
            guard !dataLines.isEmpty else {
                currentEvent = "message"
                currentID = nil
                return nil
            }
            let event = RawEvent(
                event: currentEvent,
                id: currentID,
                data: dataLines.joined(separator: "\n"))
            currentEvent = "message"
            currentID = nil
            dataLines.removeAll(keepingCapacity: true)
            return event
        }
        if line.hasPrefix(":") {
            // Comment / keepalive line
            return nil
        }
        let field: String
        let value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[..<colon])
            var rest = line[line.index(after: colon)...]
            if rest.first == " " { rest = rest.dropFirst() }
            value = String(rest)
        } else {
            field = line
            value = ""
        }
        switch field {
        case "event": currentEvent = value
        case "id": currentID = value
        case "data": dataLines.append(value)
        default: break
        }
        return nil
    }
}

/// HTTP + raw-byte SSE client for Direct Sync with multi-endpoint failover (R6, R7, R8, P1-8).
/// Compiled into `HeadroomCore` (for SwiftPM tests) and `HeadroomIOS`, and excluded from
/// `HeadroomIOSWidgets` so the widget extension performs zero networking.
public final class DirectSyncClient: Sendable {
    private let requestSession: URLSession
    private let streamSession: URLSession
    private let networkConditions: @Sendable () -> DirectSyncNetworkConditions
    private let verifiedRoutes = VerifiedRouteCache()

    public init(
        requestConfiguration: URLSessionConfiguration? = nil,
        streamConfiguration: URLSessionConfiguration? = nil,
        networkConditions: @escaping @Sendable () -> DirectSyncNetworkConditions = { .unrestricted }
    ) {
        self.networkConditions = networkConditions
        let reqCfg = requestConfiguration ?? {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 10
            cfg.timeoutIntervalForResource = 20
            cfg.waitsForConnectivity = false
            return cfg
        }()
        let sseCfg = streamConfiguration ?? {
            let cfg = URLSessionConfiguration.ephemeral
            // P1-8: server emits `: keepalive` every 20 s; keep timeout well above that.
            cfg.timeoutIntervalForRequest = 120
            cfg.timeoutIntervalForResource = 60 * 60 * 24
            cfg.waitsForConnectivity = false
            return cfg
        }()
        self.requestSession = URLSession(configuration: reqCfg)
        self.streamSession = URLSession(configuration: sseCfg)
    }

    deinit {
        requestSession.invalidateAndCancel()
        streamSession.invalidateAndCancel()
    }

    // MARK: - Discovery & Pairing

    public func discoverEnvironment(baseURL: String) async throws -> DirectSyncEnvironmentDescriptor {
        let url = try endpointURL(baseURL: baseURL, path: "/.well-known/headroom/environment")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let (data, http) = try await perform(request)
        try validateStatus(http, data: data)
        guard let descriptor = try? JSONDecoder().decode(DirectSyncEnvironmentDescriptor.self, from: data) else {
            throw DirectSyncClientError.httpError(statusCode: http.statusCode, code: nil)
        }
        guard descriptor.protocolVersion == DirectSyncProtocol.protocolVersion else {
            throw DirectSyncClientError.incompatibleProtocol(descriptor.protocolVersion)
        }
        return descriptor
    }

    public func pair(
        hostInput: String,
        code: String,
        deviceID: String,
        deviceName: String,
        deviceModel: String
    ) async throws -> (response: DirectSyncPairExchangeResponse, pairedEndpoint: DirectSyncEndpoint) {
        let normalizedBase = DirectSyncPairingURL.normalizeHostURL(hostInput)
        guard !normalizedBase.isEmpty else { throw DirectSyncClientError.invalidURL }
        _ = try await discoverEnvironment(baseURL: normalizedBase)

        let url = try endpointURL(baseURL: normalizedBase, path: "/api/v1/pair/exchange")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(DirectSyncPairExchangeRequest(
            code: DirectSyncPairingURL.normalizeCode(code),
            deviceID: deviceID,
            deviceName: deviceName,
            deviceModel: deviceModel))

        let (data, http) = try await perform(request)
        try validateStatus(http, data: data)
        guard let decoded = try? JSONDecoder().decode(DirectSyncPairExchangeResponse.self, from: data) else {
            throw DirectSyncClientError.httpError(statusCode: http.statusCode, code: nil)
        }
        let endpoint = DirectSyncEndpoint(
            kind: DirectSyncPairingURL.inferredRouteKind(for: normalizedBase),
            baseURL: normalizedBase)
        return (decoded, endpoint)
    }

    // MARK: - Authenticated Multi-Endpoint Requests (Failover)

    public func fetchHealth(
        endpoints: [DirectSyncEndpoint],
        bearerToken: String,
        pairedSourceID: String
    ) async throws -> (response: DirectSyncHealthResponse, endpoint: DirectSyncEndpoint) {
        try await withFailover(endpoints: endpoints, pairedSourceID: pairedSourceID) { endpoint in
            let url = try self.endpointURL(baseURL: endpoint.baseURL, path: "/api/v1/health")
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            let (data, http) = try await self.perform(request)
            try self.validateStatus(http, data: data)
            guard let decoded = try? JSONDecoder().decode(DirectSyncHealthResponse.self, from: data) else {
                throw DirectSyncClientError.httpError(statusCode: http.statusCode, code: nil)
            }
            guard decoded.sourceID == pairedSourceID else { throw Self.otherMacAnswered }
            return decoded
        }
    }

    public func fetchSnapshot(
        endpoints: [DirectSyncEndpoint],
        bearerToken: String,
        pairedSourceID: String
    ) async throws -> (bundle: DirectSyncSnapshotBundle, endpoint: DirectSyncEndpoint) {
        try await withFailover(endpoints: endpoints, pairedSourceID: pairedSourceID) { endpoint in
            let url = try self.endpointURL(baseURL: endpoint.baseURL, path: "/api/v1/snapshot")
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            let (data, http) = try await self.perform(request)
            try self.validateStatus(http, data: data)
            guard let decoded = try? JSONDecoder().decode(DirectSyncSnapshotBundle.self, from: data) else {
                throw DirectSyncClientError.httpError(statusCode: http.statusCode, code: nil)
            }
            guard decoded.sourceID == pairedSourceID else { throw Self.otherMacAnswered }
            return decoded
        }
    }

    public func triggerCheckNow(
        endpoints: [DirectSyncEndpoint],
        bearerToken: String,
        pairedSourceID: String,
        request payload: DirectSyncCheckNowRequest
    ) async throws -> (response: DirectSyncCheckNowResponse, endpoint: DirectSyncEndpoint) {
        try await withFailover(endpoints: endpoints, pairedSourceID: pairedSourceID) { endpoint in
            let url = try self.endpointURL(baseURL: endpoint.baseURL, path: "/api/v1/check-now")
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(payload)
            let (data, http) = try await self.perform(request)
            try self.validateStatus(http, data: data)
            guard let decoded = try? JSONDecoder().decode(DirectSyncCheckNowResponse.self, from: data) else {
                throw DirectSyncClientError.httpError(statusCode: http.statusCode, code: nil)
            }
            return decoded
        }
    }

    public func disconnect(endpoints: [DirectSyncEndpoint], bearerToken: String, pairedSourceID: String) async {
        _ = try? await withFailover(endpoints: endpoints, pairedSourceID: pairedSourceID) { endpoint in
            let url = try self.endpointURL(baseURL: endpoint.baseURL, path: "/api/v1/disconnect")
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            let (data, http) = try await self.perform(request)
            try self.validateStatus(http, data: data)
            return true
        }
    }

    /// Forgets every route's identity check, so each plain-HTTP route proves the paired Mac
    /// again before it next receives the token. The phone calls this when it comes to the
    /// foreground or leaves it: a network change while suspended may not have moved the
    /// path generation yet.
    public func forgetVerifiedRoutes() {
        verifiedRoutes.removeAll()
    }

    // MARK: - Live SSE Stream (Raw-Byte Framing — P1-8)

    public func streamEvents(
        endpoint: DirectSyncEndpoint,
        bearerToken: String,
        pairedSourceID: String
    ) -> AsyncThrowingStream<DirectSyncSSEMessage, Error> {
        AsyncThrowingStream { continuation in
            let task = Task { [streamSession] in
                do {
                    let conditions = self.networkConditions()
                    guard DirectSyncRoutePolicy.isEligible(endpoint, under: conditions) else {
                        throw DirectSyncClientError.unreachable("Route not usable on this network.")
                    }
                    try await self.verifyIdentity(
                        of: endpoint, pairedSourceID: pairedSourceID, generation: conditions.generation)
                    let url = try self.endpointURL(baseURL: endpoint.baseURL, path: "/api/v1/events")
                    var request = URLRequest(url: url)
                    request.httpMethod = "GET"
                    request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
                    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")

                    if Self.shouldUseDirectTailscaleSocket(for: url) {
                        try await TailscaleNWHTTPClient.streamSSE(
                            request: request,
                            idleTimeoutSeconds: 120,
                            onEvent: { rawEvent in
                                Self.emitSSEEvent(rawEvent, to: continuation)
                            })
                        continuation.finish()
                        return
                    }

                    let (bytes, response) = try await streamSession.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw DirectSyncClientError.unreachable("Invalid stream response.")
                    }
                    try Self.validateStreamStatus(http)

                    var parser = DirectSyncSSEParser()
                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        guard let rawEvent = parser.feed(byte: byte) else { continue }
                        Self.emitSSEEvent(rawEvent, to: continuation)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch DirectSyncClientError.unauthorized {
                    let confirmed = await self.confirmUnauthorized(on: endpoint, pairedSourceID: pairedSourceID)
                    continuation.finish(throwing: confirmed)
                } catch let error as DirectSyncClientError {
                    continuation.finish(throwing: error)
                } catch {
                    continuation.finish(throwing: Self.mapNetworkError(error, endpoint: endpoint))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func validateStreamStatus(_ http: HTTPURLResponse) throws {
        if http.statusCode == 401 {
            if http.value(forHTTPHeaderField: "X-Headroom-Direct-Sync") == "1" {
                throw DirectSyncClientError.unauthorized
            }
            throw DirectSyncClientError.unreachable("Unexpected 401 from non-Headroom host.")
        }
        if http.statusCode == 403 { throw DirectSyncClientError.funnelForbidden }
        guard (200..<300).contains(http.statusCode) else {
            throw DirectSyncClientError.httpError(statusCode: http.statusCode, code: nil)
        }
    }

    private static func emitSSEEvent(
        _ rawEvent: DirectSyncSSEParser.RawEvent,
        to continuation: AsyncThrowingStream<DirectSyncSSEMessage, Error>.Continuation
    ) {
        let payloadData = Data(rawEvent.data.utf8)
        switch rawEvent.event {
        case "snapshot":
            if let bundle = try? JSONDecoder().decode(DirectSyncSnapshotBundle.self, from: payloadData) {
                continuation.yield(.snapshot(bundle))
            }
        case "check-now":
            if case .value(let receipt) = CompanionSyncCodec.decodeReceipt(payloadData) {
                continuation.yield(.checkNowReceipt(receipt))
            }
        default:
            break
        }
    }

    /// iOS App Transport Security (`NSAllowsLocalNetworking`) exempts RFC1918/link-local/loopback
    /// but treats Tailscale CGNAT `100.64.0.0/10` and ULA `fd7a:115c:a1e0::/48` as public hosts,
    /// blocking `URLSession` plain HTTP even though the Tailscale tunnel is WireGuard-encrypted.
    /// Routing verified Tailscale IP `http://` requests through `Network.framework` keeps ATS
    /// strict for all non-tailnet hosts while allowing Tailscale IP routes to work without Serve.
    static func shouldUseDirectTailscaleSocket(for url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http", let host = url.host else { return false }
        return TailscaleHostClassification.isTailscaleIPv4(host)
            || TailscaleHostClassification.isTailscaleIPv6(host)
    }

    // MARK: - Internals

    private func withFailover<T: Sendable>(
        endpoints: [DirectSyncEndpoint],
        pairedSourceID: String,
        operation: @Sendable (DirectSyncEndpoint) async throws -> T
    ) async throws -> (T, DirectSyncEndpoint) {
        guard !endpoints.isEmpty else {
            throw DirectSyncClientError.unreachable("No Mac addresses are configured.")
        }
        let conditions = networkConditions()
        let eligible = endpoints.filter { DirectSyncRoutePolicy.isEligible($0, under: conditions) }
        guard !eligible.isEmpty else {
            throw DirectSyncClientError.unreachable("No Mac route is usable on this network.")
        }
        var lastError: Error = DirectSyncClientError.unreachable("No Mac route answered.")
        for endpoint in eligible {
            do {
                try await verifyIdentity(of: endpoint, pairedSourceID: pairedSourceID, generation: conditions.generation)
                let value = try await operation(endpoint)
                return (value, endpoint)
            } catch let error as DirectSyncClientError {
                if error == .unauthorized {
                    let confirmed = await confirmUnauthorized(on: endpoint, pairedSourceID: pairedSourceID)
                    if confirmed == .unauthorized { throw confirmed }
                    lastError = confirmed
                    continue
                }
                // Terminal auth/protocol errors must NOT keep probing fallback routes.
                switch error {
                case .incompatibleProtocol, .funnelForbidden, .snapshotUnavailable,
                    .pairingClosed, .pairingExpired, .invalidCode, .rateLimited:
                    throw error
                default:
                    lastError = error
                }
            } catch {
                lastError = Self.mapNetworkError(error, endpoint: endpoint)
            }
        }
        throw lastError
    }

    static let otherMacAnswered = DirectSyncClientError.unreachable("A different Mac answered at this address.")

    /// Before the bearer token goes to a plain-HTTP route, the route must answer the
    /// unauthenticated environment request with the paired Mac's `sourceID`. This stops the
    /// token going to a stranger who now holds a saved address (a recycled LAN IP, a 100.x
    /// address reached without Tailscale). `sourceID` is not a secret: the Mac serves it to
    /// anyone who asks, so someone who has learned it can pass this check. It does not make
    /// plain-HTTP Wi-Fi private either: a listener on the home network itself still sees the
    /// token, as Settings says.
    func verifyIdentity(
        of endpoint: DirectSyncEndpoint,
        pairedSourceID: String,
        generation: Int,
        usesCache: Bool = true
    ) async throws {
        guard DirectSyncRoutePolicy.requiresIdentityCheck(endpoint) else { return }
        if usesCache, verifiedRoutes.contains(endpoint.baseURL, generation: generation) { return }
        verifiedRoutes.remove(endpoint.baseURL)
        let url = try endpointURL(baseURL: endpoint.baseURL, path: "/.well-known/headroom/environment")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let (data, http) = try await perform(request)
        guard (200..<300).contains(http.statusCode),
            let descriptor = try? JSONDecoder().decode(DirectSyncEnvironmentDescriptor.self, from: data)
        else { throw DirectSyncClientError.unreachable("No Headroom Mac at this address.") }
        guard descriptor.sourceID == pairedSourceID else { throw Self.otherMacAnswered }
        guard descriptor.protocolVersion == DirectSyncProtocol.protocolVersion else {
            throw DirectSyncClientError.incompatibleProtocol(descriptor.protocolVersion)
        }
        verifiedRoutes.insert(endpoint.baseURL, generation: generation)
    }

    /// A 401 unpairs the phone only when the paired Mac sent it: an HTTPS route (TLS proves the
    /// name), or a plain-HTTP route that proves its `sourceID` again right now. Any other 401 is
    /// a route failure.
    func confirmUnauthorized(on endpoint: DirectSyncEndpoint, pairedSourceID: String) async -> DirectSyncClientError {
        guard DirectSyncRoutePolicy.requiresIdentityCheck(endpoint) else { return .unauthorized }
        do {
            try await verifyIdentity(
                of: endpoint, pairedSourceID: pairedSourceID,
                generation: networkConditions().generation, usesCache: false)
            return .unauthorized
        } catch {
            return .unreachable("Unexpected 401 from an unverified host.")
        }
    }

    private func endpointURL(baseURL: String, path: String) throws -> URL {
        let normalized = DirectSyncEndpoint.normalizeBaseURL(baseURL)
        guard let url = URL(string: normalized + path),
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            url.host != nil
        else { throw DirectSyncClientError.invalidURL }
        return url
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if let url = request.url, Self.shouldUseDirectTailscaleSocket(for: url) {
            return try await TailscaleNWHTTPClient.send(request: request, timeoutSeconds: 10)
        }
        do {
            let (data, response) = try await requestSession.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw DirectSyncClientError.unreachable("No HTTP response.")
            }
            return (data, http)
        } catch let error as DirectSyncClientError {
            throw error
        } catch {
            let inferred = request.url.map { DirectSyncEndpoint(
                kind: DirectSyncPairingURL.inferredRouteKind(for: $0.absoluteString),
                baseURL: $0.absoluteString) }
            throw Self.mapNetworkError(error, endpoint: inferred)
        }
    }

    private func validateStatus(_ http: HTTPURLResponse, data: Data) throws {
        guard !(200..<300).contains(http.statusCode) else { return }
        let errorBody = try? JSONDecoder().decode(DirectSyncErrorResponse.self, from: data)
        let isHeadroomServer = http.value(forHTTPHeaderField: "X-Headroom-Direct-Sync") == "1"
        switch (http.statusCode, errorBody?.code) {
        case (401, "pairing_closed"): throw DirectSyncClientError.pairingClosed
        case (401, "pairing_expired"): throw DirectSyncClientError.pairingExpired
        case (401, "invalid_code"): throw DirectSyncClientError.invalidCode
        case (401, "unauthorized") where isHeadroomServer:
            throw DirectSyncClientError.unauthorized
        case (401, _):
            // P1-1: a foreign router/printer at a recycled LAN IP returning 401 must fail over
            // to Tailscale rather than wiping the user's Keychain pairing.
            throw DirectSyncClientError.unreachable("Unexpected 401 from non-Headroom host.")
        case (403, "funnel_forbidden"): throw DirectSyncClientError.funnelForbidden
        case (429, _): throw DirectSyncClientError.rateLimited(retryAfterSeconds: errorBody?.retryAfterSeconds)
        case (503, "snapshot_unavailable"): throw DirectSyncClientError.snapshotUnavailable
        default:
            throw DirectSyncClientError.httpError(statusCode: http.statusCode, code: errorBody?.code)
        }
    }

    private static func mapNetworkError(_ error: Error, endpoint: DirectSyncEndpoint?) -> DirectSyncClientError {
        let nsError = error as NSError
        // POSIX EHOSTUNREACH / EACCES / kNWErrorCodePolicyDenied on LAN often signals denied Local Network permission.
        if endpoint?.kind == .lanIP,
            nsError.domain == NSURLErrorDomain,
            nsError.code == NSURLErrorNotConnectedToInternet || nsError.code == NSURLErrorCannotConnectToHost
        {
            if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
                underlying.code == -65555 || underlying.code == 50 || underlying.code == 65
            {
                return .localNetworkDenied
            }
        }
        return .unreachable(error.localizedDescription)
    }
}

/// Minimal HTTP/1.1 + raw-byte SSE client over `Network.framework` (`NWConnection`), used solely
/// for verified Tailscale WireGuard IP endpoints (`100.64.0.0/10` and `fd7a:115c:a1e0::/48`) where
/// iOS App Transport Security's `NSAllowsLocalNetworking` does not recognize RFC6598 CGNAT.
enum TailscaleNWHTTPClient {
    private static let maxHeaderBytes = 32 * 1024
    private static let maxBodyBytes = 8 * 1024 * 1024
    private static let headerTerminator = Data("\r\n\r\n".utf8)

    private final class ConnectionBox: @unchecked Sendable {
        let connection: NWConnection
        let queue: DispatchQueue
        private var finished = false
        private var timer: DispatchSourceTimer?
        private var onCancelAction: (@Sendable () -> Void)?
        var buffer = Data()
        var parsedResponse: HTTPURLResponse?
        var expectedContentLength: Int?
        var sseParser = DirectSyncSSEParser()

        init(connection: NWConnection, queue: DispatchQueue) {
            self.connection = connection
            self.queue = queue
        }

        func registerCancel(_ action: @escaping @Sendable () -> Void) {
            onCancelAction = action
        }

        func cancelFromTask() {
            queue.async { [weak self] in
                guard let self else { return }
                let action = self.onCancelAction
                action?()
            }
        }

        func armTimeout(seconds: Double, onTimeout: @escaping @Sendable () -> Void) {
            timer?.cancel()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + seconds)
            t.setEventHandler { [weak self] in
                guard let self, !self.finished else { return }
                onTimeout()
            }
            timer = t
            t.resume()
        }

        func claimFinish() -> Bool {
            if finished { return false }
            finished = true
            onCancelAction = nil
            timer?.cancel()
            timer = nil
            connection.stateUpdateHandler = nil
            connection.cancel()
            return true
        }
    }

    static func send(
        request: URLRequest,
        timeoutSeconds: Double
    ) async throws -> (Data, HTTPURLResponse) {
        let (host, port, url, wireRequest) = try serialize(request: request, keepAlive: false)
        let queue = DispatchQueue(label: "com.kylezantos.headroom.directsync.nw.req")
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        let box = ConnectionBox(connection: connection, queue: queue)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                @Sendable func finish(_ result: Result<(Data, HTTPURLResponse), Error>) {
                    guard box.claimFinish() else { return }
                    continuation.resume(with: result)
                }

                @Sendable func receiveNext() {
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, isComplete, error in
                        if let data, !data.isEmpty {
                            box.buffer.append(data)
                        }
                        if box.parsedResponse == nil {
                            if let range = box.buffer.range(of: headerTerminator) {
                                let headerData = box.buffer.subdata(in: box.buffer.startIndex..<range.lowerBound)
                                let remainder = box.buffer.subdata(in: range.upperBound..<box.buffer.endIndex)
                                box.buffer = remainder
                                guard let (http, contentLength) = parseResponseHead(headerData, url: url) else {
                                    finish(.failure(DirectSyncClientError.unreachable("Malformed HTTP response from Mac.")))
                                    return
                                }
                                box.parsedResponse = http
                                box.expectedContentLength = contentLength
                            } else if box.buffer.count > maxHeaderBytes {
                                finish(.failure(DirectSyncClientError.unreachable("HTTP response headers too large.")))
                                return
                            }
                        }
                        if let http = box.parsedResponse {
                            if box.buffer.count > maxBodyBytes {
                                finish(.failure(DirectSyncClientError.unreachable("HTTP response body too large.")))
                                return
                            }
                            if let expected = box.expectedContentLength, box.buffer.count >= expected {
                                let body = box.buffer.prefix(expected)
                                finish(.success((Data(body), http)))
                                return
                            }
                            if isComplete {
                                finish(.success((box.buffer, http)))
                                return
                            }
                        }
                        if let error {
                            finish(.failure(DirectSyncClientError.unreachable(error.localizedDescription)))
                            return
                        }
                        if isComplete {
                            finish(.failure(DirectSyncClientError.unreachable("Connection closed before response.")))
                            return
                        }
                        receiveNext()
                    }
                }

                queue.async {
                    if Task.isCancelled {
                        finish(.failure(CancellationError()))
                        return
                    }
                    box.registerCancel {
                        finish(.failure(CancellationError()))
                    }
                    box.armTimeout(seconds: timeoutSeconds) {
                        finish(.failure(DirectSyncClientError.unreachable("Timed out reaching Mac over Tailscale.")))
                    }
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            connection.send(content: wireRequest, completion: .contentProcessed { error in
                                if let error {
                                    finish(.failure(DirectSyncClientError.unreachable(error.localizedDescription)))
                                    return
                                }
                                receiveNext()
                            })
                        case .failed(let error):
                            finish(.failure(DirectSyncClientError.unreachable(error.localizedDescription)))
                        case .cancelled:
                            finish(.failure(CancellationError()))
                        default:
                            break
                        }
                    }
                    connection.start(queue: queue)
                }
            }
        } onCancel: {
            box.cancelFromTask()
        }
    }

    static func streamSSE(
        request: URLRequest,
        idleTimeoutSeconds: Double,
        onEvent: @escaping @Sendable (DirectSyncSSEParser.RawEvent) -> Void
    ) async throws {
        let (host, port, url, wireRequest) = try serialize(request: request, keepAlive: true)
        let queue = DispatchQueue(label: "com.kylezantos.headroom.directsync.nw.sse")
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        let box = ConnectionBox(connection: connection, queue: queue)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                @Sendable func finish(_ result: Result<Void, Error>) {
                    guard box.claimFinish() else { return }
                    continuation.resume(with: result)
                }

                @Sendable func feedSSE(_ bytes: Data) {
                    guard !bytes.isEmpty else { return }
                    for rawEvent in box.sseParser.feed(data: bytes) {
                        onEvent(rawEvent)
                    }
                }

                @Sendable func receiveNext() {
                    box.armTimeout(seconds: idleTimeoutSeconds) {
                        finish(.failure(DirectSyncClientError.unreachable("Tailscale event stream timed out.")))
                    }
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, isComplete, error in
                        if let data, !data.isEmpty {
                            if box.parsedResponse == nil {
                                box.buffer.append(data)
                                if let range = box.buffer.range(of: headerTerminator) {
                                    let headerData = box.buffer.subdata(in: box.buffer.startIndex..<range.lowerBound)
                                    let remainder = box.buffer.subdata(in: range.upperBound..<box.buffer.endIndex)
                                    box.buffer.removeAll(keepingCapacity: false)
                                    guard let (http, _) = parseResponseHead(headerData, url: url) else {
                                        finish(.failure(DirectSyncClientError.unreachable("Malformed SSE response from Mac.")))
                                        return
                                    }
                                    if http.statusCode == 401 {
                                        if http.value(forHTTPHeaderField: "X-Headroom-Direct-Sync") == "1" {
                                            finish(.failure(DirectSyncClientError.unauthorized))
                                        } else {
                                            finish(.failure(DirectSyncClientError.unreachable("Unexpected 401 from non-Headroom host.")))
                                        }
                                        return
                                    }
                                    if http.statusCode == 403 {
                                        finish(.failure(DirectSyncClientError.funnelForbidden))
                                        return
                                    }
                                    guard (200..<300).contains(http.statusCode) else {
                                        finish(.failure(DirectSyncClientError.httpError(statusCode: http.statusCode, code: nil)))
                                        return
                                    }
                                    box.parsedResponse = http
                                    feedSSE(remainder)
                                } else if box.buffer.count > maxHeaderBytes {
                                    finish(.failure(DirectSyncClientError.unreachable("SSE response headers too large.")))
                                    return
                                }
                            } else {
                                feedSSE(data)
                            }
                        }
                        if let error {
                            finish(.failure(DirectSyncClientError.unreachable(error.localizedDescription)))
                            return
                        }
                        if isComplete {
                            if box.parsedResponse == nil {
                                finish(.failure(DirectSyncClientError.unreachable("Event stream closed before headers.")))
                            } else {
                                finish(.success(()))
                            }
                            return
                        }
                        receiveNext()
                    }
                }

                queue.async {
                    if Task.isCancelled {
                        finish(.failure(CancellationError()))
                        return
                    }
                    box.registerCancel {
                        finish(.failure(CancellationError()))
                    }
                    box.armTimeout(seconds: 10) {
                        finish(.failure(DirectSyncClientError.unreachable("Timed out opening Tailscale event stream.")))
                    }
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            connection.send(content: wireRequest, completion: .contentProcessed { error in
                                if let error {
                                    finish(.failure(DirectSyncClientError.unreachable(error.localizedDescription)))
                                    return
                                }
                                receiveNext()
                            })
                        case .failed(let error):
                            finish(.failure(DirectSyncClientError.unreachable(error.localizedDescription)))
                        case .cancelled:
                            finish(.failure(CancellationError()))
                        default:
                            break
                        }
                    }
                    connection.start(queue: queue)
                }
            }
        } onCancel: {
            box.cancelFromTask()
        }
    }

    private static func serialize(
        request: URLRequest,
        keepAlive: Bool
    ) throws -> (host: String, port: NWEndpoint.Port, url: URL, wire: Data) {
        guard let url = request.url, let rawHost = url.host else {
            throw DirectSyncClientError.invalidURL
        }
        let portNumber = UInt16(url.port ?? 80)
        guard let port = NWEndpoint.Port(rawValue: portNumber) else {
            throw DirectSyncClientError.invalidURL
        }
        let cleanHost = TailscaleHostClassification.normalizedIPAddress(rawHost)
        let hostHeaderHost = cleanHost.contains(":") ? "[\(cleanHost)]" : cleanHost
        let hostHeader = portNumber == 80 ? hostHeaderHost : "\(hostHeaderHost):\(portNumber)"
        let method = request.httpMethod ?? "GET"
        var path = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty {
            path += "?\(query)"
        }
        var lines: [String] = [
            "\(method) \(path) HTTP/1.1",
            "Host: \(hostHeader)",
            "Connection: \(keepAlive ? "keep-alive" : "close")",
        ]
        let body = request.httpBody ?? Data()
        if let headers = request.allHTTPHeaderFields {
            for (name, value) in headers {
                let lower = name.lowercased()
                if lower == "host" || lower == "connection" || lower == "content-length" { continue }
                let safeName = name.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
                let safeValue = value.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
                lines.append("\(safeName): \(safeValue)")
            }
        }
        if !body.isEmpty || method == "POST" {
            lines.append("Content-Length: \(body.count)")
        }
        var wire = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        wire.append(body)
        return (cleanHost, port, url, wire)
    }

    private static func parseResponseHead(_ headerData: Data, url: URL) -> (HTTPURLResponse, Int?)? {
        guard let text = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { return nil }
        let parts = statusLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), let statusCode = Int(parts[1]) else {
            return nil
        }
        var headers: [String: String] = [:]
        var contentLength: Int?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let val = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers[key] = val
            if key.lowercased() == "content-length", let len = Int(val), len >= 0 {
                contentLength = len
            }
        }
        guard let http = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else { return nil }
        return (http, contentLength)
    }
}

/// Routes whose `sourceID` matched, per network path generation.
private final class VerifiedRouteCache: @unchecked Sendable { // guarded by `lock`
    private let lock = NSLock()
    private var verified: [String: Int] = [:]

    func contains(_ baseURL: String, generation: Int) -> Bool {
        lock.withLock { verified[baseURL] == generation }
    }

    func insert(_ baseURL: String, generation: Int) {
        lock.withLock { verified[baseURL] = generation }
    }

    func remove(_ baseURL: String) {
        lock.withLock { _ = verified.removeValue(forKey: baseURL) }
    }

    func removeAll() {
        lock.withLock { verified.removeAll() }
    }
}
