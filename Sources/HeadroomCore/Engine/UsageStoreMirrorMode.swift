#if os(macOS)
import Foundation

/// Mirror R6/KTD10: why mirror mode ended. Only a revocation leaves a notice.
public enum MirrorExitReason: Equatable, Sendable {
    case stopMirroring
    case revoked(hostName: String?)
}

/// Mirror R6: the host removed this Mac. Shown until dismissed; names the host when known.
public struct MirrorRevocationNotice: Equatable, Sendable {
    public let hostName: String?

    public init(hostName: String?) {
        self.hostName = hostName
    }
}

/// Pure Mirror Mode integration for `UsageStore`.
///
/// When bound to a paired `MacDirectSyncMirrorManager`, `UsageStore` serves all providers,
/// accounts, remembered rows, windows, API spend, menu bar meters, and macOS desktop widgets
/// directly from the host Mac's lossless v4 Direct Sync stream without running any local CLI
/// probes, touching local credentials, or publishing back to iCloud / Direct Sync.
@MainActor
extension UsageStore {
    /// Attaches a `MacDirectSyncMirrorManager` and subscribes to its pairing, snapshot, and
    /// check-now receipt streams. Call once during app composition before `start()`.
    public func bindDirectSyncMirror(_ manager: MacDirectSyncMirrorManager) {
        directSyncMirrorManager = manager
        syncMirrorMetadata(from: manager)

        manager.onPairingChanged = { [weak self, weak manager] paired in
            guard let self, let manager else { return }
            // Read before the metadata sync: a revoked pairing has already lost its profile.
            let hostName = self.mirroredMacName ?? manager.pairedMacName
            self.syncMirrorMetadata(from: manager)
            if paired {
                self.enterMirrorMode(from: manager)
            } else {
                // R9: only a pairing change ends mirror mode; an unreachable host never
                // reaches this callback.
                self.exitMirrorMode(manager.state == .revoked ? .revoked(hostName: hostName) : .stopMirroring)
            }
        }
        manager.onSnapshotIngested = { [weak self, weak manager] resolved in
            guard let self, let manager else { return }
            self.syncMirrorMetadata(from: manager)
            self.applyMirroredSnapshot(resolved)
        }
        manager.onCheckNowReceipt = { [weak self, weak manager] receipt in
            guard let self, let manager else { return }
            self.syncMirrorMetadata(from: manager)
            self.handleMirroredCheckNowReceipt(receipt)
        }

        if manager.isPaired {
            enterMirrorMode(from: manager)
            if let cached = manager.lastSnapshot {
                applyMirroredSnapshot(cached)
            }
        }
    }

    func enterMirrorMode(from manager: MacDirectSyncMirrorManager) {
        syncMirrorMetadata(from: manager)
        enterMirrorMode()
    }

    /// Mirror KTD2, KTD3, KTD5, KTD8: from here on nothing local runs or waits. The mode
    /// generation moves first, so a probe still in flight finishes unmerged; the phone
    /// publisher pauses with its pending capture dropped (nothing reaches iCloud); Direct Sync
    /// hosting is suspended without touching the saved sharing choice; then the engine stops,
    /// queued user work is withdrawn and Refresh ends, and every open sign-in handoff gets
    /// Stop Waiting. Entering again while mirroring changes nothing local.
    func enterMirrorMode() {
        let leavesLocalMode = runsLocalWork
        setOperatingMode(.mirroring)
        phoneSyncExporter?.pause()
        directSyncCoordinator?.isHostingSuspended = true
        engine?.stop()
        engine = nil
        if leavesLocalMode {
            mirrorRevocationNotice = nil
            endLocalUserWorkForMirrorEntry()
            stopOpenSetupHandoffs()
        }
        exportWidgetSnapshot()
    }

    /// Mirror KTD8: Stop Waiting on every open handoff, through the app's own path when it
    /// is wired. The Terminal window stays open for the user; its later exit finds the
    /// session cancelled and asks for no check.
    public func stopOpenSetupHandoffs() {
        guard let setupCoordinator else { return }
        for key in setupCoordinator.accountsWithOpenSessions {
            if let stop = setupHandoffStopper,
               let account = accounts(for: key.providerID).first(where: { $0.key == key }) {
                stop(account)
            } else {
                setupCoordinator.forceCancel(key)
            }
        }
    }

    /// Mirror KTD10: exit is local first, in this order: the mode turns local, the host's
    /// content leaves every surface, the phone publisher resumes (KTD3: its first write
    /// follows the launch refresh's first merge), Direct Sync hosting follows the saved
    /// sharing choice again (KTD5), then the launch path runs (one full
    /// refresh, then the engine) without waiting for the popover. Kept local readings read
    /// as last known until that refresh lands. Returns the launch-path task; nil when not
    /// mirroring.
    @discardableResult
    func exitMirrorMode(_ reason: MirrorExitReason = .stopMirroring) -> Task<Void, Never>? {
        guard isMirroring else { return nil }
        mirrorRefreshTimeoutTask?.cancel()
        mirrorRefreshTimeoutTask = nil
        pendingMirrorRefreshRequestID = nil
        setOperatingMode(.local)
        clearMirroredContent()
        mirroredMacName = nil
        mirroredRouteKind = nil
        mirroredConnectionState = directSyncMirrorManager?.state ?? .unpaired
        phoneSyncExporter?.resume()
        directSyncCoordinator?.isHostingSuspended = false
        if case .revoked(let hostName) = reason {
            mirrorRevocationNotice = MirrorRevocationNotice(hostName: hostName)
        }
        isRefreshing = false
        resumeLocalRefreshStateAfterMirrorExit()
        ageRetainedLocalReadingsForMirrorExit()
        exportWidgetSnapshot()
        return Task { [weak self] in await self?.start() }
    }

