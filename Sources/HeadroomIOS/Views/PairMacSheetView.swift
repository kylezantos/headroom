import SwiftUI
import VisionKit

/// Pair-with-Mac sheet for Direct Sync over Tailscale or opt-in local network (R6, KTD5, P0-2, P1-15).
///
/// Supports QR code scanning via VisionKit (`DataScannerViewController`), deep-link prefill
/// (`headroom://pair?pairingUrl=...`, requiring explicit user confirmation), and manual host +
/// code entry with automatic `#token=` URL splitting. Strictly neutral ink (zero system blue).
struct PairMacSheetView: View {
    let directSync: PhoneDirectSyncManager
    var initialPairingURL: String? = nil
    var onPaired: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    @State private var hostInput: String = ""
    @State private var codeInput: String = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @State private var showScanner = false
    @State private var didApplyInitialURL = false

    private var canPair: Bool {
        !isSubmitting
            && !hostInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !DirectSyncPairingURL.normalizeCode(codeInput).isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                qrScannerSection
                manualEntrySection
                privacySection
            }
            .navigationTitle(PhoneSettingsCopy.pairSheetTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("headroom.pair.cancel")
                }
            }
        }
        .tint(PhoneControlStyle.tint)
        .onAppear {
            applyInitialURLIfNeeded()
        }
    }

    // MARK: - Sections

    private var qrScannerSection: some View {
        Section {
            if showScanner, DataScannerViewController.isSupported, DataScannerViewController.isAvailable {
                DirectSyncQRScannerRepresentable { scanned in
                    handleScannedPayload(scanned)
                }
                .frame(height: 220)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
                .accessibilityIdentifier("headroom.pair.scanner")
            } else {
                Button {
                    if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                        showScanner = true
                    } else {
                        errorMessage = PhoneSettingsCopy.pairScannerUnavailable
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(.title3)
                            .foregroundStyle(.primary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(PhoneSettingsCopy.pairScanQRTitle)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(PhoneSettingsCopy.pairScanQRSubtitle)
                                .font(.caption)
                                .foregroundStyle(ProviderStyle.secondaryText(scheme: scheme))
                        }
                    }
                    .padding(.vertical, 4)
                }
                .accessibilityIdentifier("headroom.pair.scanButton")
            }
        } header: {
            Text("QR code")
        }
    }

    private var manualEntrySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(PhoneSettingsCopy.pairAddressLabel)
                    .font(.caption)
                    .foregroundStyle(ProviderStyle.secondaryText(scheme: scheme))
                TextField("my-mac.tailnet.ts.net or 100.x.y.z:48712", text: $hostInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(.URL)
                    .font(.system(.body, design: .monospaced))
                    .accessibilityIdentifier("headroom.pair.hostField")
                    .onChange(of: hostInput) { _, newValue in
                        handleHostChange(newValue)
                    }
            }
            .padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 6) {
                Text(PhoneSettingsCopy.pairCodeLabel)
                    .font(.caption)
                    .foregroundStyle(ProviderStyle.secondaryText(scheme: scheme))
                TextField("XXXX-XXXX-XXXX", text: $codeInput)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled(true)
                    .font(.system(.body, design: .monospaced))
                    .accessibilityIdentifier("headroom.pair.codeField")
                    .onChange(of: codeInput) { _, _ in
                        errorMessage = nil
                    }
            }
            .padding(.vertical, 2)

            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(ProviderStyle.secondaryText(scheme: scheme))
                    .accessibilityIdentifier("headroom.pair.error")
            }

            Button {
                Task { await submitPair() }
            } label: {
                HStack {
                    Spacer()
                    Text(isSubmitting ? PhoneSettingsCopy.pairSubmittingTitle : PhoneSettingsCopy.pairSubmitTitle)
                        .font(.body.weight(.semibold))
                    Spacer()
                }
                .padding(.vertical, 4)
            }
            .disabled(!canPair)
            .accessibilityIdentifier("headroom.pair.submit")
        } header: {
            Text("Direct address")
        } footer: {
            Text(PhoneSettingsCopy.pairDirectFooter)
        }
    }

    private var privacySection: some View {
        Section {
            Text(PhoneSettingsCopy.directSyncPrivacyFooter)
                .font(.footnote)
                .foregroundStyle(ProviderStyle.secondaryText(scheme: scheme))
        }
    }

    // MARK: - Actions

    private func applyInitialURLIfNeeded() {
        guard !didApplyInitialURL, let initialPairingURL, !initialPairingURL.isEmpty else { return }
        didApplyInitialURL = true
        let parsed = DirectSyncPairingURL.parse(initialPairingURL)
        hostInput = parsed.host
        codeInput = parsed.code
    }

    private func handleHostChange(_ value: String) {
        errorMessage = nil
        let parsed = DirectSyncPairingURL.parse(value)
        // Wait until a complete 12-char code is present so typing `#token=...` character by
        // character doesn't strip the token prefix after the first keystroke.
        if DirectSyncPairingURL.normalizeCode(parsed.code).count >= DirectSyncPairingURL.codeLength {
            hostInput = parsed.host
            codeInput = parsed.code
        }
    }

    private func handleScannedPayload(_ payload: String) {
        do {
            let pairingURL = try DirectSyncPairingURL.extractPairingURL(fromQRPayload: payload)
            let parsed = DirectSyncPairingURL.parse(pairingURL)
            guard !parsed.host.isEmpty else {
                errorMessage = PhoneSettingsCopy.pairInvalidQR
                return
            }
            hostInput = parsed.host
            codeInput = parsed.code
            showScanner = false
            errorMessage = nil
        } catch {
            errorMessage = PhoneSettingsCopy.pairInvalidQR
        }
    }

    private func submitPair() async {
        guard canPair else { return }
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
            try await directSync.pair(hostInput: hostInput, code: codeInput)
            onPaired()
            dismiss()
        } catch let error as DirectSyncClientError {
            errorMessage = error.userMessage
        } catch {
            errorMessage = DirectSyncClientError.unreachable(error.localizedDescription).userMessage
        }
    }
}

/// VisionKit QR code scanner wrapped cleanly for SwiftUI (P2-7).
private struct DirectSyncQRScannerRepresentable: UIViewControllerRepresentable {
    let onScan: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onScan: onScan)
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: false)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: DataScannerViewController, coordinator: Coordinator) {
        uiViewController.stopScanning()
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let onScan: (String) -> Void
        private var delivered = false

        init(onScan: @escaping (String) -> Void) {
            self.onScan = onScan
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !delivered else { return }
            for item in addedItems {
                if case .barcode(let barcode) = item, let payload = barcode.payloadStringValue {
                    delivered = true
                    dataScanner.stopScanning()
                    onScan(payload)
                    return
                }
            }
        }
    }
}
