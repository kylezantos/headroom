import Foundation

/// Pairing code formatting, URL construction, QR payload extraction, and deep-link parsing.
/// Ported from T3 Code's MIT pairing contract (`apps/mobile/src/features/connection/pairing.ts`
/// and `packages/contracts` `PAIRING_CODE_ALPHABET`).
public enum DirectSyncPairingURL {
    /// No-ambiguity uppercase Crockford-style alphabet (omits `0`, `1`, `I`, `O`).
    public static let codeAlphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    public static let codeLength = 12

    public struct Parsed: Equatable, Sendable {
        public let host: String
        public let code: String

        public init(host: String, code: String) {
            self.host = host
            self.code = code
        }
    }

    public enum QRPayloadError: Error, Equatable, Sendable {
        case empty
    }

    /// Formats a 12-character code into readable `XXXX-XXXX-XXXX` groups for display.
    public static func formatCodeForDisplay(_ raw: String) -> String {
        let clean = normalizeCode(raw)
        guard clean.count == codeLength else { return clean }
        let chars = Array(clean)
        return "\(String(chars[0..<4]))-\(String(chars[4..<8]))-\(String(chars[8..<12]))"
    }

    /// Strips hyphens, spaces, and lowercases into canonical uppercase code characters.
    public static func normalizeCode(_ raw: String) -> String {
        raw.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// Builds `https://<host>/#token=<code>` (or `http://<ip>:<port>/#token=<code>` for IP literals).
    /// Token goes in the URL fragment `#token=` so it never travels in query strings or logs.
    public static func buildPairingURL(host: String, code: String) -> String {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return "" }
        let normalizedHostURL = normalizeHostURL(trimmedHost)
        guard !normalizedHostURL.isEmpty else { return "" }
        guard !trimmedCode.isEmpty else { return normalizedHostURL }

        guard var components = URLComponents(string: normalizedHostURL) else {
            return "\(normalizedHostURL)#token=\(trimmedCode)"
        }
        // Clear query so a pasted link cannot sneak another destination parameter.
        components.query = nil
        var fragmentItems = URLComponents()
        fragmentItems.queryItems = [URLQueryItem(name: "token", value: trimmedCode)]
        components.fragment = fragmentItems.percentEncodedQuery
        return components.string ?? "\(normalizedHostURL)#token=\(trimmedCode)"
    }

    /// Wraps a pairing URL into a `headroom://pair?pairingUrl=...` deep link for QR codes so
    /// scanning from the iOS Camera app opens Headroom directly into the Pair Mac sheet.
    public static func buildAppDeepLink(pairingURL: String) -> String {
        var components = URLComponents()
        components.scheme = DirectSyncProtocol.deepLinkScheme
        components.host = DirectSyncProtocol.deepLinkPairHost
        components.queryItems = [
            URLQueryItem(name: DirectSyncProtocol.deepLinkPairingURLParam, value: pairingURL)
        ]
        return components.string ?? pairingURL
    }

    /// Extracts the inner pairing URL from a scanned QR payload or `headroom://pair?...` deep link.
    public static func extractPairingURL(fromQRPayload payload: String) throws -> String {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw QRPayloadError.empty }