    public func dismissMirrorRevocationNotice() {
        mirrorRevocationNotice = nil
    }

    /// Mirror R11: paired, with no host content yet. Surfaces show one waiting state and no
    /// local reading.
    public var isWaitingForMirroredContent: Bool {
        isMirroring && mirroredState.isWaitingForHost
    }

    /// Takes a resolved Direct Sync snapshot. Content replaces the kept host content; a
    /// paused, waiting, unreadable or scope-less snapshot keeps the last content, aged, or
    /// leaves the waiting state when there is none (mirror KTD11).
    public func applyMirroredSnapshot(_ snapshot: CompanionResolvedSnapshot) {
        guard isMirroring else { return }
        if let content = snapshot.content {
            mirroredContent = content
        }
        reprojectMirroredContent()
        if let content = snapshot.content,
           let pendingID = pendingMirrorRefreshRequestID,
           content.answeredRequests.contains(where: { $0.requestID == pendingID })
        {
            completeMirroredRefresh()
        }
    }

    /// Mirror KTD6: re-projects the kept host content as of now. Runs on ingest, popover open,
    /// system wake and at the armed transition moment. The store and the Mac widget file are
    /// written only when the projection changed, so an idle mirror invalidates no view.
    func reprojectMirroredContent() {
        guard isMirroring, let content = mirroredContent else { return }
        let date = now()
        armMirrorFreshnessClock(for: content, after: date)
        let projected = CompanionMirrorProjector.project(content, now: date)
        guard projected != mirroredState else { return }
        mirroredState = projected
        exportWidgetSnapshot()
    }

    /// Mirror KTD6: readings that aged while the Mac slept read their age before any network
    /// result; then the manager re-verifies routes and reconnects.
    public func handleSystemWake() {
        reprojectMirroredContent()
        directSyncMirrorManager?.handleSystemWake()
    }

    /// Mirror KTD6: one bounded task for the next moment the projection changes on its own
    /// (the dim moment or a window's reset plus the grace), never a periodic timer. The same
    /// moment already armed keeps its task.
    private func armMirrorFreshnessClock(for content: CompanionResolvedContent, after date: Date) {
        let next = CompanionMirrorProjector.nextTransition(in: content, after: date)
        guard next != mirrorFreshnessDeadline else { return }
        mirrorFreshnessTask?.cancel()
        mirrorFreshnessTask = nil
        mirrorFreshnessDeadline = next
        guard let next else { return }
        // A floor so a wall clock that lags the sleep clock re-arms a short wait, not a spin.
        let delay = max(1, next.timeIntervalSince(date))
        mirrorFreshnessTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.mirrorFreshnessClockDidFire()
        }
    }

    func mirrorFreshnessClockDidFire() {
        mirrorFreshnessTask = nil
        mirrorFreshnessDeadline = nil
        reprojectMirroredContent()
    }

    /// Mirror KTD10, KTD11: the host's content leaves every surface and its clock stops.
    func clearMirroredContent() {
        mirrorFreshnessTask?.cancel()
        mirrorFreshnessTask = nil
        mirrorFreshnessDeadline = nil
        mirroredContent = nil
        mirroredState = .empty
    }

    func triggerMirroredRefresh() {
        guard isMirroring, let manager = directSyncMirrorManager, manager.isPaired else { return }
        let requestID = UUID().uuidString.lowercased()
        pendingMirrorRefreshRequestID = requestID
        isRefreshing = true
        mirrorRefreshTimeoutTask?.cancel()
        mirrorRefreshTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard !Task.isCancelled, let self, self.pendingMirrorRefreshRequestID == requestID else { return }
            self.completeMirroredRefresh()
        }
        Task { [weak self] in
            guard let self else { return }
            let response = await manager.triggerDirectCheckNow(requestID: requestID)
            self.syncMirrorMetadata(from: manager)
            if response == nil || response?.accepted == false {
                // Fall back to pulling the latest snapshot immediately if check-now was
                // throttled/rejected or unreachable, then settle the Refresh button.
                _ = await manager.fetchSnapshotNow()
                if self.pendingMirrorRefreshRequestID == requestID {
                    self.completeMirroredRefresh()
                }
            }
        }
    }

    private func handleMirroredCheckNowReceipt(_ receipt: CompanionReceipt) {
        guard isMirroring else { return }
        if let pendingID = pendingMirrorRefreshRequestID {
            let matchesPending = receipt.requestIDs.contains(pendingID)
                || receipt.answeredRequests.contains(where: { $0.requestID == pendingID })
            guard matchesPending else { return }
        }
        switch receipt.state {
        case .accepted, .running:
            isRefreshing = true
        case .finished, .cooldown, .unknown:
            completeMirroredRefresh()
        }
    }

    private func completeMirroredRefresh() {
        mirrorRefreshTimeoutTask?.cancel()
        mirrorRefreshTimeoutTask = nil
        pendingMirrorRefreshRequestID = nil
        isRefreshing = false
    }

    func syncMirrorMetadata(from manager: MacDirectSyncMirrorManager) {
        mirroredMacName = manager.pairedMacName
        mirroredRouteKind = manager.activeRouteKind
        mirroredConnectionState = manager.state
    }
}
#endif
