import AppKit
import Foundation
import HeadroomCore
import SwiftUI
import Testing
@testable import Headroom

/// U9/U12 provider reorder: the drag model (`ProviderReorderDrag`) lifts only from a handle,
/// treats a split provider's two handles as one move, resolves end/out-of-range targets in one
/// and two columns (spend is always `.end`), freezes its geometry against height reports, and on
/// cancel clears the lift and advances the generation so a late landing cannot commit or restart
/// until the gesture is released. The plan model (`PopoverPlanModel`) keeps the open generation
/// and two columns for an order-only move or slot reorder, and replans on close.
@MainActor
@Suite(.sharedAppState, .serialized)
struct ProviderReorderTests {

    // MARK: - ProviderReorderDrag

    private func item(_ provider: ProviderID?, _ column: Int = 0) -> ProviderReorderItem {
        ProviderReorderItem(id: provider?.raw ?? PopoverColumnSlot.spendID, providerID: provider, column: column)
    }

    /// One column: Claude, Codex, then the spend card; handles sit at each provider's top-left.
    private func oneColumnFixture() -> (drag: ProviderReorderDrag, items: [ProviderReorderItem]) {
        let drag = ProviderReorderDrag()
        drag.frames = [
            "claude": CGRect(x: 0, y: 0, width: 100, height: 40),
            "codex": CGRect(x: 0, y: 46, width: 100, height: 40),
            PopoverColumnSlot.spendID: CGRect(x: 0, y: 92, width: 100, height: 30),
        ]
        drag.handles = [
            .claude: [CGRect(x: 0, y: 0, width: 24, height: 24)],
            .codex: [CGRect(x: 0, y: 46, width: 24, height: 24)],
        ]
        drag.restingHeight = 122
        return (drag, [item(.claude), item(.codex), item(nil)])
    }

    @Test func aDragStartsOnlyFromAHandle() {
        let (drag, items) = oneColumnFixture()
        // A press away from every handle is rejected and never lifts.
        drag.begin(at: CGPoint(x: 80, y: 20), items: items)
        #expect(drag.lift == nil)
        #expect(drag.rejectedGesture)

        // A fresh press on Claude's handle lifts Claude and freezes the geometry.
        let fresh = oneColumnFixture().drag
        fresh.begin(at: CGPoint(x: 12, y: 12), items: items)
        let lift = try? #require(fresh.lift)
        #expect(lift?.provider == .claude)
        #expect(fresh.generation == 1)
        #expect(fresh.frozenFrames == fresh.frames)
        #expect(fresh.frozenHeight == 122)
    }

    @Test func eitherFragmentOfASplitProviderLiftsThatProvider() {
        // A split provider reports two handles; a press in either starts the same move.
        func fixtureWithTwoClaudeHandles() -> (ProviderReorderDrag, [ProviderReorderItem]) {
            let (drag, items) = oneColumnFixture()
            drag.handles[.claude] = [
                CGRect(x: 0, y: 0, width: 24, height: 24),
                CGRect(x: 110, y: 0, width: 24, height: 24),
            ]
            return (drag, items)
        }
        let (a, itemsA) = fixtureWithTwoClaudeHandles()
        a.begin(at: CGPoint(x: 12, y: 12), items: itemsA) // first fragment
        #expect(a.lift?.provider == .claude)

        let (b, itemsB) = fixtureWithTwoClaudeHandles()
        b.begin(at: CGPoint(x: 120, y: 12), items: itemsB) // second fragment
        #expect(b.lift?.provider == .claude)
    }

    @Test func aSplitProviderStartsItsMorphAtTheGrabbedFragment() throws {
        let drag = ProviderReorderDrag()
        let first = CGRect(x: 0, y: 0, width: 100, height: 80)
        let second = CGRect(x: 110, y: 0, width: 100, height: 60)
        drag.frames = ["claude#0": first, "claude#1": second]
        drag.handles = [.claude: [CGRect(x: 0, y: 0, width: 24, height: 24),
            CGRect(x: 110, y: 0, width: 24, height: 24)]]
        let items = [ProviderReorderItem(id: "claude#0", providerID: .claude, column: 0),
            ProviderReorderItem(id: "claude#1", providerID: .claude, column: 1)]
        drag.begin(at: CGPoint(x: 120, y: 12), items: items)
        let lift = try #require(drag.lift)
        #expect(lift.sourceFrame == second)
        #expect(lift.target.column == 1)
        #expect(drag.frozenFrames["claude#0"] == first)
    }

