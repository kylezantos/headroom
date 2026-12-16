#if SWIFT_PACKAGE
import HeadroomSharedUI
#endif
import SwiftUI
import HeadroomCore

/// PO6: one implementation for context menus, Settings header menus and VoiceOver.
struct ProviderOrderMoveActions: View {
    let store: UsageStore
    let providerID: ProviderID
    let visible: [ProviderID]
    var inSettings = false
    var onMove: ((ProviderID, ProviderOrder.Placement) -> Void)?

    var body: some View {
        let index = visible.firstIndex(of: providerID)
        Button("Move Up") { if let index, index > 0 { move(.before(visible[index - 1])) } }
            .disabled(index == nil || index == 0)
        Button("Move Down") { if let index, index + 1 < visible.count { move(.after(visible[index + 1])) } }
            .disabled(index == nil || index == visible.count - 1)
        Button("Move to Top") { move(.top) }.disabled(index == nil || index == 0)
        Button("Move to Bottom") { move(.end) }.disabled(index == nil || index == visible.count - 1)
    }
    private func move(_ placement: ProviderOrder.Placement) {
        if let onMove { onMove(providerID, placement) }
        else { store.moveProvider(providerID, to: placement, among: visible, replayOnNextOpen: inSettings) }
    }
}

struct ProviderOrderMenu: View {
    let store: UsageStore
    let providerID: ProviderID
    let visible: [ProviderID]
    var inSettings = false
    var onMove: ((ProviderID, ProviderOrder.Placement) -> Void)?
    var body: some View {
        ProviderOrderMoveActions(store: store, providerID: providerID, visible: visible,
            inSettings: inSettings, onMove: onMove)
        Divider()
        Button("Reset Order") { store.resetProviderOrder(replayOnNextOpen: inSettings) }
            .disabled(!store.hasCustomProviderOrder)
    }
}

struct ProviderReorderCard<Content: View>: View {
    let store: UsageStore
    let providerID: ProviderID
    let visible: [ProviderID]
    var inSettings = false
    var onMove: ((ProviderID, ProviderOrder.Placement) -> Void)?
    @ViewBuilder let content: () -> Content
    @State private var hovered = false
    @Environment(\.providerReorderActive) private var active
    @Environment(\.providerReorderLiftedID) private var lifted

    var body: some View {
        content()
            .overlay(alignment: .topTrailing) {
                if !inSettings, hovered, !active {
                    ProviderReorderHandle(providerID: providerID)
                        // A small 5pt grip backing sits 4pt inside the card edge, leaving
                        // the card's resting layout and controls untouched.
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                        .padding(4)
                }
            }
            .onHover { hovered = $0 }
            .opacity(lifted == providerID ? 0 : 1)
            // Hidden content shares the chip's pointer position. Release fades it in
            // along the same layout-owned flight, without a second positional source.
            .transaction { if lifted == providerID { $0.animation = nil } }
            .allowsHitTesting(lifted != providerID)
            .contextMenu {
                ProviderOrderMenu(store: store, providerID: providerID, visible: visible,
                    inSettings: inSettings, onMove: onMove)
            }
            .accessibilityActions {
                ProviderOrderMoveActions(store: store, providerID: providerID, visible: visible,
                    inSettings: inSettings, onMove: onMove)
                if store.hasCustomProviderOrder {
                    Button("Reset Order") { store.resetProviderOrder(replayOnNextOpen: inSettings) }
                }
            }
    }
}
