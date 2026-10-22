import SwiftUI

/// The floating controls down the right edge: layers, location/compass, 2D/3D, search.
///
/// One fused Liquid Glass column, the way the main map fuses its location and modes buttons,
/// rather than four separate bubbles — at arm's length on a dash mount a single column is one
/// target to find instead of four.
struct DriveSideRail: View {
    let tracking: DriveTrackingMode
    let perspective: DrivePerspective
    /// The map's current rotation, which the compass dial counter-rotates to keep pointing north.
    let mapHeading: Double
    let isRotated: Bool
    let onLayers: () -> Void
    let onLocation: () -> Void
    let onAlignNorth: () -> Void
    let onTogglePerspective: () -> Void
    let onSearch: () -> Void

    var body: some View {
        GlassEffectContainer(spacing: 0) {
            VStack(spacing: 0) {
                railButton(action: onLayers) {
                    Image(systemName: "square.2.layers.3d")
                }
                .accessibilityLabel("Map layers")
                .accessibilityIdentifier("driveLayersButton")

                divider

                railButton(action: onLocation) {
                    CompassDial(
                        heading: mapHeading,
                        showsNeedle: isRotated || tracking == .headingFollow,
                        symbol: tracking.symbol,
                        isActive: tracking != .freeRoam
                    )
                }
                .accessibilityLabel(tracking.accessibilityLabel)
                .accessibilityIdentifier("driveLocationButton")
                .accessibilityAction(named: "Face north", onAlignNorth)

                divider

                railButton(action: onTogglePerspective) {
                    Text(perspective == .cockpit ? "2D" : "3D")
                        .scaledFont(size: 16, weight: .bold, relativeTo: .callout)
                        .contentTransition(.numericText())
                }
                .accessibilityLabel(perspective == .cockpit ? "Switch to top-down view" : "Switch to 3D view")
                .accessibilityIdentifier("drivePerspectiveButton")

                divider

                railButton(action: onSearch) {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel("Search")
                .accessibilityIdentifier("driveSearchButton")
            }
            .glassEffect(.regular.interactive(), in: Capsule())
        }
    }

    private var divider: some View {
        Divider()
            .frame(width: 30)
            .overlay(Color.primary.opacity(0.15))
    }

    private func railButton<Label: View>(action: @escaping () -> Void, @ViewBuilder label: () -> Label) -> some View {
        Button {
            Haptics.select()
            action()
        } label: {
            label()
                .scaledFont(size: 18, weight: .semibold, relativeTo: .body)
                .foregroundStyle(.primary)
                .frame(width: 52, height: 52)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The location glyph inside a compass ring whose north tick stays on true north as the map
/// turns. The tick only shows once the map is actually rotated — on a north-up map it would be a
/// red dot that says nothing.
private struct CompassDial: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let heading: Double
    let showsNeedle: Bool
    let symbol: String
    let isActive: Bool

    var body: some View {
        ZStack {
            if showsNeedle {
                ZStack {
                    Circle()
                        .stroke(Color.primary.opacity(0.25), lineWidth: 1.5)
                    Image(systemName: "arrowtriangle.up.fill")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(.red)
                        .offset(y: -17)
                }
                .frame(width: 34, height: 34)
                .rotationEffect(.degrees(-heading))
                .transition(.opacity)
            }

            Image(systemName: symbol)
                .foregroundStyle(isActive ? Color.accentColor : Color.primary)
                .contentTransition(.symbolEffect(.replace))
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: showsNeedle)
    }
}

/// Default vector versus 3D satellite, as two big previews rather than a list of names.
struct DriveLayerSheet: View {
    @Binding var layer: DriveMapLayer
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            ZStack {
                Text("Map Layer")
                    .scaledFont(size: 20, weight: .bold, relativeTo: .title3)
                HStack {
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .scaledFont(size: 14, weight: .bold, relativeTo: .subheadline)
                            .foregroundStyle(.secondary)
                            .frame(width: 30, height: 30)
                            .background(.quaternary, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close map layers")
                }
            }

            HStack(spacing: 14) {
                ForEach(DriveMapLayer.allCases) { candidate in
                    LayerTile(layer: candidate, isSelected: candidate == layer) {
                        Haptics.tap()
                        layer = candidate
                        onClose()
                    }
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
    }
}

private struct LayerTile: View {
    let layer: DriveMapLayer
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14)
                        .fill(previewFill)
                    Image(systemName: layer.symbol)
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                }
                .frame(height: 84)
                .overlay {
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(isSelected ? Color.accentColor : Color.primary.opacity(0.15),
                                lineWidth: isSelected ? 3 : 1)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(layer.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(layer.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2, reservesSpace: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("driveLayer-\(layer.rawValue)")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var previewFill: AnyShapeStyle {
        switch layer {
        case .standard:
            AnyShapeStyle(LinearGradient(
                colors: [Color(red: 0.42, green: 0.55, blue: 0.72), Color(red: 0.27, green: 0.36, blue: 0.50)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ))
        case .satellite:
            AnyShapeStyle(LinearGradient(
                colors: [Color(red: 0.30, green: 0.40, blue: 0.24), Color(red: 0.16, green: 0.22, blue: 0.14)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ))
        }
    }
}
