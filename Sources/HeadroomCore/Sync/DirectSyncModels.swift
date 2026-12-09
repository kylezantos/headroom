import Foundation

/// Direct Sync wire contract shared by Mac (`HeadroomApp` / `HeadroomCore`), iOS
/// (`HeadroomIOS`), and iOS widgets/intents (`HeadroomIOSWidgets`).
///
/// Reuses Headroom's v4 `CompanionManifest` and `CompanionProviderPayload` bytes at ladder
/// level 0 so Direct Sync never creates a second usage model and never drops extra accounts or
/// model rows under iCloud KVS's 64 KB budget.
public enum DirectSyncProtocol {
    public static let protocolVersion = 1
    public static let defaultPort: UInt16 = 48712
    public static let defaultTailscaleServePort: UInt16 = 443
    public static let defaultPairingTTLSeconds: TimeInterval = 5 * 60
    public static let deepLinkScheme = "headroom"
    public static let deepLinkPairHost = "pair"
    public static let deepLinkPairingURLParam = "pairingUrl"
}

/// How an advertised Mac endpoint reaches the phone, ordered by preference.
public enum DirectSyncRouteKind: String, Codable, Equatable, Sendable, CaseIterable {
    case tailscaleHTTPS
    case tailscaleIP
    case lanIP

    /// Priority rank (lower is preferred). Tailscale Serve HTTPS > Tailscale WireGuard IP > LAN.
    public var priority: Int {
        switch self {
        case .tailscaleHTTPS: 0
        case .tailscaleIP: 1
        case .lanIP: 2
        }
    }

    /// Short neutral label for UI and `CheckNowStatusLine` resting text (zero banned words).
    public var shortLabel: String {
        switch self {
        case .tailscaleHTTPS: "Tailscale"
        case .tailscaleIP: "Tailscale"
        case .lanIP: "Local network"
        }
    }

    /// Descriptive label for Mac & iOS Settings rows.
    public var detailedLabel: String {
        switch self {
        case .tailscaleHTTPS: "Tailscale HTTPS"
        case .tailscaleIP: "Tailscale IP"
        case .lanIP: "Local network"
        }
    }
}

/// One advertised URL on which Headroom for Mac accepts Direct Sync requests.
public struct DirectSyncEndpoint: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let kind: DirectSyncRouteKind
    /// Normalized base URL with no trailing slash (e.g. `https://my-mac.tail99.ts.net` or
    /// `http://100.72.14.9:48712`).
    public let baseURL: String

    public var id: String { "\(kind.rawValue)|\(baseURL)" }

    public init(kind: DirectSyncRouteKind, baseURL: String) {
        self.kind = kind
        self.baseURL = Self.normalizeBaseURL(baseURL)
    }

    public static func normalizeBaseURL(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    public var url: URL? { URL(string: baseURL) }
}

/// Unauthenticated response for `GET /.well-known/headroom/environment`.
/// Deliberately omits the Mac's hostname / computer name (P1-11); only random `sourceID` and
/// protocol metadata appear before pairing succeeds.
public struct DirectSyncEnvironmentDescriptor: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let sourceID: String
    public let capabilities: [String]

    public static let defaultCapabilities = ["snapshot-v4", "sse", "check-now"]

    public init(
        protocolVersion: Int = DirectSyncProtocol.protocolVersion,
        sourceID: String,
        capabilities: [String] = Self.defaultCapabilities
    ) {
        self.protocolVersion = protocolVersion
        self.sourceID = sourceID
        self.capabilities = capabilities
    }
}

/// Body for `POST /api/v1/pair/exchange`.
public struct DirectSyncPairExchangeRequest: Codable, Equatable, Sendable {
    public let code: String
    public let deviceID: String
    public let deviceName: String
    public let deviceModel: String

    public init(code: String, deviceID: String, deviceName: String, deviceModel: String) {
        self.code = code
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.deviceModel = deviceModel
    }
}

