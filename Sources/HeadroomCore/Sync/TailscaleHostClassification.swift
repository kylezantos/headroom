import Foundation

/// Host, IPv4, IPv6, and network-interface classification for Direct Sync over Tailscale and
/// local networks. Ported from T3 Code's MIT sharing stack (`packages/tailscale/src/tailscale.ts`,
/// `apps/server/src/environment/DirectEndpoints.ts`, `apps/server/src/startupAccess.ts`).
public enum TailscaleHostClassification {
    /// Classification of a normalized IP address for private-network peer filtering.
    public enum PeerKind: Equatable, Sendable {
        case loopback
        case tailscaleIPv4
        case tailscaleIPv6
        case lanPrivateIPv4
        case lanUniqueLocalIPv6
        case linkLocalIPv6
        case publicOrUnknown
    }

    /// Strips brackets and IPv6 zone suffixes (`%en0`, `%utun3`) from an address literal.
    public static func normalizedIPAddress(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("["), value.hasSuffix("]"), value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }
        if let percent = value.firstIndex(of: "%") {
            value = String(value[..<percent])
        }
        return value.lowercased()
    }

    /// Parses a dotted-quad IPv4 address into four octets, rejecting leading zeros or >255.
    public static func ipv4Octets(_ raw: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        let host = normalizedIPAddress(raw)
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber) else {
                return nil
            }
            if part.count > 1, part.first == "0" { return nil }
            guard let byte = UInt8(part) else { return nil }
            octets.append(byte)
        }
        return (octets[0], octets[1], octets[2], octets[3])
    }

    /// True for RFC 6598 CGNAT space (`100.64.0.0/10`), used by Tailscale (and some CGNAT/VPNs).
    /// Callers must pair this with interface identity or `tailscale status` before trusting it
    /// as Tailscale.
    public static func isTailscaleIPv4(_ raw: String) -> Bool {
        guard let (a, b, _, _) = ipv4Octets(raw) else { return false }
        return a == 100 && b >= 64 && b <= 127
    }

    /// True for Tailscale's ULA prefix `fd7a:115c:a1e0::/48`.
    public static func isTailscaleIPv6(_ raw: String) -> Bool {
        let host = normalizedIPAddress(raw)
        guard let bytes = ipv6Bytes(host) else { return false }
        return bytes[0] == 0xfd && bytes[1] == 0x7a && bytes[2] == 0x11 && bytes[3] == 0x5c
            && bytes[4] == 0xa1 && bytes[5] == 0xe0
    }

    /// True for RFC 1918 LAN IPv4 addresses (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`).
    public static func isRFC1918IPv4(_ raw: String) -> Bool {
        guard let (a, b, _, _) = ipv4Octets(raw) else { return false }
        if a == 10 { return true }
        if a == 172, b >= 16, b <= 31 { return true }
        if a == 192, b == 168 { return true }
        return false
    }

    /// True for IPv4 loopback `127.0.0.0/8` or IPv6 loopback `::1` (and IPv4-mapped `::ffff:127.x`).
    public static func isLoopback(_ raw: String) -> Bool {
        let host = normalizedIPAddress(raw)
        if host == "localhost" { return true }
        if let mapped = ipv4MappedFromIPv6(host) {
            return isLoopback(mapped)
        }
        if let (a, _, _, _) = ipv4Octets(host) {
            return a == 127
        }
        if let bytes = ipv6Bytes(host) {
            return bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
        }
        return false
    }

    /// Classifies an IPv4 or IPv6 address literal, unwrapping IPv4-mapped IPv6 (`::ffff:a.b.c.d`).
    public static func classifyPeer(_ raw: String) -> PeerKind {
        let host = normalizedIPAddress(raw)
        if let mapped = ipv4MappedFromIPv6(host) {
            return classifyPeer(mapped)
        }
        if let (a, b, _, _) = ipv4Octets(host) {
            if a == 127 { return .loopback }
            if a == 100 && b >= 64 && b <= 127 { return .tailscaleIPv4 }
            if a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) {
                return .lanPrivateIPv4
            }
            return .publicOrUnknown
        }
        if let bytes = ipv6Bytes(host) {
            if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 {
                return .loopback
            }
            if bytes[0] == 0xfd && bytes[1] == 0x7a && bytes[2] == 0x11 && bytes[3] == 0x5c
                && bytes[4] == 0xa1 && bytes[5] == 0xe0
            {
                return .tailscaleIPv6
            }
            // fe80::/10 link-local
            if bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80 {
                return .linkLocalIPv6
            }
            // fc00::/7 unique local address (ULA)
            if (bytes[0] & 0xfe) == 0xfc {
                return .lanUniqueLocalIPv6
            }
            return .publicOrUnknown
        }
        return .publicOrUnknown
    }

    /// Whether a peer IP is allowed under the server's current network policy.
    /// - Loopback is always allowed (local tests & Tailscale Serve reverse proxy, which must
    ///   separately reject `Tailscale-Funnel-Request`).
    /// - Tailscale IPv4 (`100.64.0.0/10`) requires either `isTailscaleInterface` or
    ///   `knownTailscaleHostActive` so a carrier CGNAT peer on `en0` is never mistaken for Tailscale.
    /// - Tailscale IPv6 (`fd7a:115c:a1e0::/48`) arriving on a known interface must arrive on a
    ///   Tailscale one: on the LAN that source address is spoofable.
    /// - LAN RFC1918 / ULA / link-local peers require `allowLAN == true`.
    public static func isPeerAllowed(
        _ rawAddress: String,
        interfaceName: String? = nil,
        tailscaleInterfaceNames: Set<String> = [],
        knownTailscaleHostActive: Bool = false,
        allowLAN: Bool
    ) -> Bool {
        let onTailscaleInterface = interfaceName.map { name in
            tailscaleInterfaceNames.contains(name) || isTailscaleInterfaceName(name)
        } ?? false
        switch classifyPeer(rawAddress) {
        case .loopback:
            return true
        case .tailscaleIPv6:
            if interfaceName != nil {
                return onTailscaleInterface
            }
            return true
        case .tailscaleIPv4:
            if interfaceName != nil {
                return onTailscaleInterface
            }
            return knownTailscaleHostActive
        case .lanPrivateIPv4, .lanUniqueLocalIPv6, .linkLocalIPv6:
            return allowLAN
        case .publicOrUnknown:
            return false
        }
    }

    /// True if `name` explicitly names a Tailscale adapter (`tailscale0`, `tailscale`, etc.).
    public static func isTailscaleInterfaceName(_ name: String) -> Bool {
        let low = name.lowercased()
        guard low.hasPrefix("tailscale") else { return false }
        let suffix = low.dropFirst("tailscale".count)
        return suffix.isEmpty || suffix.allSatisfy(\.isNumber) || suffix == "ipv4" || suffix == "ipv6"
    }

    /// True when a macOS/BSD interface is confirmed as Tailscale: either named `tailscale*` with
    /// a non-link-local address, or any `utun*` interface carrying Tailscale IPv6 `fd7a:115c:a1e0::`.
    public static func isTailscaleInterface(name: String, addresses: [String]) -> Bool {
        for raw in addresses {
            if isTailscaleIPv6(raw) { return true }
            if isTailscaleInterfaceName(name), isTailscaleIPv4(raw) { return true }
        }
        return false
    }

    /// Interfaces excluded from LAN endpoint advertisement (Apple peer-to-peer, bridges, VMs,
    /// loopback, and container networks). Tailscale `utun*` interfaces are handled separately.
    public static func isVirtualOrExcludedLANInterface(_ name: String) -> Bool {
        let low = name.lowercased()
        let prefixes = [
            "lo", "awdl", "llw", "anpi", "ap", "bridge", "utun", "ipsec", "ppp",
            "vmnet", "veth", "docker", "podman", "virbr", "br-", "cni", "flannel", "tailscale",
        ]
        return prefixes.contains { low.hasPrefix($0) }
    }

    /// True if `host` is a literal IPv4 or IPv6 address (so URL construction defaults to `http://`
    /// rather than `https://`, matching T3 Mobile's `isIpLiteral`).
    public static func isIPLiteral(_ raw: String) -> Bool {
        let cleaned = normalizedIPAddress(raw)
        if ipv4Octets(cleaned) != nil { return true }
        return ipv6Bytes(cleaned) != nil
    }

    /// Formats an IPv4, IPv6, or hostname cleanly for use in a URL authority.
    public static func formatHostForURL(_ raw: String) -> String {
        let cleaned = normalizedIPAddress(raw)
        if cleaned.contains(":") {
            return "[\(cleaned)]"
        }
        return cleaned
    }

    /// Unwraps an IPv4-mapped IPv6 address (`::ffff:a.b.c.d` or `::ffff:xxyy:zzww`) to IPv4.
    public static func ipv4MappedFromIPv6(_ raw: String) -> String? {
        let host = normalizedIPAddress(raw)
        guard let bytes = ipv6Bytes(host) else { return nil }
        guard bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff else {
            return nil
        }
        return "\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])"
    }

    /// Pure Swift RFC 4291 IPv6 parser (handles `::` compression and embedded IPv4 tail).
    public static func ipv6Bytes(_ raw: String) -> [UInt8]? {
        let host = normalizedIPAddress(raw)
        guard host.contains(":") else { return nil }
        let halves = host.components(separatedBy: "::")
        guard halves.count <= 2 else { return nil }

        func parseGroupList(_ section: String) -> [UInt16]? {
            guard !section.isEmpty else { return [] }
            let tokens = section.split(separator: ":", omittingEmptySubsequences: false)
            var groups: [UInt16] = []
            for (idx, token) in tokens.enumerated() {
                if token.contains(".") {
                    // Embedded IPv4 allowed only as the last token.
                    guard idx == tokens.count - 1, let (a, b, c, d) = ipv4Octets(String(token)) else {
                        return nil
                    }
                    groups.append((UInt16(a) << 8) | UInt16(b))
                    groups.append((UInt16(c) << 8) | UInt16(d))
                } else {
                    guard !token.isEmpty, token.count <= 4,
                        let val = UInt16(token, radix: 16)
                    else { return nil }
                    groups.append(val)
                }
            }
            return groups
        }

        let groups: [UInt16]
        if halves.count == 1 {
            guard let parsed = parseGroupList(halves[0]), parsed.count == 8 else { return nil }
            groups = parsed
        } else {
            guard let left = parseGroupList(halves[0]), let right = parseGroupList(halves[1]) else {
                return nil
            }
            let missing = 8 - (left.count + right.count)
            guard missing >= 1 else { return nil }
            groups = left + Array(repeating: UInt16(0), count: missing) + right
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        for group in groups {
            bytes.append(UInt8(group >> 8))
            bytes.append(UInt8(group & 0xff))
        }
        return bytes
    }
}
