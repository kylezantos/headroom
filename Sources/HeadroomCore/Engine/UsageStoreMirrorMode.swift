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
    /// Attaches a `MacDirectSyncMirrorManager` and subscribes to its connection, snapshot and
    /// check-now receipt streams. Call once during app composition before `start()`.
    public func bindDirectSyncMirror(_ manager: MacDirectSyncMirrorManager) {
        directSyncMirrorManager = manager
        showMirrorConnection(manager.connection)

        manager.onConnectionChanged = { [weak self] connection in
            self?.receiveMirrorConnection(connection)
        }
        manager.onSnapshotIngested = { [weak self] resolved in
            self?.applyMirroredSnapshot(resolved)
        }
        manager.onCheckNowReceipt = { [weak self] receipt in
            self?.receiveMirroredCheckNowReceipt(receipt)
        }

        if manager.isPaired {
            enterMirrorMode()
            if let cached = manager.lastSnapshot {
                applyMirroredSnapshot(cached)
            }
        }
    }

    /// Mirror KTD11: the manager's one connection callback. A pairing enters mirror mode, a
    /// different host replaces the previous one's content before its own first snapshot, and
    /// only an ended pairing exits (R9: an unreachable host, or a different Mac answering at
    /// its address, stays paired).
    func receiveMirrorConnection(_ connection: MacMirrorConnection) {
        let previous = mirrorConnection
        showMirrorConnection(connection)
        if connection.isPaired {
            if !isMirroring {
                enterMirrorMode()
            } else if let previousHost = previous.hostSourceID, previousHost != connection.hostSourceID {
                leavePreviousMirroredHost()
            }
        } else if isMirroring {
            exitMirrorMode(connection.state == .revoked ? .revoked(hostName: previous.hostName) : .stopMirroring)
        }
    }

    /// Mirror KTD13: poses mirror mode with no paired manager. The connection goes through
    /// the manager's own connection callback and the content through its snapshot callback,
    /// so a pose is projected, aged, given attention and exported to the widget file the way
    /// real host content is; an unpaired connection after a paired one runs the real exit (a
    /// revoked one leaves its notice). Demos, the render harness, the bench and tests use it.
    /// A real launch reaches mirror mode only through `bindDirectSyncMirror`, so a store bound
    /// to a manager ignores a pose.
    public func poseMirror(connection: MacMirrorConnection, content: CompanionResolvedContent?) {
        guard directSyncMirrorManager == nil else { return }
        receiveMirrorConnection(connection)
        if let content {
            applyMirroredSnapshot(CompanionResolvedSnapshot(state: .content(content)))
        }
    }

    /// Writes only what changed, so a repeated state invalidates no view.
    private func showMirrorConnection(_ connection: MacMirrorConnection) {
        mirrorConnection = connection
        if mirroredMacName != connection.hostName { mirroredMacName = connection.hostName }
        if mirroredRouteKind != connection.routeKind { mirroredRouteKind = connection.routeKind }
        if mirroredConnectionState != connection.state { mirroredConnectionState = connection.state }
    }

    /// Mirror KTD11, R7: nothing of the previous host stays on any surface: its readings, its
    /// pending Refresh request and the Refresh state go before the new host's first snapshot.
    private func leavePreviousMirroredHost() {
        clearMirroredRefreshRequest()
        if isRefreshing { isRefreshing = false }
        clearMirroredContent()
        exportWidgetSnapshot()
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
        clearMirroredRefreshRequest()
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
        if let state = mirrorRefreshRequest {
            settleMirroredRefresh(CheckNowMachine.receive(snapshot, into: state, now: now()))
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

    /// Mirror KTD9: Refresh, per-card retry and provider recovery all ask the host through
    /// one request. A request already outstanding absorbs the next ask (the phone's pull
    /// coalescing), so a retry while Refresh runs sends nothing. With no host content yet
    /// there is no generation to finish against, so the Mac only re-reads, as the phone does.
    func triggerMirroredRefresh() {
        guard isMirroring, let manager = directSyncMirrorManager, manager.isPaired else { return }
        switch beginMirroredRefresh(requestID: UUID().uuidString.lowercased()) {
        case .pending:
            return
        case .rereadOnly:
            Task { [weak manager] in
                _ = await manager?.fetchSnapshotNow()
            }
        case .requested(let state, _):
            let requestID = state.requestID
            Task { [weak self, weak manager] in
                guard let manager else { return }
                let response = await manager.triggerDirectCheckNow(requestID: requestID)
                guard let self else { return }
                self.mirroredRefreshSendDidReturn(response, requestID: requestID)
                if response?.accepted == false {
                    _ = await manager.fetchSnapshotNow()
                }
            }
        }
    }

    /// Mirror KTD9: starts this Mac's request against the kept host content, whose source ID
    /// is the paired host's (the manager adopts nothing from another source). Raises Refresh
    /// and arms the 45-second ceiling only for a new request.
    func beginMirroredRefresh(requestID: String) -> CheckNowBegin {
        guard isMirroring else { return .rereadOnly }
        let snapshot = CompanionResolvedSnapshot(state: mirroredContent.map { .content($0) } ?? .waiting(nil))
        let date = now()
        let begin = CheckNowMachine.begin(
            snapshot: snapshot, current: mirrorRefreshRequest, requestID: requestID, now: date)
        guard case .requested(let state, _) = begin else { return begin }
        mirrorRefreshRequest = state
        isRefreshing = true
        mirrorRefreshCeilingTask?.cancel()
        mirrorRefreshCeilingTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.mirrorRefreshCeiling))
            guard !Task.isCancelled else { return }
            self?.mirrorRefreshCeilingDidFire(requestID: requestID)
        }
        return begin
    }

    /// Mirror KTD9: the host's reply to this Mac's request. No reply (the host unreachable,
    /// the manager already offline) ends the request at once; a decline settles it quietly.
    /// An acceptance's receipt also arrives through the manager's receipt callback; folding
    /// it in twice changes nothing.
    func mirroredRefreshSendDidReturn(_ response: DirectSyncCheckNowResponse?, requestID: String) {
        guard isMirroring, mirrorRefreshRequest?.requestID == requestID else { return }
        guard let response, response.accepted else {
            endMirroredRefresh()
            return
        }
        if let receipt = response.receipt {
            receiveMirroredCheckNowReceipt(receipt)
        } else if let state = mirrorRefreshRequest {
            settleMirroredRefresh(state)
        }
    }

    /// Mirror KTD9, AE6: own-ID evidence only. A receipt naming another device's request, or
    /// any receipt while nothing is pending, changes nothing. The kept content supplies the
    /// assembled generation, so a finished receipt ends Refresh only once its generation is in.
    func receiveMirroredCheckNowReceipt(_ receipt: CompanionReceipt) {
        guard isMirroring, var state = mirrorRefreshRequest else { return }
        let date = now()
        state = CheckNowMachine.receive(receipt, into: state, now: date)
        if let content = mirroredContent {
            state = CheckNowMachine.receive(CompanionResolvedSnapshot(state: .content(content)), into: state, now: date)
        }
        settleMirroredRefresh(state)
    }

    /// Mirror KTD9: the ceiling stays 45 seconds, shorter than every machine timeout, so it
    /// is the one that ends an unanswered request (check-now timing is provisional; nothing
    /// new derives from it).
    static let mirrorRefreshCeiling: TimeInterval = 45

    func mirrorRefreshCeilingDidFire(requestID: String) {
        guard mirrorRefreshRequest?.requestID == requestID else { return }
        endMirroredRefresh()
    }

    private func settleMirroredRefresh(_ state: CheckNowRequestState) {
        guard mirrorRefreshRequest?.requestID == state.requestID else { return }
        mirrorRefreshRequest = state
        let date = now()
        let inFlight: Bool
        switch CheckNowMachine.phase(of: state, now: date) {
        case .asking, .checking: inFlight = date.timeIntervalSince(state.askedAt) < Self.mirrorRefreshCeiling
        case .noAnswer, .notFinished, .finished, .cooldown: inFlight = false
        }
        if !inFlight { endMirroredRefresh() }
    }

    private func endMirroredRefresh() {
        clearMirroredRefreshRequest()
        if isRefreshing { isRefreshing = false }
    }

    /// Mirror KTD9: entry and exit leave no request behind, so a late receipt finds nothing.
    func clearMirroredRefreshRequest() {
        mirrorRefreshCeilingTask?.cancel()
        mirrorRefreshCeilingTask = nil
        mirrorRefreshRequest = nil
    }
}
#endif
