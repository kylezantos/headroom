#if os(macOS)
import Foundation
import Network
import Testing
@testable import HeadroomCore

/// Findings 2 and 3: the bearer token reaches only a route that proves the paired Mac's
/// `sourceID`, and a 401 unpairs only when it provably came from that Mac. Every listener
/// binds port 0 on loopback.
@Suite("Direct Sync phone: route identity check and 401 handling")
struct DirectSyncPhoneIdentityTests {

    @Test("A Mac that answers with another sourceID never receives the token, and the client fails over")
    func strangerNeverSeesToken() async throws {
        let paired = try await PairedMac.start()
        defer { paired.server.stop() }
        let stranger = StubHost(environmentSourceIDs: ["another-mac"])
        let strangerPort = try await stranger.start()
        defer { stranger.stop() }

        let strangerRoute = DirectSyncEndpoint(kind: .lanIP, baseURL: "http://127.0.0.1:\(strangerPort)")
        let client = DirectSyncClient()
        let (bundle, winner) = try await client.fetchSnapshot(
            endpoints: [strangerRoute, paired.endpoint], bearerToken: paired.token, pairedSourceID: paired.sourceID)
        #expect(winner == paired.endpoint)
        #expect(bundle.sourceID == paired.sourceID)

        let stream = client.streamEvents(endpoint: strangerRoute, bearerToken: paired.token, pairedSourceID: paired.sourceID)
        await #expect(throws: DirectSyncClient.otherMacAnswered) {
            for try await _ in stream {}
        }