    @Test func oneColumnTargetsResolveEndAndSpendToEnd() {
        let (drag, items) = oneColumnFixture()
        drag.begin(at: CGPoint(x: 12, y: 12), items: items) // lift Claude

        // Above Codex's mid-line → before Codex.
        let beforeCodex = drag.target(at: CGPoint(x: 10, y: 60), items: items, columns: 1, width: 100)
        #expect(beforeCodex == ProviderReorderTarget(placement: .before(.codex), column: 0))

        // Between Codex and the spend card → the spend slot resolves to `.end`.
        let ontoSpend = drag.target(at: CGPoint(x: 10, y: 100), items: items, columns: 1, width: 100)
        #expect(ontoSpend == ProviderReorderTarget(placement: .end, column: 0))

        // Below everything → `.end`.
        let belowAll = drag.target(at: CGPoint(x: 10, y: 500), items: items, columns: 1, width: 100)
        #expect(belowAll == ProviderReorderTarget(placement: .end, column: 0))
    }

    @Test func twoColumnTargetsFollowThePointerColumnAndEnd() {
        let drag = ProviderReorderDrag()
        drag.frames = [
            "claude": CGRect(x: 0, y: 0, width: 100, height: 40),
            "codex": CGRect(x: 110, y: 0, width: 100, height: 40),
        ]
        drag.handles = [.claude: [CGRect(x: 0, y: 0, width: 24, height: 24)]]
        drag.restingHeight = 40
        let items = [item(.claude, 0), item(.codex, 1)]
        drag.begin(at: CGPoint(x: 12, y: 12), items: items) // lift Claude from column 0

        // Pointer on the left half stays in column 0.
        #expect(drag.target(at: CGPoint(x: 40, y: 10), items: items, columns: 2, width: 210)?.column == 0)

        // Right half, above Codex's mid-line → before Codex in column 1.
        #expect(drag.target(at: CGPoint(x: 150, y: 10), items: items, columns: 2, width: 210)
            == ProviderReorderTarget(placement: .before(.codex), column: 1))

