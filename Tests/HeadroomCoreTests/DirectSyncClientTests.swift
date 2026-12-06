#if os(macOS)
import Foundation
import Testing
@testable import HeadroomCore

@Suite("Direct Sync Client, Raw-Byte SSE Parser & Live Failover Tests")
struct DirectSyncClientTests {

    @Test("DirectSyncSSEParser preserves blank-line delimiters, comments, keepalives, and multi-line data")
    func sseParserHandlesRawFrames() {
        var parser = DirectSyncSSEParser()
        let wire = Data(
            ": keepalive\r\n\r\nid: 42\r\nevent: snapshot\r\ndata: {\"ok\":true}\r\n\r\nevent: check-now\ndata: line1\ndata: line2\n\n".utf8)
        let events = parser.feed(data: wire)
        #expect(events.count == 2)
        #expect(events[0].id == "42")
        #expect(events[0].event == "snapshot")
        #expect(events[0].data == #"{"ok":true}"#)
        #expect(events[1].id == nil)
        #expect(events[1].event == "check-now")
        #expect(events[1].data == "line1\nline2")
    }

    @Test("DirectSyncClient pairs, streams live SSE snapshot updates, runs check-now, fails over, and detects revocation")
    func endToEndClientServerRoundTrip() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let sourceID = UUID().uuidString.lowercased()
        let authStore = DirectSyncAuthStore()

        let server = DirectSyncServer(
            sourceID: sourceID,
            authStore: authStore,
            policy: DirectSyncServer.Policy(allowLAN: false, serverName: "Work MacBook", macAppVersion: "1.8.5 (52)"),
            onCheckNow: { req in
                let receipt = try? CompanionReceipt(
                    sourceID: sourceID, state: .accepted, requestIDs: [req.requestID],
                    startedAt: CompanionWireDate(date: now))
                return DirectSyncCheckNowResponse(accepted: true, receipt: receipt)
            })
        let port = try await server.start(port: 0)
        defer { server.stop() }

        let liveEndpoint = DirectSyncEndpoint(kind: .tailscaleIP, baseURL: "http://127.0.0.1:\(port)")
        let deadEndpoint = DirectSyncEndpoint(kind: .tailscaleHTTPS, baseURL: "http://127.0.0.1:1")
        server.updatePolicy(DirectSyncServer.Policy(
            allowLAN: false,
            advertisedEndpoints: [liveEndpoint],
            serverName: "Work MacBook",
            macAppVersion: "1.8.5 (52)"))

        let bundle1 = try makeBundle(sourceID: sourceID, generation: 1, percent: 80, now: now)
        server.publishSnapshot(bundle1)

        let client = DirectSyncClient()
        let grant = authStore.mintPairingGrant()

        // 1. Pair using formatted code
        let (paired, pairedEndpoint) = try await client.pair(
            hostInput: "127.0.0.1:\(port)",
            code: grant.formattedCode,
            deviceID: "iphone-e2e",
            deviceName: "Matt iPhone",
            deviceModel: "iPhone 17")
        #expect(paired.sourceID == sourceID)
        #expect(paired.serverName == "Work MacBook")
        #expect(pairedEndpoint.baseURL == "http://127.0.0.1:\(port)")
        let token = paired.accessToken

        // 2. Multi-endpoint failover: dead primary falls over cleanly to live secondary
        let (fetched, winner) = try await client.fetchSnapshot(
            endpoints: [deadEndpoint, liveEndpoint],
            bearerToken: token)
        #expect(winner.baseURL == liveEndpoint.baseURL)
        #expect(fetched.generation == 1)

