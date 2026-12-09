import Foundation

/// Persists non-secret paired Mac metadata in the shared App Group UserDefaults so the iOS app,
/// Home/Lock Screen widgets, and Siri App Intents all see the same active pairing scope.
public struct DirectSyncProfileStore: @unchecked Sendable { // UserDefaults is thread-safe
    public static let profileKey = "directSync.pairedProfile.v1"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public static func appGroup(
        suiteName: String = WidgetSnapshotCache.appGroupSuiteName
    ) -> DirectSyncProfileStore? {
        guard let defaults = UserDefaults(suiteName: suiteName) else { return nil }
        return DirectSyncProfileStore(defaults: defaults)
    }

    public func load() -> DirectSyncPairedProfile? {
        guard let data = defaults.data(forKey: Self.profileKey) else { return nil }
        return try? JSONDecoder().decode(DirectSyncPairedProfile.self, from: data)
    }

    public func save(_ profile: DirectSyncPairedProfile) {
        guard let data = try? JSONEncoder().encode(profile) else { return }
        defaults.set(data, forKey: Self.profileKey)
    }

    public func clear() {
        defaults.removeObject(forKey: Self.profileKey)
    }
}

/// Account-scope provider for Direct Sync's dedicated `CompanionSnapshotCache` (P0-3, P0-4).
/// Keyed by `(sourceID, deviceID)` of the active paired Mac so pairing with a new Mac or
/// re-pairing starts a clean epoch and unpairing returns `.unavailable` and wipes cached bytes.
public struct DirectSyncAccountScope: CompanionAccountScopeProviding {
    private let readProfile: @Sendable () -> DirectSyncPairedProfile?

    public init(readProfile: @escaping @Sendable () -> DirectSyncPairedProfile?) {
        self.readProfile = readProfile
    }

    public init(profileStore: DirectSyncProfileStore) {
        self.readProfile = { profileStore.load() }
    }

    public func check(against archive: Data?) -> CompanionScopeCheck {
        guard let profile = readProfile() else { return .unavailable }
        let identity = "\(profile.sourceID)|\(profile.deviceID)"
        guard let currentArchive = identity.data(using: .utf8) else { return .unavailable }
        if archive == currentArchive {
            return .unchanged
        }
        return .changed(archive: currentArchive)
    }
}

/// Scoped, coordinated storage for Direct Sync snapshots on iOS (P0-3, P0-4, P1-10).
///
/// Uses its own `CompanionSnapshotCache` subdirectory (`direct-sync/`) under the App Group
/// container and runs every read and write through `CompanionSnapshotCache.transact` +
/// `CompanionSnapshotResolver.resolve`, so `firstSeen`, lag, grace periods, and "Last known"
/// behave identically across the app, widgets, and Siri intents — without touching iCloud's
/// cache files or requiring iCloud identity.
public struct DirectSyncSnapshotStore: Sendable {
    public static let subdirectoryName = "direct-sync"
    private static let latestReceiptFilename = "latest-receipt.json"

    private let cache: CompanionSnapshotCache
    private let profileStore: DirectSyncProfileStore
    private let receiptDirectory: URL?
    private let now: @Sendable () -> Date

    public init(
        cache: CompanionSnapshotCache,
        profileStore: DirectSyncProfileStore,
        receiptDirectory: URL? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.cache = cache
        self.profileStore = profileStore
        self.receiptDirectory = receiptDirectory
        self.now = now
    }

    /// Production App Group store shared by `HeadroomIOS`, `HeadroomIOSWidgets`, and App Intents.
    public static func appGroup(
        appGroupIdentifier: String = WidgetSnapshotCache.appGroupSuiteName,
        now: @escaping @Sendable () -> Date = Date.init
    ) -> DirectSyncSnapshotStore? {
        guard
            let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: appGroupIdentifier),
            let coordinator = CompanionFileCacheCoordinator(appGroupIdentifier: appGroupIdentifier),
            let profileStore = DirectSyncProfileStore.appGroup(suiteName: appGroupIdentifier)
        else { return nil }
        let directory = container.appendingPathComponent(subdirectoryName, isDirectory: true)
        let storage = CompanionDirectoryCacheStorage(directory: directory)
        let cache = CompanionSnapshotCache(
            storage: storage,
            coordinator: coordinator,
            scope: DirectSyncAccountScope(profileStore: profileStore))
        return DirectSyncSnapshotStore(
            cache: cache,
            profileStore: profileStore,
            receiptDirectory: directory,
            now: now)
    }

    public var isPaired: Bool {
        profileStore.load() != nil
    }

    public var pairedProfile: DirectSyncPairedProfile? {
        profileStore.load()
    }

    /// Adopts one verified `DirectSyncSnapshotBundle` inside the coordinated transaction and
    /// returns the resolved snapshot. Returns nil only when unpaired or coordination fails.
    @discardableResult
    public func ingest(_ bundle: DirectSyncSnapshotBundle) -> CompanionResolvedSnapshot? {
        guard let capture = cache.captureScope() else { return nil }
        let snapshot = cache.transact(capture: capture) { contents in
            let resolution = CompanionSnapshotResolver.resolve(
                CompanionResolverInput(
                    manifest: bundle.manifestData,
                    providerKeys: bundle.providerPayloads,
                    v3: nil,
                    cache: contents,
                    now: now()))
            return (resolution.cache, resolution.snapshot)
        }
        if let receipt = bundle.checkNowReceipt {
            writeReceipt(receipt)
        }
        return snapshot
    }

    /// Resolves the latest cached Direct Sync snapshot without network I/O (used by widgets,
    /// intents, and app cold launch before the live stream connects).
    public func loadCached() -> CompanionResolvedSnapshot? {
        guard profileStore.load() != nil else { return nil }
        guard let capture = cache.captureScope() else { return nil }
        return cache.transact(capture: capture) { contents in
            let resolution = CompanionSnapshotResolver.resolve(
                CompanionResolverInput(
                    manifest: nil,
                    providerKeys: [:],
                    v3: nil,
                    cache: contents,
                    now: now()))
            return (resolution.cache, resolution.snapshot)
        }
    }

    /// Persists the latest check-now receipt alongside the direct cache.
    public func writeReceipt(_ receipt: CompanionReceipt) {
        guard let directory = receiptDirectory else { return }
        guard let data = try? CompanionSyncCodec.encode(receipt) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: directory.appendingPathComponent(Self.latestReceiptFilename), options: [.atomic])
    }

    public func readReceipt() -> CompanionReceipt? {
        guard let directory = receiptDirectory else { return nil }
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(Self.latestReceiptFilename)) else {
            return nil
        }
        if case .value(let receipt) = CompanionSyncCodec.decodeReceipt(data) {
            return receipt
        }
        return nil
    }

    /// Wipes both the Direct Sync cache files and pairing metadata (called on Unpair or 401).
    public func clearAll() {
        profileStore.clear()
        cache.invalidate()
        if let directory = receiptDirectory {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(Self.latestReceiptFilename))
        }
    }
}