/// Successful response for `POST /api/v1/pair/exchange` (`Cache-Control: no-store`).
public struct DirectSyncPairExchangeResponse: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let accessToken: String
    public let deviceID: String
    public let sourceID: String
    public let serverName: String
    public let macAppVersion: String?
    public let advertisedEndpoints: [DirectSyncEndpoint]

    public init(
        protocolVersion: Int = DirectSyncProtocol.protocolVersion,
        accessToken: String,
        deviceID: String,
        sourceID: String,
        serverName: String,
        macAppVersion: String?,
        advertisedEndpoints: [DirectSyncEndpoint]
    ) {
        self.protocolVersion = protocolVersion
        self.accessToken = accessToken
        self.deviceID = deviceID
        self.sourceID = sourceID
        self.serverName = serverName
        self.macAppVersion = macAppVersion
        self.advertisedEndpoints = advertisedEndpoints
    }
}

/// Authenticated response for `GET /api/v1/health`.
public struct DirectSyncHealthResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let protocolVersion: Int
    public let sourceID: String
    public let serverName: String
    public let generation: Int64
    public let serverTime: CompanionWireDate
    public let advertisedEndpoints: [DirectSyncEndpoint]

    public init(
        ok: Bool = true,
        protocolVersion: Int = DirectSyncProtocol.protocolVersion,
        sourceID: String,
        serverName: String,
        generation: Int64,
        serverTime: CompanionWireDate,
        advertisedEndpoints: [DirectSyncEndpoint]
    ) {
        self.ok = ok
        self.protocolVersion = protocolVersion
        self.sourceID = sourceID
        self.serverName = serverName
        self.generation = generation
        self.serverTime = serverTime
        self.advertisedEndpoints = advertisedEndpoints
    }
}

/// Lossless v4 snapshot bundle delivered by `GET /api/v1/snapshot` and SSE `event: snapshot`.
/// Carries the exact raw `CompanionManifest` bytes and per-provider `CompanionProviderPayload`
/// bytes produced at ladder level 0 so SHA-256 digests in the manifest verify against the
/// exact bytes received on iOS.
public struct DirectSyncSnapshotBundle: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let sourceID: String
    public let serverName: String
    public let generation: Int64
    public let generatedAt: CompanionWireDate
    /// Raw JSON bytes of `CompanionManifest` (active or disabled).
    public let manifestData: Data
    /// Raw JSON bytes of each `CompanionProviderPayload`, keyed by provider ID.
    public let providerPayloads: [String: Data]
    /// Latest check-now receipt (if any) so the phone sees progress without iCloud KVS.
    public let checkNowReceipt: CompanionReceipt?
    /// Current advertised endpoints so the phone learns new IPs or Tailscale Serve routes.
    public let advertisedEndpoints: [DirectSyncEndpoint]

    public init(
        protocolVersion: Int = DirectSyncProtocol.protocolVersion,
        sourceID: String,
        serverName: String,
        generation: Int64,
        generatedAt: CompanionWireDate,
        manifestData: Data,
        providerPayloads: [String: Data],
        checkNowReceipt: CompanionReceipt? = nil,
        advertisedEndpoints: [DirectSyncEndpoint] = []
    ) {
        self.protocolVersion = protocolVersion
        self.sourceID = sourceID
        self.serverName = serverName
        self.generation = generation
        self.generatedAt = generatedAt
        self.manifestData = manifestData
        self.providerPayloads = providerPayloads
        self.checkNowReceipt = checkNowReceipt
        self.advertisedEndpoints = advertisedEndpoints
    }
}

/// Body for `POST /api/v1/check-now`.
public struct DirectSyncCheckNowRequest: Codable, Equatable, Sendable {
    public let requestID: String
    public let deviceID: String
    public let requestedAt: CompanionWireDate

    public init(requestID: String, deviceID: String, requestedAt: CompanionWireDate) {
        self.requestID = requestID
        self.deviceID = deviceID
        self.requestedAt = requestedAt
    }
}

/// Response for `POST /api/v1/check-now`.
public struct DirectSyncCheckNowResponse: Codable, Equatable, Sendable {
    public let accepted: Bool
    public let receipt: CompanionReceipt?

    public init(accepted: Bool, receipt: CompanionReceipt?) {
        self.accepted = accepted
        self.receipt = receipt
    }
}

/// Structured error body returned by `DirectSyncServer` (`code` is a stable static category).
public struct DirectSyncErrorResponse: Codable, Equatable, Sendable {
    public let code: String
    public let message: String
    public let retryAfterSeconds: Int?

    public init(code: String, message: String, retryAfterSeconds: Int? = nil) {
        self.code = code
        self.message = message
        self.retryAfterSeconds = retryAfterSeconds
    }
}

