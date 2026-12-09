import SwiftUI

/// KTD22: the iPhone sync section — status, the manifest's age, the last check-now round trip
/// and exactly what syncs. No row ever shows the Mac's source ID.
struct SyncSection: View {
    let snapshot: CompanionResolvedSnapshot?
    let isDemoMode: Bool
    /// U9 hands this over once a check-now request finishes; until then the row is absent.
    let lastCheckNow: PhoneCheckNowRoundTrip?
    let now: Date
    var directSync: PhoneDirectSyncManager? = nil
    var onPairWithMac: (() -> Void)? = nil

    var body: some View {
        let status = PhoneSyncStatus(snapshot: snapshot, now: now)
        if let directSync {
            Section {
                LabeledContent("Status", value: directSync.state.settingsLabel)
                    .accessibilityIdentifier("headroom.settings.directSync.status")
                if let macName = directSync.pairedMacName {
                    LabeledContent("Mac", value: macName)
                        .accessibilityIdentifier("headroom.settings.directSync.mac")
                }
                if let route = directSync.activeRouteLabel {
                    LabeledContent("Route", value: route)
                        .accessibilityIdentifier("headroom.settings.directSync.route")
                }
                if let error = directSync.lastErrorMessage, directSync.state != .unpaired {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("headroom.settings.directSync.error")
                }
                if directSync.isPaired {
                    Button(directSync.isCheckingMac ? CompanionStatusCopy.checking : PhoneSettingsCopy.directSyncCheckMacButton) {
                        Task { _ = await directSync.checkMacNow() }
                    }
                    .disabled(directSync.isCheckingMac)
                    .accessibilityIdentifier("headroom.settings.directSync.checkMac")

                    if let onPairWithMac {
                        Button(PhoneSettingsCopy.directSyncSwitchButton) {
                            onPairWithMac()
                        }
                        .accessibilityIdentifier("headroom.settings.directSync.switchMac")
                    }

                    Button(PhoneSettingsCopy.directSyncUnpairButton, role: .destructive) {
                        Task { await directSync.unpair() }
                    }
                    .accessibilityIdentifier("headroom.settings.directSync.unpair")
                } else if let onPairWithMac {
                    Button(PhoneSettingsCopy.directSyncPairButton) {
                        onPairWithMac()
                    }
                    .accessibilityIdentifier("headroom.settings.directSync.pair")
                }
            } header: {
                Text(PhoneSettingsCopy.directSyncSectionTitle)
            } footer: {
                Text(directSync.isPaired
                    ? PhoneSettingsCopy.directSyncPairedFooter
                    : PhoneSettingsCopy.directSyncPrivacyFooter)
            }
        }

        Section {
            LabeledContent("Status", value: status.state)
                .accessibilityIdentifier("headroom.settings.sync.status")
            if isDemoMode {
                LabeledContent("Source", value: "Sample data")
            }
            if let lastUpdate = status.lastUpdate {
                LabeledContent("Last update", value: lastUpdate)
                    .accessibilityIdentifier("headroom.settings.sync.lastUpdate")
            }
            if let dimmedLine = status.dimmedLine {
                // KTD15: the same sentence the Usage screen and widgets show once the Mac goes
                // quiet. Neutral ink (R4).
                Text(dimmedLine)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("headroom.settings.sync.dimmed")
            }
            if let lastCheckNow {
                LabeledContent("Last check", value: lastCheckNow.text(now: now))
            }
        } header: {
            Text("iPhone sync")
        } footer: {
            Text(PhoneSettingsCopy.managedOnMac)
        }

        Section {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(PhoneSettingsCopy.whatSyncs, id: \.self) { item in
                    Text(item)
                }
            }
            .font(.subheadline)
            .padding(.vertical, 2)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("headroom.settings.whatSyncs")
        } header: {
            Text("What syncs through your iCloud")
        } footer: {
            Text(PhoneSettingsCopy.whatSyncsFooter)
        }
    }
}
