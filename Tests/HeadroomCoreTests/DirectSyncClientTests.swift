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
}
#endif
