import Observation
import SwiftUI
import HeadroomCore

/// What the confirmation needs from the mirror manager. A protocol so tests can count
/// pairing calls without a network.
@MainActor
protocol MirrorPairingClient: AnyObject {
    var isExchangingPairing: Bool { get }
    /// The host this Mac mirrors now, nil when unpaired.
    var currentHost: MirrorPairingCurrentHost? { get }
    func pair(hostInput: String, code: String) async throws(MacMirrorPairingError)
}

struct MirrorPairingCurrentHost: Equatable {
    let name: String
    /// Normalized base URLs the current pairing knows for its host.
    let addresses: Set<String>
}

extension MacDirectSyncMirrorManager: MirrorPairingClient {
    var currentHost: MirrorPairingCurrentHost? {
        guard isPaired, let profile, let name = pairedMacName else { return nil }
        let urls = profile.endpoints.map(\.baseURL)
            + [profile.pairingEndpoint?.baseURL, profile.preferredEndpointURL].compactMap { $0 }
        return MirrorPairingCurrentHost(name: name, addresses: Set(urls.map(DirectSyncEndpoint.normalizeBaseURL)))
    }
}

/// Mirror KTD12 (R16, R17): a `headroom://pair` link opened on this Mac never pairs on
/// arrival. `AppDelegate.application(_:open:)` parks it here and Settings opens on Widgets &
/// iPhone to confirm it. The confirmation names the link's address: the host's name is only
/// known after the exchange, which spends the one-time code.
///
/// A link that does not parse, one that arrives while an exchange runs, and any link in a
/// session with no mirror manager (demos, harnesses, the XCTest host) park nothing and open
/// nothing. A newer link replaces a pending one.
@MainActor
@Observable
final class MirrorPairingConfirmation {
    static let shared = MirrorPairingConfirmation(client: { AppComposition.directSyncMirrorManager })

    struct Request: Identifiable, Equatable {
        let id: UUID
        /// The pairing link's normalized base URL.
        let address: String
        let code: String

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }

    private(set) var pending: Request?
    /// R17: the one error a confirmed link's failed exchange reports, shown in the Mirror
    /// another Mac tile until the next attempt.
    private(set) var failureMessage: String?

    @ObservationIgnored private let client: () -> (any MirrorPairingClient)?
    @ObservationIgnored private var settingsOpener: (() -> Void)?
    @ObservationIgnored private var opensSettingsWhenReady = false

    init(client: @escaping () -> (any MirrorPairingClient)?) {
        self.client = client
    }

    func receive(_ urls: [URL]) {
        guard let client = client(), !client.isExchangingPairing else { return }
        guard let request = urls.compactMap(Self.request(from:)).last else { return }
        pending = request
        openSettings()
    }

    /// The scene installs this once it can open windows. A link parked before then opens
    /// Settings now.
    func installSettingsOpener(_ opener: @escaping () -> Void) {
        settingsOpener = opener
        guard opensSettingsWhenReady else { return }
        opensSettingsWhenReady = false
        opener()
    }

    /// Runs the exchange for the request it is handed, not `pending`: the dialog's own
    /// dismissal (which clears `pending`) can land first.
    func confirm(_ request: Request) async {
        if pending?.id == request.id { pending = nil }
        guard let client = client() else { return }
        failureMessage = nil
        do throws(MacMirrorPairingError) {
            try await client.pair(hostInput: request.address, code: request.code)
        } catch {
            failureMessage = error.userMessage
        }
    }

    func cancel(_ request: Request) {
        if pending?.id == request.id { pending = nil }
    }

    /// The tile's own Pair Mac starts a new attempt.
    func clearFailure() { failureMessage = nil }

    func copy(for request: Request) -> MirrorPairingConfirmationCopy {
        MirrorPairingConfirmationCopy.make(address: request.address, currentHost: client()?.currentHost)
    }

