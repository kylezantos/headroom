import Testing
@testable import HeadroomCore

struct ProviderOrderColumnsTests {
    private let items = [
        AccountColumnsItem(id: "a1", groupID: "claude", height: 40),
        AccountColumnsItem(id: "a2", groupID: "claude", height: 40),
        AccountColumnsItem(id: "b", groupID: "codex", height: 40),
        AccountColumnsItem(id: "c", groupID: "grok", height: 40),
        AccountColumnsItem(id: "spend", groupID: "spend", height: 40, isSpend: true)
    ]

    @Test func aCrossColumnMoveJoinsTheDroppedColumnWithoutOpeningANewGeneration() {
        let original = AccountColumnsPlan(columnCount: 2, splitIndex: 3, itemIDs: items.map(\.id), generation: 7)
        let moved = original.movingProvider(.claude, to: .end, in: items, destinationColumn: 1)
        #expect(moved.itemIDs == ["b", "c", "a1", "a2", "spend"])
        #expect(moved.splitIndex == 1)
        #expect(moved.columnCount == 2 && moved.generation == 7)
        let back = original.movingProvider(.grok, to: .top, in: items, destinationColumn: 0)
        #expect(back.itemIDs == ["c", "a1", "a2", "b", "spend"])
        #expect(back.splitIndex == 4 && back.columnCount == 2)
    }

    @Test func aProviderThatStraddledTheSplitMovesAsOneWholeGroup() {
        let original = AccountColumnsPlan(columnCount: 2, splitIndex: 1, itemIDs: items.map(\.id), generation: 9)
        let right = original.movingProvider(.claude, to: .end, in: items, destinationColumn: 1)
        #expect(right.itemIDs == ["b", "c", "a1", "a2", "spend"])
        #expect(right.splitIndex == 0)
        #expect(right.generation == 9 && right.columnCount == 2)
    }

    @Test func everyDestinationColumnActuallyContainsTheWholeMovedProvider() {
        for split in 0...items.count {
            let original = AccountColumnsPlan(columnCount: 2, splitIndex: split, itemIDs: items.map(\.id), generation: 2)
            for id: ProviderID in [.claude, .codex, .grok] {
                for placement: ProviderOrder.Placement in [.top, .end, .before(.claude), .before(.codex), .after(.grok)] {
                    for column in 0...1 {
                        let moved = original.movingProvider(id, to: placement, in: items, destinationColumn: column)
                        let reordered = moved.itemIDs.compactMap { key in items.first { $0.id == key } }
                        let drawn = AccountColumnsPlanner.placement(of: moved, items: reordered)
                        #expect(drawn.fragments.filter { $0.groupID == id.raw }.allSatisfy { $0.column == column })
                        #expect(moved.generation == 2 && moved.columnCount == 2)
                        #expect(moved.itemIDs.last == "spend")
                    }
                }
            }
        }
    }

    @Test func aSameOrderDropCanChangeColumnsWithoutChangingTheProviderSequence() {
        let original = AccountColumnsPlan(columnCount: 2, splitIndex: 2, itemIDs: items.map(\.id), generation: 2)
        let moved = original.movingProvider(.codex, to: .before(.grok), in: items, destinationColumn: 0)
        #expect(moved.itemIDs == original.itemIDs)
        #expect(moved.splitIndex == 3)
    }

    @Test func aNoOpAndASingleColumnMoveKeepTheirColumnContract() {
        let original = AccountColumnsPlan(columnCount: 1, splitIndex: items.count,
            itemIDs: items.map(\.id), generation: 4)
        #expect(original.movingProvider(.claude, to: .top, in: items, destinationColumn: 0) == original)
        let last = original.movingProvider(.claude, to: .end, in: items, destinationColumn: 0)
        #expect(last.splitIndex == items.count && last.columnCount == 1)
        #expect(last.itemIDs.last == "spend")
    }
}