        #expect(stranger.paths.contains("/.well-known/headroom/environment"))
        #expect(!stranger.sawAuthorization)
    }

    @Test("A 401 from a host that fails the identity re-check is a route failure, not an unpair")
    func unverifiedUnauthorizedIsRouteFailure() async throws {
        let paired = try await PairedMac.start()
        defer { paired.server.stop() }
        // Claims the paired Mac's identity once (so the token goes out), answers 401, then shows
        // its real identity on the re-check.
        let impostor = StubHost(environmentSourceIDs: [paired.sourceID, "another-mac"])
        let port = try await impostor.start()
        defer { impostor.stop() }

        let impostorRoute = DirectSyncEndpoint(kind: .lanIP, baseURL: "http://127.0.0.1:\(port)")
        let client = DirectSyncClient()
        let (_, winner) = try await client.fetchHealth(
            endpoints: [impostorRoute, paired.endpoint], bearerToken: paired.token, pairedSourceID: paired.sourceID)
        #expect(winner == paired.endpoint)
        #expect(impostor.paths.filter { $0 == "/.well-known/headroom/environment" }.count == 2)

        // Alone, the same host yields a route failure.
        let lone = StubHost(environmentSourceIDs: [paired.sourceID, "another-mac"])
        let lonePort = try await lone.start()
        defer { lone.stop() }
        let loneRoute = DirectSyncEndpoint(kind: .lanIP, baseURL: "http://127.0.0.1:\(lonePort)")
        do {
            _ = try await client.fetchHealth(
                endpoints: [loneRoute], bearerToken: paired.token, pairedSourceID: paired.sourceID)
            Issue.record("Expected a route failure")
        } catch let error as DirectSyncClientError {
            #expect(error != .unauthorized)
        }
    }

    @Test("A 401 from a route that proves the paired sourceID again is unauthorized")
    func verifiedUnauthorizedUnpairs() async throws {
        let host = StubHost(environmentSourceIDs: ["mac-a"])
        let port = try await host.start()
        defer { host.stop() }
        let route = DirectSyncEndpoint(kind: .lanIP, baseURL: "http://127.0.0.1:\(port)")
        let client = DirectSyncClient()
        await #expect(throws: DirectSyncClientError.unauthorized) {
            _ = try await client.fetchHealth(endpoints: [route], bearerToken: "t", pairedSourceID: "mac-a")
        }
    }

    @Test("Routes the network cannot use are never contacted")
    func ineligibleRoutesAreSkipped() async throws {
        let host = StubHost(environmentSourceIDs: ["another-mac"])
        let port = try await host.start()
        defer { host.stop() }
        let lan = DirectSyncEndpoint(kind: .lanIP, baseURL: "http://127.0.0.1:\(port)")
        let tailscale = DirectSyncEndpoint(kind: .tailscaleIP, baseURL: "http://127.0.0.1:\(port)/ts")
        let cellular = DirectSyncClient(networkConditions: {
            DirectSyncNetworkConditions(generation: 1, hasConnectivity: true, hasLocalInterface: false)
        })
        await #expect(throws: DirectSyncClientError.self) {
            _ = try await cellular.fetchSnapshot(endpoints: [lan], bearerToken: "t", pairedSourceID: "mac-a")
        }
        let stream = cellular.streamEvents(endpoint: lan, bearerToken: "t", pairedSourceID: "mac-a")
        await #expect(throws: DirectSyncClientError.self) {
            for try await _ in stream {}
        }
        let offline = DirectSyncClient(networkConditions: {
            DirectSyncNetworkConditions(generation: 1, hasConnectivity: false, hasLocalInterface: false)
        })
        await #expect(throws: DirectSyncClientError.self) {
            _ = try await offline.fetchSnapshot(endpoints: [tailscale, lan], bearerToken: "t", pairedSourceID: "mac-a")
        }
        #expect(host.paths.isEmpty)
    }

    @Test("A positive identity check is reused within one network path and repeated after a change")
    func identityCheckCachedPerGeneration() async throws {
        let paired = try await PairedMac.start()
        defer { paired.server.stop() }
        let generation = GenerationBox()
        let client = DirectSyncClient(networkConditions: {
            DirectSyncNetworkConditions(generation: generation.value, hasConnectivity: true, hasLocalInterface: true)
        })
        // Through a counting proxy, the paired Mac's environment requests can be counted.
        let proxy = StubHost(environmentSourceIDs: [paired.sourceID], forwardTo: paired.port)
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }
        let route = DirectSyncEndpoint(kind: .lanIP, baseURL: "http://127.0.0.1:\(proxyPort)")

        for _ in 0..<3 {
            _ = try await client.fetchSnapshot(endpoints: [route], bearerToken: paired.token, pairedSourceID: paired.sourceID)
        }
        #expect(proxy.paths.filter { $0 == "/.well-known/headroom/environment" }.count == 1)

        generation.value = 2
        _ = try await client.fetchSnapshot(endpoints: [route], bearerToken: paired.token, pairedSourceID: paired.sourceID)
        #expect(proxy.paths.filter { $0 == "/.well-known/headroom/environment" }.count == 2)

        // Coming back from the background on the same path generation still re-checks.
        client.forgetVerifiedRoutes()
        _ = try await client.fetchSnapshot(endpoints: [route], bearerToken: paired.token, pairedSourceID: paired.sourceID)
        #expect(proxy.paths.filter { $0 == "/.well-known/headroom/environment" }.count == 3)
    }

    @Test("Error copy comes from a fixed set chosen by the error code, never the server's message")
    func serverMessageIsNeverShown() async throws {
        let host = StubHost(environmentSourceIDs: ["mac-a"], errorBody: DirectSyncErrorResponse(
            code: "too_many_streams", message: "Visit http://evil.example to fix your Mac"), errorStatus: "503 Busy")
        let port = try await host.start()
        defer { host.stop() }
        let route = DirectSyncEndpoint(kind: .lanIP, baseURL: "http://127.0.0.1:\(port)")
        do {
            _ = try await DirectSyncClient().fetchHealth(endpoints: [route], bearerToken: "t", pairedSourceID: "mac-a")
            Issue.record("Expected an error")
        } catch let error as DirectSyncClientError {
            #expect(error == .httpError(statusCode: 503, code: "too_many_streams"))
            #expect(!error.userMessage.contains("evil"))
            #expect(error.userMessage == DirectSyncClientError.httpError(statusCode: 503, code: "too_many_streams").userMessage)
        }
        #expect(DirectSyncClientError.httpError(statusCode: 500, code: "whatever").userMessage
            == DirectSyncClientError.httpError(statusCode: 500, code: nil).userMessage)
        for code in ["too_many_streams", "not_found", "bad_request", nil, "anything"] {
            let message = DirectSyncClientError.httpError(statusCode: 400, code: code).userMessage
            #expect(!message.contains("'"))
            #expect(!message.localizedCaseInsensitiveContains("connect"))
        }
    }
}

// MARK: - Fixtures