        if let deepLinkTarget = extractDeepLinkPairingURL(from: trimmed) {
            return deepLinkTarget
        }
        return trimmed
    }

    /// If `url` is a `headroom://pair?pairingUrl=...` deep link, returns the inner pairing URL.
    public static func extractDeepLinkPairingURL(from rawURL: String) -> String? {
        guard let components = URLComponents(string: rawURL),
            components.scheme?.lowercased() == DirectSyncProtocol.deepLinkScheme,
            components.host?.lowercased() == DirectSyncProtocol.deepLinkPairHost
        else { return nil }
        let value = components.queryItems?
            .first(where: { $0.name == DirectSyncProtocol.deepLinkPairingURLParam })?
            .value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    /// Parses a raw host, pairing URL (`#token=` or `?token=`), or `headroom://pair?pairingUrl=...`
    /// deep link into a normalized `(host, code)` pair.
    public static func parse(_ raw: String) -> Parsed {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Parsed(host: "", code: "") }

        let target = extractDeepLinkPairingURL(from: trimmed) ?? trimmed
        // Review #8: refused, not stripped, so no caller can show the name before the `@`.
        guard !carriesUserInfo(target) else { return Parsed(host: "", code: "") }
        let withScheme = target.contains("://") ? target : normalizeHostURL(target)

        guard var components = URLComponents(string: withScheme),
            let scheme = components.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let hostName = components.host, !hostName.isEmpty
        else {
            return Parsed(host: trimmed, code: "")
        }

        let fragmentCode = fragmentToken(from: components.fragment)
        let queryCode = components.queryItems?.first(where: { $0.name == "token" })?.value
        let code = (fragmentCode ?? queryCode ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        components.fragment = nil
        components.query = nil
        components.path = ""
        let normalizedHost = DirectSyncEndpoint.normalizeBaseURL(components.string ?? withScheme)
        return Parsed(host: normalizedHost, code: code)
    }

    /// Normalizes a bare host or `host:port` to `http://` for IP literals and `https://` for
    /// MagicDNS / hostnames.
    public static func normalizeHostURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !carriesUserInfo(trimmed) else { return "" }
        if trimmed.contains("://") {
            return DirectSyncEndpoint.normalizeBaseURL(trimmed)
        }
        // Extract hostname portion before optional `:port` or `/path` (preserving `[ipv6]`).
        let authority = trimmed.split(separator: "/", maxSplits: 1).first.map(String.init) ?? trimmed
        let hostOnly: String
        if authority.hasPrefix("["), let close = authority.firstIndex(of: "]") {
            hostOnly = String(authority[...close])
        } else if let colon = authority.lastIndex(of: ":"),
            authority[authority.startIndex..<colon].contains(":") == false
        {
            hostOnly = String(authority[..<colon])
        } else {
            hostOnly = authority
        }
        let scheme = TailscaleHostClassification.isIPLiteral(hostOnly) ? "http" : "https"
        return DirectSyncEndpoint.normalizeBaseURL("\(scheme)://\(trimmed)")
    }

    /// Infers the route kind from a base URL (used for manually typed hosts before `/api/v1/health`
    /// returns the server's authoritative advertised endpoints).
    public static func inferredRouteKind(for baseURL: String) -> DirectSyncRouteKind {
        guard let url = URL(string: normalizeHostURL(baseURL)), let host = url.host else {
            return .tailscaleIP
        }
        if url.scheme?.lowercased() == "https" {
            return .tailscaleHTTPS
        }
        switch TailscaleHostClassification.classifyPeer(host) {
        case .tailscaleIPv4, .tailscaleIPv6:
            return .tailscaleIP
        case .loopback, .lanPrivateIPv4, .lanUniqueLocalIPv6, .linkLocalIPv6:
            return .lanIP
        case .publicOrUnknown:
            return host.lowercased().hasSuffix(".ts.net") ? .tailscaleHTTPS : .lanIP
        }
    }

    /// Review #8: a host with a user or password (`http://trusted.ts.net@203.0.113.5`) reads as
    /// the name before the `@` but connects to the host after it.
    private static func carriesUserInfo(_ raw: String) -> Bool {
        let candidate = raw.contains("://") ? raw : "https://\(raw)"
        guard let components = URLComponents(string: candidate) else { return false }
        return components.user != nil || components.password != nil
    }

    private static func fragmentToken(from fragment: String?) -> String? {
        guard let fragment, !fragment.isEmpty else { return nil }
        var dummy = URLComponents()
        dummy.percentEncodedQuery = fragment
        return dummy.queryItems?.first(where: { $0.name == "token" })?.value
    }
}
