#if os(macOS)
import Foundation

/// Mirror R26: the words two Mac surfaces print about the mirrored host. The popover header
/// and the Settings tile read `connectionState`, so a state never reads two ways.
public enum MirrorCopy {
    /// The host's name, or "Mac" before the first exchange names it.
    private static func host(_ hostName: String?) -> String {
        guard let hostName, !hostName.isEmpty else { return "Mac" }
        return hostName
    }

    /// The popover header and the Settings tile share this wording: the header is the only
    /// place in the popover that names the host.
    public static func connectionState(_ state: MacDirectSyncMirrorState, hostName: String?) -> String {
        let host = host(hostName)
        return switch state {
        case .unpaired: "Not paired"
        case .live(let route): "\(host) · \(route.shortLabel)"
        case .reconnecting: "Checking \(host)…"
        case .offline: "\(host) unreachable"
        case .revoked: "Unpaired on \(host)"
        case .differentMac: "A different Mac answered"
        }
    }

    /// Mirror R6: after revocation the Mac says why, naming the host when it is known.
    public static func revocationNotice(hostName: String?) -> String {
        let subject = hostName.flatMap { $0.isEmpty ? nil : $0 } ?? "Your main Mac"
        return "\(subject) unpaired this Mac. Headroom shows this Mac’s own usage again."
    }

    /// A Direct Sync failure as a mirroring Mac says it. The phone's wording is
    /// `DirectSyncClientError.userMessage`, which never changes for this.
    public static func clientError(_ error: DirectSyncClientError) -> String {
        switch error {
        case .invalidURL:
            "Enter a valid Tailscale or local address for your main Mac."
        case .incompatibleProtocol:
            "Update Headroom on both Macs so they speak the same protocol."
        case .unauthorized:
            "This Mac is no longer paired with your main Mac. Pair again to resume mirroring."
        case .pairingClosed:
            "Open Pair Device in Headroom on your main Mac to get a pairing code."
        case .pairingExpired:
            "That pairing code expired. Generate a new code on your main Mac."
        case .invalidCode:
            "That pairing code didn’t match. Check the code on your main Mac and try again."
        case .rateLimited, .funnelForbidden, .pairingKeyNotSaved:
            // The phone's wording for these names no device.
            error.userMessage
        case .snapshotUnavailable:
            "Your main Mac hasn’t published a reading yet. Try again in a moment."
        case .httpError(_, let code):
            switch code {
            case "too_many_streams":
                "Your main Mac is sending to too many devices right now. Try again in a moment."
            case "bad_request", "invalid_request", "not_found", "payload_too_large", "headers_too_large":
                "Your main Mac didn’t understand the request. Update Headroom on both Macs."
            default:
                "Your main Mac returned an unexpected response."
            }
        case .localNetworkDenied:
            "Local Network access is off for Headroom. Allow it in System Settings or use Tailscale."
        case .unreachable:
            "Couldn’t reach your main Mac. Check that Headroom is open there and Tailscale is running."
        }
    }

    /// Mirror KTD11: another Headroom Mac answers at the host's address.
    public static let differentMac =
        "A different Mac answered at your main Mac’s address. Headroom keeps the last reading and reconnects when your main Mac answers."
}
#endif