        // 3. Live SSE stream receives initial snapshot AND pushed generation 2
        let stream = client.streamEvents(endpoint: liveEndpoint, bearerToken: token)
        let receivedGenerations = try await withThrowingTaskGroup(of: [Int64].self) { group in
            group.addTask {
                var gens: [Int64] = []
                for try await message in stream {
                    if case .snapshot(let snap) = message {
                        gens.append(snap.generation)
                        if gens.count >= 2 { break }
                    }
                }
                return gens
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(150))
                let bundle2 = try makeBundle(sourceID: sourceID, generation: 2, percent: 55, now: now.addingTimeInterval(60))
                server.publishSnapshot(bundle2)
                return []
            }
            var result: [Int64] = []
            for try await partial in group {
                if !partial.isEmpty { result = partial }
            }
            return result
        }
        #expect(receivedGenerations == [1, 2])

        // 4. Direct check-now triggers Mac handler
        let (checkResp, _) = try await client.triggerCheckNow(
            endpoints: [liveEndpoint],
            bearerToken: token,
            request: DirectSyncCheckNowRequest(
                requestID: UUID().uuidString.lowercased(),
                deviceID: "iphone-e2e",
                requestedAt: try #require(CompanionWireDate(date: now))))
        #expect(checkResp.accepted)
        #expect(checkResp.receipt?.state == .accepted)

        // 5. Server-side revocation causes 401 unauthorized on next request (never silently falls over)
        _ = authStore.revokeDevice(deviceID: "iphone-e2e")
        server.disconnectDevice(deviceID: "iphone-e2e")
        await #expect(throws: DirectSyncClientError.unauthorized) {
            _ = try await client.fetchHealth(endpoints: [liveEndpoint], bearerToken: token)
        }
    }

    private func makeBundle(sourceID: String, generation: Int64, percent: Double, now: Date) throws -> DirectSyncSnapshotBundle {
        let stamp = try #require(CompanionWireDate(date: now))
        let deadline = try #require(CompanionWireDate(date: now.addingTimeInterval(3600)))
        let window = try CompanionSlimWindow(
            kind: .fiveHour, percentRemaining: percent, resetKind: .scheduled, resetDeadline: deadline)
        let main = try CompanionAccountSummary(
            id: "main", title: "Personal", planName: "Max", freshness: .live, capturedAt: stamp, windows: [window])
        let capture = CompanionPublishCapture(
            generation: generation,
            generatedAt: stamp,
            status: .enabled,
            providers: [
                CompanionCapturedProvider(
                    providerID: "claude", mode: .subscription, mainAccount: main,
                    extraAccounts: [], apiSpend: nil, effectiveIntervalSeconds: 300)
            ],
            providerOrder: ["claude"],
            spendOrder: [],
            chosenIntervalSeconds: 300,
            v3: .disabled(generatedAt: now))
        return try CompanionPublishImage.losslessDirectBundle(
            capture: capture, sourceID: sourceID, serverName: "Work MacBook")
    }

    @Test("TailscaleNWHTTPClient targets only Tailscale WireGuard HTTP IPs and completes REST + SSE")
    func tailscaleNWHTTPClientRESTAndSSE() async throws {
        // Routing policy: only plain HTTP to verified Tailscale CGNAT / ULA IPs uses NWConnection.
        #expect(DirectSyncClient.shouldUseDirectTailscaleSocket(for: URL(string: "http://100.98.176.68:48712/api/v1/health")!))
        #expect(DirectSyncClient.shouldUseDirectTailscaleSocket(for: URL(string: "http://[fd7a:115c:a1e0::e801:b08d]:48712/api/v1/health")!))
        #expect(!DirectSyncClient.shouldUseDirectTailscaleSocket(for: URL(string: "https://mac.tail2b.ts.net/api/v1/health")!))
        #expect(!DirectSyncClient.shouldUseDirectTailscaleSocket(for: URL(string: "http://192.168.1.20:48712/api/v1/health")!))
        #expect(!DirectSyncClient.shouldUseDirectTailscaleSocket(for: URL(string: "http://127.0.0.1:48712/api/v1/health")!))
        #expect(!DirectSyncClient.shouldUseDirectTailscaleSocket(for: URL(string: "http://8.8.8.8:48712/api/v1/health")!))

        let sourceID = UUID().uuidString.lowercased()
        let auth = DirectSyncAuthStore(fileURL: nil)
        let server = DirectSyncServer(
            sourceID: sourceID,
            authStore: auth,
            policy: DirectSyncServer.Policy(
                serverName: "NW Test Mac",
                macAppVersion: "1.8.5"))
        let port = try await server.start(port: 0)
        defer { server.stop() }

        let base = "http://127.0.0.1:\(port)"
        let grant = auth.mintPairingGrant()

        // 1. Discovery via NWConnection
        var discoverReq = URLRequest(url: URL(string: "\(base)/.well-known/headroom/environment")!)
        discoverReq.httpMethod = "GET"
        let (discData, discHTTP) = try await TailscaleNWHTTPClient.send(request: discoverReq, timeoutSeconds: 5)
        #expect(discHTTP.statusCode == 200)
        #expect(discHTTP.value(forHTTPHeaderField: "X-Headroom-Direct-Sync") == "1")
        let descriptor = try JSONDecoder().decode(DirectSyncEnvironmentDescriptor.self, from: discData)
        #expect(descriptor.sourceID == sourceID)

        // 2. Pair exchange via NWConnection
        var pairReq = URLRequest(url: URL(string: "\(base)/api/v1/pair/exchange")!)
        pairReq.httpMethod = "POST"
        pairReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        pairReq.httpBody = try JSONEncoder().encode(DirectSyncPairExchangeRequest(
            code: grant.code,
            deviceID: "nw-iphone",
            deviceName: "Matt's iPhone",
            deviceModel: "iPhone"))
        let (pairData, pairHTTP) = try await TailscaleNWHTTPClient.send(request: pairReq, timeoutSeconds: 5)
        #expect(pairHTTP.statusCode == 200)
        let pairResp = try JSONDecoder().decode(DirectSyncPairExchangeResponse.self, from: pairData)

        // 3. Live SSE over NWConnection
        let bundle = try makeBundle(sourceID: sourceID, generation: 11, percent: 88, now: Date())
        server.publishSnapshot(bundle)

        var sseReq = URLRequest(url: URL(string: "\(base)/api/v1/events")!)
        sseReq.httpMethod = "GET"
        sseReq.setValue("Bearer \(pairResp.accessToken)", forHTTPHeaderField: "Authorization")
        sseReq.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        let immutableSSEReq = sseReq
        let received = AsyncStream<DirectSyncSSEParser.RawEvent> { continuation in
            let task = Task {
                _ = try? await TailscaleNWHTTPClient.streamSSE(
                    request: immutableSSEReq,
                    idleTimeoutSeconds: 10,
                    onEvent: { event in
                        continuation.yield(event)
                    })
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        var iterator = received.makeAsyncIterator()
        let firstEvent = await iterator.next()
        #expect(firstEvent?.event == "snapshot")
        let decoded = try JSONDecoder().decode(
            DirectSyncSnapshotBundle.self,
            from: Data((firstEvent?.data ?? "").utf8))
        #expect(decoded.generation == 11)
    }
}
#endif
