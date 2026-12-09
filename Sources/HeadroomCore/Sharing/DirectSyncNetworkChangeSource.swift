#if os(macOS)
import Foundation
import Network

/// Reports that the Mac's network path changed (an interface came up, went down or switched).
/// `DirectSyncCoordinator` watches one while its server runs; tests inject a fake.
@MainActor
public protocol DirectSyncNetworkChangeSource: AnyObject {
    /// Begins reporting. `onChange` may be called on any thread and in bursts.
    func start(onChange: @escaping @Sendable () -> Void)
    func stop()
}

/// Production source: an `NWPathMonitor` on its own queue. A cancelled monitor cannot be
/// restarted, so each `start` makes a new one.
@MainActor
public final class NWPathNetworkChangeSource: DirectSyncNetworkChangeSource {
    private let queue = DispatchQueue(label: "headroom.directsync.network-path")
    private var monitor: NWPathMonitor?

    public init() {}

    public func start(onChange: @escaping @Sendable () -> Void) {
        monitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { _ in onChange() }
        monitor.start(queue: queue)
        self.monitor = monitor
    }

    public func stop() {
        monitor?.cancel()
        monitor = nil
    }
}
#endif
