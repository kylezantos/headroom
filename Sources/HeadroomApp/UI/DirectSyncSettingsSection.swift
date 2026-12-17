import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import HeadroomCore
import SwiftUI

/// Direct Sync (Tailscale & opt-in LAN) section in Settings › Widgets & iPhone (R1, R4, R5).
/// Follows `DESIGN.md` rule 9: flat tile chrome, neutral ink, sentence case labels, Title Case buttons.
struct DirectSyncSettingsSection: View {
    let store: UsageStore
    @State private var showPairingSheet = false
    @State private var copiedEndpointID: String?

    private static let subOptionIndent: CGFloat = 20

    var body: some View {
        if let coordinator = store.directSyncCoordinator {
            content(coordinator)
        } else {
            VStack(alignment: .leading, spacing: SettingsMetrics.labelToControl) {
                SettingsHelpText(text: "Direct sync over Tailscale is inactive in demo or test sessions.")
            }
        }
    }

    @ViewBuilder
    private func content(_ coordinator: DirectSyncCoordinator) -> some View {
        @Bindable var coordinator = coordinator
        VStack(alignment: .leading, spacing: SettingsMetrics.withinGroup) {
            VStack(alignment: .leading, spacing: SettingsMetrics.labelToControl) {
                SettingsSwitchRow(title: "Share over Tailscale", isOn: $coordinator.isEnabled)
                    .disabled(store.isMirroring)
                SettingsHelpText(
                    text: store.isMirroring
                        ? "Unavailable while this Mac is mirroring another Mac."
                        : "Streams usage directly to your paired iPhone or another Mac over Tailscale without iCloud. No credentials ever leave this Mac.")
            }

            if coordinator.isEnabled, !store.isMirroring {
                VStack(alignment: .leading, spacing: SettingsMetrics.withinGroup) {
                    statusLine(coordinator)

                    VStack(alignment: .leading, spacing: SettingsMetrics.labelToControl) {
                        Toggle("Use Tailscale Serve HTTPS", isOn: $coordinator.tailscaleServeEnabled)
                        SettingsHelpText(
                            text: coordinator.tailscaleDiagnostic?.userMessage
                                ?? "Publishes a private HTTPS address on your tailnet (*.ts.net).")
                        if coordinator.tailscaleServeEnabled,
                           coordinator.tailscaleDiagnostic == .portConflict || coordinator.tailscaleServePort != DirectSyncProtocol.defaultTailscaleServePort
                        {
                            HStack(spacing: SettingsMetrics.withinGroup) {
                                Text("Serve port: \(coordinator.tailscaleServePort)")
                                    .font(SettingsType.help.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                if coordinator.tailscaleDiagnostic == .portConflict {
                                    let fallbackPort = DirectSyncProtocol.fallbackTailscaleServePort(after: coordinator.tailscaleServePort)
                                    Button("Use Port \(fallbackPort)") {
                                        coordinator.tailscaleServePort = fallbackPort
                                    }
                                    .controlSize(.small)
                                } else if coordinator.tailscaleServePort != DirectSyncProtocol.defaultTailscaleServePort {
                                    Button("Reset to \(DirectSyncProtocol.defaultTailscaleServePort)") {
                                        coordinator.tailscaleServePort = DirectSyncProtocol.defaultTailscaleServePort
                                    }
                                    .controlSize(.small)
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: SettingsMetrics.labelToControl) {
                        Toggle("Allow local network (Wi-Fi)", isOn: $coordinator.allowLAN)
                        SettingsHelpText(
                            text: "Uses unencrypted HTTP on your current Wi-Fi. Leave off on public or shared networks.")
                    }

                    if !coordinator.advertisedEndpoints.isEmpty {
                        endpointsBlock(coordinator)
                    }

                    HStack(spacing: SettingsMetrics.withinGroup) {
                        Button("Pair Device") {
                            showPairingSheet = true
                        }
                        .controlSize(.small)
                        .disabled(!coordinator.serverState.isRunning || coordinator.advertisedEndpoints.isEmpty)

                        Button("Refresh Routes") {
                            Task { await coordinator.refreshNetworkPolicy() }
                        }
                        .controlSize(.small)
                    }

                    if !coordinator.pairedDevices.isEmpty {
                        pairedDevicesBlock(coordinator)
                    }
                }
                .padding(.leading, Self.subOptionIndent)
            }
        }
        .sheet(isPresented: $showPairingSheet) {
            DirectSyncPairingSheet(coordinator: coordinator)
        }
    }

    @ViewBuilder
    private func statusLine(_ coordinator: DirectSyncCoordinator) -> some View {
        switch coordinator.serverState {
        case .stopped:
            SettingsHelpText(text: "Direct sync server is stopped.")
        case .starting:
            SettingsHelpText(text: "Starting direct sync server…")
        case .running(let port):
            if coordinator.advertisedEndpoints.isEmpty {
                SettingsHelpText(
                    text: "Listening on port \(port). Start Tailscale or allow local network to advertise a route.")
            } else if let published = coordinator.lastPublishedAt {
                let time = published.formatted(date: .omitted, time: .shortened)
                SettingsHelpText(text: "Listening on port \(port) · Last pushed at \(time).")
            } else {
                SettingsHelpText(text: "Listening on port \(port) · Ready to pair.")
            }
        case .failed(.portInUse):
            SettingsHelpText(text: "Couldn’t start direct sync. Another app is using its port.")
        case .failed(.couldNotStart):
            SettingsHelpText(text: "Couldn’t start direct sync. Turn it off and on again to retry.")
        }
    }

    private func endpointsBlock(_ coordinator: DirectSyncCoordinator) -> some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.labelToStackedControl) {
            SettingsGroupLabel("Advertised routes")
            ForEach(coordinator.advertisedEndpoints) { endpoint in
                HStack(spacing: SettingsMetrics.withinGroup) {
                    Text(endpoint.kind.detailedLabel)
                        .font(SettingsType.help)
                        .foregroundStyle(.secondary)
                        .frame(width: 96, alignment: .leading)
                    Text(endpoint.baseURL)
                        .font(SettingsType.help.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button(copiedEndpointID == endpoint.id ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(endpoint.baseURL, forType: .string)
                        copiedEndpointID = endpoint.id
                    }
                    // CA-S10: small, the switches' height, so the trailing column shares one size.
                    .controlSize(.small)
                }
            }
        }
    }

    private func pairedDevicesBlock(_ coordinator: DirectSyncCoordinator) -> some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.labelToStackedControl) {
            SettingsGroupLabel("Paired devices")
            ForEach(coordinator.pairedDevices) { device in
                HStack(spacing: SettingsMetrics.withinGroup) {
                    // The account rows' two-line grammar: 13pt name, help-style second line.
                    VStack(alignment: .leading, spacing: 1) {
                        Text(device.deviceName)
                            .font(.system(size: 13))
                        Text(deviceSubtitle(device))
                            .font(SettingsType.help)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button("Revoke") {
                        coordinator.revokeDevice(deviceID: device.deviceID)
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private func deviceSubtitle(_ device: DirectSyncPairedDeviceSummary) -> String {
        var parts: [String] = []
        if let route = device.lastRouteKind {
            parts.append(route.shortLabel)
        }
        if let seen = device.lastSeenAt {
            parts.append("Last seen \(seen.formatted(date: .abbreviated, time: .shortened))")
        } else {
            parts.append("Paired \(device.pairedAt.formatted(date: .abbreviated, time: .shortened))")
        }
        return parts.joined(separator: " · ")
    }
}

/// Interactive QR code + manual pairing code sheet (R4, R5, P1-1).
/// Mints a single-use 5-minute pairing grant on open and revokes any unused grant on close.
struct DirectSyncPairingSheet: View {
    let coordinator: DirectSyncCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var selectedEndpointID: String?
    @State private var copiedLink = false
    @State private var initialPairSuccessCounter = 0
    @State private var didPairDevice = false

    private static let qrSize: CGFloat = 196

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            let endpoint = selectedEndpoint
            let grant = coordinator.activeGrant
            let qrPayload = coordinator.activeQRCodePayload(for: endpoint)
            let pairingURL = coordinator.activePairingURL(for: endpoint)

            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Pair Device")
                        .font(.headline)
                    Spacer()
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }

                if didPairDevice {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Device paired", systemImage: "checkmark.circle")
                            .font(.title3.weight(.semibold))
                        Text("Usage is now streaming directly to your paired device.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 24)
                } else {
                    Text("Scan this code in Headroom on your iPhone, or copy the pairing link to pair another Mac.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    if coordinator.advertisedEndpoints.count > 1 {
                        Picker("Route", selection: Binding(
                            get: { selectedEndpointID ?? coordinator.advertisedEndpoints.first?.id ?? "" },
                            set: { selectedEndpointID = $0 }
                        )) {
                            ForEach(coordinator.advertisedEndpoints) { item in
                                Text("\(item.kind.detailedLabel) — \(item.baseURL)")
                                    .tag(item.id)
                            }
                        }
                        .controlSize(.small)
                    }

                    HStack(alignment: .center, spacing: 18) {
                        qrView(payload: qrPayload)
                        VStack(alignment: .leading, spacing: 10) {
                            if let endpoint {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Address")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text(endpoint.baseURL)
                                        .font(.system(size: 12, design: .monospaced))
                                        .textSelection(.enabled)
                                }
                            }
                            if let grant, !grant.isExpired(at: timeline.date) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("One-time code")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text(grant.formattedCode)
                                        .font(.system(size: 15, weight: .semibold, design: .monospaced))
                                        .textSelection(.enabled)
                                }
                                Text(expiryText(expiresAt: grant.expiresAt, now: timeline.date))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            } else {
                                Text("Code expired. Generate a new code to pair.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            HStack(spacing: 8) {
                                Button(copiedLink ? "Copied Link" : "Copy Link") {
                                    if let pairingURL {
                                        NSPasteboard.general.clearContents()
                                        // A link another Mac can click: the `headroom://` form opens Headroom's
                                        // confirmation there; the plain form would open a browser.
                                        NSPasteboard.general.setString(
                                            DirectSyncPairingURL.buildAppDeepLink(pairingURL: pairingURL), forType: .string)
                                        copiedLink = true
                                    }
                                }
                                .disabled(pairingURL == nil)
                                .controlSize(.small)

                                Button("New Code") {
                                    copiedLink = false
                                    coordinator.mintPairingGrant()
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(20)
            .frame(width: 480)
        }
        .onAppear {
            initialPairSuccessCounter = coordinator.pairSuccessCounter
            selectedEndpointID = coordinator.advertisedEndpoints.first?.id
            coordinator.mintPairingGrant()
        }
        .onDisappear {
            coordinator.clearActiveGrant()
        }
        .onChange(of: coordinator.pairSuccessCounter) { _, newValue in
            if newValue > initialPairSuccessCounter {
                didPairDevice = true
            }
        }
    }

    private var selectedEndpoint: DirectSyncEndpoint? {
        if let id = selectedEndpointID,
            let match = coordinator.advertisedEndpoints.first(where: { $0.id == id })
        {
            return match
        }
        return coordinator.advertisedEndpoints.first
    }

    @ViewBuilder
    private func qrView(payload: String?) -> some View {
        if let payload, let nsImage = DirectSyncQRCode.makeImage(for: payload, size: Self.qrSize) {
            Image(nsImage: nsImage)
                .interpolation(.none)
                .resizable()
                .frame(width: Self.qrSize, height: Self.qrSize)
                .padding(10)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityLabel("Pairing QR code")
        } else {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.secondary.opacity(0.1))
                .frame(width: Self.qrSize + 20, height: Self.qrSize + 20)
                .overlay {
                    Text("No active route")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
        }
    }

    private func expiryText(expiresAt: Date, now: Date) -> String {
        let remaining = max(0, Int(expiresAt.timeIntervalSince(now).rounded(.down)))
        let minutes = remaining / 60
        let seconds = remaining % 60
        return String(format: "Expires in %d:%02d", minutes, seconds)
    }
}

/// CoreImage QR code generator with crisp pixel scaling for iPhone camera scanning.
enum DirectSyncQRCode {
    static func makeImage(for text: String, size: CGFloat) -> NSImage? {
        guard let data = text.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scale = max(1, floor(size / max(1, output.extent.width)))
        let transformed = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext(options: nil)
        guard let cgImage = context.createCGImage(transformed, from: transformed.extent) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: size, height: size))
    }
}

/// Mirror R6, R17: the tile's one message line. A revocation sets both the store's
/// notice and the manager's error; the notice speaks for both, so dismissing it leaves no
/// second copy of the same why. A newer pairing attempt's own error wins.
enum MirrorTileMessage: Equatable {
    case none
    case error(String)
    case revocation(String)

    static func resolve(
        localError: String?,
        linkFailure: String?,
        managerError: String?,
        managerState: MacDirectSyncMirrorState,
        notice: MirrorRevocationNotice?
    ) -> MirrorTileMessage {
        if let message = localError ?? linkFailure, !message.isEmpty { return .error(message) }
        if let notice { return .revocation(MirrorCopy.revocationNotice(hostName: notice.hostName)) }
        guard managerState != .revoked, let managerError, !managerError.isEmpty else { return .none }
        return .error(managerError)
    }
}

/// The mirror mode tile in Settings › Widgets & iPhone ("Mirror another Mac").
/// Lets a secondary or travel Mac mirror every provider, account, and API spend row from a host
/// Mac over Tailscale without signing into any local CLIs or copying credentials.
struct DirectSyncMirrorSettingsSection: View {
    let store: UsageStore
    @State private var hostOrLinkInput = ""
    @State private var codeInput = ""
    @State private var isPairing = false
    @State private var errorMessage: String?
    private let pairingLinks = MirrorPairingConfirmation.shared

    var body: some View {
        if let manager = store.directSyncMirrorManager {
            content(manager)
        } else {
            SettingsHelpText(text: MacMirrorPairingError.unavailable.userMessage)
        }
    }

    private func content(_ manager: MacDirectSyncMirrorManager) -> some View {
        let paired: MirrorSettingsTileBody.Paired? = if manager.isPaired, let profile = manager.profile {
            MirrorSettingsTileBody.Paired(
                serverName: profile.serverName, state: manager.state,
                lastSyncedAt: profile.lastSyncedAt, isCheckingMac: manager.isCheckingMac)
        } else {
            nil
        }
        return MirrorSettingsTileBody(
            paired: paired,
            // R17: a failed link keeps the current pairing; its one error shows there too.
            message: MirrorTileMessage.resolve(
                localError: paired == nil ? errorMessage : nil,
                linkFailure: pairingLinks.failureMessage,
                managerError: manager.lastErrorMessage,
                managerState: manager.state,
                notice: store.mirrorRevocationNotice),
            hostOrLinkInput: $hostOrLinkInput,
            codeInput: $codeInput,
            // A confirmed pairing link runs its exchange outside this tile.
            isPairing: isPairing || manager.isExchangingPairing,
            canSubmitPairing: canSubmitPairing,
            onCheckMac: { Task { _ = await manager.checkMacNow() } },
            onStopMirroring: { Task { await manager.unpair() } },
            onPair: { submitPairing(manager: manager) },
            onDismissNotice: { store.dismissMirrorRevocationNotice() })
    }

    private var canSubmitPairing: Bool {
        MirrorPairingInput.submission(linkOrHost: hostOrLinkInput, typedCode: codeInput) != nil
    }

    private func submitPairing(manager: MacDirectSyncMirrorManager) {
        guard let submission = MirrorPairingInput.submission(linkOrHost: hostOrLinkInput, typedCode: codeInput) else {
            return
        }
        isPairing = true
        errorMessage = nil
        pairingLinks.clearFailure()
        Task {
            do throws(MacMirrorPairingError) {
                try await manager.pair(hostInput: submission.host, code: submission.code)
                hostOrLinkInput = ""
                codeInput = ""
            } catch {
                errorMessage = error.userMessage
            }
            isPairing = false
        }
    }
}

/// Mirror R25: the Mirror another Mac tile's drawing, every input handed in, so the
/// render harness poses each state without a mirror manager. `DirectSyncMirrorSettingsSection`
/// feeds it from the manager.
struct MirrorSettingsTileBody: View {
    struct Paired: Equatable {
        let serverName: String
        let state: MacDirectSyncMirrorState
        let lastSyncedAt: Date?
        let isCheckingMac: Bool
    }

    let paired: Paired?
    let message: MirrorTileMessage
    @Binding var hostOrLinkInput: String
    @Binding var codeInput: String
    let isPairing: Bool
    let canSubmitPairing: Bool
    var onCheckMac: () -> Void = {}
    var onStopMirroring: () -> Void = {}
    var onPair: () -> Void = {}
    var onDismissNotice: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.withinGroup) {
            if let paired {
                VStack(alignment: .leading, spacing: SettingsMetrics.labelToControl) {
                    HStack(alignment: .firstTextBaseline, spacing: SettingsMetrics.withinGroup) {
                        Text(paired.serverName)
                            .font(SettingsType.groupLabel)
                        Spacer(minLength: SettingsMetrics.withinGroup)
                        Text(MirrorCopy.connectionState(paired.state, hostName: paired.serverName))
                            .font(SettingsType.help)
                            .foregroundStyle(.secondary)
                    }
                    if let synced = paired.lastSyncedAt {
                        SettingsHelpText(
                            text: "Mirroring all accounts and usage from \(paired.serverName). Last synced \(synced.formatted(date: .omitted, time: .shortened)).")
                    } else {
                        SettingsHelpText(text: "Mirroring all accounts and usage from \(paired.serverName). Nothing is signed in on this Mac.")
                    }
                    messageLine
                }

                HStack(spacing: SettingsMetrics.withinGroup) {
                    Button(paired.isCheckingMac ? "Checking…" : "Check Mac", action: onCheckMac)
                        .controlSize(.small)
                        .disabled(paired.isCheckingMac)

                    Button("Stop Mirroring", action: onStopMirroring)
                        .controlSize(.small)
                }
            } else {
                VStack(alignment: .leading, spacing: SettingsMetrics.labelToControl) {
                    SettingsHelpText(
                        text: "Mirror all providers and accounts from your main Mac, over Tailscale or your local network, without signing in on this Mac. Open Pair Device on your main Mac, then paste its pairing link or enter its address and code.")
                }

                VStack(alignment: .leading, spacing: SettingsMetrics.withinGroup) {
                    TextField("Pairing link or host (e.g. http://100.x.y.z:48712)", text: $hostOrLinkInput)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: hostOrLinkInput) { _, newValue in
                            if let code = MirrorPairingInput.linkCode(in: newValue) { codeInput = code }
                        }

                    HStack(spacing: SettingsMetrics.withinGroup) {
                        TextField("One-time code (if not in link)", text: $codeInput)
                            .textFieldStyle(.roundedBorder)
                            // Monospaced so the code's characters read apart; 12pt as the Pair Device sheet's address.
                            .font(.system(size: 12, design: .monospaced))
                        Button(isPairing ? "Pairing…" : "Pair Mac", action: onPair)
                            .controlSize(.regular)
                            .disabled(!canSubmitPairing || isPairing)
                    }
                }

                messageLine
            }
        }
    }

    @ViewBuilder
    private var messageLine: some View {
        switch message {
        case .none:
            EmptyView()
        case .error(let message):
            SettingsHelpText(text: message)
        case .revocation(let message):
            HStack(alignment: .firstTextBaseline, spacing: SettingsMetrics.withinGroup) {
                SettingsHelpText(text: message)
                Spacer(minLength: SettingsMetrics.withinGroup)
                Button("Dismiss", action: onDismissNotice)
                    .controlSize(.small)
            }
        }
    }
}
