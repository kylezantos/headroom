import Foundation
import Testing

@testable import HeadroomCore

/// Tailscale IPv6 peers follow the same interface rule as Tailscale IPv4 peers.
@Suite
struct TailscalePeerPolicyTests {
    private let tailnetIPv6 = "fd7a:115c:a1e0::ab12"

    @Test func aTailscaleIPv6SourceOnTheLANIsRefused() {
        #expect(!TailscaleHostClassification.isPeerAllowed(
            tailnetIPv6, interfaceName: "en0", tailscaleInterfaceNames: ["utun4"], allowLAN: false))
        // LAN sharing on does not make a spoofed tailnet address a LAN peer either.
        #expect(!TailscaleHostClassification.isPeerAllowed(
            tailnetIPv6, interfaceName: "en0", tailscaleInterfaceNames: ["utun4"], allowLAN: true))
    }

    @Test func aTailscaleIPv6SourceOnTheTailscaleInterfaceIsAllowed() {
        #expect(TailscaleHostClassification.isPeerAllowed(
            tailnetIPv6, interfaceName: "utun4", tailscaleInterfaceNames: ["utun4"], allowLAN: false))
        #expect(TailscaleHostClassification.isPeerAllowed(
            tailnetIPv6, interfaceName: "tailscale0", tailscaleInterfaceNames: [], allowLAN: false))
    }

    @Test func aTailscaleIPv6SourceOnAnUnlistedUtunIsRefused() {
        // Another VPN's utun is not Tailscale until the resolver has confirmed it.
        #expect(!TailscaleHostClassification.isPeerAllowed(
            tailnetIPv6, interfaceName: "utun7", tailscaleInterfaceNames: ["utun4"], allowLAN: false))
    }
}
