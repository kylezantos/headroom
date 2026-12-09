import Foundation

/// What the phone's current network path can reach. The iOS app derives it from
/// `NWPathMonitor`; Core takes it as a plain value so route choice is testable without one.
public struct DirectSyncNetworkConditions: Equatable, Sendable {
    /// Bumped on every network path change, so a route's identity check is repeated after the
    /// phone moves to another network.
    public var generation: Int
    /// The path is usable at all (any interface up).
    public var hasConnectivity: Bool
    /// The path uses Wi-Fi or wired Ethernet (never true for cellular alone).
    public var hasLocalInterface: Bool

    public init(generation: Int, hasConnectivity: Bool, hasLocalInterface: Bool) {
        self.generation = generation
        self.hasConnectivity = hasConnectivity
        self.hasLocalInterface = hasLocalInterface
    }

    /// No path information yet (or a test host). Every route stays eligible; the identity check
    /// still guards the token on plain-HTTP routes.
    public static let unrestricted = DirectSyncNetworkConditions(
        generation: 0, hasConnectivity: true, hasLocalInterface: true)

    public enum InterfaceKind: Equatable, Sendable {
        case wifi, wiredEthernet, cellular, loopback, other
    }

    /// Builds conditions from the path's interfaces as (kind, BSD name) pairs; an unsatisfied
    /// path passes none.
    public static func from(
        interfaces: [(kind: InterfaceKind, name: String)],
        generation: Int
    ) -> DirectSyncNetworkConditions {
        let local = interfaces.contains { $0.kind == .wifi || $0.kind == .wiredEthernet }
        return DirectSyncNetworkConditions(
            generation: generation, hasConnectivity: !interfaces.isEmpty, hasLocalInterface: local)
    }
}

/// Which saved Mac routes the phone may try, and which need the Mac's identity proven first.
public enum DirectSyncRoutePolicy {
    /// Nothing is tried without connectivity. A LAN route is tried only on Wi-Fi or Ethernet.
    /// Tailscale routes are tried on any usable path: whether iOS lists Tailscale's tunnel
    /// among the path's interfaces is unverified, and the identity check already keeps the
    /// token from a stranger holding a 100.x address.
    public static func isEligible(_ endpoint: DirectSyncEndpoint, under conditions: DirectSyncNetworkConditions) -> Bool {
        guard conditions.hasConnectivity else { return false }
        let host = endpoint.url?.host ?? ""
        let isTailscaleIP = TailscaleHostClassification.isTailscaleIPv4(host)
            || TailscaleHostClassification.isTailscaleIPv6(host)
        if endpoint.kind == .lanIP, !isTailscaleIP {
            return conditions.hasLocalInterface
        }
        return true
    }

    /// False when no saved route can be tried on this path: the phone shows offline and waits
    /// for the next path change instead of retrying.
    public static func hasUsableRoute(
        _ endpoints: [DirectSyncEndpoint],
        under conditions: DirectSyncNetworkConditions
    ) -> Bool {
        endpoints.contains { isEligible($0, under: conditions) }
    }

    /// HTTPS routes (Tailscale Serve `*.ts.net`) are authenticated by TLS; every plain-HTTP
    /// route must show the paired Mac's `sourceID` before the bearer token is sent.
    public static func requiresIdentityCheck(_ endpoint: DirectSyncEndpoint) -> Bool {
        endpoint.url?.scheme?.lowercased() != "https"
    }
}

/// Retry pacing for the phone's live event stream (P1-8). Only the stream's own outcome moves
/// it: a snapshot fetch that succeeds while the stream keeps failing must not hold the loop at
/// the one-second floor.
public struct DirectSyncStreamRetry: Equatable, Sendable {
    public static let baseDelays: [TimeInterval] = [1, 2, 5, 10, 20, 30]

    public private(set) var consecutiveFailures = 0

    public init() {}

    /// The stream opens on the route the snapshot fetch just reached, never simply the first
    /// saved route (which may be one the fetch just failed on). With no such route, or one the
    /// path can no longer use, there is nothing to open and the cycle counts as a failure.
    public static func streamRoute(
        afterSnapshotReached winner: DirectSyncEndpoint?,
        candidates: [DirectSyncEndpoint],
        under conditions: DirectSyncNetworkConditions
    ) -> DirectSyncEndpoint? {
        guard let winner,
            candidates.contains(where: { $0.baseURL == winner.baseURL }),
            DirectSyncRoutePolicy.isEligible(winner, under: conditions)
        else { return nil }
        return winner
    }

    public mutating func streamDeliveredMessage() {
        consecutiveFailures = 0
    }

    /// Records a stream that ended (or could not open) and returns the base delay before the
    /// next cycle, before jitter.
    public mutating func streamEnded() -> TimeInterval {
        consecutiveFailures += 1
        return Self.baseDelays[min(consecutiveFailures - 1, Self.baseDelays.count - 1)]
    }

    /// Three misses in a row read as offline rather than "Checking Mac…".
    public var showsOffline: Bool { consecutiveFailures >= 3 }
}

/// The three outcomes of reading the bearer token. Only "not found" means the phone is not
/// paired; "unavailable" (for example before first unlock after a restart) is temporary.
public enum DirectSyncTokenLookup: Equatable, Sendable {
    case found(String)
    case notFound
    case unavailable

    public var token: String? {
        if case .found(let token) = self { return token }
        return nil
    }
}

/// What the phone does with its pairing given the saved profile and the token read.
public enum DirectSyncPairingRestore: Equatable, Sendable {
    /// Paired: use the token.
    case restore
    /// Keep the profile and cache, show offline, start nothing, read again on next activation.
    case waitForKeychain
    /// The token is gone for good: clear the profile and the cache.
    case clearPairing
    /// A token with no profile was left by an uninstall (P2-4): delete it.
    case removeOrphanToken
    case unpaired

    public static func decide(hasProfile: Bool, token: DirectSyncTokenLookup) -> DirectSyncPairingRestore {
        switch (hasProfile, token) {
        case (true, .found): .restore
        case (true, .unavailable): .waitForKeychain
        case (true, .notFound): .clearPairing
        case (false, .found): .removeOrphanToken
        case (false, .notFound), (false, .unavailable): .unpaired
        }
    }
}

extension DirectSyncPairedProfile {
    /// Bundles and receipts from any other Mac are ignored, never a reason to unpair.
    public func accepts(sourceID: String) -> Bool {
        sourceID == self.sourceID
    }
}
