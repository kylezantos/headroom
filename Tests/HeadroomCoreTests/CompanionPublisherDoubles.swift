import Foundation
@testable import HeadroomCore

// U5 doubles. Kept out of Mocks.swift per the parity plan's stream rules.

/// The existing widget spies keep their assertions: the phone path now receives a full
/// capture, and they record its paired schema-3 export.
extension SpyWidgetExporter: CompanionPhoneSyncing {
    @MainActor func submit(_ capture: CompanionPublishCapture) {
        export(capture.v3)
    }
}

extension FailingWidgetExporter: CompanionPhoneSyncing {
    @MainActor func submit(_ capture: CompanionPublishCapture) {
        export(capture.v3)
    }
}

/// Records every capture the store submits, and the provider it binds.
@MainActor
final class SpyPhoneSync: CompanionPhoneSyncing {
    private(set) var captures: [CompanionPublishCapture] = []
    private(set) var captureProvider: (@MainActor @Sendable () -> CompanionPublishCapture?)?
    private(set) var flushes = 0

    var last: CompanionPublishCapture? { captures.last }

    func submit(_ capture: CompanionPublishCapture) {
        captures.append(capture)
    }

    func bind(captureProvider: @escaping @MainActor @Sendable () -> CompanionPublishCapture?) {
        self.captureProvider = captureProvider
    }

    func flushNow() async {
        flushes += 1
    }
}

/// A KVS double that logs every mutation in order, so tests can assert write order,
/// counts and the exact sync-off sequence.
final class RecordingKeyValueStore: iCloudKeyValueSyncing, @unchecked Sendable {
    enum Operation: Hashable {
        case set(String)
        case remove(String)
    }

    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var log: [Operation] = []
    private var rejecting = false

    var operations: [Operation] { lock.withLock { log } }
    /// While true every `set` is refused (iCloud's quota or a full disk), storing nothing.
    var rejectsWrites: Bool {
        get { lock.withLock { rejecting } }
        set { lock.withLock { rejecting = newValue } }
    }
    var setCount: Int { lock.withLock { log.filter { if case .set = $0 { true } else { false } }.count } }
    var allKeys: [String] { lock.withLock { storage.keys.sorted() } }

    func data(forKey key: String) -> Data? {
        lock.withLock { storage[key] }
    }

    @discardableResult func set(_ data: Data, forKey key: String) -> Bool {
        lock.withLock {
            guard !rejecting else { return false }
            storage[key] = data
            log.append(.set(key))
            return true
        }
    }

    @discardableResult func synchronize() -> Bool { true }

    func removeValue(forKey key: String) {
        lock.withLock {
            storage[key] = nil
            log.append(.remove(key))
        }
    }

    func keys(withPrefix prefix: String) -> [String] {
        lock.withLock { storage.keys.filter { $0.hasPrefix(prefix) }.sorted() }
    }

    /// Simulates another writer (or a lost write) without logging an app operation.
    func seed(_ key: String, _ data: Data?) {
        lock.withLock { storage[key] = data }
    }

    func clearLog() {
        lock.withLock { log = [] }
    }
}

