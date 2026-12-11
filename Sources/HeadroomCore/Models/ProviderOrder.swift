/// PO-KTD7: all provider moves are decisions in Core. Views supply their visible IDs;
/// hidden providers keep their slots while the visible subsequence is rearranged.
public struct ProviderOrder: Sendable, Equatable {
    public enum Placement: Sendable, Equatable {
        case before(ProviderID)
        case after(ProviderID)
        case top
        case end
    }

    /// PO8 is a design choice, kept as an input rather than baked into a view.
    public enum InsertionPolicy: Sendable, Equatable {
        case afterBuiltInPredecessor
        case last
    }

    public let builtIn: [ProviderID]
    public private(set) var saved: [ProviderID]
    public let insertionPolicy: InsertionPolicy

    public init(
        builtIn: [ProviderID], saved: [ProviderID] = [],
        insertionPolicy: InsertionPolicy = .afterBuiltInPredecessor
    ) {
        var seen = Set<ProviderID>()
        self.builtIn = builtIn.filter { seen.insert($0).inserted }
        seen = []
        self.saved = saved.filter { seen.insert($0).inserted }
        self.insertionPolicy = insertionPolicy
    }

    public var resolved: [ProviderID] {
        let registered = Set(builtIn)
        var result = saved.filter(registered.contains)
        for (index, id) in builtIn.enumerated() where !result.contains(id) {
            switch insertionPolicy {
            case .last:
                result.append(id)
            case .afterBuiltInPredecessor:
                let predecessor = builtIn[..<index].last { result.contains($0) }
                let slot = predecessor.flatMap { result.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
                result.insert(id, at: slot)
            }
        }
        return result
    }

    @discardableResult
    public mutating func move(
        _ id: ProviderID, to placement: Placement, among visible: [ProviderID]? = nil
    ) -> Bool {
        let current = resolved
        let visibleSet = Set(visible ?? current)
        let moving = current.filter(visibleSet.contains)
        guard moving.contains(id) else { return false }
        var reordered = moving.filter { $0 != id }
        let slot: Int
        switch placement {
        case .top: slot = 0
        case .end: slot = reordered.endIndex
        case .before(let neighbour):
            guard let index = reordered.firstIndex(of: neighbour) else { return false }
            slot = index
        case .after(let neighbour):
            guard let index = reordered.firstIndex(of: neighbour) else { return false }
            slot = index + 1
        }
        reordered.insert(id, at: slot)
        guard reordered != moving else { return false }
        var iterator = reordered.makeIterator()
        let order = current.map { visibleSet.contains($0) ? iterator.next()! : $0 }
        saved = order + saved.filter { !current.contains($0) }
        return true
    }

    @discardableResult
    public mutating func reset() -> Bool {
        guard !saved.isEmpty else { return false }
        saved = []
        return true
    }
}
