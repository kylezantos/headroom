#if os(macOS)
import Foundation

/// Decides when a Direct Sync snapshot is built and sent, so a store merge costs almost
/// nothing on the main actor.
///
/// - No live event stream: nothing is captured, stamped or encoded; the snapshot is only
///   marked out of date and is built when a phone next asks (`prepareForClient()`).
/// - A live stream: changes coalesce behind a short trailing delay, latest capture wins, and
///   a capture whose content matches the last one sent (timestamps and generation aside) is
///   skipped until about the chosen interval has passed (90% of it, so poll jitter cannot
///   skip every other interval), so "Updated" on the phone stays honest.
/// - Check-now finishes (`publishForced`) are sent at once and drop anything pending, so the
///   forced snapshot always reaches the server before its receipt.
/// - A capture counts as sent only when `deliver` reports it reached the server; otherwise the
///   snapshot stays out of date and the next phone request or merge builds it again.
@MainActor
final class DirectSyncPublishScheduler {
    enum Pending: Equatable {
        /// Already stamped by the iCloud facade on the shared lineage (P0-6): sent as is.
        case stamped(CompanionPublishCapture)
        /// Built from the store and stamped only if it is actually sent.
        case fresh
    }

    private let delay: Duration
    private let hasLiveStream: @MainActor () -> Bool
    private let buildCapture: @MainActor () -> CompanionPublishCapture?
    private let stamp: @MainActor () -> Int64
    private let sourceID: String
    private let deliver: @MainActor (CompanionPublishCapture) -> Bool

    private var pending: Pending?
    private var flushTask: Task<Void, Never>?
    private var lastSent: (fingerprint: CompanionPublishImage.DirectContentFingerprint, generatedAt: Date)?
    /// The server's snapshot is older than the store (or there is none yet).
    private(set) var isOutOfDate = true

    init(
        delay: Duration,
        sourceID: String,
        hasLiveStream: @escaping @MainActor () -> Bool,
        buildCapture: @escaping @MainActor () -> CompanionPublishCapture?,
        stamp: @escaping @MainActor () -> Int64,
        deliver: @escaping @MainActor (CompanionPublishCapture) -> Bool
    ) {
        self.delay = delay
        self.sourceID = sourceID
        self.hasLiveStream = hasLiveStream
        self.buildCapture = buildCapture
        self.stamp = stamp
        self.deliver = deliver
    }

    var hasPendingPublish: Bool { flushTask != nil }

    func submit(_ next: Pending) {
        guard hasLiveStream() else {
            cancelPending()
            isOutOfDate = true
            return
        }
        pending = next
        guard flushTask == nil else { return }
        let delay = delay
        flushTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            self?.flushTask = nil
            self?.flush(skipUnchanged: true)
        }
    }

    /// Sends `capture` now, ahead of anything pending. False when it did not reach the server.
    @discardableResult
    func publishForced(_ capture: CompanionPublishCapture) -> Bool {
        cancelPending()
        return send(capture)
    }

    /// A phone is about to read the snapshot: send what is pending now, or build a fresh one
    /// when the server's copy is out of date.
    func prepareForClient() {
        if pending != nil {
            cancelPendingTimer()
            flush(skipUnchanged: false)
            return
        }
        guard isOutOfDate else { return }
        pending = .fresh
        flush(skipUnchanged: false)
    }

    func reset() {
        cancelPending()
        lastSent = nil
        isOutOfDate = true
    }

    private func flush(skipUnchanged: Bool) {
        guard let next = pending else { return }
        pending = nil
        if skipUnchanged, !hasLiveStream() {
            isOutOfDate = true
            return
        }
        var capture: CompanionPublishCapture
        switch next {
        case .stamped(let stamped):
            capture = stamped
        case .fresh:
            guard let built = buildCapture() else { return }
            capture = built
        }
        if skipUnchanged, isUnchanged(capture) { return }
        if case .fresh = next { capture.generation = stamp() }
        send(capture)
    }

    private func isUnchanged(_ capture: CompanionPublishCapture) -> Bool {
        guard let lastSent, !isOutOfDate else { return false }
        let heartbeat = TimeInterval(max(60, capture.chosenIntervalSeconds))
        guard capture.generatedAt.date.timeIntervalSince(lastSent.generatedAt) < heartbeat * 0.9 else { return false }
        return CompanionPublishImage.directContentFingerprint(capture, sourceID: sourceID) == lastSent.fingerprint
    }

    @discardableResult
    private func send(_ capture: CompanionPublishCapture) -> Bool {
        guard deliver(capture) else {
            isOutOfDate = true
            return false
        }
        lastSent = (
            CompanionPublishImage.directContentFingerprint(capture, sourceID: sourceID),
            capture.generatedAt.date)
        isOutOfDate = false
        return true
    }

    private func cancelPending() {
        cancelPendingTimer()
        pending = nil
    }

    private func cancelPendingTimer() {
        flushTask?.cancel()
        flushTask = nil
    }
}
#endif
