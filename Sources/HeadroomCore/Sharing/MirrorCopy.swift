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

    /// Mirror U10: the popover's wording won where the two surfaces differed, because the
    /// header has no other place that names the host.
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
}
#endif
