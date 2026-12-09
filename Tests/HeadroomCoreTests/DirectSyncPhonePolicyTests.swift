import Foundation
import Testing
@testable import HeadroomCore

@Suite("Direct Sync phone policy: stream retry, route eligibility, Keychain restore, saved routes")
struct DirectSyncPhonePolicyTests {

    // MARK: - Stream retry (finding 1)

    @Test("A stream that keeps failing backs off 1, 2, 5, 10, 20, 30 s whatever the snapshot did")
    func streamFailuresBackOff() {
        var retry = DirectSyncStreamRetry()
        var delays: [TimeInterval] = []
        for _ in 0..<7 {
            // A snapshot fetch succeeding between cycles does not touch the retry state.
            delays.append(retry.streamEnded())
        }
        #expect(delays == [1, 2, 5, 10, 20, 30, 30])
        #expect(retry.showsOffline)
    }

    @Test("Only a delivered stream message resets the backoff")
    func streamMessageResets() {
        var retry = DirectSyncStreamRetry()
        _ = retry.streamEnded()
        _ = retry.streamEnded()
        #expect(!retry.showsOffline)
        _ = retry.streamEnded()
        #expect(retry.showsOffline)
        retry.streamDeliveredMessage()
        #expect(retry.consecutiveFailures == 0)
        #expect(retry.streamEnded() == 1)
    }

