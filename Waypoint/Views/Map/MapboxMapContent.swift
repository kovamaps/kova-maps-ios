import CoreLocation
import MapboxMaps
import SwiftUI

/// One pass of paint along a line: a colour at a width, optionally dashed.
///
/// `dash` is in points, the way SwiftUI's `StrokeStyle` measures it, so the same numbers the
/// MapKit version used carry straight over. Mapbox measures dashes in multiples of the line's
/// width instead, which `StrokedLine` converts.
struct LineStroke: Equatable {
    var color: UIColor
    var width: Double
    var dash: [CGFloat] = []

    init(_ color: Color, width: CGFloat, dash: [CGFloat] = []) {
        self.color = UIColor(color)
        self.width = Double(width)
        self.dash = dash
    }
}

/// A line drawn as a stack of up to three strokes, bottom first — a casing under a fill, or the
/// three-layer navigation line. What `MapPolyline(...).stroke(...)` stacked two or three times
/// was under MapKit.
///
/// Style content rather than map content, so the same line draws in the SwiftUI map and on the
/// CarPlay screen's UIKit `MapView`.
///
/// Every layer sits in Standard's `middle` slot: above the roads, below the place labels and the
/// 3D buildings, which is where Mapbox puts a route so street names stay readable on top of it.
/// Declaration order decides the stacking within the slot, the same way `@MapContentBuilder`
/// order did before — so the congestion overlay still has to be declared after the route it
/// paints over.
struct StrokedLine: MapStyleContent {
    let id: String
    let coordinates: [CLLocationCoordinate2D]
    let strokes: [LineStroke]

    var body: some MapStyleContent {
        if coordinates.count > 1 {
            GeoJSONSource(id: id)
                .data(.geometry(.lineString(LineString(coordinates))))
            if strokes.count > 0 { layer(0) }
            if strokes.count > 1 { layer(1) }
            if strokes.count > 2 { layer(2) }
        }
    }

    private func layer(_ index: Int) -> LineLayer {
        let stroke = strokes[index]
        return LineLayer(id: "\(id)-\(index)", source: id)
            .lineColor(StyleColor(stroke.color))
            .lineWidth(stroke.width)
            .lineCap(.round)
            .lineJoin(.round)
            .lineDashArray(stroke.dash.isEmpty ? [] : stroke.dash.map { Double($0) / max(stroke.width, 1) })
            // Standard dims everything for its dusk and night light presets. Route colours are
            // information, not scenery, so they keep full strength.
            .lineEmissiveStrength(1)
            // Tilted into 3D, a building between the camera and the road would hide the route
            // outright. This keeps the hidden stretch showing through, faintly.
            .lineOcclusionOpacity(0.55)
            .slot(.middle)
    }
}

/// All 29 subway lines, in their MTA colours, as one source.
///
/// Built once: the geometry never changes, and the map content re-evaluates on every location
/// fix. It's handed in as a reference so Mapbox's diff is an identity check rather than a walk
/// over every point of every line. Width grows with zoom — thin enough at city scale that the
/// trunks don't merge into a solid mass, thick enough at street level to be the dominant thing
/// on screen, which is what the MapKit version did by hand off the camera distance.
struct SubwayLinesContent: MapStyleContent {
    /// Immutable once built, so sharing it across isolation is safe.
    final class Geometry: @unchecked Sendable {
        let data: GeoJSONSourceData

        @MainActor static let shared = Geometry()

        @MainActor private init() {
            let features = MTASubwayLines.all.map { line -> Feature in
                var feature = Feature(geometry: .lineString(LineString(line.drawnCoordinates)))
                feature.properties = ["color": .string(StyleColor(UIColor(line.color)).rawValue)]
                return feature
            }
            data = .featureCollection(FeatureCollection(features: features))
        }
    }

    let geometry: Geometry

    var body: some MapStyleContent {
        GeoJSONSource(id: "waypoint-subway")
            .data(geometry.data)
        LineLayer(id: "waypoint-subway-lines", source: "waypoint-subway")
            .lineColor(Exp(.toColor) { Exp(.get) { "color" } })
            .lineWidth(Exp(.interpolate) {
                Exp(.linear)
                Exp(.zoom)
                10; 2.5
                12.5; 3.5
                14; 4.5
                15.5; 5.5
            })
            .lineCap(.round)
            .lineJoin(.round)
            .lineEmissiveStrength(1)
            .minZoom(9.5)
            .slot(.middle)
    }
}

/// Live traffic, Mapbox's own feed, painted over the roads.
///
/// Apple-style: only the stretches that aren't moving get a colour. Free-flowing roads draw
/// nothing, so the map doesn't turn into a sheet of green.
struct TrafficContent: MapStyleContent {
    var body: some MapStyleContent {
        VectorSource(id: "waypoint-traffic")
            .url("mapbox://mapbox.mapbox-traffic-v1")
        LineLayer(id: "waypoint-traffic-lines", source: "waypoint-traffic")
            .sourceLayer("traffic")
            .filter(Exp(.match) {
                Exp(.get) { "congestion" }
                ["moderate", "heavy", "severe"]
                true
                false
            })
            .lineColor(Exp(.match) {
                Exp(.get) { "congestion" }
                "moderate"; UIColor.systemOrange
                "heavy"; UIColor.systemRed
                "severe"; UIColor(red: 0.55, green: 0.05, blue: 0.08, alpha: 1)
                UIColor.clear
            })
            .lineWidth(Exp(.interpolate) {
                Exp(.linear)
                Exp(.zoom)
                10; 1.5
                14; 3
                18; 7
            })
            .lineCap(.round)
            .lineJoin(.round)
            .lineEmissiveStrength(1)
            .slot(.middle)
    }
}

/// The balloon pin, standing in for MapKit's `Marker`: a tinted circle with a glyph, on a
/// point that touches the exact spot.
struct PlacePin: View {
    let tint: Color
    var systemImage: String = "mappin"
    var isSelected = false

    var body: some View {
        let size: CGFloat = isSelected ? 38 : 30
        VStack(spacing: -3) {
            Image(systemName: systemImage)
                .font(.system(size: size * 0.45, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(tint, in: Circle())
                .overlay(Circle().stroke(.white, lineWidth: 2))
            Triangle()
                .fill(tint)
                .frame(width: 10, height: 7)
        }
        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
    }

    private struct Triangle: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            path.closeSubpath()
            return path
        }
    }
}

/// A map label under a marker — what `Annotation("Title", ...)` drew for free under MapKit.
///
/// Hung off the marker as an overlay rather than stacked under it, so the marker itself stays
/// centred on its coordinate: a view annotation is placed by the middle of its frame, and a
/// `VStack` would have lifted the marker off the spot by half the label's height.
struct MapLabelStack<Marker: View>: View {
    let title: String?
    @ViewBuilder let marker: Marker

    var body: some View {
        marker
            .overlay(alignment: .bottom) {
                if let title, !title.isEmpty {
                    Text(title)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .shadow(color: Color(.systemBackground), radius: 1.5)
                        .shadow(color: Color(.systemBackground), radius: 1.5)
                        .fixedSize()
                        .alignmentGuide(.bottom) { $0[.top] - 2 }
                }
            }
    }
}
