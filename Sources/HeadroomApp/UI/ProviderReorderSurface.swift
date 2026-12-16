#if SWIFT_PACKAGE
import HeadroomSharedUI
#endif
import SwiftUI
import AppKit
import Observation
import HeadroomCore

struct ProviderReorderItem: Equatable, Sendable {
    let id: String
    let providerID: ProviderID?
    let column: Int
}

struct ProviderReorderTarget: Equatable, Sendable {
    let placement: ProviderOrder.Placement
    let column: Int
}

struct ProviderReorderProjection: Equatable, Sendable {
    let provider: ProviderID
    let target: ProviderReorderTarget
    var landing = false
    var retainsSourceSpace = false
    func order(among ids: [ProviderID]) -> [ProviderID] {
        var order = ProviderOrder(builtIn: ids)
        order.move(provider, to: target.placement)
        return order.resolved
    }
}

/// Geometry is not observed by the popover. Only the small drag surface reads pointer
/// state; the layout owns both pointer placement and the flight to the destination.
@MainActor
@Observable
final class ProviderReorderDrag {
    struct Lift: Equatable, Sendable {
        let provider: ProviderID
        let generation: Int
        let sourceID: String
        let sourceFrame: CGRect
        let sourceColumn: Int
        var pointer: CGPoint
        var target: ProviderReorderTarget
        var landing = false
        /// Keep the chip before the cursor; clamp when the surface edge prevents that.
        func pointerOrigin(chipWidth: CGFloat, surfaceWidth: CGFloat) -> CGPoint {
            // 12pt clears the closed-hand cursor while keeping the chip close to the grab.
            CGPoint(x: min(max(pointer.x - chipWidth - 12, 0), max(surfaceWidth - chipWidth, 0)),
                y: pointer.y - ProviderReorderMetrics.chipHeight / 2)
        }
    }
    var lift: Lift?
    // The parent observes only target changes. Pointer writes never invalidate it.
    var projection: ProviderReorderProjection?
    var edge = 0
    @ObservationIgnored var frames: [String: CGRect] = [:]
    @ObservationIgnored var handles: [ProviderID: [CGRect]] = [:]
    @ObservationIgnored var hitFrames: [String: CGRect] = [:]
    @ObservationIgnored var hitItems: [ProviderReorderItem] = []
    @ObservationIgnored var frozenFrames: [String: CGRect] = [:]
    @ObservationIgnored var frozenItems: [ProviderReorderItem] = []
    @ObservationIgnored var restingHeight: CGFloat = 0
    @ObservationIgnored var frozenHeight: CGFloat = 0
    @ObservationIgnored var currentVisibleRect: @MainActor () -> CGRect = { .zero }
    /// Native hosts can exercise the system read-only accessibility value without changing macOS settings.
    @ObservationIgnored var reduceMotionOverride: Bool?
    @ObservationIgnored var generation = 0
    @ObservationIgnored var rejectedGesture = false

    func begin(at point: CGPoint, items: [ProviderReorderItem]) {
        guard lift == nil, !rejectedGesture else { return }
        guard let id = items.compactMap(\.providerID).first(where: { id in
            handles[id, default: []].contains { $0.contains(point) }
        }) else { rejectedGesture = true; return }
        let source = items.first { $0.providerID == id && frames[$0.id]?.contains(point) == true }
            ?? items.first { $0.providerID == id }
        guard let source, let frame = frames[source.id] else { rejectedGesture = true; return }
        generation += 1
        frozenFrames = frames
        frozenItems = items
        frozenHeight = restingHeight
        lift = Lift(provider: id, generation: generation, sourceID: source.id, sourceFrame: frame, sourceColumn: source.column,
            pointer: point, target: ProviderReorderTarget(placement: .before(id), column: source.column))
        projection = ProviderReorderProjection(provider: id, target: lift!.target, retainsSourceSpace: true)
    }