        // Right half, below everything in column 1 → `.end` in column 1 (out of range).
        #expect(drag.target(at: CGPoint(x: 150, y: 500), items: items, columns: 2, width: 210)
            == ProviderReorderTarget(placement: .end, column: 1))
    }

    @Test func frozenGeometryIgnoresLaterHeightReports() {
        let (drag, items) = oneColumnFixture()
        drag.begin(at: CGPoint(x: 12, y: 12), items: items) // freezes frames + height
        let frozen = drag.frozenFrames

        // Simulate the layout reporting new, taller geometry mid-drag.
        drag.frames = [
            "claude": CGRect(x: 0, y: 0, width: 100, height: 40),
            "codex": CGRect(x: 0, y: 0, width: 100, height: 10),   // mid-line now 5, far above
            PopoverColumnSlot.spendID: CGRect(x: 0, y: 900, width: 100, height: 30),
        ]
        drag.restingHeight = 999

        // The frozen snapshot and the frozen height are unchanged.
        #expect(drag.frozenFrames == frozen)
        #expect(drag.frozenHeight == 122)
        // Targeting still uses the frozen frames: Codex's frozen mid-line (66) is below y=60,
        // so the target is still "before Codex", not what the reported frames (mid-line 5) imply.
        #expect(drag.target(at: CGPoint(x: 10, y: 60), items: items, columns: 1, width: 100)
            == ProviderReorderTarget(placement: .before(.codex), column: 0))
    }

    @Test func cancelClearsTheLiftAdvancesTheGenerationAndBlocksRestartUntilReleased() {
        let (drag, items) = oneColumnFixture()
        drag.begin(at: CGPoint(x: 12, y: 12), items: items)
        let staleGeneration = try? #require(drag.lift?.generation)
        #expect(staleGeneration == 1)

        drag.cancel()
        #expect(drag.lift == nil)
        // The generation advanced past the lift's, so a late landing whose commit is guarded by
        // `drag.generation == lift.generation` (ProviderReorderSurface.land) can no longer fire.
        #expect(drag.generation == 2)
        #expect(staleGeneration != drag.generation)

        // A held gesture cannot restart after Esc: begin stays rejected until release.
        drag.begin(at: CGPoint(x: 12, y: 12), items: items)
        #expect(drag.lift == nil)
        #expect(drag.rejectedGesture)

        // Releasing the gesture (the surface clears `rejectedGesture`) lets a new drag begin.
        drag.rejectedGesture = false
        drag.begin(at: CGPoint(x: 12, y: 12), items: items)
        #expect(drag.lift?.provider == .claude)
        #expect(drag.generation == 3)
    }

    @Test(arguments: [false, true])
    func anExternalProviderMoveCancelsAnActivePopoverDrag(_ landing: Bool) async throws {
        let defaults = UserDefaults(suiteName: "headroom.reorder-host.\(UUID().uuidString)")!
        let store = UsageStore(providers: [
            DemoUsageProvider(id: .claude, displayName: "Claude", snapshot: DemoFixture.claudeSnapshot),
            DemoUsageProvider(id: .codex, displayName: "Codex", snapshot: DemoFixture.codexSnapshot)
        ], preferences: Preferences(defaults: defaults), persistsProviderOrder: false,
            accountStorage: DemoAccountStorage())
        await store.refreshAll()
        let drag = ProviderReorderDrag()
        let hosting = NSHostingView(rootView: PopoverView(store: store, onOpenSettings: {}, reorderDriver: drag))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 1100),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // Same offscreen host recipe as PopoverColumnsSizingTests; never fronts the desktop.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary]
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func settle() async {
            for _ in 0..<12 {
                hosting.layoutSubtreeIfNeeded(); hosting.displayIfNeeded()
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        await settle()
        let visible = drag.currentVisibleRect()
        #expect(!visible.isEmpty && !visible.isNull)
        #expect(visible.minY >= 0) // The header is outside the drop area, despite unclipped drawing.
        let frame = try #require(drag.frames["claude#0"])
        let point = CGPoint(x: frame.minX + 8, y: frame.minY + 8)
        drag.handles = [.claude: [CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4)]]
        let items = store.providerOrder.map { ProviderReorderItem(id: $0.raw + "#0", providerID: $0, column: 0) }
        drag.begin(at: point, items: items)
        await settle()
        #expect(drag.lift != nil)
        if landing {
            drag.beginLanding()
            await settle()
            // Release must already put neighbors at their committed full-card slots;
            // the later store write must not start a second movement.
            #expect(drag.hitFrames["codex#0"] == drag.frames["codex#0"])
        }
        store.moveProvider(.codex, to: .top)
        await settle()
        #expect(drag.lift == nil)
        #expect(!drag.rejectedGesture)
        #expect(store.providerOrder == [.codex, .claude])
    }

    @Test(arguments: [false, true])
    func theLiftHoldsItsSpaceUntilThePointerCrossesANeighbor(_ reduceMotion: Bool) async throws {
        let defaults = UserDefaults(suiteName: "headroom.lift-host.\(UUID().uuidString)")!
        let store = UsageStore(providers: [
            DemoUsageProvider(id: .claude, displayName: "Claude", snapshot: DemoFixture.claudeSnapshot),
            DemoUsageProvider(id: .codex, displayName: "Codex", snapshot: DemoFixture.codexSnapshot)
        ], preferences: Preferences(defaults: defaults), persistsProviderOrder: false,
            accountStorage: DemoAccountStorage())
        await store.refreshAll()
        let drag = ProviderReorderDrag()
        drag.reduceMotionOverride = reduceMotion
        let hosting = NSHostingView(rootView: PopoverView(store: store, onOpenSettings: {}, reorderDriver: drag))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 1100),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary]
        window.contentView = hosting; window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func draw() async {
            hosting.layoutSubtreeIfNeeded(); hosting.displayIfNeeded()
            try? await Task.sleep(for: .milliseconds(16))
        }
        for _ in 0..<15 { await draw() }
        let before = try #require(drag.hitFrames["codex#0"]?.minY)
        let source = try #require(drag.frames["claude#0"])
        let point = CGPoint(x: source.maxX - 12, y: source.minY + 12)
        drag.handles = [.claude: [CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4)]]
        drag.begin(at: point, items: drag.hitItems)
        var samples: [CGFloat] = []
        for _ in 0..<20 {
            await draw()
            samples.append(try #require(drag.hitFrames["codex#0"]?.minY))
        }
        #expect(samples.allSatisfy { abs($0 - before) < 0.5 })
        // A nearby no-op target (before the next provider) also keeps the original hole.
        drag.updatePointer(CGPoint(x: point.x, y: point.y + 5), items: drag.frozenItems,
            columns: 1, width: 346, visibleRect: CGRect(x: 0, y: 0, width: 346, height: 1000),
            reduceMotion: reduceMotion)
        for _ in 0..<3 { await draw() }
        #expect(drag.projection?.retainsSourceSpace == true)
        #expect(drag.hitFrames["codex#0"]?.minY == before)
        let neighbor = try #require(drag.hitFrames["codex#0"])
        drag.updatePointer(CGPoint(x: point.x, y: neighbor.midY + 1), items: drag.frozenItems,
            columns: 1, width: 346, visibleRect: CGRect(x: 0, y: 0, width: 346, height: 1000),
            reduceMotion: reduceMotion)
        #expect(drag.projection?.retainsSourceSpace == false)
        samples = []
        for _ in 0..<30 {
            await draw()
            samples.append(try #require(drag.hitFrames["codex#0"]?.minY))
        }
        let after = try #require(samples.last)
        #expect(after < before - 20)
        // Layout reports target hit frames; presentation interpolation is checked
        // in the native frame captures rather than inferred from those hit targets.
        #expect(drag.projection?.order(among: store.providerOrder) == [.codex, .claude])
        #expect(store.providerOrder == [.claude, .codex]) // Presentation never saves a move.
        drag.cancel()
        for _ in 0..<3 { await draw() }
        #expect(drag.lift == nil)
        #expect(drag.hitFrames["codex#0"]?.minY == before)
    }

    @Test func aLivePollCannotResizeTheRetainedSourceHole() async throws {
        let source = ReorderPollingProvider()
        let defaults = UserDefaults(suiteName: "headroom.poll-drag.\(UUID().uuidString)")!
        let preferences = Preferences(defaults: defaults)
        preferences.expandAccountsHorizontally = false
        let store = UsageStore(providers: [source,
            DemoUsageProvider(id: .codex, displayName: "Codex", snapshot: DemoFixture.codexSnapshot)
        ], preferences: preferences, persistsProviderOrder: false, accountStorage: DemoAccountStorage())
        await store.refreshAll()
        let drag = ProviderReorderDrag()
        let hosting = NSHostingView(rootView: PopoverView(store: store, onOpenSettings: {}, reorderDriver: drag))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 1100),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary]
        window.contentView = hosting; window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func settle() async {
            for _ in 0..<16 {
                hosting.layoutSubtreeIfNeeded(); hosting.displayIfNeeded()
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        await settle()
        let before = try #require(drag.hitFrames["codex#0"])
        let original = try #require(drag.frames["claude#0"])
        let point = CGPoint(x: original.maxX - 12, y: original.minY + 12)
        drag.handles = [.claude: [CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4)]]
        drag.begin(at: point, items: drag.hitItems)
        await settle()
        await source.addRows()
        await store.refreshAll()
        await settle()
        #expect(drag.lift != nil) // Same account and IDs; a normal poll doesn't cancel.
        let measured = try #require(drag.frames["claude#0"])
        #expect(measured.height > original.height + 20) // Actual card content grew.
        #expect(drag.frozenFrames["claude#0"] == original)
        #expect(drag.hitFrames["codex#0"] == before) // Its reserved space did not.
        drag.cancel()
        await settle()
        #expect(drag.hitFrames["codex#0"]!.minY > before.minY + 20) // Adopt the fresh size afterward.
    }

    @Test func aNoOpSplitDropKeepsBothFragmentsThroughLanding() async throws {
        let store = PopoverRenderHarness.multiStore(for: .envelope)
        await store.refreshAll()
        let drag = ProviderReorderDrag()
        let hosting = NSHostingView(rootView: PopoverView(store: store, onOpenSettings: {}, reorderDriver: drag))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 1100),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary]
        window.contentView = hosting; window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func settle() async {
            for _ in 0..<16 {
                hosting.layoutSubtreeIfNeeded(); hosting.displayIfNeeded()
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        await settle()
        let originalItems = drag.hitItems
        let originalFrames = drag.frames
        let split = try #require(originalItems.first { candidate in
            candidate.providerID != nil && originalItems.contains {
                $0.providerID == candidate.providerID && $0.column != candidate.column
            }
        }?.providerID)
        let second = try #require(originalItems.first { $0.providerID == split && $0.column == 1 })
        let source = try #require(originalFrames[second.id])
        let point = CGPoint(x: source.maxX - 12, y: source.minY + 12)
        drag.handles = [split: [CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4)]]
        drag.begin(at: point, items: originalItems)
        await settle()
        #expect(drag.projection?.retainsSourceSpace == true)
        drag.beginLanding()
        await settle()
        #expect(drag.frames.keys.sorted() == originalFrames.keys.sorted())
        for item in originalItems where item.providerID == split {
            #expect(drag.frames[item.id] == originalFrames[item.id])
        }
        var moves = 0
        drag.finishLanding(generation: drag.generation) { moves += 1 }
        await settle()
        #expect(moves == 0)
        #expect(drag.lift == nil && drag.projection == nil)
        #expect(drag.frames.keys.sorted() == originalFrames.keys.sorted())
        for item in originalItems where item.providerID == split {
            #expect(drag.frames[item.id] == originalFrames[item.id])
        }
    }

    @Test func pointerPreviewKeepsNonmovingFragmentsInTheirOriginalColumns() async throws {
        let store = PopoverRenderHarness.multiStore(for: .envelope)
        await store.refreshAll()
        let drag = ProviderReorderDrag()
        let hosting = NSHostingView(rootView: PopoverView(store: store, onOpenSettings: {}, reorderDriver: drag))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 1100),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary]
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func settle() async {
            for _ in 0..<12 {
                hosting.layoutSubtreeIfNeeded(); hosting.displayIfNeeded()
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        await settle()
        let original = drag.hitItems.filter { $0.providerID != nil && $0.providerID != .claude }
        #expect(original.contains { $0.providerID == .codex && $0.column == 0 })
        let first = try #require(drag.frames["claude#0"])
        let point = CGPoint(x: first.minX + 8, y: first.minY + 8)
        drag.handles = [.claude: [CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4)]]
        drag.begin(at: point, items: drag.hitItems)
        let target = ProviderReorderTarget(placement: .before(.codex), column: 1)
        drag.lift?.target = target
        drag.projection = ProviderReorderProjection(provider: .claude, target: target)
        await settle()
        #expect(drag.hitItems.filter { $0.providerID != nil && $0.providerID != .claude } == original)
        #expect(store.providerOrder.first == .claude)
        drag.beginLanding()
        await settle()
        // Only release may re-fragment neighbors for the destination plan.
        #expect(drag.hitItems.filter { $0.providerID != nil && $0.providerID != .claude } != original)
        #expect(drag.hitItems.filter { $0.providerID != .claude }.allSatisfy { $0.column == 1 })
        #expect(store.providerOrder.first == .claude) // Landing still precedes the write.
    }

    @Test func targetsFollowVisibleNeighborsAfterATallCardCollapses() throws {
        let drag = ProviderReorderDrag()
        let items = [item(.claude), item(.codex), item(.grok)]
        drag.frames = ["claude": CGRect(x: 0, y: 0, width: 100, height: 400),
                       "codex": CGRect(x: 0, y: 420, width: 100, height: 80),
                       "grok": CGRect(x: 0, y: 520, width: 100, height: 80)]
        drag.handles = [.claude: [CGRect(x: 0, y: 0, width: 24, height: 24)]]
        drag.begin(at: CGPoint(x: 8, y: 8), items: items)
        // The layout collapses Claude to a 32pt chip; target the neighbors where
        // they now draw, rather than the tall card's old vacant space.
        drag.hitItems = [item(.codex), item(.grok)]
        drag.hitFrames = ["codex": CGRect(x: 0, y: 52, width: 100, height: 80),
                          "grok": CGRect(x: 0, y: 152, width: 100, height: 80)]
        let target = try #require(drag.target(at: CGPoint(x: 20, y: 140), items: items, columns: 1, width: 100))
        #expect(target.placement == .before(.grok))
        #expect(drag.lift?.pointer == CGPoint(x: 8, y: 8))
    }

    @Test func onlyARealCurrentLandingWritesOnce() {
        let (drag, items) = oneColumnFixture()
        var moves = 0
        drag.begin(at: CGPoint(x: 12, y: 12), items: items)
        let first = drag.generation
        drag.finishLanding(generation: first) { moves += 1 }
        #expect(drag.lift != nil && moves == 0) // Not released yet.
        drag.beginLanding()
        drag.finishLanding(generation: first) { moves += 1 }
        #expect(drag.lift == nil && moves == 0) // A no-op release only clears the lift.
        drag.begin(at: CGPoint(x: 12, y: 12), items: items)
        drag.updatePointer(CGPoint(x: 12, y: 150), items: items, columns: 1, width: 100,
            visibleRect: CGRect(x: 0, y: 0, width: 100, height: 300), reduceMotion: true)
        drag.beginLanding()
        let second = drag.generation
        drag.finishLanding(generation: first) { moves += 1 }
        #expect(drag.lift != nil && moves == 0) // An old animation cannot finish this one.
        drag.finishLanding(generation: second) { moves += 1 }
        drag.finishLanding(generation: second) { moves += 1 }
        #expect(drag.lift == nil && moves == 1)
    }

    @Test func onlyTheCurrentLandingCanCommit() {
        let drag = ProviderReorderDrag()
        let rows = [item(.claude), item(.codex)]
        drag.frames = ["claude": CGRect(x: 0, y: 0, width: 100, height: 60)]
        drag.handles = [.claude: [CGRect(x: 0, y: 0, width: 24, height: 24)]]
        drag.begin(at: CGPoint(x: 8, y: 8), items: rows)
        let generation = drag.generation
        #expect(!drag.canCommit(generation: generation))
        drag.beginLanding()
        #expect(drag.canCommit(generation: generation))
        drag.cancel()
        #expect(!drag.canCommit(generation: generation))
        drag.rejectedGesture = false
        drag.begin(at: CGPoint(x: 8, y: 8), items: rows)
        drag.beginLanding()
        #expect(!drag.canCommit(generation: generation))
        #expect(drag.canCommit(generation: drag.generation))
    }

    // MARK: - PopoverPlanModel: order-only move keeps the open generation and two columns

    private func slots(_ provider: ProviderID, _ count: Int) -> [PopoverColumnSlot] {
        (0..<count).map { PopoverColumnSlot(id: "\(provider.raw)/\($0)", providerID: provider) }
    }

    private func measure(_ model: PopoverPlanModel, _ slots: [PopoverColumnSlot], height: CGFloat) async {
        for slot in slots { model.record(slot.isSpend ? 40 : height, for: slot.id) }
        try? await Task.sleep(for: .milliseconds(5))
    }

    private func twoColumnModel() async -> (PopoverPlanModel, [PopoverColumnSlot], Int) {
        let model = PopoverPlanModel(cap: 640)
        let all = slots(.claude, 7) + slots(.codex, 1)
        model.update(slots: all)
        await measure(model, all, height: 74)
        return (model, all, model.plan?.generation ?? -1)
    }

    @Test func anOrderOnlyMoveKeepsTheGenerationAndTwoColumnsThenCloseReplans() async {
        let (model, all, generation) = await twoColumnModel()
        #expect(model.plan?.columnCount == 2)

        model.moveProvider(.codex, to: .before(.claude), destinationColumn: 0, slots: all)
        let moved = try? #require(model.plan)
        #expect(moved?.columnCount == 2)            // KTD8: the move keeps two columns
        #expect(moved?.generation == generation)    // and the same open generation
        #expect(moved?.itemIDs.first == "codex/0")  // Codex's group moved to the top

        model.popoverDidClose()
        let replanned = try? #require(model.plan)
        #expect((replanned?.generation ?? 0) > generation) // close opens a new generation
    }

    @Test func anOrderOnlySlotReorderKeepsTwoColumnsInPlace() async {
        let (model, all, generation) = await twoColumnModel()
        // The same provider set in a new order (a menu/Settings move that only reorders).
        let reordered = slots(.codex, 1) + slots(.claude, 7)
        model.update(slots: reordered)
        let plan = try? #require(model.plan)
        #expect(plan?.columnCount == 2)                              // still two columns
        #expect(plan?.generation == generation)                     // in place, not a new open
        #expect(plan.map { Set($0.itemIDs) } == Set(reordered.map(\.id)))
    }
}

/// A real store poll can add model windows while account identity and slot IDs stay the same.
private actor ReorderPollingProvider: UsageProvider {
    nonisolated let id = ProviderID.claude
    nonisolated let displayName = "Claude"
    private var snapshot = DemoFixture.claudeSnapshot
    func fetchSnapshot() async -> UsageSnapshot { snapshot }
    func addRows() {
        let extra = (0..<4).map { index in
            UsageWindow(kind: .other("Polling row \(index)"), utilization: 42,
                resetsAt: Date().addingTimeInterval(86_400))
        }
        snapshot = UsageSnapshot(providerID: .claude, windows: snapshot.windows + extra,
            planLabel: snapshot.planLabel, capturedAt: .now, freshness: .live)
    }
}