    @Test("The stream opens on the route the snapshot reached, not the first saved route")
    func streamUsesSnapshotRoute() {
        let candidates = [https, tsIP, lan]
        // The fetch failed over past HTTPS and Tailscale and landed on the LAN route.
        #expect(DirectSyncStreamRetry.streamRoute(
            afterSnapshotReached: lan, candidates: candidates, under: .unrestricted) == lan)
        // Nothing reached: no fallback to the first saved route.
        #expect(DirectSyncStreamRetry.streamRoute(
            afterSnapshotReached: nil, candidates: candidates, under: .unrestricted) == nil)
        // The path changed to cellular since the fetch: the LAN route is no longer opened.
        let cellular = DirectSyncNetworkConditions(generation: 2, hasConnectivity: true, hasLocalInterface: false)
        #expect(DirectSyncStreamRetry.streamRoute(
            afterSnapshotReached: lan, candidates: candidates, under: cellular) == nil)
        // A route that is no longer saved (another Mac's profile replaced it) is not opened.
        #expect(DirectSyncStreamRetry.streamRoute(
            afterSnapshotReached: lan, candidates: [https], under: .unrestricted) == nil)
    }

    // MARK: - Route eligibility (finding 2b)

    private let https = DirectSyncEndpoint(kind: .tailscaleHTTPS, baseURL: "https://mac.tail99.ts.net")
    private let tsIP = DirectSyncEndpoint(kind: .tailscaleIP, baseURL: "http://100.72.14.9:48712")
    private let tsIPv6 = DirectSyncEndpoint(kind: .tailscaleIP, baseURL: "http://[fd7a:115c:a1e0::ab12]:48712")
    private let lan = DirectSyncEndpoint(kind: .lanIP, baseURL: "http://192.168.1.20:48712")

    @Test("Network conditions read any interface as connectivity and Wi-Fi or Ethernet as local")
    func conditionsFromInterfaces() {
        let cellularOnly = DirectSyncNetworkConditions.from(
            interfaces: [(.cellular, "pdp_ip0")], generation: 3)
        #expect(cellularOnly.hasConnectivity)
        #expect(!cellularOnly.hasLocalInterface)
        #expect(cellularOnly.generation == 3)

        let homeWiFi = DirectSyncNetworkConditions.from(interfaces: [(.wifi, "en0")], generation: 1)
        #expect(homeWiFi.hasConnectivity)
        #expect(homeWiFi.hasLocalInterface)

        let wired = DirectSyncNetworkConditions.from(interfaces: [(.wiredEthernet, "en2")], generation: 1)
        #expect(wired.hasLocalInterface)

        // An unsatisfied path passes no interfaces.
        let none = DirectSyncNetworkConditions.from(interfaces: [], generation: 1)
        #expect(!none.hasConnectivity)
        #expect(!none.hasLocalInterface)
    }

    @Test("Tailscale routes need only connectivity, LAN routes need Wi-Fi or Ethernet, nothing qualifies offline")
    func eligibility() {
        // Cellular with no tunnel interface listed: Tailscale IP routes are still tried.
        let cellular = DirectSyncNetworkConditions(generation: 1, hasConnectivity: true, hasLocalInterface: false)
        #expect(DirectSyncRoutePolicy.isEligible(https, under: cellular))
        #expect(DirectSyncRoutePolicy.isEligible(tsIP, under: cellular))
        #expect(DirectSyncRoutePolicy.isEligible(tsIPv6, under: cellular))
        #expect(!DirectSyncRoutePolicy.isEligible(lan, under: cellular))

        let homeWiFi = DirectSyncNetworkConditions(generation: 1, hasConnectivity: true, hasLocalInterface: true)
        #expect(DirectSyncRoutePolicy.isEligible(tsIP, under: homeWiFi))
        #expect(DirectSyncRoutePolicy.isEligible(lan, under: homeWiFi))

        let offline = DirectSyncNetworkConditions(generation: 1, hasConnectivity: false, hasLocalInterface: false)
        for route in [https, tsIP, tsIPv6, lan] {
            #expect(!DirectSyncRoutePolicy.isEligible(route, under: offline))
        }

        // A 100.x host saved under the LAN kind is treated as Tailscale.
        let mislabeled = DirectSyncEndpoint(kind: .lanIP, baseURL: "http://100.72.14.9:48712")
        #expect(DirectSyncRoutePolicy.isEligible(mislabeled, under: cellular))
    }

    @Test("With every saved route unusable on this path there is nothing to try")
    func noUsableRoute() {
        let cellular = DirectSyncNetworkConditions(generation: 1, hasConnectivity: true, hasLocalInterface: false)
        #expect(!DirectSyncRoutePolicy.hasUsableRoute([lan], under: cellular))
        #expect(DirectSyncRoutePolicy.hasUsableRoute([lan, tsIP], under: cellular))
        let offline = DirectSyncNetworkConditions(generation: 1, hasConnectivity: false, hasLocalInterface: false)
        #expect(!DirectSyncRoutePolicy.hasUsableRoute([https, tsIP, lan], under: offline))
        #expect(!DirectSyncRoutePolicy.hasUsableRoute([], under: .unrestricted))
    }

    @Test("Only plain-HTTP routes need the identity check")
    func identityCheckScope() {
        #expect(!DirectSyncRoutePolicy.requiresIdentityCheck(https))
        #expect(DirectSyncRoutePolicy.requiresIdentityCheck(tsIP))
        #expect(DirectSyncRoutePolicy.requiresIdentityCheck(lan))
    }

    // MARK: - Keychain restore (finding 5)

    @Test("Only a token that is not found clears a pairing; an unavailable Keychain keeps it")
    func pairingRestoreDecision() {
        #expect(DirectSyncPairingRestore.decide(hasProfile: true, token: .found("t")) == .restore)
        #expect(DirectSyncPairingRestore.decide(hasProfile: true, token: .unavailable) == .waitForKeychain)
        #expect(DirectSyncPairingRestore.decide(hasProfile: true, token: .notFound) == .clearPairing)
        #expect(DirectSyncPairingRestore.decide(hasProfile: false, token: .found("t")) == .removeOrphanToken)
        #expect(DirectSyncPairingRestore.decide(hasProfile: false, token: .notFound) == .unpaired)
        #expect(DirectSyncPairingRestore.decide(hasProfile: false, token: .unavailable) == .unpaired)
        #expect(DirectSyncTokenLookup.found("t").token == "t")
        #expect(DirectSyncTokenLookup.unavailable.token == nil)
    }

    // MARK: - Saved routes (finding 4)

    private func profile(_ endpoints: [DirectSyncEndpoint], preferred: String? = nil) -> DirectSyncPairedProfile {
        DirectSyncPairedProfile(
            sourceID: "mac-a", deviceID: "iphone-1", serverName: "Mac",
            endpoints: endpoints, preferredEndpointURL: preferred)
    }

    private let newLAN = DirectSyncEndpoint(kind: .lanIP, baseURL: "http://192.168.1.44:48712")

    @Test("An empty or absent list changes nothing")
    func emptyListIsANoOp() {
        var saved = profile([https, tsIP, lan])
        saved.applyAdvertisedEndpoints([], connectedThrough: lan)
        #expect(saved.endpoints == [https, tsIP, lan])
        saved.applyAdvertisedEndpoints(nil, connectedThrough: https)
        #expect(saved.endpoints == [https, tsIP, lan])
        // A list whose every entry is invalid counts as empty.
        let publicHost = DirectSyncEndpoint(kind: .lanIP, baseURL: "http://8.8.8.8:48712")
        saved.applyAdvertisedEndpoints([publicHost], connectedThrough: https)
        #expect(saved.endpoints == [https, tsIP, lan])
    }

    @Test("LAN routes the Mac stopped advertising are removed, and a new LAN address replaces the old")
    func staleLANIsRemoved() {
        var saved = profile([https, tsIP, lan])
        saved.applyAdvertisedEndpoints([https, tsIP], connectedThrough: https)
        #expect(saved.endpoints == [https, tsIP])

        saved = profile([https, tsIP, lan])
        saved.applyAdvertisedEndpoints([https, newLAN], connectedThrough: https)
        #expect(saved.endpoints == [https, tsIP, newLAN])
    }

    @Test("A Tailscale kind the list leaves out keeps its saved routes; one it names is replaced")
    func tailscaleKeptWhenAbsent() {
        var saved = profile([https, tsIP, lan])
        // The Mac's Tailscale is down: only its LAN address is advertised.
        saved.applyAdvertisedEndpoints([newLAN], connectedThrough: lan)
        #expect(saved.endpoints == [https, tsIP, lan, newLAN].sortedForTest())

        let otherTS = DirectSyncEndpoint(kind: .tailscaleIP, baseURL: "http://100.80.1.2:48712")
        saved = profile([https, tsIP])
        saved.applyAdvertisedEndpoints([https, otherTS], connectedThrough: https)
        #expect(saved.endpoints == [https, otherTS])
    }

    @Test("A list that arrived over plain HTTP never adds or changes a Tailscale HTTPS route")
    func httpsNotAcceptedOverPlainHTTP() {
        let planted = DirectSyncEndpoint(kind: .tailscaleHTTPS, baseURL: "https://evil.tail00.ts.net")
        var saved = profile([lan])
        saved.applyAdvertisedEndpoints([planted, lan], connectedThrough: lan)
        #expect(saved.endpoints == [lan])

        saved = profile([https, lan])
        saved.applyAdvertisedEndpoints([planted, lan], connectedThrough: lan)
        #expect(saved.endpoints == [https, lan])

        // Over HTTPS the same entry is taken.
        saved = profile([https, lan])
        saved.applyAdvertisedEndpoints([planted], connectedThrough: https)
        #expect(saved.endpoints == [https, planted].sortedForTest())
    }

    @Test("Entries whose scheme or host do not match their kind are dropped")
    func invalidEntriesDropped() {
        let cases: [DirectSyncEndpoint] = [
            DirectSyncEndpoint(kind: .tailscaleHTTPS, baseURL: "https://example.com"),
            DirectSyncEndpoint(kind: .tailscaleHTTPS, baseURL: "http://mac.tail99.ts.net"),
            DirectSyncEndpoint(kind: .tailscaleIP, baseURL: "https://100.72.14.9:48712"),
            DirectSyncEndpoint(kind: .tailscaleIP, baseURL: "http://192.168.1.20:48712"),
            DirectSyncEndpoint(kind: .tailscaleIP, baseURL: "http://mac.tail99.ts.net:48712"),
            DirectSyncEndpoint(kind: .lanIP, baseURL: "http://8.8.8.8:48712"),
            DirectSyncEndpoint(kind: .lanIP, baseURL: "http://100.72.14.9:48712"),
            DirectSyncEndpoint(kind: .lanIP, baseURL: "https://192.168.1.20:48712"),
            DirectSyncEndpoint(kind: .lanIP, baseURL: "http://router.local:48712"),
            DirectSyncEndpoint(kind: .lanIP, baseURL: "http://user@192.168.1.20:48712"),
        ]
        for endpoint in cases {
            #expect(
                !DirectSyncPairedProfile.isValidAdvertisedEndpoint(endpoint, receivedOverHTTPS: true),
                "accepted \(endpoint.baseURL)")
        }
        let valid: [DirectSyncEndpoint] = [
            https, tsIP, tsIPv6, lan,
            DirectSyncEndpoint(kind: .lanIP, baseURL: "http://10.0.0.5:48712"),
            DirectSyncEndpoint(kind: .lanIP, baseURL: "http://172.20.1.1:48712"),
            DirectSyncEndpoint(kind: .lanIP, baseURL: "http://[fd12:3456::1]:48712"),
            DirectSyncEndpoint(kind: .lanIP, baseURL: "http://[fe80::1]:48712"),
        ]
        for endpoint in valid {
            #expect(
                DirectSyncPairedProfile.isValidAdvertisedEndpoint(endpoint, receivedOverHTTPS: true),
                "rejected \(endpoint.baseURL)")
        }

        var saved = profile([https, lan])
        saved.applyAdvertisedEndpoints(cases + [newLAN], connectedThrough: https)
        #expect(saved.endpoints == [https, newLAN])
    }

    @Test("The route this response came through and the pairing route always stay")
    func currentAndPairingRoutesKept() {
        let typed = DirectSyncEndpoint(kind: .lanIP, baseURL: "http://192.168.1.99:48712")
        var saved = DirectSyncPairedProfile(
            sourceID: "mac-a", deviceID: "iphone-1", serverName: "Mac",
            endpoints: [typed, lan], pairingEndpoint: typed)
        saved.applyAdvertisedEndpoints([newLAN], connectedThrough: lan)
        #expect(saved.endpoints == [lan, typed, newLAN].sortedForTest())
    }

    @Test("Candidate order stays Tailscale HTTPS, Tailscale IP, LAN after an update")
    func orderingSurvivesUpdates() {
        var saved = profile([https], preferred: https.baseURL)
        saved.applyAdvertisedEndpoints([lan, tsIP, https], connectedThrough: https)
        #expect(saved.orderedCandidateEndpoints.map(\.kind) == [.tailscaleHTTPS, .tailscaleIP, .lanIP])
    }

    @Test("A profile saved before the pairing route was recorded still decodes")
    func oldProfileDecodes() throws {
        let old = #"{"sourceID":"mac-a","deviceID":"iphone-1","serverName":"Mac","endpoints":[],"pairedAt":0}"#
        let decoded = try JSONDecoder().decode(DirectSyncPairedProfile.self, from: Data(old.utf8))
        #expect(decoded.pairingEndpoint == nil)
    }

    @Test("Bundles and receipts from another Mac are not accepted")
    func sourceIDAcceptance() {
        let saved = profile([https])
        #expect(saved.accepts(sourceID: "mac-a"))
        #expect(!saved.accepts(sourceID: "mac-b"))
    }
}

private extension Array where Element == DirectSyncEndpoint {
    func sortedForTest() -> [DirectSyncEndpoint] { DirectSyncPairedProfile.sortedDeduplicated(self) }
}