    func target(at point: CGPoint, items: [ProviderReorderItem], columns: Int, width: CGFloat) -> ProviderReorderTarget? {
        guard let lift else { return nil }
        let hasLiveTargets = !hitItems.isEmpty && !hitFrames.isEmpty
        let items = hasLiveTargets ? hitItems : (frozenItems.isEmpty ? items : frozenItems)
        let frames = hasLiveTargets ? hitFrames : frozenFrames
        let column = columns == 2 && point.x > width / 2 ? 1 : 0
        let others = items.filter { $0.providerID != lift.provider && $0.column == column }
        for item in others {
            guard let frame = frames[item.id], point.y < frame.midY else { continue }
            return ProviderReorderTarget(placement: item.providerID.map(ProviderOrder.Placement.before) ?? .end,
                column: column)
        }
        // The gap after column zero is still before column one's first provider.
        let next = items.first { $0.column > column && $0.providerID != lift.provider }
        return ProviderReorderTarget(placement: next?.providerID.map(ProviderOrder.Placement.before) ?? .end,
            column: column)
    }

    func updatePointer(_ point: CGPoint, items: [ProviderReorderItem], columns: Int,
                       width: CGFloat, visibleRect: CGRect, reduceMotion: Bool) {
        guard var lift = self.lift, !lift.landing else { return }
        // Pointer has no animation; only target/neighbor placement uses the spring.
        lift.pointer = point
        self.lift = lift
        if let target = target(at: point, items: items, columns: columns, width: width), target != lift.target {
            withAnimation(HeadroomMotion.resolved(HeadroomMotion.reorder, .movement, reduceMotion: reduceMotion)) {
                self.lift?.target = target
                var originalOrder = ProviderOrder(builtIn: frozenItems.compactMap(\.providerID))
                let changesOrder = originalOrder.move(lift.provider, to: target.placement)
                projection = ProviderReorderProjection(provider: lift.provider, target: target,
                    retainsSourceSpace: !changesOrder && target.column == lift.sourceColumn)
            }
        }
        let clip = visibleRect
        // A 28pt clip-edge band starts scrolling before the pointer leaves the list.
        edge = clip.contains(point) && point.y < clip.minY + 28 ? -1
            : clip.contains(point) && point.y > clip.maxY - 28 ? 1 : 0
    }

    func beginLanding() {
        guard lift != nil, projection != nil else { return }
        edge = 0
        lift?.landing = true
        projection?.landing = true
    }

    func canCommit(generation: Int) -> Bool {
        self.generation == generation && lift?.generation == generation
            && lift?.landing == true && projection?.landing == true
    }

    func finishLanding(generation: Int, onMove: () -> Void) {
        guard canCommit(generation: generation) else { return }
        if projection?.retainsSourceSpace != true { onMove() }
        lift = nil
        projection = nil
        frozenFrames = [:]
        frozenItems = []
    }

    func cancel() {
        edge = 0
        generation += 1
        lift = nil
        projection = nil
        frozenFrames = [:]
        frozenItems = []
        hitFrames = [:]
        hitItems = []
        rejectedGesture = true // Esc must not restart a held mouse gesture.
    }
}

private struct ProviderReorderItemKey: LayoutValueKey { static let defaultValue: ProviderReorderItem? = nil }
private enum ProviderReorderMetrics {
    // A 32pt chip replaces an arbitrarily tall account card and reserves one drop slot.
    static let chipHeight: CGFloat = 32
}
private struct ProviderReorderChipKey: LayoutValueKey { static let defaultValue = false }
private struct ProviderReorderHandlesKey: PreferenceKey {
    static let defaultValue: [ProviderID: [CGRect]] = [:]
    static func reduce(value: inout [ProviderID: [CGRect]], nextValue: () -> [ProviderID: [CGRect]]) {
        value.merge(nextValue(), uniquingKeysWith: +)
    }
}
private struct ProviderReorderSpaceKey: EnvironmentKey { static let defaultValue: UUID? = nil }
private struct ProviderReorderLiftedKey: EnvironmentKey { static let defaultValue: ProviderID? = nil }
private struct ProviderReorderActiveKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    fileprivate var providerReorderSpace: UUID? {
        get { self[ProviderReorderSpaceKey.self] }
        set { self[ProviderReorderSpaceKey.self] = newValue }
    }
    var providerReorderLiftedID: ProviderID? {
        get { self[ProviderReorderLiftedKey.self] }
        set { self[ProviderReorderLiftedKey.self] = newValue }
    }
    var providerReorderActive: Bool {
        get { self[ProviderReorderActiveKey.self] }
        set { self[ProviderReorderActiveKey.self] = newValue }
    }
}

extension View {
    func providerReorderItem(_ item: ProviderReorderItem) -> some View {
        layoutValue(key: ProviderReorderItemKey.self, value: item)
    }
}