/// Non-secret paired Mac metadata stored in the iOS App Group defaults (never holds the bearer
/// token, which lives exclusively in the iOS Keychain).
public struct DirectSyncPairedProfile: Codable, Equatable, Sendable {
    public let sourceID: String
    public let deviceID: String
    public var serverName: String
    public var endpoints: [DirectSyncEndpoint]
    public var preferredEndpointURL: String?
    public let pairedAt: Date
    public var lastSyncedAt: Date?
    public var lastRouteKind: DirectSyncRouteKind?

    public init(
        sourceID: String,
        deviceID: String,
        serverName: String,
        endpoints: [DirectSyncEndpoint],
        preferredEndpointURL: String? = nil,
        pairedAt: Date = Date(),
        lastSyncedAt: Date? = nil,
        lastRouteKind: DirectSyncRouteKind? = nil
    ) {
        self.sourceID = sourceID
        self.deviceID = deviceID
        self.serverName = serverName
        self.endpoints = Self.sortedDeduplicated(endpoints)
        self.preferredEndpointURL = preferredEndpointURL.map(DirectSyncEndpoint.normalizeBaseURL)
        self.pairedAt = pairedAt
        self.lastSyncedAt = lastSyncedAt
        self.lastRouteKind = lastRouteKind
    }

    /// Candidate endpoints ordered by route priority (`tailscaleHTTPS` > `tailscaleIP` > `lanIP`),
    /// promoting `preferredEndpointURL` only within its own route tier so a stale home LAN IP
    /// never precedes encrypted Tailscale routes on a foreign Wi-Fi (P1-1).
    public var orderedCandidateEndpoints: [DirectSyncEndpoint] {
        let sorted = Self.sortedDeduplicated(endpoints)
        guard let preferred = preferredEndpointURL,
            let index = sorted.firstIndex(where: { $0.baseURL == preferred })
        else { return sorted }
        var reordered = sorted
        let item = reordered.remove(at: index)
        let tierStart = reordered.firstIndex { $0.kind.priority >= item.kind.priority } ?? reordered.endIndex
        reordered.insert(item, at: tierStart)
        return reordered
    }

    /// The Mac's latest authenticated list replaces the saved routes, so an address it stopped
    /// advertising (Wi-Fi sharing off, a new LAN IP) drops off. The route the phone reached the
    /// Mac through in this same contact is always kept, so a Mac that momentarily advertises
    /// nothing never strands the phone and the list never ends empty.
    public mutating func applyAdvertisedEndpoints(
        _ advertised: [DirectSyncEndpoint],
        connectedThrough current: DirectSyncEndpoint
    ) {
        var combined = advertised
        if !combined.contains(where: { $0.baseURL == current.baseURL }) {
            combined.append(current)
        }
        endpoints = Self.sortedDeduplicated(combined)
    }

    public static func sortedDeduplicated(_ raw: [DirectSyncEndpoint]) -> [DirectSyncEndpoint] {
        var seen: Set<String> = []
        var unique: [DirectSyncEndpoint] = []
        for endpoint in raw where !endpoint.baseURL.isEmpty {
            let normalized = DirectSyncEndpoint(kind: endpoint.kind, baseURL: endpoint.baseURL)
            if seen.insert(normalized.baseURL).inserted {
                unique.append(normalized)
            }
        }
        return unique.sorted { lhs, rhs in
            if lhs.kind.priority != rhs.kind.priority {
                return lhs.kind.priority < rhs.kind.priority
            }
            return lhs.baseURL < rhs.baseURL
        }
    }
}

/// Summary of one paired device shown in Mac Settings > Direct Sync.
public struct DirectSyncPairedDeviceSummary: Codable, Equatable, Identifiable, Sendable {
    public let deviceID: String
    public let deviceName: String
    public let deviceModel: String
    public let pairedAt: Date
    public var lastSeenAt: Date?
    public var lastRouteKind: DirectSyncRouteKind?

    public var id: String { deviceID }

    public init(
        deviceID: String,
        deviceName: String,
        deviceModel: String,
        pairedAt: Date,
        lastSeenAt: Date? = nil,
        lastRouteKind: DirectSyncRouteKind? = nil
    ) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.deviceModel = deviceModel
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
        self.lastRouteKind = lastRouteKind
    }
}
