#if os(macOS)
import Foundation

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
            self.syncMirrorMetadata(from: manager)
            if paired {
                self.enterMirrorMode(from: manager)
            } else {
                self.exitMirrorMode()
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

    func enterMirrorMode() {
        setOperatingMode(.mirroring)
        // Never run local CLI probes or host Direct Sync while mirroring another Mac.
        engine?.stop()
        engine = nil
        if let coordinator = directSyncCoordinator, coordinator.isEnabled {
            coordinator.isEnabled = false
        }
        exportWidgetSnapshot()
    }

    func exitMirrorMode() {
        mirrorRefreshTimeoutTask?.cancel()
        mirrorRefreshTimeoutTask = nil
        pendingMirrorRefreshRequestID = nil
        setOperatingMode(.local)
        mirroredState = .empty
        mirroredMacName = nil
        mirroredRouteKind = nil
        mirroredConnectionState = directSyncMirrorManager?.state ?? .unpaired
        isRefreshing = false
        exportWidgetSnapshot()
    }

    /// Projects a resolved Direct Sync snapshot into `mirroredState` and updates macOS widgets.
    public func applyMirroredSnapshot(_ snapshot: CompanionResolvedSnapshot) {
        guard isMirroring else { return }
        switch snapshot.state {
        case .content(let content):
            let projected = CompanionMirrorProjector.project(content)
            if mirroredState != projected {
                mirroredState = projected
            }
            if let pendingID = pendingMirrorRefreshRequestID,
               content.answeredRequests.contains(where: { $0.requestID == pendingID })
            {
                completeMirroredRefresh()
            }
            exportWidgetSnapshot(generatedAt: content.generatedAt)
        case .paused, .waiting, .accountScopeUnavailable, .unreadable:
            break
        }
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
