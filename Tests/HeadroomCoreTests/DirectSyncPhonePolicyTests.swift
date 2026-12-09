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

    @Test("The stream opens on the route the snapshot fetch reached, and on none when it reached none")
    func streamUsesSnapshotRoute() {
        let lan = DirectSyncEndpoint(kind: .lanIP, baseURL: "http://192.168.1.20:48712")
        #expect(DirectSyncStreamRetry.streamRoute(afterSnapshotReached: lan) == lan)
        #expect(DirectSyncStreamRetry.streamRoute(afterSnapshotReached: nil) == nil)
    }

    // MARK: - Route eligibility (finding 2b)

    private let https = DirectSyncEndpoint(kind: .tailscaleHTTPS, baseURL: "https://mac.tail99.ts.net")
    private let tsIP = DirectSyncEndpoint(kind: .tailscaleIP, baseURL: "http://100.72.14.9:48712")
    private let tsIPv6 = DirectSyncEndpoint(kind: .tailscaleIP, baseURL: "http://[fd7a:115c:a1e0::ab12]:48712")
    private let lan = DirectSyncEndpoint(kind: .lanIP, baseURL: "http://192.168.1.20:48712")

    @Test("Network conditions read a utun .other interface as a tunnel and Wi-Fi or Ethernet as local")
    func conditionsFromInterfaces() {
        let cellularOnly = DirectSyncNetworkConditions.from(
            interfaces: [(.cellular, "pdp_ip0")], generation: 3)
        #expect(!cellularOnly.hasTunnelInterface)
        #expect(!cellularOnly.hasLocalInterface)
        #expect(cellularOnly.generation == 3)

        let cellularWithTailscale = DirectSyncNetworkConditions.from(
            interfaces: [(.cellular, "pdp_ip0"), (.other, "utun4")], generation: 1)
        #expect(cellularWithTailscale.hasTunnelInterface)
        #expect(!cellularWithTailscale.hasLocalInterface)

        let homeWiFi = DirectSyncNetworkConditions.from(interfaces: [(.wifi, "en0")], generation: 1)
        #expect(!homeWiFi.hasTunnelInterface)
        #expect(homeWiFi.hasLocalInterface)

        let wired = DirectSyncNetworkConditions.from(interfaces: [(.wiredEthernet, "en2")], generation: 1)
        #expect(wired.hasLocalInterface)

        // An `.other` interface that is not a utun is not a tunnel.
        let other = DirectSyncNetworkConditions.from(interfaces: [(.other, "bridge0")], generation: 1)
        #expect(!other.hasTunnelInterface)
    }

    @Test("Tailscale IP routes need a tunnel, LAN routes need Wi-Fi or Ethernet, HTTPS always qualifies")
    func eligibility() {
        let cellular = DirectSyncNetworkConditions(generation: 1, hasTunnelInterface: false, hasLocalInterface: false)
        #expect(DirectSyncRoutePolicy.isEligible(https, under: cellular))
        #expect(!DirectSyncRoutePolicy.isEligible(tsIP, under: cellular))
        #expect(!DirectSyncRoutePolicy.isEligible(tsIPv6, under: cellular))
        #expect(!DirectSyncRoutePolicy.isEligible(lan, under: cellular))

        let homeNoTailscale = DirectSyncNetworkConditions(generation: 1, hasTunnelInterface: false, hasLocalInterface: true)
        #expect(!DirectSyncRoutePolicy.isEligible(tsIP, under: homeNoTailscale))
        #expect(DirectSyncRoutePolicy.isEligible(lan, under: homeNoTailscale))

        let awayWithTailscale = DirectSyncNetworkConditions(generation: 1, hasTunnelInterface: true, hasLocalInterface: false)
        #expect(DirectSyncRoutePolicy.isEligible(tsIP, under: awayWithTailscale))
        #expect(!DirectSyncRoutePolicy.isEligible(lan, under: awayWithTailscale))

        // A 100.x host saved under the LAN kind still needs the tunnel.
        let mislabeled = DirectSyncEndpoint(kind: .lanIP, baseURL: "http://100.72.14.9:48712")
        #expect(!DirectSyncRoutePolicy.isEligible(mislabeled, under: homeNoTailscale))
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

    @Test("A route the Mac no longer advertises drops off")
    func unadvertisedRouteIsRemoved() {
        var saved = profile([https, tsIP, lan])
        saved.applyAdvertisedEndpoints([https, tsIP], connectedThrough: https)
        #expect(saved.endpoints == [https, tsIP])

        // A new LAN address replaces the old one.
        let newLAN = DirectSyncEndpoint(kind: .lanIP, baseURL: "http://192.168.1.44:48712")
        saved.applyAdvertisedEndpoints([https, newLAN], connectedThrough: https)
        #expect(saved.endpoints == [https, newLAN])
    }

    @Test("The route the phone is connected through survives an update that omits it, and the list never empties")
    func connectedRouteIsKept() {
        var saved = profile([tsIP, lan], preferred: lan.baseURL)
        saved.applyAdvertisedEndpoints([], connectedThrough: lan)
        #expect(saved.endpoints == [lan])

        saved.applyAdvertisedEndpoints([https], connectedThrough: lan)
        #expect(saved.endpoints == [https, lan])
        // Next contact through Tailscale: the Mac stopped advertising the LAN route, so it goes.
        saved.applyAdvertisedEndpoints([https], connectedThrough: https)
        #expect(saved.endpoints == [https])
    }

    @Test("Candidate order stays Tailscale HTTPS, Tailscale IP, LAN after an update")
    func orderingSurvivesUpdates() {
        var saved = profile([lan], preferred: lan.baseURL)
        saved.applyAdvertisedEndpoints([lan, tsIP, https], connectedThrough: lan)
        #expect(saved.orderedCandidateEndpoints.map(\.kind) == [.tailscaleHTTPS, .tailscaleIP, .lanIP])
    }

    @Test("Bundles and receipts from another Mac are not accepted")
    func sourceIDAcceptance() {
        let saved = profile([https])
        #expect(saved.accepts(sourceID: "mac-a"))
        #expect(!saved.accepts(sourceID: "mac-b"))
    }
}
