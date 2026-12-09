#if os(macOS)
import Darwin
import Foundation

/// Snapshot of one local network interface's IPv4 and IPv6 addresses.
public struct NetworkInterfaceSnapshot: Equatable, Sendable {
    public let name: String
    public let ipv4Addresses: [String]
    public let ipv6Addresses: [String]

    public init(name: String, ipv4Addresses: [String], ipv6Addresses: [String]) {
        self.name = name
        self.ipv4Addresses = ipv4Addresses
        self.ipv6Addresses = ipv6Addresses
    }

    public var allAddresses: [String] { ipv4Addresses + ipv6Addresses }
}

/// Output of `DirectSyncEndpointResolver.resolve(...)`.
public struct DirectSyncResolvedNetwork: Equatable, Sendable {
    public let endpoints: [DirectSyncEndpoint]
    public let tailscaleInterfaceNames: Set<String>
    public let hasTailscaleRoute: Bool
    public let hasLANRoute: Bool

    public init(
        endpoints: [DirectSyncEndpoint],
        tailscaleInterfaceNames: Set<String>,
        hasTailscaleRoute: Bool,
        hasLANRoute: Bool
    ) {
        self.endpoints = endpoints
        self.tailscaleInterfaceNames = tailscaleInterfaceNames
        self.hasTailscaleRoute = hasTailscaleRoute
        self.hasLANRoute = hasLANRoute
    }
}

/// Discovers advertised Tailscale and opt-in LAN endpoints from local interfaces and
/// `TailscaleStatus`. Modeled on T3 Code's `tailscaleEndpointProvider.ts` and `DirectEndpoints.ts`.
public enum DirectSyncEndpointResolver {
    /// Reads active non-loopback network interfaces via `getifaddrs`.
    public static func currentInterfaces() -> [NetworkInterfaceSnapshot] {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let first = ifaddrPointer else { return [] }
        defer { freeifaddrs(ifaddrPointer) }

        var ipv4ByName: [String: [String]] = [:]
        var ipv6ByName: [String: [String]] = [:]
        var order: [String] = []
        var seenNames: Set<String> = []

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor?.pointee {
            defer { cursor = entry.ifa_next }
            let flags = Int32(entry.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0, (flags & IFF_LOOPBACK) == 0 else {
                continue
            }
            guard let addr = entry.ifa_addr else { continue }
            let family = Int32(addr.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let name = String(cString: entry.ifa_name)

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let addrLen = socklen_t(addr.pointee.sa_len)
            guard getnameinfo(addr, addrLen, &hostBuffer, socklen_t(hostBuffer.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            let rawIP = String(cString: hostBuffer)
            let normalized = TailscaleHostClassification.normalizedIPAddress(rawIP)
            guard !normalized.isEmpty else { continue }

            if seenNames.insert(name).inserted {
                order.append(name)
            }
            if family == AF_INET {
                ipv4ByName[name, default: []].append(normalized)
            } else {
                ipv6ByName[name, default: []].append(normalized)
            }
        }

        return order.map { name in
            NetworkInterfaceSnapshot(
                name: name,
                ipv4Addresses: ipv4ByName[name] ?? [],
                ipv6Addresses: ipv6ByName[name] ?? [])
        }
    }

    /// Pure endpoint resolver: orders Tailscale Serve HTTPS first, verified Tailscale IPv4 second,
    /// and opt-in LAN RFC1918 IPv4 third.
    ///
    /// - Enforces P1-2: `100.64.0.0/10` is advertised as Tailscale ONLY if it belongs to a
    ///   confirmed Tailscale interface (`tailscale*` or `utun*` with `fd7a:115c:a1e0::`) or is
    ///   explicitly listed in `tailscaleStatus.tailnetIPv4Addresses` while Tailscale is running.
    /// - Enforces P1-1: LAN addresses are advertised ONLY when `allowLAN == true`.
    /// - Enforces P1-4: Tailscale Serve HTTPS is NOT advertised if `serveStatus.hasFunnelEnabled`.
    public static func resolve(
        interfaces: [NetworkInterfaceSnapshot],
        tailscaleStatus: TailscaleStatus?,
        serveEnabled: Bool,
        serveStatus: TailscaleServePortStatus? = nil,
        localPort: UInt16,
        servePort: UInt16 = DirectSyncProtocol.defaultTailscaleServePort,
        allowLAN: Bool
    ) -> DirectSyncResolvedNetwork {
        var endpoints: [DirectSyncEndpoint] = []
        var tailscaleInterfaceNames: Set<String> = []
        var seenTailscaleIPs: Set<String> = []
        var seenLANIPs: Set<String> = []

        let statusTailnetIPv4s = Set(tailscaleStatus?.running == true ? (tailscaleStatus?.tailnetIPv4Addresses ?? []) : [])

        // 1. Tailscale Serve HTTPS (preferred: valid TLS certificate on *.ts.net)
        if serveEnabled,
            serveStatus?.hasFunnelEnabled != true,
            let httpsURL = tailscaleStatus?.httpsBaseURL(servePort: servePort)
        {
            endpoints.append(DirectSyncEndpoint(kind: .tailscaleHTTPS, baseURL: httpsURL))
        }

        // 2. Confirmed Tailscale interfaces and IPv4 addresses (WireGuard-encrypted)
        for iface in interfaces {
            let interfaceConfirmed = TailscaleHostClassification.isTailscaleInterface(
                name: iface.name, addresses: iface.allAddresses)
            var matchedTailscale = interfaceConfirmed
            for ip in iface.ipv4Addresses where TailscaleHostClassification.isTailscaleIPv4(ip) {
                if interfaceConfirmed || statusTailnetIPv4s.contains(ip) {
                    matchedTailscale = true
                    if seenTailscaleIPs.insert(ip).inserted {
                        endpoints.append(DirectSyncEndpoint(
                            kind: .tailscaleIP,
                            baseURL: "http://\(ip):\(localPort)"))
                    }
                }
            }
            if matchedTailscale {
                tailscaleInterfaceNames.insert(iface.name)
            }
        }

        // Include running status IPv4s if not already seen on a local interface
        for ip in statusTailnetIPv4s.sorted() where seenTailscaleIPs.insert(ip).inserted {
            endpoints.append(DirectSyncEndpoint(kind: .tailscaleIP, baseURL: "http://\(ip):\(localPort)"))
        }

        // 3. Opt-in LAN IPv4 addresses (unencrypted HTTP; off by default per P1-1)
        if allowLAN {
            for iface in interfaces where !TailscaleHostClassification.isVirtualOrExcludedLANInterface(iface.name) {
                for ip in iface.ipv4Addresses where TailscaleHostClassification.isRFC1918IPv4(ip) {
                    if seenLANIPs.insert(ip).inserted {
                        endpoints.append(DirectSyncEndpoint(kind: .lanIP, baseURL: "http://\(ip):\(localPort)"))
                    }
                }
            }
        }

        let sorted = DirectSyncPairedProfile.sortedDeduplicated(endpoints)
        return DirectSyncResolvedNetwork(
            endpoints: sorted,
            tailscaleInterfaceNames: tailscaleInterfaceNames,
            hasTailscaleRoute: sorted.contains { $0.kind == .tailscaleHTTPS || $0.kind == .tailscaleIP },
            hasLANRoute: sorted.contains { $0.kind == .lanIP })
    }
}
#endif