/// A settable clock for the publisher.
final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { current = start }

    var now: Date { lock.withLock { current } }

    func advance(_ seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

/// Counts lifecycle calls in order.
actor RecordingLifecycle: CompanionSyncLifecycle {
    private(set) var events: [String] = []

    func companionSyncDidEnable() async { events.append("enable") }
    func companionSyncDidPurge() async { events.append("purge") }
    func companionSyncAccountDidChange() async { events.append("account") }
}

/// The publisher's timer sleep with the real clock taken out: records every requested delay
/// and then parks (cancellably) so only the test's own `tick()` calls drive decisions.
final class RecordingSleep: @unchecked Sendable {
    private let lock = NSLock()
    private var delays: [TimeInterval] = []
    private var cursor = 0

    var requested: [TimeInterval] { lock.withLock { delays } }

    /// The next delay the publisher scheduled, in order. The timer task records it once it
    /// starts, so this waits (bounded) rather than racing it.
    func next() async -> TimeInterval? {
        for _ in 0..<2_000 {
            let delay: TimeInterval? = lock.withLock {
                guard cursor < delays.count else { return nil }
                cursor += 1
                return delays[cursor - 1]
            }
            if let delay { return delay }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return nil
    }

    var sleep: @Sendable (TimeInterval) async -> Void {
        { [self] seconds in
            lock.withLock { delays.append(seconds) }
            try? await Task.sleep(for: .seconds(3_600))
        }
    }
}

#if os(macOS)
/// Mirror plan U3 (KTD3, KTD4): the real store over the real phone facade, a recording KVS
/// and a manual clock, so a test can prove a mirroring Mac leaves iCloud untouched.
@MainActor
final class MirrorSilenceRig {
    static let hostAccountID = AccountID("host-work")

    let kvs: RecordingKeyValueStore
    let clock: ManualClock
    let defaults: UserDefaults
    let preferences: Preferences
    let lineage: CompanionLineage
    let sync: CompanionPhoneSync
    let probe: CountingProvider
    let store: UsageStore

    /// `kvs` and `defaults` carry over from an earlier launch to pose a relaunch.
    init(syncOn: Bool = true, kvs: RecordingKeyValueStore = RecordingKeyValueStore(), defaults: UserDefaults? = nil) {
        let clock = ManualClock(Date(timeIntervalSince1970: 2_000_000_000))
        let defaults = defaults ?? {
            let suite = "headroom.mirror-silence.\(UUID().uuidString)"
            let fresh = UserDefaults(suiteName: suite)!
            fresh.removePersistentDomain(forName: suite)
            return fresh
        }()
        let preferences = Preferences(defaults: defaults)
        preferences.syncToIPhoneEnabled = syncOn
        let lineage = CompanionLineage(defaults: defaults)
        let sync = CompanionPhoneSync(store: kvs, lineage: lineage, diagnosticsStore: nil, macAppVersion: "1.5") {
            $0.now = { clock.now }
            $0.autoSchedule = false
        }
        let probe = CountingProvider(id: .claude, displayName: "Claude")
        self.kvs = kvs
        self.clock = clock
        self.defaults = defaults
        self.preferences = preferences
        self.lineage = lineage
        self.sync = sync
        self.probe = probe
        store = UsageStore(
            providers: [probe], preferences: preferences, now: { clock.now }, phoneSyncExporter: sync)
    }

    /// What `bindDirectSyncMirror` does on pairing, with the host's content in place.
    func enterMirror() {
        store.enterMirrorMode()
        store.mirroredState = Self.hostState(at: clock.now)
    }

    /// Lets the facade's hops to the publisher actor land.
    func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    /// Bounded: waits for work on the publisher actor, which runs off the main actor.
    func settle(until condition: () async -> Bool) async {
        for _ in 0..<200 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func coordinator() -> CheckNowCoordinator {
        let clock = clock
        return CheckNowCoordinator(
            store: kvs, host: store, ledger: CheckNowLedger(defaults: defaults),
            configuration: .init(sourceID: lineage.sourceID, now: { clock.now }, sleep: { clock.advance($0) }))
    }

    /// Writes a phone request for this Mac into iCloud without logging it as a Mac write.
    @discardableResult
    func seedRequest(device: String, id: String) -> String {
        let key = CompanionSyncKeys.request(deviceUUID: device)!
        let request = try! CompanionRequest(
            requestID: id, requestedAt: CompanionWireDate(date: clock.now)!, sourceID: lineage.sourceID)
        kvs.seed(key, try! CompanionSyncCodec.encode(request))
        return key
    }

    /// The account titles in a published Claude provider key, main first.
    func publishedClaudeTitles() -> [String] {
        guard case .value(let payload) = CompanionSyncCodec.decodeProviderPayload(
            kvs.data(forKey: CompanionSyncKeys.provider("claude")!), providerID: "claude") else { return [] }
        return ([payload.mainAccount].compactMap { $0 } + payload.accounts).map(\.title)
    }

    static func hostState(at date: Date) -> MirroredUsageState {
        let key = AccountKey(providerID: .claude, accountID: hostAccountID)
        let host = ProviderAccount(id: hostAccountID, providerID: .claude, label: "Host Work")
        return MirroredUsageState(
            sourceID: "host-source", generation: 7, generatedAt: date, providerOrder: [.claude],
            projections: [
                .claude: DisplayAccountsProjection(
                    providerID: .claude, rows: [DisplayAccount(account: host, kind: .engine)],
                    primaryKey: key, mergeMap: [:]),
            ],
            snapshots: [
                key: UsageSnapshot(
                    providerID: .claude,
                    windows: [UsageWindow(kind: .weekly, utilization: 64, resetsAt: date.addingTimeInterval(86_400))],
                    planLabel: "Max", capturedAt: date, freshness: .live),
            ],
            apiSpendProviderOrder: [], apiSpendSnapshots: [:], displayNames: [.claude: "Claude"],
            apiSpendDisplayNames: [:], capabilities: [:], colabNextRefillDays: [:], displayBlock: nil)
    }
}
#endif
