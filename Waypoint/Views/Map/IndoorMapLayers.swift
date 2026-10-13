import MapboxMaps
import SwiftUI

/// The selected floor, drawn over the street map the way Apple's indoor maps replace the
/// building footprint: rooms shaded by what they are, corridors left light, names on the shops.
struct IndoorMapLayers: MapboxMaps.MapContent {
    let features: [IndoorFeature]

    private var areas: [IndoorFeature] {
        // Big spaces first so rooms drawn on top of a concourse stay visible.
        features.filter(\.isArea).sorted { Self.order($0.kind) < Self.order($1.kind) }
    }
    private var lines: [IndoorFeature] { features.filter { !$0.isArea && $0.coordinates.count > 1 } }
    private var labelled: [IndoorFeature] {
        features.filter { $0.name != nil && $0.isArea && [.shop, .amenity, .room, .gate, .area].contains($0.kind) }
    }

    var body: some MapboxMaps.MapContent {
        PolygonAnnotationGroup(areas) { feature in
            PolygonAnnotation(polygon: Polygon([feature.coordinates]))
                .fillColor(Self.fill(for: feature.kind))
                .fillOutlineColor(Self.outline(for: feature.kind))
        }
        .slot(.top)

        PolylineAnnotationGroup(lines) { feature in
            PolylineAnnotation(lineCoordinates: feature.coordinates)
                .lineColor(feature.kind == .stairs ? UIColor.systemOrange : UIColor(white: 0.45, alpha: 1))
                .lineWidth(feature.kind == .wall ? 1.5 : 2.5)
                .lineEmissiveStrength(1)
        }
        .lineCap(.round)
        .slot(.top)

        PointAnnotationGroup(labelled) { feature in
            PointAnnotation(coordinate: feature.centroid)
                .textField(feature.name ?? "")
                .textSize(11)
                .textColor(UIColor(white: 0.12, alpha: 1))
                .textHaloColor(UIColor.white.withAlphaComponent(0.9))
                .textHaloWidth(1.4)
                .textEmissiveStrength(1)
        }
        .slot(.top)
    }

    private static func order(_ kind: IndoorFeature.Kind) -> Int {
        switch kind {
        case .area: 0
        case .corridor: 1
        case .room: 2
        case .shop, .amenity, .gate: 3
        case .stairs, .wall: 4
        }
    }

    private static func fill(for kind: IndoorFeature.Kind) -> UIColor {
        switch kind {
        case .shop: UIColor(red: 1.00, green: 0.91, blue: 0.80, alpha: 0.96)
        case .amenity: UIColor(red: 0.89, green: 0.93, blue: 1.00, alpha: 0.96)
        case .gate: UIColor(red: 0.88, green: 0.95, blue: 0.88, alpha: 0.96)
        case .corridor: UIColor(white: 1.0, alpha: 0.96)
        case .area: UIColor(red: 0.97, green: 0.96, blue: 0.93, alpha: 0.96)
        case .room, .stairs, .wall: UIColor(red: 0.94, green: 0.93, blue: 0.91, alpha: 0.96)
        }
    }

    private static func outline(for kind: IndoorFeature.Kind) -> UIColor {
        kind == .corridor ? UIColor(white: 0.85, alpha: 1) : UIColor(white: 0.55, alpha: 1)
    }
}

/// Apple's level picker: a vertical pill of floors down the trailing edge, highest on top.
struct IndoorLevelPicker: View {
    let levels: [IndoorLevel]
    @Binding var selected: Double?

    /// Past this many floors the pill scrolls rather than running into the map controls.
    private static let visibleRows = 6
    private static let rowSize: CGFloat = 36

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            rows
        }
        .scrollDisabled(levels.count <= Self.visibleRows)
        .frame(height: CGFloat(min(levels.count, Self.visibleRows)) * (Self.rowSize + 2) - 2)
        .padding(4)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
        .accessibilityIdentifier("indoorLevelPicker")
    }

    private var rows: some View {
        VStack(spacing: 2) {
            ForEach(levels.reversed()) { level in
                let isSelected = level.value == selected
                Button {
                    Haptics.select()
                    selected = level.value
                } label: {
                    Text(level.label)
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .frame(width: Self.rowSize, height: Self.rowSize)
                        .background(isSelected ? Color.accentColor : Color.clear, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Floor \(level.label)")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("indoorLevel-\(level.label)")
            }
        }
    }
}
