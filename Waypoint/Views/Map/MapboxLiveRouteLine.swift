import CoreLocation
import MapboxMaps
import OSLog
import SwiftUI

/// The driving route as the map draws it during a trip.
struct MapboxLiveRoute: Equatable {
    struct Span: Equatable {
        /// Point indices into `coordinates`.
        var start: Int
        var end: Int
        var level: CongestionLevel
    }

    var routeID: UUID
    var coordinates: [CLLocationCoordinate2D]
    var spans: [Span]
    /// `NavigationViewModel.geometryRevision` of `coordinates`, when known. Two routes with the
    /// same id and revision have the same line, so it is compared instead of every point.
    var geometryRevision: Int? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.routeID == rhs.routeID, lhs.spans == rhs.spans else { return false }
        // Congestion is compared above on its own: it changes without the line changing.
        if let a = lhs.geometryRevision, let b = rhs.geometryRevision { return a == b }
        // The coordinates themselves: a line swapped onto the map's roads keeps its id, and may
        // keep its point count too.
        return sameLine(lhs.coordinates, rhs.coordinates)
    }

    /// Point for point.
    nonisolated static func sameLine(_ a: [CLLocationCoordinate2D], _ b: [CLLocationCoordinate2D]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { $0.latitude == $1.latitude && $0.longitude == $1.longitude }
    }
}

/// Draws the trip's route as one line that is cut exactly at the dot, every frame.
///
/// The line used to be two pieces rebuilt on each GPS fix, about once a second, while the dot
/// glides ahead of the fix between them. At speed the bright "road ahead" therefore started a
/// car length or three behind the dot and snapped forward each second. Here the geometry never
/// changes during a trip; only the trim point moves, with the dot.
@MainActor
final class MapboxLiveRouteLine {
    private static let sourceID = "waypoint-live-route"
    private static let behindID = "waypoint-live-route-behind"
    private static let casingID = "waypoint-live-route-casing"
    private static let fillID = "waypoint-live-route-fill"
    private static let puckLayerID = "waypoint-puck"

    private var map: MapboxMap?
    private var route: MapboxLiveRoute?
    private var follower: RouteLineFollower?
    private var lastCoordinate: CLLocationCoordinate2D?
    private var lastFraction = -1.0

    private static func attempt(_ edit: () throws -> Void, line: Int = #line) {
        do { try edit() } catch { Logger.mapStyle.error("Route line style edit failed (line \(line)): \(error.localizedDescription)") }
    }

    func install(on map: MapboxMap?) { self.map = map }

    func set(_ route: MapboxLiveRoute?) {
        guard route != self.route || (route != nil && map?.layerExists(withId: Self.fillID) == false) else { return }
        self.route = route
        rebuild()
    }

    /// Puts the layers back after a style reload, which drops everything added by hand.
    func styleReloaded() { rebuild() }

    /// Moves the cut to where the dot is drawn. Called every frame of the glide.
    func trim(to coordinate: CLLocationCoordinate2D) {
        lastCoordinate = coordinate
        guard let map, route != nil, let fraction = follower?.fraction(at: coordinate) else { return }
        // A change too small to see isn't worth a style edit.
        guard abs(fraction - lastFraction) > 1e-7 else { return }
        apply(fraction, on: map)
    }

    private func apply(_ fraction: Double, on map: MapboxMap) {
        guard map.layerExists(withId: Self.fillID) else { return }
        lastFraction = fraction
        Self.attempt { try map.setLayerProperty(for: Self.fillID, property: "line-trim-offset", value: [0, fraction]) }
        Self.attempt { try map.setLayerProperty(for: Self.casingID, property: "line-trim-offset", value: [0, fraction]) }
        Self.attempt { try map.setLayerProperty(for: Self.behindID, property: "line-trim-offset", value: [fraction, 1]) }
    }

