import Foundation
import Testing
@testable import HeadroomCore

/// DV-KTD2: the pure hold rule, independent of any provider or store.
struct CountdownResetDeadlineTests {
    private static let anchor = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func noPreviousDeadlineUsesTheEstimate() {
        let estimate = Self.anchor.addingTimeInterval(5 * 86_400)
        #expect(CountdownResetDeadline.held(previous: nil, estimate: estimate) == estimate)
    }

    @Test func estimateWithinToleranceKeepsThePreviousDeadline() {
        let previous = Self.anchor
        // 59 minutes later — inside the one-hour window.
        let estimate = Self.anchor.addingTimeInterval(59 * 60)
        #expect(CountdownResetDeadline.held(previous: previous, estimate: estimate) == previous)
    }

    @Test func estimateExactlyAtToleranceStillHolds() {
        let previous = Self.anchor
        let estimate = Self.anchor.addingTimeInterval(CountdownResetDeadline.defaultTolerance)
        #expect(CountdownResetDeadline.held(previous: previous, estimate: estimate) == previous)
    }

    @Test func estimateBeyondToleranceIsANewCycle() {
        let previous = Self.anchor
        let estimate = Self.anchor.addingTimeInterval(CountdownResetDeadline.defaultTolerance + 1)
        #expect(CountdownResetDeadline.held(previous: previous, estimate: estimate) == estimate)
    }

    @Test func anEarlierEstimateBeyondToleranceIsAlsoANewCycle() {
        let previous = Self.anchor
        let estimate = Self.anchor.addingTimeInterval(-2 * 60 * 60)
        #expect(CountdownResetDeadline.held(previous: previous, estimate: estimate) == estimate)
    }
}
