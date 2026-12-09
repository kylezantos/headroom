import SwiftUI

/// Compact menu bar vessel strip mirroring Headroom for Mac's menu bar pills at the top of
/// the iOS Usage screen (R9, P0-1, P1-14).
///
/// Built exclusively from shared `HalftoneVesselView`, `ProviderLogoView`, `ProviderStyle`, and
/// `HeadroomTheme` — never imports AppKit, never uses system blue or provider-tinted card fills,
/// and derives every pill directly from `CompanionResolvedContent`.
struct PhoneMenuBarStrip: View {
    let pills: [PhoneMenuBarPill]
    let scale: CGFloat
    let onSelectProvider: (String) -> Void

    @Environment(\.colorScheme) private var scheme

    // Local geometry constants matching Headroom Mac's compact menu bar vessel proportions (11:18).
    private static let vesselWidth: CGFloat = 10
    private static let vesselHeight: CGFloat = 16
    private static let markSize: CGFloat = 11
    private static let pillCornerRadius: CGFloat = 12
    private static let pillHorizontalPadding: CGFloat = 11
    private static let pillVerticalPadding: CGFloat = 7
    private static let pillGap: CGFloat = 8

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Self.pillGap) {
                ForEach(pills) { pill in
                    Button {
                        onSelectProvider(pill.providerID)
                    } label: {
                        pillChip(pill)
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(pill.displayName), \(pill.percentageText)")
                    .accessibilityHint("Jumps to \(pill.displayName)")
                    .accessibilityIdentifier("headroom.menubar.pill.\(pill.providerID)")
                }
            }
            .padding(.vertical, 2) // Room for subtle elevation hairline without clipping
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("headroom.menubar.strip")
    }

    private func pillChip(_ pill: PhoneMenuBarPill) -> some View {
        let dark = scheme == .dark
        return HStack(spacing: 6) {
            ProviderLogoView(providerID: pill.providerID, size: Self.markSize * scale)
            HalftoneVesselView(
                state: vesselState(for: pill),
                motion: .still,
                width: Self.vesselWidth * scale,
                height: Self.vesselHeight * scale,
                columns: 4,
                rows: 7
            )
            .foregroundStyle(vesselInk(for: pill))
            Text(pill.percentageText)
                .font(.system(size: 13 * scale, weight: .semibold).monospacedDigit())
                .foregroundStyle(percentageInk(for: pill))
                .lineLimit(1)
        }
        .padding(.horizontal, Self.pillHorizontalPadding)
        .padding(.vertical, Self.pillVerticalPadding)
        .background(
            HeadroomTheme.tileFill(scheme),
            in: RoundedRectangle(cornerRadius: Self.pillCornerRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Self.pillCornerRadius, style: .continuous)
                .strokeBorder(
                    Color.primary.opacity(dark ? 0.08 : 0.07),
                    lineWidth: 1
                )
        )
    }

    private func vesselState(for pill: PhoneMenuBarPill) -> LoadingPillState {
        if let level = pill.vesselLevel {
            return LoadingPillState(id: pill.providerID, level: level, ink: .full)
        }
        return LoadingPillState(id: pill.providerID, level: 0, ink: .ghost)
    }

    private func vesselInk(for pill: PhoneMenuBarPill) -> Color {
        if pill.isStale || pill.isPending {
            return ProviderStyle.tertiaryText(scheme: scheme)
        }
        guard let severity = pill.severity else {
            return ProviderStyle.secondaryText(scheme: scheme)
        }
        switch severity {
        case .healthy:
            return ProviderStyle.secondaryText(scheme: scheme)
        case .low, .critical:
            return ProviderStyle.severityColor(for: severity, scheme: scheme)
        }
    }

    private func percentageInk(for pill: PhoneMenuBarPill) -> Color {
        if pill.isStale || pill.isPending {
            return ProviderStyle.secondaryText(scheme: scheme)
        }
        return .primary
    }
}
