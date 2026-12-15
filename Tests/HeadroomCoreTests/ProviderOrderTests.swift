import Testing
@testable import HeadroomCore

struct ProviderOrderTests {
    private let ids: [ProviderID] = [.claude, .codex, .grok, .cursor]

    @Test func everyMoveReachesItsNeighbourAndTheEnds() {
        var order = ProviderOrder(builtIn: ids)
        let changed1 = order.move(.claude, to: .end)
        #expect(changed1 == true)
        #expect(order.resolved == [.codex, .grok, .cursor, .claude])
        let changed2 = order.move(.claude, to: .before(.grok))
        #expect(changed2 == true)
        #expect(order.resolved == [.codex, .claude, .grok, .cursor])
        let changed3 = order.move(.claude, to: .after(.cursor))
        #expect(changed3 == true)
        #expect(order.resolved == [.codex, .grok, .cursor, .claude])
        let changed4 = order.move(.claude, to: .top)
        #expect(changed4 == true)
        #expect(order.resolved == ids)
    }

    @Test func visibleMovesLeaveHiddenSlotsInPlace() {
        var order = ProviderOrder(builtIn: ids)
        let changed5 = order.move(.cursor, to: .top, among: [.claude, .grok, .cursor])
        #expect(changed5 == true)
        #expect(order.resolved == [.cursor, .codex, .claude, .grok])
        let changed6 = order.move(.cursor, to: .end, among: [.cursor, .claude, .grok])
        #expect(changed6 == true)
        #expect(order.resolved == [.claude, .codex, .grok, .cursor])
    }

    @Test func futureProvidersUseAnExplicitInsertionPolicy() {
        let saved: [ProviderID] = [.cursor, .claude, .codex]
        #expect(ProviderOrder(builtIn: ids, saved: saved, insertionPolicy: .afterBuiltInPredecessor).resolved == [.cursor, .claude, .codex, .grok])
        #expect(ProviderOrder(builtIn: ids, saved: [.cursor, .codex, .claude]).resolved
                == [.cursor, .codex, .claude, .grok])
        #expect(ProviderOrder(builtIn: ids, saved: [.cursor, .codex, .claude], insertionPolicy: .last).resolved
                == [.cursor, .codex, .claude, .grok])
        #expect(ProviderOrder(builtIn: ids, saved: [.cursor]).resolved == [.cursor, .claude, .codex, .grok])
    }

    @Test func unknownIDsAreIgnoredForDisplayAndKeptWhenSaving() {
        let unknown = ProviderID("future")
        var order = ProviderOrder(builtIn: ids, saved: [unknown, .cursor, .cursor, .claude])
        #expect(Set(order.resolved) == Set(ids))
        let changed7 = order.move(.claude, to: .end)
        #expect(changed7 == true)
        #expect(order.saved.last == unknown)
        #expect(order.saved.filter { $0 == unknown }.count == 1)
        let changed8 = order.reset()
        #expect(changed8 == true)
        #expect(order.saved.isEmpty)
        #expect(order.resolved == ids)
        let changed9 = order.reset()
        #expect(changed9 == false)
    }

    @Test func invalidAndUnchangedMovesDoNothing() {
        var order = ProviderOrder(builtIn: ids)
        let changed10 = order.move(.claude, to: .top)
        #expect(changed10 == false)
        let changed11 = order.move(.claude, to: .before(.claude))
        #expect(changed11 == false)
        let changed12 = order.move(.claude, to: .after(.claude))
        #expect(changed12 == false)
        let changed13 = order.move(.claude, to: .before(.codex))
        #expect(changed13 == false)
        let changed14 = order.move(.claude, to: .before(ProviderID("missing")))
        #expect(changed14 == false)
        let changed15 = order.move(ProviderID("missing"), to: .end)
        #expect(changed15 == false)
        let changed16 = order.move(.codex, to: .top, among: [.claude, .grok])
        #expect(changed16 == false)
        let changed17 = order.move(.claude, to: .before(.codex), among: [.claude, .grok])
        #expect(changed17 == false)
        #expect(order.saved.isEmpty)
    }

    @Test func everyVisibleStartAndDestinationMatchesTheRequestedSlot() {
        for source in ids.indices {
            for destination in ids.indices {
                var order = ProviderOrder(builtIn: ids)
                var expected = ids
                let moved = expected.remove(at: source)
                expected.insert(moved, at: destination)
                let placement: ProviderOrder.Placement = destination == ids.count - 1
                    ? .end : .before(expected[destination + 1])
                let changed18 = order.move(moved, to: placement)
                #expect(changed18 == (source != destination))
                #expect(order.resolved == expected)
            }
        }
    }
}