/// Six 2pt dots, separated by 2pt: a familiar grip, quieter than the provider mark.
private struct ProviderReorderGrip: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for row in 0..<3 {
            for column in 0..<2 {
                path.addEllipse(in: CGRect(x: rect.minX + CGFloat(column) * 4,
                    y: rect.minY + CGFloat(row) * 4, width: 2, height: 2))
            }
        }
        return path
    }
}

/// A handle's frame is reported in the parent's stable gesture space. A split
/// provider may report two handles; either starts the same provider-wide move.
struct ProviderReorderHandle: View {
    let providerID: ProviderID
    @Environment(\.providerReorderSpace) private var space
    @Environment(\.providerReorderActive) private var active
    var body: some View {
        ProviderReorderGrip()
            .fill(.secondary)
            .frame(width: 6, height: 10)
            // 24pt keeps the small grip easy to grab without covering card controls.
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
            .pointerStyle(active ? .grabActive : .grabIdle)
            .accessibilityHidden(true) // Equivalent named actions live on the card/group.
            .background {
                if let space {
                    GeometryReader { proxy in
                        Color.clear.preference(key: ProviderReorderHandlesKey.self,
                            value: [providerID: [proxy.frame(in: .named(space))]])
                    }
                }
            }
    }
}

/// The bridge reads the enclosing scroll clip, without publishing geometry up the
/// view tree. It scrolls only while this surface holds a drag near a clip edge.
@MainActor
private final class ProviderReorderViewport {
    weak var view: NSView?
    var scrollView: NSScrollView? { view?.enclosingScrollView }
    var visibleRect: CGRect {
        guard let view else { return .zero }
        guard let scroll = scrollView else { return view.bounds }
        // scrollClipDisabled lets native visibleRect bleed under the header/footer.
        // Drops and edge scrolling use the actual clip bounds in the gesture's space.
        return view.convert(scroll.contentView.bounds, from: scroll.contentView).intersection(view.bounds)
    }
    func scroll(_ delta: CGFloat) -> CGFloat {
        guard let scroll = scrollView else { return 0 }
        let clip = scroll.contentView
        let old = clip.bounds.origin.y
        let limit = max(0, (scroll.documentView?.bounds.height ?? 0) - clip.bounds.height)
        let direction: CGFloat = clip.isFlipped ? 1 : -1
        let next = min(max(old + delta * direction, 0), limit)
        guard next != old else { return 0 }
        clip.scroll(to: CGPoint(x: clip.bounds.origin.x, y: next))
        scroll.reflectScrolledClipView(clip)
        return (next - old) * direction
    }
}
private struct ProviderReorderViewportReader: NSViewRepresentable {
    let viewport: ProviderReorderViewport
    final class FlippedView: NSView { override var isFlipped: Bool { true } }
    func makeNSView(context: Context) -> NSView {
        let view = FlippedView(); viewport.view = view; return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct ProviderReorderSurface<Content: View>: View {
    let items: [ProviderReorderItem]
    var columnCount = 1
    var metrics = AccountColumnsMetrics.popover
    var flexibleWidth = false
    let name: (ProviderID) -> String
    let onMove: (ProviderID, ProviderReorderTarget) -> Void
    var controller: ProviderReorderDrag? = nil
    var validityIDs: [String] = []
    // Construct content only when the parent/target changes. Pointer frames reuse
    // this same value, so layout moves cards without rebuilding their account rows.
    private let content: Content

    init(items: [ProviderReorderItem], columnCount: Int = 1,
         metrics: AccountColumnsMetrics = .popover, flexibleWidth: Bool = false,
         name: @escaping (ProviderID) -> String,
         onMove: @escaping (ProviderID, ProviderReorderTarget) -> Void,
         controller: ProviderReorderDrag? = nil, validityIDs: [String] = [],
         @ViewBuilder content: () -> Content) {
        self.items = items
        self.columnCount = columnCount
        self.metrics = metrics
        self.flexibleWidth = flexibleWidth
        self.name = name
        self.onMove = onMove
        self.controller = controller
        self.validityIDs = validityIDs
        self.content = content()
    }
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { drag.reduceMotionOverride ?? systemReduceMotion }
    @State private var ownDrag = ProviderReorderDrag()
    private var drag: ProviderReorderDrag { controller ?? ownDrag }
    @State private var viewport = ProviderReorderViewport()
    @State private var space = UUID()
    @State private var escapeMonitor: Any?
    @State private var width: CGFloat = 0
    @State private var liftPhase: CGFloat = 0
    @State private var liftPhaseStart: CGFloat = 0
    @GestureState private var pressing = false

    var body: some View {
        let _ = BenchCounters.hit("ProviderReorderSurface")
        let lift = drag.lift
        let phase = reduceMotion ? liftPhaseStart + 1 : liftPhase
        ProviderReorderLayout(columns: columnCount, metrics: metrics, flexibleWidth: flexibleWidth,
            lift: lift, frozenHeight: drag.frozenHeight, liftPhase: phase, liftPhaseStart: liftPhaseStart,
            sourceFrames: drag.frozenFrames, retainsSourceSpace: drag.projection?.retainsSourceSpace == true,
            report: { [drag] frames, height, hitFrames, hitItems in
                MainActor.assumeIsolated {
                    drag.frames = frames
                    drag.restingHeight = height
                    drag.hitFrames = hitFrames
                    drag.hitItems = hitItems
                }
            }) {
                content
                // Match the mark/name rhythm of the Accounts group header. The 32pt
                // chip deliberately replaces a potentially 20-account card while lifted.
                HStack(spacing: 7) {
                    if let id = lift?.provider {
                        ProviderLogoView(providerID: id, size: 15)
                        Text(name(id)).font(SettingsType.groupLabel)
                    }
                }
                .modifier(ProviderReorderLiftFade(phase: phase, start: liftPhaseStart))
                .animation(HeadroomMotion.resolved(HeadroomMotion.settle, .movement,
                    reduceMotion: reduceMotion), value: liftPhase)
                // Local drag chrome: 10pt inset fits the short mark/name label, and an
                // 8pt corner keeps this temporary chip compact beside the full card.
                .padding(.horizontal, 10).frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                // A single soft 8pt shadow, 3pt below, separates the lift from neighbors.
                .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
                .opacity(lift?.landing == false ? 1 : 0)
                .transaction { if lift?.landing != true { $0.animation = nil } }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .layoutValue(key: ProviderReorderChipKey.self, value: true)
        }
        .environment(\.providerReorderSpace, space)
        .environment(\.providerReorderActive, lift != nil)
        .environment(\.providerReorderLiftedID, lift?.landing == false ? lift?.provider : nil)
        .coordinateSpace(name: space)
        .background(ProviderReorderViewportReader(viewport: viewport))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onPreferenceChange(ProviderReorderHandlesKey.self) { [drag] handles in drag.handles = handles }
        .simultaneousGesture(DragGesture(minimumDistance: 3, coordinateSpace: .named(space))
            .updating($pressing) { _, state, _ in state = true }
            .onChanged { value in
                drag.begin(at: value.startLocation, items: items)
                updatePointer(value.location)
            }
            .onEnded { value in
                defer { drag.rejectedGesture = false }
                guard let lift = drag.lift, !lift.landing else { return }
                let visible = viewport.visibleRect
                guard visible.contains(value.location) else { cancel(); return }
                land(lift)
            })
        .onChange(of: pressing) { _, pressed in
            if !pressed {
                if drag.lift?.landing == false { cancel() }
                drag.rejectedGesture = false
            }
        }
        .onChange(of: lift?.generation) { _, generation in
            guard generation != nil else { return }
            // Advance a phase instead of resetting to zero: a cancel and second lift
            // may coalesce into one frame. Each generation still gets its own morph.
            liftPhaseStart = liftPhase
            withAnimation(HeadroomMotion.resolved(HeadroomMotion.settle, .movement, reduceMotion: reduceMotion)) {
                liftPhase += 1
            }
        }
        .onChange(of: validityIDs) { _, _ in cancel() }
        .task(id: drag.edge) {
            guard drag.edge != 0 else { return }
            while !Task.isCancelled, let lift = drag.lift, !lift.landing {
                // Five points per 16ms tick is a bounded ~300pt/s, only while lifted.
                let moved = viewport.scroll(CGFloat(drag.edge) * 5)
                if moved != 0 { updatePointer(CGPoint(x: lift.pointer.x, y: lift.pointer.y + moved)) }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        .onAppear {
            drag.rejectedGesture = false
            let currentViewport = viewport
            drag.currentVisibleRect = { [weak currentViewport] in currentViewport?.visibleRect ?? .zero }
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                let consumed = MainActor.assumeIsolated {
                    if event.keyCode == 53, drag.lift != nil, event.window == viewport.view?.window {
                        cancel(); return true
                    }
                    return false
                }
                return consumed ? nil : event
            }
        }
        .onDisappear {
            cancel()
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
            escapeMonitor = nil
            drag.currentVisibleRect = { .zero }
        }
    }

    private func updatePointer(_ point: CGPoint) {
        drag.updatePointer(point, items: items, columns: columnCount, width: width,
            visibleRect: viewport.visibleRect, reduceMotion: reduceMotion)
    }

    private func land(_ lift: ProviderReorderDrag.Lift) {
        let commit = {
            guard drag.canCommit(generation: lift.generation) else { return }
            withAnimation(HeadroomMotion.resolved(HeadroomMotion.reorder, .movement, reduceMotion: reduceMotion)) {
                drag.finishLanding(generation: lift.generation) {
                    onMove(lift.provider, lift.target)
                }
            }
        }
        if reduceMotion {
            drag.beginLanding(); commit()
        } else {
            withAnimation(HeadroomMotion.dragSettle, completionCriteria: .removed) {
                drag.beginLanding()
            } completion: { commit() }
        }
    }

    private func cancel() { drag.cancel(); drag.rejectedGesture = pressing }
}

/// Only the label fades; the persistent surface owns the rectangle throughout the morph.
private struct ProviderReorderLiftFade: @preconcurrency AnimatableModifier {
    var phase: CGFloat
    let start: CGFloat
    var animatableData: CGFloat {
        get { phase }
        set { phase = newValue }
    }
    func body(content: Content) -> some View {
        content.opacity(Double(min(max(phase - start, 0), 1)))
    }
}

/// The chip is a persistent layout subview: release clears its pointer input in one
/// animated transaction. No .offset-to-layout handover, and no delayed store writes
/// survive a cancellation or account-set change.
private struct ProviderReorderLayout: Layout {
    let columns: Int
    let metrics: AccountColumnsMetrics
    let flexibleWidth: Bool
    let lift: ProviderReorderDrag.Lift?
    let frozenHeight: CGFloat
    var liftPhase: CGFloat
    let liftPhaseStart: CGFloat
    let sourceFrames: [String: CGRect]
    let retainsSourceSpace: Bool
    var animatableData: CGFloat {
        get { liftPhase }
        set { liftPhase = newValue }
    }
    let report: @Sendable ([String: CGRect], CGFloat, [String: CGRect], [ProviderReorderItem]) -> Void

    struct Arrangement { var frames: [Int: CGRect]; var height: CGFloat; var chip: CGPoint }
    struct Cache { var resting: Arrangement?; var width: CGFloat? }
    func makeCache(subviews: Subviews) -> Cache { Cache() }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width = flexibleWidth ? (proposal.width ?? metrics.columnWidth) : metrics.gridWidth(columns: columns)
        let resting = arrange(subviews, width: width, dragging: false)
        cache.resting = resting
        cache.width = width
        return CGSize(width: width, height: lift?.landing == false ? frozenHeight : resting.height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let resting = cache.width == bounds.width ? cache.resting ?? arrange(subviews, width: bounds.width, dragging: false)
            : arrange(subviews, width: bounds.width, dragging: false)
        let chipWidth = subviews.first { $0[ProviderReorderChipKey.self] }?
            .sizeThatFits(ProposedViewSize(width: nil, height: ProviderReorderMetrics.chipHeight)).width ?? 0
        let pointerOrigin = lift?.pointerOrigin(chipWidth: chipWidth, surfaceWidth: bounds.width) ?? .zero
        let progress = min(max(liftPhase - liftPhaseStart, 0), 1)
        let chipFrame = lift.map { lift -> CGRect in
            let target = CGRect(origin: pointerOrigin, size: CGSize(width: chipWidth,
                height: ProviderReorderMetrics.chipHeight))
            let source = lift.sourceFrame
            return CGRect(x: source.minX + (target.minX - source.minX) * progress,
                y: source.minY + (target.minY - source.minY) * progress,
                width: source.width + (target.width - source.width) * progress,
                height: source.height + (target.height - source.height) * progress)
        } ?? .zero
        // Release restores the full geometry in the landing transaction. Committing
        // afterward changes neither neighbor positions nor the scroll content height.
        let drawn = lift?.landing == false ? arrange(subviews, width: bounds.width, dragging: true,
            measured: resting, pointerOrigin: chipFrame.origin) : resting
        let cardWidth = flexibleWidth ? bounds.width : metrics.columnWidth
        var frames: [String: CGRect] = [:]
        var hitFrames: [String: CGRect] = [:]
        var hitItems: [ProviderReorderItem] = []
        for (index, subview) in subviews.enumerated() {
            if subview[ProviderReorderChipKey.self] {
                let landingPoint = retainsSourceSpace ? lift?.sourceFrame.origin ?? drawn.chip : drawn.chip
                let frame = lift?.landing == false ? chipFrame
                    : CGRect(origin: landingPoint, size: CGSize(width: chipWidth, height: ProviderReorderMetrics.chipHeight))
                subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), anchor: .topLeading,
                    proposal: ProposedViewSize(width: frame.width, height: frame.height))
            } else if let frame = drawn.frames[index] {
                subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                    anchor: .topLeading, proposal: ProposedViewSize(width: cardWidth, height: nil))
                if let item = subview[ProviderReorderItemKey.self] {
                    if let restingFrame = resting.frames[index] { frames[item.id] = restingFrame }
                    if (lift == nil || item.providerID != lift?.provider), frame.height > 0 {
                        // Neighbors move when a tall card collapses. Hit-test where
                        // they draw now; retain the frozen origin/height for the lift.
                        hitFrames[item.id] = frame
                        hitItems.append(item)
                    }
                }
            }
        }
        report(frames, resting.height, hitFrames, hitItems)
    }
    private func arrange(_ subviews: Subviews, width: CGFloat, dragging: Bool,
                         measured: Arrangement? = nil, pointerOrigin: CGPoint = .zero) -> Arrangement {
        let cardWidth = flexibleWidth ? width : metrics.columnWidth
        let entries = subviews.enumerated().compactMap { index, view -> (Int, ProviderReorderItem)? in
            view[ProviderReorderItemKey.self].map { (index, $0) }
        }
        var heights = Array(repeating: CGFloat(0), count: max(columns, 1))
        var occupied = Set<Int>()
        var result = Arrangement(frames: [:], height: 0, chip: .zero)
        var inserted = false
        func append(_ column: Int, height: CGFloat) -> CGPoint {
            let column = min(max(column, 0), heights.count - 1)
            if occupied.contains(column) { heights[column] += metrics.cardGap }
            occupied.insert(column)
            let point = CGPoint(x: flexibleWidth ? 0 : metrics.columnX(column), y: heights[column])
            heights[column] += height
            return point
        }
        func insertChip(in column: Int) {
            guard dragging, !inserted else { return }
            result.chip = append(column, height: ProviderReorderMetrics.chipHeight); inserted = true
        }
        for (index, item) in entries {
            if dragging, let lift {
                if item.providerID == lift.provider {
                    if retainsSourceSpace {
                        // A lift alone does not move neighbors or their hit targets.
                        let height = sourceFrames[item.id]?.height ?? measured?.frames[index]?.height
                            ?? subviews[index].sizeThatFits(ProposedViewSize(width: cardWidth, height: nil)).height
                        let origin = append(item.column, height: height)
                        if item.id != lift.sourceID {
                            result.frames[index] = CGRect(origin: origin, size: .zero)
                            continue
                        }
                    } else {
                        insertChip(in: item.column)
                    }
                    // Hidden provider content keeps its identity until after landing.
                    result.frames[index] = CGRect(origin: pointerOrigin, size: .zero)
                    continue
                }
            }
            let height = measured.map { $0.frames[index]?.height ?? 0 }
                ?? subviews[index].sizeThatFits(ProposedViewSize(width: cardWidth, height: nil)).height
            guard height > 0 else { continue }
            let point = append(item.column, height: height)
            result.frames[index] = CGRect(x: point.x, y: point.y, width: cardWidth, height: height)
            if let lift, item.providerID == lift.provider, !inserted {
                result.chip = point
                inserted = true
            }
        }
        result.height = heights.max() ?? 0
        return result
    }
}
