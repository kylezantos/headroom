#if os(macOS)
import Testing
@testable import HeadroomCore

/// Mirror R6, R26: connection-state wording and the revocation notice live in
/// Core, so the popover header and the Settings tile print one string per state.
@Suite
struct MirrorCopyTests {
    private static let states: [MacDirectSyncMirrorState] = [
        .unpaired, .live(.tailscaleHTTPS), .live(.tailscaleIP), .live(.lanIP),
        .reconnecting, .offline, .revoked, .differentMac,
    ]

    @Test func eachConnectionStateMapsToOneStringNamingTheHost() {
        let host = "Studio"
        #expect(MirrorCopy.connectionState(.unpaired, hostName: host) == "Not paired")
        #expect(MirrorCopy.connectionState(.live(.tailscaleHTTPS), hostName: host) == "Studio · Tailscale")
        #expect(MirrorCopy.connectionState(.live(.tailscaleIP), hostName: host) == "Studio · Tailscale")
        #expect(MirrorCopy.connectionState(.live(.lanIP), hostName: host) == "Studio · Local network")
        #expect(MirrorCopy.connectionState(.reconnecting, hostName: host) == "Checking Studio…")
        #expect(MirrorCopy.connectionState(.offline, hostName: host) == "Studio unreachable")
        #expect(MirrorCopy.connectionState(.revoked, hostName: host) == "Unpaired on Studio")
        #expect(MirrorCopy.connectionState(.differentMac, hostName: host) == "A different Mac answered")
    }

    @Test func anUnknownHostReadsMac() {
        #expect(MirrorCopy.connectionState(.reconnecting, hostName: nil) == "Checking Mac…")
        #expect(MirrorCopy.connectionState(.offline, hostName: nil) == "Mac unreachable")
        #expect(MirrorCopy.connectionState(.revoked, hostName: nil) == "Unpaired on Mac")
        #expect(MirrorCopy.connectionState(.live(.lanIP), hostName: nil) == "Mac · Local network")
        #expect(MirrorCopy.connectionState(.revoked, hostName: "") == "Unpaired on Mac")
    }

    /// One function, one string: every state but the two Tailscale routes reads differently.
    @Test func distinctStatesNeverShareAString() {
        let texts = Self.states.map { MirrorCopy.connectionState($0, hostName: "Studio") }
        #expect(Set(texts).count == Self.states.count - 1)
    }

    @Test func revocationNamesTheHostWhenKnown() {
        #expect(MirrorCopy.revocationNotice(hostName: "Studio")
            == "Studio unpaired this Mac. Headroom shows this Mac’s own usage again.")
        #expect(MirrorCopy.revocationNotice(hostName: nil)
            == "Your main Mac unpaired this Mac. Headroom shows this Mac’s own usage again.")
        #expect(MirrorCopy.revocationNotice(hostName: "")
            == MirrorCopy.revocationNotice(hostName: nil))
    }

    /// CONCEPTS.md: mirror copy calls the host "your main Mac".
    @Test func clientErrorsCallTheHostYourMainMac() {
        #expect(MirrorCopy.clientError(.unreachable("x"))
            == "Couldn’t reach your main Mac. Check that Headroom is open there and Tailscale is running.")
        #expect(MirrorCopy.clientError(.unauthorized)
            == "This Mac is no longer paired with your main Mac. Pair again to resume mirroring.")
        #expect(MirrorCopy.clientError(.snapshotUnavailable)
            == "Your main Mac hasn’t published a reading yet. Try again in a moment.")
        #expect(MirrorCopy.clientError(.rateLimited(retryAfterSeconds: 5))
            == DirectSyncClientError.rateLimited(retryAfterSeconds: 5).userMessage)
        #expect(MirrorCopy.differentMac
            == "A different Mac answered at your main Mac’s address. Headroom keeps the last reading and reconnects when your main Mac answers.")
    }
}
#endif
