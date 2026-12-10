import Foundation

/// WCW4: every state a widget can show instead of usage, and the exact words for it.
///
/// The two hosts had written their own copy for the same nine situations, in two different
/// voices — title case on one side, a sentence fragment on the other, "Waiting for Mac data"
/// versus "No data yet". Keeping the strings in Core means the words are reviewable and
/// testable in one place, and a status card is the same object on a Mac tile and an iPhone
/// tile. Sentence case throughout; the message always names the one action that fixes it.
///
/// Not localised this round (recorded in the plan's "Not in this round").
public enum WidgetStatusState: Sendable, Equatable, CaseIterable {
    /// The Mac app has never written a snapshot (no container file yet).
    case macSetupNeeded
    /// The snapshot on disk is newer than this widget build can read.
    case macIncompatibleSchema
    /// The user turned "Share data with widgets" off.
    case macDisabled
    /// Sharing is on and the file exists, but no provider has been read yet.
    case macPending
    /// The Mac is not syncing to iPhone.
    case iosDisabled
    /// iCloud is off for Headroom on this iPhone.
    case iosSetupNeeded
    /// Sync is on, iCloud is on, and nothing has arrived yet.
    case iosWaitingForMac
    /// A payload arrived but could not be decoded.
    case iosCorrupt
    /// The payload's schema is newer than this build can read.
    case iosIncompatibleSchema
    /// Audit B3: sharing or sync is on, but every subscription provider is switched off on the
    /// Mac (a spend-only setup). Both the Mac and the phone widgets show it.
    case noSubscriptions

    public var title: String {
        switch self {
        case .macSetupNeeded: "No usage yet"
        case .macIncompatibleSchema: "Update Headroom"
        case .macDisabled: "Widgets are off"
        case .macPending: "Not checked yet"
        case .iosDisabled: "Sync is off"
        case .iosSetupNeeded: "iCloud is off"
        case .iosWaitingForMac: "Waiting for your Mac"
        case .iosCorrupt: "Couldn’t read the data"
        case .iosIncompatibleSchema: "Update Headroom"
        case .noSubscriptions: CompanionCardCopy.noSubscriptionsTitle
        }
    }

    public var message: String {
        switch self {
        case .macSetupNeeded: "Open Headroom on this Mac to send usage to widgets."
        case .macIncompatibleSchema: "This widget needs a newer version of the app."
        case .macDisabled: "Turn on Share data with widgets in Headroom Settings."
        case .macPending: "Open Headroom to take the first reading."
        case .iosDisabled: "Turn on Sync usage to iPhone in Headroom on your Mac."
        // D1 (copy audit 08): one instruction for both causes, signed out of iCloud or
        // iCloud off for Headroom; the app's status screen and Siri read the same words.
        case .iosSetupNeeded:
            "Sign in to iCloud with your Mac’s Apple Account and turn it on for Headroom in Settings."
        case .iosWaitingForMac: "Open Headroom on your Mac to send a reading."
        case .iosCorrupt: "Open Headroom on your Mac and choose Check Now."
        case .iosIncompatibleSchema: "Update the app on your Mac and iPhone."
        case .noSubscriptions: CompanionCardCopy.noSubscriptionsAction
        }
    }

    /// R9 (2026-10-04 Lock Screen plan): one word in the circle's caption slot.
    public var lockScreenWord: String {
        switch self {
        case .macSetupNeeded, .iosSetupNeeded: "Setup"
        case .macPending, .iosWaitingForMac: "Waiting"
        case .macDisabled, .iosDisabled: "Off"
        case .iosCorrupt: "Unreadable"
        case .macIncompatibleSchema, .iosIncompatibleSchema: "Update"
        case .noSubscriptions: "None"
        }
    }

    /// WCW4: the fallback vessel mark, 0…1. KTD15's waiting states use `loadingPlaceholder`
    /// instead; other states keep the neutral mark without implying a usage value.
    public var vesselFill: Double {
        switch self {
        case .macPending, .iosWaitingForMac: 0
        case .macSetupNeeded, .macIncompatibleSchema, .macDisabled,
             .iosDisabled, .iosSetupNeeded, .iosCorrupt, .iosIncompatibleSchema, .noSubscriptions: 0.46
        }
    }
}

public extension WidgetStatusState {
    /// Audit B3: the status an enabled envelope shows in place of its styled body. An empty
    /// provider list with sync on means the Mac tracks no subscription (sync off arrives as a
    /// disabled envelope, which the hosts route first), so the tile says that rather than
    /// drawing nothing. A non-empty list draws as usage: a provider it lacks is not this state.
    static func content(_ envelope: WidgetSnapshotEnvelope) -> WidgetStatusState? {
        envelope.status == .enabled && envelope.providers.isEmpty ? .noSubscriptions : nil
    }
}
