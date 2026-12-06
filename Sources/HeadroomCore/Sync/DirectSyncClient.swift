import Foundation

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
    case httpError(statusCode: Int, message: String)
    case localNetworkDenied
    case unreachable(String)

    public var userMessage: String {
        switch self {
        case .invalidURL:
            "Enter a valid Tailscale or local address for your Mac."
        case .incompatibleProtocol:
            "Update Headroom on your Mac and iPhone so both speak the same protocol."
        case .unauthorized:
            "This iPhone is no longer paired with your Mac. Pair again to resume syncing."
        case .pairingClosed:
            "Open Pair iPhone in Headroom on your Mac to mint a pairing code."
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
        case .httpError(_, let message):
            message.isEmpty ? "Your Mac returned an unexpected response." : message
        case .localNetworkDenied:
            "Local Network access is off for Headroom. Allow it in iOS Settings or use Tailscale."
        case .unreachable:
            "Couldn’t reach your Mac. Check that Headroom is open and Tailscale is running."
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

    public init(
        requestConfiguration: URLSessionConfiguration? = nil,
        streamConfiguration: URLSessionConfiguration? = nil
    ) {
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
            throw DirectSyncClientError.httpError(statusCode: http.statusCode, message: "Unreadable Mac descriptor.")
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
            throw DirectSyncClientError.httpError(statusCode: http.statusCode, message: "Unreadable pairing response.")
        }
        let endpoint = DirectSyncEndpoint(
            kind: DirectSyncPairingURL.inferredRouteKind(for: normalizedBase),
            baseURL: normalizedBase)
        return (decoded, endpoint)
    }

    // MARK: - Authenticated Multi-Endpoint Requests (Failover)

    public func fetchHealth(
        endpoints: [DirectSyncEndpoint],
        bearerToken: String
    ) async throws -> (response: DirectSyncHealthResponse, endpoint: DirectSyncEndpoint) {
        try await withFailover(endpoints: endpoints) { endpoint in
            let url = try self.endpointURL(baseURL: endpoint.baseURL, path: "/api/v1/health")
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            let (data, http) = try await self.perform(request)
            try self.validateStatus(http, data: data)
            guard let decoded = try? JSONDecoder().decode(DirectSyncHealthResponse.self, from: data) else {
                throw DirectSyncClientError.httpError(statusCode: http.statusCode, message: "Unreadable health response.")
            }
            return decoded
        }
    }

    public func fetchSnapshot(
        endpoints: [DirectSyncEndpoint],
        bearerToken: String
    ) async throws -> (bundle: DirectSyncSnapshotBundle, endpoint: DirectSyncEndpoint) {
        try await withFailover(endpoints: endpoints) { endpoint in
            let url = try self.endpointURL(baseURL: endpoint.baseURL, path: "/api/v1/snapshot")
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            let (data, http) = try await self.perform(request)
            try self.validateStatus(http, data: data)
            guard let decoded = try? JSONDecoder().decode(DirectSyncSnapshotBundle.self, from: data) else {
                throw DirectSyncClientError.httpError(statusCode: http.statusCode, message: "Unreadable snapshot payload.")
            }
            return decoded
        }
    }

    public func triggerCheckNow(
        endpoints: [DirectSyncEndpoint],
        bearerToken: String,
        request payload: DirectSyncCheckNowRequest
    ) async throws -> (response: DirectSyncCheckNowResponse, endpoint: DirectSyncEndpoint) {
        try await withFailover(endpoints: endpoints) { endpoint in
            let url = try self.endpointURL(baseURL: endpoint.baseURL, path: "/api/v1/check-now")
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(payload)
            let (data, http) = try await self.perform(request)
            try self.validateStatus(http, data: data)
            guard let decoded = try? JSONDecoder().decode(DirectSyncCheckNowResponse.self, from: data) else {
                throw DirectSyncClientError.httpError(statusCode: http.statusCode, message: "Unreadable check-now response.")
            }
            return decoded
        }
    }

    public func disconnect(endpoints: [DirectSyncEndpoint], bearerToken: String) async {
        _ = try? await withFailover(endpoints: endpoints) { endpoint in
            let url = try self.endpointURL(baseURL: endpoint.baseURL, path: "/api/v1/disconnect")
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            let (data, http) = try await self.perform(request)
            try self.validateStatus(http, data: data)
            return true
        }
    }

    // MARK: - Live SSE Stream (Raw-Byte Framing — P1-8)

    public func streamEvents(
        endpoint: DirectSyncEndpoint,
        bearerToken: String
    ) -> AsyncThrowingStream<DirectSyncSSEMessage, Error> {
        AsyncThrowingStream { continuation in
            let task = Task { [streamSession] in
                do {
                    let url = try self.endpointURL(baseURL: endpoint.baseURL, path: "/api/v1/events")
                    var request = URLRequest(url: url)
                    request.httpMethod = "GET"
                    request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
                    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")

                    let (bytes, response) = try await streamSession.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw DirectSyncClientError.unreachable("Invalid stream response.")
                    }
                    if http.statusCode == 401 {
                        if http.value(forHTTPHeaderField: "X-Headroom-Direct-Sync") == "1" {
                            throw DirectSyncClientError.unauthorized
                        }
                        throw DirectSyncClientError.unreachable("Unexpected 401 from non-Headroom host.")
                    }
                    if http.statusCode == 403 { throw DirectSyncClientError.funnelForbidden }
                    guard (200..<300).contains(http.statusCode) else {
                        throw DirectSyncClientError.httpError(statusCode: http.statusCode, message: "")
                    }

                    var parser = DirectSyncSSEParser()
                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        guard let rawEvent = parser.feed(byte: byte) else { continue }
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
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch let error as DirectSyncClientError {
                    continuation.finish(throwing: error)
                } catch {
                    continuation.finish(throwing: Self.mapNetworkError(error, endpoint: endpoint))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Internals

    private func withFailover<T: Sendable>(
        endpoints: [DirectSyncEndpoint],
        operation: @Sendable (DirectSyncEndpoint) async throws -> T
    ) async throws -> (T, DirectSyncEndpoint) {
        guard !endpoints.isEmpty else {
            throw DirectSyncClientError.unreachable("No Mac addresses are configured.")
        }
        var lastError: Error = DirectSyncClientError.unreachable("No Mac route answered.")
        for endpoint in endpoints {
            do {
                let value = try await operation(endpoint)
                return (value, endpoint)
            } catch let error as DirectSyncClientError {
                // Terminal auth/protocol errors must NOT keep probing fallback routes.
                switch error {
                case .unauthorized, .incompatibleProtocol, .funnelForbidden, .snapshotUnavailable,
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
            throw DirectSyncClientError.httpError(
                statusCode: http.statusCode,
                message: errorBody?.message ?? "")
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
