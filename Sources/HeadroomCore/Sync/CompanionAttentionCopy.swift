import Foundation

/// U4's fixed phone categories. No provider error, path or session-associated string
/// enters the wire value; Mac-owned session mapping is a separate integration.
public enum CompanionAttention: String, Codable, Equatable, Sendable, CaseIterable {
    case signInRequired, signInAgain, finishingSignIn, setupInProgress, workspaceApproval
    case cliMissing, cliUpdateRequired, allowSignInFile, signInFileUnreadable, signInStorageMismatch
    case externalToolsApproval, retrying, cliDiscoveryRetrying, setupScreenUnknown, neverOnboarded
    case accessDenied, setupFailed, setupBlocked, unknown

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .unknown
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Transport adds an explicit unknown marker without expanding the source spend enum.
public enum CompanionSpendAttention: String, Codable, Equatable, Sendable, CaseIterable {
    case missingKey, keyRejected, keyLacksAccess, setupRequired, retryable, unknown

    public init(_ attention: APISpendAttention) {
        switch attention {
        case .missingKey: self = .missingKey
        case .keyRejected: self = .keyRejected
        case .keyLacksAccess: self = .keyLacksAccess
        case .setupRequired: self = .setupRequired
        case .retryable: self = .retryable
        }
    }

    public var apiSpendAttention: APISpendAttention? {
        switch self {
        case .missingKey: .missingKey
        case .keyRejected: .keyRejected
        case .keyLacksAccess: .keyLacksAccess
        case .setupRequired: .setupRequired
        case .retryable: .retryable
        case .unknown: nil
        }
    }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .unknown
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Who reads a sync sentence, which decides the Mac it points at. The phone's "your Mac" is
/// the Mac that publishes. A mirroring Mac is itself "your Mac" and has no local recovery, so
/// its attention copy points at the host instead (mirror KTD7, plan open question on attention
/// wording) and its Direct Sync failures never read "iPhone". The phone's strings never change.
/// Lives here, not in `DirectSyncClient.swift`, because the widget extension compiles this file.
public enum CompanionAudience: Sendable, Equatable {
    case phone
    case mirroringMac

    fileprivate var mac: String {
        switch self {
        case .phone: "your Mac"
        case .mirroringMac: "your main Mac"
        }
    }

    fileprivate var leadingMac: String {
        switch self {
        case .phone: "Your Mac"
        case .mirroringMac: "Your main Mac"
        }
    }
}

/// Canonical phone-sync stale messages. Freshness/permanence stay caller-owned;
/// these functions accept only typed categories, never free-form source text.
public enum CompanionAttentionCopy {

    public static let generic = generic(for: .phone)

    public static func generic(for audience: CompanionAudience) -> String {
        "Needs attention on \(audience.mac)"
    }

    /// The generic sentence naming its provider ("Codex needs attention on your Mac"), for
    /// widget and Lock Screen VoiceOver (audit C2).
    public static func generic(providerName: String) -> String {
        "\(providerName) needs attention on your Mac"
    }

    public static func account(_ attention: CompanionAttention?, audience: CompanionAudience = .phone) -> String {
        let mac = audience.mac
        return switch attention {
        case .signInRequired: "Sign in on \(mac)"
        case .signInAgain: "Sign in again on \(mac)"
        case .finishingSignIn: "Finishing sign-in on \(mac)"
        case .setupInProgress: "Finish setup on \(mac)"
        // CA-P9: the CLI asks about a folder, so the phone says folder too.
        case .workspaceApproval: "Approve Headroom’s folder on \(mac)"
        case .cliMissing: "Install the official CLI on \(mac)"
        case .cliUpdateRequired: "Update the official CLI on \(mac)"
        case .allowSignInFile: "Allow Headroom to read sign-in data on \(mac)"
        case .signInFileUnreadable: "Sign-in data is unreadable on \(mac)"
        case .signInStorageMismatch: "Review where sign-in data is stored on \(mac)"
        case .externalToolsApproval: "Review the CLI’s external tools on \(mac)"
        // CA-P9: two sentences, no em dash, like the Mac's retry lines.
        case .retrying: "Couldn’t read usage. \(audience.leadingMac) will try again."
        case .cliDiscoveryRetrying: "\(audience.leadingMac) couldn’t find the official CLI. It will try again."
        case .setupScreenUnknown: "Review the official CLI’s setup screen on \(mac)"
        case .neverOnboarded: "Sign in to this account on \(mac)"
        case .accessDenied: "Review this account’s access on \(mac)"
        case .setupFailed: "Setup needs attention on \(mac)"
        case .setupBlocked: "Another account is being set up on \(mac)"
        case .unknown, nil: generic(for: audience)
        }
    }

    /// U8 (V12, spec-flow F3): the phone card names the account it is talking about, so the
    /// sign-in family reads "Sign in to Work on your Mac" where a stack holds several. The
    /// title is the name the Mac shows (KTD9), which is an email only when the user names
    /// accounts by email there; every other category keeps its canonical sentence.
    public static func account(
        _ attention: CompanionAttention?, title: String?, audience: CompanionAudience = .phone
    ) -> String {
        guard let title, !title.isEmpty else { return account(attention, audience: audience) }
        // "Sign in to Main on your main Mac" reads as a stutter, so a mirror drops the
        // default account's name and keeps every name the person chose.
        if audience == .mirroringMac, title.caseInsensitiveCompare("Main") == .orderedSame {
            return account(attention, audience: audience)
        }
        let mac = audience.mac
        switch attention {
        case .signInRequired, .neverOnboarded: return "Sign in to \(title) on \(mac)"
        case .signInAgain: return "Sign in to \(title) again on \(mac)"
        default: return account(attention, audience: audience)
        }
    }

    public static func spend(_ attention: CompanionSpendAttention?, audience: CompanionAudience = .phone) -> String {
        let mac = audience.mac
        return switch attention {
        case .missingKey, .setupRequired: "Set up API spend on \(mac)"
        case .keyRejected: "Replace the rejected key on \(mac)"
        case .keyLacksAccess: "Review the API key’s access on \(mac)"
        case .retryable: "Couldn’t read the amount. \(audience.leadingMac) will try again."
        case .unknown, nil: generic(for: audience)
        }
    }

    public static func spend(apiSpendAttention: APISpendAttention?) -> String {
        spend(apiSpendAttention.map(CompanionSpendAttention.init))
    }
}