private final class GenerationBox: @unchecked Sendable { // guarded by `lock`
    private let lock = NSLock()
    private var stored = 1
    var value: Int {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private struct PairedMac {
    let server: DirectSyncServer
    let port: UInt16
    let sourceID: String
    let token: String
    var endpoint: DirectSyncEndpoint { DirectSyncEndpoint(kind: .lanIP, baseURL: "http://127.0.0.1:\(port)") }

    static func start() async throws -> PairedMac {
        let sourceID = UUID().uuidString.lowercased()
        let auth = DirectSyncAuthStore(fileURL: nil)
        let server = DirectSyncServer(sourceID: sourceID, authStore: auth, policy: .init(serverName: "Paired Mac"))
        let port = try await server.start(port: 0)
        server.publishSnapshot(try makeBundle(sourceID: sourceID))
        let grant = auth.mintPairingGrant()
        let (paired, _) = try await DirectSyncClient().pair(
            hostInput: "127.0.0.1:\(port)", code: grant.code,
            deviceID: "iphone-identity", deviceName: "iPhone", deviceModel: "iPhone")
        return PairedMac(server: server, port: port, sourceID: sourceID, token: paired.accessToken)
    }

    private static func makeBundle(sourceID: String) throws -> DirectSyncSnapshotBundle {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stamp = try #require(CompanionWireDate(date: now))
        let deadline = try #require(CompanionWireDate(date: now.addingTimeInterval(3600)))
        let window = try CompanionSlimWindow(
            kind: .fiveHour, percentRemaining: 60, resetKind: .scheduled, resetDeadline: deadline)
        let main = try CompanionAccountSummary(
            id: "main", title: "Personal", planName: "Max", freshness: .live, capturedAt: stamp, windows: [window])
        let capture = CompanionPublishCapture(
            generation: 1, generatedAt: stamp, status: .enabled,
            providers: [
                CompanionCapturedProvider(
                    providerID: "claude", mode: .subscription, mainAccount: main,
                    extraAccounts: [], apiSpend: nil, effectiveIntervalSeconds: 300)
            ],
            providerOrder: ["claude"], spendOrder: [], chosenIntervalSeconds: 300,
            v3: .disabled(generatedAt: now))
        return try CompanionPublishImage.losslessDirectBundle(
            capture: capture, sourceID: sourceID, serverName: "Paired Mac")
    }
}

/// A loopback HTTP host that answers the environment request with a scripted `sourceID`
/// sequence (the last repeats) and every other request with a Headroom-style 401, or forwards
/// other requests to `forwardTo`. Records each request's path and whether it carried a token.
private final class StubHost: @unchecked Sendable { // guarded by `lock`
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "DirectSyncPhoneIdentityTests.stub")
    private var listener: NWListener?
    private var environmentSourceIDs: [String]
    private let forwardTo: UInt16?
    private let errorBody: DirectSyncErrorResponse?
    private let errorStatus: String
    private var recordedPaths: [String] = []
    private var recordedAuthorization = false

    init(
        environmentSourceIDs: [String], forwardTo: UInt16? = nil,
        errorBody: DirectSyncErrorResponse? = nil, errorStatus: String = "401 Unauthorized"
    ) {
        self.environmentSourceIDs = environmentSourceIDs
        self.forwardTo = forwardTo
        self.errorBody = errorBody
        self.errorStatus = errorStatus
    }

    var paths: [String] { lock.withLock { recordedPaths } }
    var sawAuthorization: Bool { lock.withLock { recordedAuthorization } }

    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        lock.withLock { self.listener = listener }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        return try await withCheckedThrowingContinuation { continuation in
            let resumed = ResumeOnce()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.claim() { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let error):
                    if resumed.claim() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        lock.withLock { listener?.cancel() }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
                self.respond(to: head, on: connection)
                return
            }
            if error != nil || isComplete {
                connection.cancel()
                return
            }
            self.receive(on: connection, buffer: buffer)
        }
    }

    private func respond(to head: String, on connection: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.first?.split(separator: " ") ?? []
        let method = requestLine.first.map(String.init) ?? "GET"
        let path = requestLine.count > 1 ? String(requestLine[1]) : "/"
        let hasAuthorization = lines.dropFirst().contains { $0.lowercased().hasPrefix("authorization:") }
        let sourceID: String = lock.withLock {
            recordedPaths.append(path)
            if hasAuthorization { recordedAuthorization = true }
            let next = environmentSourceIDs.first ?? ""
            if path == "/.well-known/headroom/environment", environmentSourceIDs.count > 1 {
                environmentSourceIDs.removeFirst()
            }
            return next
        }

        if path == "/.well-known/headroom/environment" {
            let body = (try? JSONEncoder().encode(DirectSyncEnvironmentDescriptor(sourceID: sourceID))) ?? Data()
            send(status: "200 OK", headers: ["Content-Type: application/json"], body: body, on: connection)
        } else if let forwardTo {
            forward(method: method, path: path, lines: Array(lines.dropFirst()), to: forwardTo, on: connection)
        } else {
            let body = (try? JSONEncoder().encode(
                errorBody ?? DirectSyncErrorResponse(code: "unauthorized", message: "No."))) ?? Data()
            send(
                status: errorStatus,
                headers: ["Content-Type: application/json", "X-Headroom-Direct-Sync: 1"],
                body: body, on: connection)
        }
    }

    private func forward(method: String, path: String, lines: [String], to port: UInt16, on connection: NWConnection) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon])
            if ["host", "connection", "content-length"].contains(name.lowercased()) { continue }
            request.setValue(String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces), forHTTPHeaderField: name)
        }
        let task = URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 502
            self?.send(status: "\(status) Forwarded", headers: ["Content-Type: application/json"], body: data ?? Data(), on: connection)
        }
        task.resume()
    }

    private func send(status: String, headers: [String], body: Data, on connection: NWConnection) {
        var head = "HTTP/1.1 \(status)\r\n"
        for header in headers { head += header + "\r\n" }
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var wire = Data(head.utf8)
        wire.append(body)
        connection.send(content: wire, completion: .contentProcessed { _ in connection.cancel() })
    }
}

private final class ResumeOnce: @unchecked Sendable { // guarded by `lock`
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.withLock {
            if done { return false }
            done = true
            return true
        }
    }
}
#endif
