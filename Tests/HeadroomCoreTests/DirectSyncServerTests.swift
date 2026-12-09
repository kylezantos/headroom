#if os(macOS)
import Foundation
import Network
import Testing
@testable import HeadroomCore

@Suite("Direct Sync Mac Server, Tailscale CLI, Endpoint Resolver & Auth Store")
struct DirectSyncServerTests {

    // MARK: - Start Failure

    @Test("A start failure maps to a typed reason, never the system error text")
    func startFailureIsTyped() {
        typealias Failure = DirectSyncCoordinator.ServerFailure
        #expect(Failure(error: NWError.posix(.EADDRINUSE)) == .portInUse)
        #expect(Failure(error: POSIXError(.EADDRINUSE)) == .portInUse)
        #expect(Failure(error: NWError.posix(.EACCES)) == .couldNotStart)
        #expect(Failure(error: CancellationError()) == .couldNotStart)
    }

    // MARK: - TailscaleCLI Parsing & Redaction

    @Test("TailscaleCLI parses status JSON, serve JSON, Funnel detection, and redacts stderr")
    func tailscaleCLIParsing() throws {
        let statusJSON = Data("""
        {
          "BackendState": "Running",
          "Self": {
            "DNSName": "Matt-MacBook.tail1234.ts.net.",
            "TailscaleIPs": ["100.72.14.9", "fd7a:115c:a1e0::ab12"]
          }
        }
        """.utf8)
        let status = try #require(TailscaleCLI.parseStatusJSON(statusJSON))
        #expect(status.running)
        #expect(status.dnsName == "matt-macbook.tail1234.ts.net")
        #expect(status.tailnetIPv4Addresses == ["100.72.14.9"])
        #expect(status.tailnetIPv6Addresses == ["fd7a:115c:a1e0::ab12"])
        #expect(status.httpsBaseURL() == "https://matt-macbook.tail1234.ts.net")
        #expect(status.httpsBaseURL(servePort: 8443) == "https://matt-macbook.tail1234.ts.net:8443")

        // Stopped Tailscale must report empty IPs and nil DNS
        let stoppedJSON = Data("""
        {
          "BackendState": "Stopped",
          "Self": {
            "DNSName": "old.tail1234.ts.net.",
            "TailscaleIPs": ["100.72.14.9"]
          }
        }
        """.utf8)
        let stopped = try #require(TailscaleCLI.parseStatusJSON(stoppedJSON))
        #expect(!stopped.running)
        #expect(stopped.tailnetIPv4Addresses.isEmpty)
        #expect(stopped.httpsBaseURL() == nil)

        // Serve status: detects Funnel and conflicting third-party handler (P1-4, P1-5)
        let funnelServeJSON = Data("""
        {
          "AllowFunnel": { "matt-macbook.tail1234.ts.net:443": true },
          "Web": {
            "matt-macbook.tail1234.ts.net:443": {
              "Handlers": { "/": { "Proxy": "http://127.0.0.1:9999" } }
            }
          }
        }
        """.utf8)
        let serveStatus = TailscaleCLI.parseServeStatusJSON(funnelServeJSON, httpsPort: 443)
        #expect(serveStatus.hasFunnelEnabled)
        #expect(serveStatus.conflictsWithLocalPort(48712))
        #expect(!serveStatus.conflictsWithLocalPort(9999))

        // Stderr classification maps known failures and never leaks raw stderr or auth keys
        #expect(TailscaleCLI.classifyStderr("Tailscale doesn't appear to be running") == .notRunning)
        #expect(TailscaleCLI.classifyStderr("Error: not logged in with tskey-auth-SECRET123") == .notLoggedIn)
        #expect(TailscaleCLI.classifyStderr("Access denied: permission denied") == .permissionDenied)
        #expect(TailscaleCLI.classifyStderr("handler does not exist") == .noExistingHandler)
        #expect(TailscaleCLI.classifyStderr("arbitrary tskey-secret error") == .unknown)
    }

    // MARK: - DirectSyncEndpointResolver