    private func openSettings() {
        if let settingsOpener {
            settingsOpener()
        } else {
            opensSettingsWhenReady = true
        }
    }

    static func request(from url: URL) -> Request? {
        guard let pairingURL = DirectSyncPairingURL.extractDeepLinkPairingURL(from: url.absoluteString) else {
            return nil
        }
        // `parse` hands an unparseable link back with no code, so a missing code covers both.
        let parsed = DirectSyncPairingURL.parse(pairingURL)
        guard !DirectSyncPairingURL.normalizeCode(parsed.code).isEmpty else { return nil }
        return Request(id: UUID(), address: parsed.host, code: parsed.code)
    }
}

/// R16: what the confirmation says. Wording is provisional until the design and copy pass.
struct MirrorPairingConfirmationCopy: Equatable {
    let title: String
    let message: String
    let confirmLabel: String

    static func make(address: String, currentHost: MirrorPairingCurrentHost?) -> Self {
        guard let currentHost else {
            return Self(
                title: "Mirror another Mac?",
                message: "This Mac will show the usage of the Mac at \(address).",
                confirmLabel: "Pair Mac")
        }
        if currentHost.addresses.contains(address) {
            return Self(
                title: "Pair with \(currentHost.name) again?",
                message: "The link is for \(currentHost.name) at \(address), the Mac this Mac mirrors.",
                confirmLabel: "Pair Again")
        }
        // The address alone cannot prove the link is for a different Mac: one host has
        // several routes.
        return Self(
            title: "Mirror a different Mac?",
            message: "This Mac mirrors \(currentHost.name). Pairing with the Mac at \(address) replaces it if it is a different Mac.",
            confirmLabel: "Pair Mac")
    }
}

/// R18: the Mirror another Mac tile's two fields. A pasted link's code always wins; a
/// hand-typed code is used only with a bare host.
enum MirrorPairingInput {
    struct Submission: Equatable {
        let host: String
        let code: String
    }

    /// The code the code field takes when the link field changes, nil to leave it alone.
    static func linkCode(in text: String) -> String? {
        let parsed = DirectSyncPairingURL.parse(text)
        guard !parsed.code.isEmpty else { return nil }
        return DirectSyncPairingURL.formatCodeForDisplay(parsed.code)
    }

    static func submission(linkOrHost: String, typedCode: String) -> Submission? {
        let trimmed = linkOrHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parsed = DirectSyncPairingURL.parse(trimmed)
        let code = (parsed.code.isEmpty ? typedCode : parsed.code).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !DirectSyncPairingURL.normalizeCode(code).isEmpty else { return nil }
        return Submission(host: parsed.host.isEmpty ? trimmed : parsed.host, code: code)
    }
}

/// Draws the pending confirmation on the Settings root and moves Settings to Widgets &
/// iPhone, where the Mirror another Mac tile shows the outcome.
struct MirrorPairingConfirmationModifier: ViewModifier {
    let onRequest: () -> Void
    private let center = MirrorPairingConfirmation.shared

    func body(content: Content) -> some View {
        let request = center.pending
        content
            .onChange(of: request?.id, initial: true) { _, id in
                if id != nil { onRequest() }
            }
            .confirmationDialog(
                request.map { center.copy(for: $0).title } ?? "",
                isPresented: Binding(
                    get: { request != nil },
                    set: { if !$0, let request { center.cancel(request) } }
                ),
                titleVisibility: .visible,
                presenting: request
            ) { request in
                Button(center.copy(for: request).confirmLabel) {
                    Task { await center.confirm(request) }
                }
                Button("Cancel", role: .cancel) { center.cancel(request) }
            } message: { request in
                Text(center.copy(for: request).message)
            }
    }
}

extension View {
    func mirrorPairingConfirmation(onRequest: @escaping () -> Void) -> some View {
        modifier(MirrorPairingConfirmationModifier(onRequest: onRequest))
    }
}