    private func rebuild() {
        guard let map else { return }
        for id in [Self.fillID, Self.casingID, Self.behindID] where map.layerExists(withId: id) {
            Self.attempt { try map.removeLayer(withId: id) }
        }
        if map.sourceExists(withId: Self.sourceID) { Self.attempt { try map.removeSource(withId: Self.sourceID) } }
        follower = nil
        lastFraction = -1
        guard let route, route.coordinates.count > 1 else { return }

        let drawn = RoundedPathCache.rounded(route.coordinates)
        let measure = RouteLineMeasure(drawn)
        guard !measure.isEmpty else { return }
        follower = RouteLineFollower(measure)

        var source = GeoJSONSource(id: Self.sourceID)
        // Needed for trimming and for colouring by distance along the line.
        source.lineMetrics = true
        source.data = .geometry(.lineString(LineString(drawn)))
        Self.attempt { try map.addSource(source) }

        func layer(_ id: String, color: UIColor, extra: Double, opacity: Double = 1) -> LineLayer {
            var layer = LineLayer(id: id, source: Self.sourceID)
            layer.lineColor = .constant(StyleColor(color))
            layer.lineWidth = .expression(Self.width(extra: extra))
            layer.lineOpacity = .constant(opacity)
            layer.lineCap = .constant(.round)
            layer.lineJoin = .constant(.round)
            // Unlit: Standard's lighting otherwise dims the route to a dark navy.
            layer.lineEmissiveStrength = .constant(1)
            layer.slot = .top
            return layer
        }
        // Under the dot, so its arrow is never painted over.
        let position: LayerPosition? = map.layerExists(withId: Self.puckLayerID) ? .below(Self.puckLayerID) : nil
        let layers = [
            layer(Self.behindID, color: UIColor(RouteLineStyle.blue), extra: -3, opacity: 0.3),
            layer(Self.casingID, color: UIColor(RouteLineStyle.blueEdge), extra: 7),
            layer(Self.fillID, color: UIColor(RouteLineStyle.blue), extra: 0),
        ]
        for layer in layers { Self.attempt { try map.addLayer(layer, layerPosition: position) } }

        // Traffic: the slow stretches are the line itself in amber or red, as before.
        let stops = Self.gradientStops(for: route, on: measure)
        if !stops.isEmpty {
            func gradient(_ colour: (Color) -> Color) -> [Any] {
                var expression: [Any] = ["step", ["line-progress"], Self.css(colour(RouteLineStyle.blue))]
                for stop in stops {
                    expression.append(stop.fraction)
                    expression.append(Self.css(colour(stop.color ?? RouteLineStyle.blue)))
                }
                return expression
            }
            Self.attempt { try map.setLayerProperty(for: Self.fillID, property: "line-gradient", value: gradient { $0 }) }
            Self.attempt { try map.setLayerProperty(for: Self.casingID, property: "line-gradient",
                                                    value: gradient { RouteLineStyle.edge(for: $0) }) }
        }

        if let lastCoordinate, let fraction = follower?.fraction(at: lastCoordinate) { apply(fraction, on: map) }
    }

    /// The route's width in points at each zoom, as wide as the road it is on and then some, as
    /// Google's and Apple's are: a fixed 10 points was a thread beside a highway seen close up,
    /// and on a divided road it was hard to tell which side it was on.
    nonisolated static let widthStops: [(zoom: Double, points: Double)] = [
        (10, 6), (13, 8), (15, 11), (16, 13), (17, 18), (18, 28), (19, 44), (20, 70),
    ]

    static func width(extra: Double) -> Exp {
        var arguments: [Exp.Argument] = [.expression(Exp(.exponential) { 1.5 }), .expression(Exp(.zoom))]
        for stop in widthStops {
            arguments.append(.number(stop.zoom))
            arguments.append(.number(max(1, stop.points + extra * (stop.points / 11).squareRoot())))
        }
        return Exp(operator: .interpolate, arguments: arguments)
    }

    /// Where the line's colour changes, as strictly rising fractions. A nil colour is the
    /// route's own blue.
    static func gradientStops(for route: MapboxLiveRoute, on measure: RouteLineMeasure) -> [(fraction: Double, color: Color?)] {
        var stops: [(fraction: Double, color: Color?)] = []
        var hint = 0
        for span in route.spans.sorted(by: { $0.start < $1.start }) {
            guard let color = span.level.overlayColor,
                  route.coordinates.indices.contains(span.start), route.coordinates.indices.contains(span.end),
                  let from = measure.match(route.coordinates[span.start], in: hint..<measure.segmentCount),
                  let to = measure.match(route.coordinates[span.end], in: from.segment..<measure.segmentCount)
            else { continue }
            hint = to.segment
            let floor = (stops.last?.fraction ?? 0) + 1e-6
            let start = max(from.fraction, floor)
            let end = min(1, max(to.fraction, start + 1e-6))
            guard start < 1, end > start else { continue }
            // A span that begins where the last one ended replaces its closing blue stop.
            if let last = stops.last, last.color == nil, start - last.fraction <= 2e-6 { stops.removeLast() }
            stops.append((start, color))
            if end < 1 { stops.append((end, nil)) }
        }
        return stops
    }

    private static func css(_ color: Color) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        return "rgba(\(Int((r * 255).rounded())), \(Int((g * 255).rounded())), \(Int((b * 255).rounded())), \(a))"
    }
}