    @Test("Endpoint resolver orders Tailscale HTTPS > Tailscale IP > opt-in LAN and rejects unverified CGNAT")
    func endpointResolverOrderingAndSafety() {
        let interfaces = [
            // Unverified CGNAT on en0 (carrier NAT, not Tailscale!) must NOT become Tailscale
            NetworkInterfaceSnapshot(name: "en0", ipv4Addresses: ["192.168.1.50", "100.88.1.2"], ipv6Addresses: []),
            // Verified macOS Tailscale utun interface (carries fd7a:115c:a1e0::)
            NetworkInterfaceSnapshot(name: "utun4", ipv4Addresses: ["100.72.14.9"], ipv6Addresses: ["fd7a:115c:a1e0::1"]),
            // Virtual bridge must be excluded from LAN
            NetworkInterfaceSnapshot(name: "bridge100", ipv4Addresses: ["192.168.64.1"], ipv6Addresses: []),
        ]
        let tsStatus = TailscaleStatus(
            running: true, backendState: "Running",
            dnsName: "mac.tail99.ts.net",
            tailnetIPv4Addresses: ["100.72.14.9"],
            tailnetIPv6Addresses: ["fd7a:115c:a1e0::1"])

        // Default: allowLAN == false
        let noLAN = DirectSyncEndpointResolver.resolve(
            interfaces: interfaces, tailscaleStatus: tsStatus,
            serveEnabled: true, serveStatus: TailscaleServePortStatus(hasFunnelEnabled: false, existingProxyTarget: nil),
            localPort: 48712, allowLAN: false)
        #expect(noLAN.endpoints.map(\.kind) == [.tailscaleHTTPS, .tailscaleIP])
        #expect(noLAN.endpoints[0].baseURL == "https://mac.tail99.ts.net")
        #expect(noLAN.endpoints[1].baseURL == "http://100.72.14.9:48712")
        #expect(noLAN.tailscaleInterfaceNames == ["utun4"])
        #expect(!noLAN.hasLANRoute)

        // Opt-in LAN adds en0 RFC1918 last, still excluding bridge100 and unverified 100.88.1.2
        let withLAN = DirectSyncEndpointResolver.resolve(
            interfaces: interfaces, tailscaleStatus: tsStatus,
            serveEnabled: true, serveStatus: nil,
            localPort: 48712, allowLAN: true)
        #expect(withLAN.endpoints.map(\.baseURL) == [
            "https://mac.tail99.ts.net",
            "http://100.72.14.9:48712",
            "http://192.168.1.50:48712",
        ])

        // Funnel enabled suppresses Serve HTTPS advertisement
        let funnelBlocked = DirectSyncEndpointResolver.resolve(
            interfaces: interfaces, tailscaleStatus: tsStatus,
            serveEnabled: true, serveStatus: TailscaleServePortStatus(hasFunnelEnabled: true, existingProxyTarget: nil),
            localPort: 48712, allowLAN: false)
        #expect(funnelBlocked.endpoints.map(\.kind) == [.tailscaleIP])
    }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func get() -> T { lock.withLock { value } }
        func set(_ newValue: T) { lock.withLock { value = newValue } }
    }

    // MARK: - DirectSyncAuthStore

    @Test("Auth store enforces active grant, single-use, lockout, 0600 persistence, and revocation")
    func authStoreLifecycleAndSecurity() throws {
        let clock = Box(Date(timeIntervalSince1970: 1_800_000_000))
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("auth-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("sessions.json")

        let store = DirectSyncAuthStore(fileURL: fileURL, now: { clock.get() })

        // No active grant -> rejected
        let closed = store.exchange(code: "ABCD-EFGH-JKLM", peerKey: "100.72.14.2", deviceID: "d1", deviceName: "iPhone", deviceModel: "iPhone")
        #expect(closed == .noActiveGrant)

        // Mint grant & verify 12-char no-ambiguity code
        let grant = store.mintPairingGrant(ttl: 300)
        #expect(grant.code.count == 12)
        #expect(grant.formattedCode.count == 14)

        // Wrong code rejected; 5 failures against this grant trigger lockout. The no-grant
        // attempt above does not count: failures belong to the grant they guessed at.
        for _ in 0..<5 {
            let bad = store.exchange(code: "ZZZZ-ZZZZ-ZZZZ", peerKey: "100.72.14.2", deviceID: "d1", deviceName: "iPhone", deviceModel: "iPhone")
            #expect(bad == .invalidCode)
        }
        if case .rateLimited(let retry) = store.exchange(code: grant.code, peerKey: "100.72.14.2", deviceID: "d1", deviceName: "iPhone", deviceModel: "iPhone") {
            #expect(retry == 60)
        } else {
            Issue.record("Expected rateLimited after 5 failures")
        }

        // Advance past lockout -> exchange succeeds once, replay fails
        clock.set(clock.get().addingTimeInterval(61))
        let exchange = store.exchange(code: grant.formattedCode, peerKey: "100.72.14.2", deviceID: "d1", deviceName: "Matt's iPhone", deviceModel: "iPhone 17")
        guard case .success(let token, let device) = exchange else {
            Issue.record("Expected success, got \(exchange)")
            return
        }
        #expect(token.hasPrefix("hr_"))
        #expect(device.deviceID == "d1")
        #expect(store.currentGrant == nil)

        // Replay of same code fails because grant was consumed
        #expect(store.exchange(code: grant.code, peerKey: "100.72.14.2", deviceID: "d2", deviceName: "Other", deviceModel: "iPhone") == .noActiveGrant)

        // File permissions must be 0600 and must NOT contain plaintext bearer token
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)
        let diskText = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(!diskText.contains(token))

        // Reload from disk authenticates bearer token cleanly
        let reloaded = DirectSyncAuthStore(fileURL: fileURL, now: { clock.get() })
        #expect(reloaded.authenticate(bearerToken: token)?.deviceID == "d1")
        #expect(reloaded.authenticate(bearerToken: "hr_wrong") == nil)

        // Revocation invalidates token immediately
        #expect(reloaded.revokeDevice(deviceID: "d1"))
        #expect(reloaded.authenticate(bearerToken: token) == nil)
    }

    // MARK: - Live Loopback DirectSyncServer Integration

    @Test("Live DirectSyncServer serves discovery, Funnel block, pairing, snapshot, SSE push, check-now, and disconnect")
    func liveServerIntegration() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let sourceID = UUID().uuidString.lowercased()
        let authStore = DirectSyncAuthStore()
        let checkNowCalled = Box(false)

        let server = DirectSyncServer(
            sourceID: sourceID,
            authStore: authStore,
            policy: DirectSyncServer.Policy(allowLAN: false, serverName: "Studio Mac", macAppVersion: "1.8.5 (52)"),
            onCheckNow: { req in
                checkNowCalled.set(true)
                let receipt = try? CompanionReceipt(
                    sourceID: sourceID, state: .accepted, requestIDs: [req.requestID],
                    startedAt: CompanionWireDate(date: now))
                return DirectSyncCheckNowResponse(accepted: true, receipt: receipt)
            })

        let port = try await server.start(port: 0)
        defer { server.stop() }
        let base = URL(string: "http://127.0.0.1:\(port)")!
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // 1. /.well-known/headroom/environment returns random sourceID only (no hostname — P1-11)
        let (envData, envResp) = try await session.data(from: base.appendingPathComponent(".well-known/headroom/environment"))
        #expect((envResp as? HTTPURLResponse)?.statusCode == 200)
        let envText = String(data: envData, encoding: .utf8) ?? ""
        #expect(!envText.contains("Studio Mac"))
        let descriptor = try JSONDecoder().decode(DirectSyncEnvironmentDescriptor.self, from: envData)
        #expect(descriptor.sourceID == sourceID)
        #expect(descriptor.protocolVersion == DirectSyncProtocol.protocolVersion)

        // 2. Tailscale-Funnel-Request header is always rejected with 403 (P1-4)
        var funnelReq = URLRequest(url: base.appendingPathComponent(".well-known/headroom/environment"))
        funnelReq.setValue("1", forHTTPHeaderField: "Tailscale-Funnel-Request")
        let (_, funnelResp) = try await session.data(for: funnelReq)
        #expect((funnelResp as? HTTPURLResponse)?.statusCode == 403)

        // 3. Unauthenticated snapshot returns 401
        let (_, unauthResp) = try await session.data(from: base.appendingPathComponent("api/v1/snapshot"))
        #expect((unauthResp as? HTTPURLResponse)?.statusCode == 401)

        // 4. Pair exchange succeeds once and fails on replay
        let grant = authStore.mintPairingGrant()
        var pairReq = URLRequest(url: base.appendingPathComponent("api/v1/pair/exchange"))
        pairReq.httpMethod = "POST"
        pairReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        pairReq.httpBody = try JSONEncoder().encode(DirectSyncPairExchangeRequest(
            code: grant.formattedCode, deviceID: "iphone-1", deviceName: "Test iPhone", deviceModel: "iPhone"))
        let (pairData, pairResp) = try await session.data(for: pairReq)
        let pairHTTP = try #require(pairResp as? HTTPURLResponse)
        #expect(pairHTTP.statusCode == 200)
        #expect(pairHTTP.value(forHTTPHeaderField: "Cache-Control")?.contains("no-store") == true)
        let pairBody = try JSONDecoder().decode(DirectSyncPairExchangeResponse.self, from: pairData)
        #expect(pairBody.serverName == "Studio Mac")
        let token = pairBody.accessToken

        // Replay fails with 401
        let (_, replayResp) = try await session.data(for: pairReq)
        #expect((replayResp as? HTTPURLResponse)?.statusCode == 401)

        // 5. Publish lossless snapshot & fetch via GET /api/v1/snapshot
        let bundle = try makeBundle(sourceID: sourceID, generation: 10, now: now)
        server.publishSnapshot(bundle)
        try await Task.sleep(for: .milliseconds(50))

        var snapReq = URLRequest(url: base.appendingPathComponent("api/v1/snapshot"))
        snapReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (snapData, snapResp) = try await session.data(for: snapReq)
        #expect((snapResp as? HTTPURLResponse)?.statusCode == 200)
        let fetched = try JSONDecoder().decode(DirectSyncSnapshotBundle.self, from: snapData)
        #expect(fetched.generation == 10)
        #expect(fetched.providerPayloads["claude"] != nil)

        // 6. POST /api/v1/check-now triggers callback and returns receipt
        var checkReq = URLRequest(url: base.appendingPathComponent("api/v1/check-now"))
        checkReq.httpMethod = "POST"
        checkReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        checkReq.httpBody = try JSONEncoder().encode(DirectSyncCheckNowRequest(
            requestID: UUID().uuidString.lowercased(), deviceID: "iphone-1",
            requestedAt: try #require(CompanionWireDate(date: now))))
        let (checkData, checkResp) = try await session.data(for: checkReq)
        #expect((checkResp as? HTTPURLResponse)?.statusCode == 200)
        let checkBody = try JSONDecoder().decode(DirectSyncCheckNowResponse.self, from: checkData)
        #expect(checkBody.accepted)
        #expect(checkBody.receipt?.state == .accepted)
        #expect(checkNowCalled.get())

        // 7. POST /api/v1/disconnect revokes session so subsequent health returns 401
        var discReq = URLRequest(url: base.appendingPathComponent("api/v1/disconnect"))
        discReq.httpMethod = "POST"
        discReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (_, discResp) = try await session.data(for: discReq)
        #expect((discResp as? HTTPURLResponse)?.statusCode == 200)

        var healthReq = URLRequest(url: base.appendingPathComponent("api/v1/health"))
        healthReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (_, afterDiscResp) = try await session.data(for: healthReq)
        #expect((afterDiscResp as? HTTPURLResponse)?.statusCode == 401)
    }

    @Test("Every snapshot frame carries the route list in force when it is sent, not when it was published")
    func sseFramesCarryTheCurrentPolicysRoutes() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let sourceID = UUID().uuidString.lowercased()
        let authStore = DirectSyncAuthStore()
        // Started with no routes, as the coordinator does before its first network read.
        let server = DirectSyncServer(
            sourceID: sourceID, authStore: authStore, policy: DirectSyncServer.Policy(serverName: "Studio Mac"))
        let port = try await server.start(port: 0)
        defer { server.stop() }
        let grant = authStore.mintPairingGrant()
        guard case .success(let token, _) = authStore.exchange(
            code: grant.code, peerKey: "127.0.0.1", deviceID: "iphone-1", deviceName: "iPhone", deviceModel: "iPhone")
        else {
            Issue.record("Expected pairing to succeed")
            return
        }

        server.publishSnapshot(try makeBundle(sourceID: sourceID, generation: 1, now: now))
        let first = [DirectSyncEndpoint(kind: .tailscaleIP, baseURL: "http://100.72.14.9:48712")]
        server.updatePolicy(DirectSyncServer.Policy(advertisedEndpoints: first, serverName: "Studio Mac"))

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/events")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)

        var parser = DirectSyncSSEParser()
        var bundles: [DirectSyncSnapshotBundle] = []
        let second = [DirectSyncEndpoint(kind: .lanIP, baseURL: "http://192.168.1.5:48712")]
        for try await byte in bytes {
            guard let event = parser.feed(byte: byte), event.event == "snapshot" else { continue }
            bundles.append(try JSONDecoder().decode(DirectSyncSnapshotBundle.self, from: Data(event.data.utf8)))
            if bundles.count == 1 {
                server.updatePolicy(DirectSyncServer.Policy(advertisedEndpoints: second, serverName: "Studio Mac"))
                server.publishSnapshot(try makeBundle(sourceID: sourceID, generation: 2, now: now))
            } else {
                break
            }
        }
        #expect(bundles.map(\.generation) == [1, 2])
        #expect(bundles.first?.advertisedEndpoints == first)
        #expect(bundles.last?.advertisedEndpoints == second)
    }

    private func makeBundle(sourceID: String, generation: Int64, now: Date) throws -> DirectSyncSnapshotBundle {
        let stamp = try #require(CompanionWireDate(date: now))
        let deadline = try #require(CompanionWireDate(date: now.addingTimeInterval(3600)))
        let window = try CompanionSlimWindow(
            kind: .fiveHour, percentRemaining: 65, resetKind: .scheduled, resetDeadline: deadline)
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
            capture: capture, sourceID: sourceID, serverName: "Studio Mac")
    }
}
#endif
