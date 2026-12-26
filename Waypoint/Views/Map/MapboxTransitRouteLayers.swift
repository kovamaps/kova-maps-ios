import Combine
import MapboxMaps
import OSLog
import SwiftUI

/// Draws a transit itinerary (`TransitRouteContent`) with the map's own layers. Station names are
/// placed by the map, which keeps them off each other and off the line, so every stop can be named
/// as Apple Maps does; a view hung off each dot could only name the two ends of a ride.
@MainActor
final class MapboxTransitRouteLayers {
    private static let lineSource = "kova-ride-lines"
    private static let stopSource = "kova-ride-stops"
    private static let badgeSource = "kova-ride-badges"
    private static let puckLayerID = "waypoint-puck"

    private var map: MapboxMap?
    private var content = TransitRouteContent()
    private var styleLoads: AnyCancelable?
    /// "Q ▸ L" images on the style now. Only an itinerary uses them, so they go with it; the line
    /// badges are shared with the Transit map (`MapboxTransitLayers`) and stay.
    private(set) var transferImages: Set<String> = []

    private static func attempt(_ edit: () throws -> Void, line: Int = #line) {
        do { try edit() } catch { Logger.mapStyle.error("Transit route style edit failed (line \(line)): \(error.localizedDescription)") }
    }

    func install(on map: MapboxMap?) {
        guard self.map !== map else { return }
        self.map = map
        // Each style load drops everything added by hand.
        styleLoads = map?.onStyleLoaded.observe { [weak self] _ in
            self?.transferImages = []
            self?.draw()
        }
        if !content.isEmpty { draw() }
    }

    func set(_ content: TransitRouteContent) {
        let before = self.content
        guard content != before else { return }
        self.content = content
        guard let map else { return }
        guard !content.isEmpty, !before.isEmpty, content.key.isDark == before.key.isDark, map.sourceExists(withId: Self.lineSource) else { return draw() }
        addImages(to: map)
        for (id, features) in Self.sources(content) { map.updateGeoJSONSource(withId: id, geoJSON: .featureCollection(features)) }
        dropUnusedImages(from: map)
    }

    private func draw() {
        guard let map, !content.isEmpty || map.sourceExists(withId: Self.lineSource) else { return }
        let specs = Self.layers(isDark: content.key.isDark)
        for id in specs.compactMap({ $0["id"] as? String }) where map.layerExists(withId: id) {
            Self.attempt { try map.removeLayer(withId: id) }
        }
        let sources = Self.sources(content)
        guard !content.isEmpty else {
            for (id, _) in sources where map.sourceExists(withId: id) { Self.attempt { try map.removeSource(withId: id) } }
            dropUnusedImages(from: map)
            return
        }
        addImages(to: map)
        for (id, features) in sources {
            if map.sourceExists(withId: id) {
                map.updateGeoJSONSource(withId: id, geoJSON: .featureCollection(features))
                continue
            }
            var source = GeoJSONSource(id: id)
            source.data = .featureCollection(features)
            // No style yet: `onStyleLoaded` draws when there is.
            do { try map.addSource(source) } catch { return }
        }
        // Under the dot.
        let position: LayerPosition? = map.layerExists(withId: Self.puckLayerID) ? .below(Self.puckLayerID) : nil
        defer { dropUnusedImages(from: map) }
        for spec in specs { Self.attempt { try map.addLayer(with: spec, layerPosition: spec["slot"] == nil ? nil : position) } }
    }

    /// Itinerary after itinerary, each with its own change of trains, would pile up in the style.
    private func dropUnusedImages(from map: MapboxMap) {
        for id in transferImages.subtracting(content.stops.map(\.transfer)) {
            if map.imageExists(withId: id) { Self.attempt { try map.removeImage(withId: id) } }
            transferImages.remove(id)
        }
    }

    private func addImages(to map: MapboxMap) {
        transferImages.formUnion(content.stops.map(\.transfer).filter { !$0.isEmpty })
        for id in Set(content.badges.map(\.image) + content.stops.map(\.transfer)) where !id.isEmpty && !map.imageExists(withId: id) {
            guard let image = TransitBadge.image(named: id) else { continue }
            Self.attempt { try map.addImage(image, id: id) }
        }
    }

    // MARK: Features

    static func sources(_ content: TransitRouteContent) -> [(String, FeatureCollection)] {
        let lines = content.lines.map { line in
            var feature = Feature(geometry: .lineString(LineString(line.coordinates)))
            feature.properties = ["walk": .boolean(line.color == nil), "color": .string("#" + (line.color ?? "000000")), "done": .boolean(line.isDone)]
            return feature
        }
        let stops = content.stops.map { stop in
            var feature = Feature(geometry: .point(Point(CLLocationCoordinate2D(latitude: stop.latitude, longitude: stop.longitude))))
            feature.properties = ["name": .string(stop.name), "color": .string("#" + stop.color), "role": .string(role(stop.role)),
                                  "transfer": .string(stop.transfer), "done": .boolean(stop.isDone)]
            return feature
        }
        let badges = content.badges.map { badge in
            var feature = Feature(geometry: .point(Point(CLLocationCoordinate2D(latitude: badge.latitude, longitude: badge.longitude))))
            feature.properties = ["image": .string(badge.image), "done": .boolean(badge.isDone)]
            return feature
        }
        return [(lineSource, FeatureCollection(features: lines)), (stopSource, FeatureCollection(features: stops)),
                (badgeSource, FeatureCollection(features: badges))]
    }

    private static func role(_ role: TransitStationDot.Role) -> String {
        switch role {
        case .board: "board"
        case .passing: "passing"
        case .exit: "exit"
        }
    }

    // MARK: The layers, in Mapbox's own style language

    /// Bottom to top. The names and badges are in no slot, so above the style's own place names,
    /// which make way for them: "WILLIAMSBURG" lay across the L's badge. Colours and sizes are measured off Apple Maps on macOS 27, day and night.
    static func layers(isDark: Bool) -> [[String: Any]] {
        func get(_ key: String) -> [Any] { ["get", key] }
        func zoomed(_ stops: Any...) -> [Any] { ["interpolate", ["linear"], ["zoom"]] + stops }
        func isRole(_ role: String) -> [Any] { ["==", get("role"), role] }
        /// What is behind the rider is a trace of itself.
        func faded(_ trace: Double) -> [Any] { ["case", get("done"), trace, 1] }
        let ink = isDark ? "#E6E9F2" : "#3F4C66", halo = isDark ? "#1A2030" : "#FFFFFF"
        let bold = ["DIN Pro Bold", "Arial Unicode MS Bold"], medium = ["DIN Pro Medium", "Arial Unicode MS Regular"]
        let round: [String: Any] = ["line-join": "round", "line-cap": "round"]
        let plainLine: [String: Any] = ["line-emissive-strength": 1, "line-color-use-theme": "none"]
        let width = zoomed(10, 4.5, 14, 5.5, 18, 8)

        func line(_ id: String, walk: Bool, layout: [String: Any], paint: [String: Any]) -> [String: Any] {
            ["id": "kova-ride-" + id, "type": "line", "source": lineSource, "slot": "top", "filter": ["==", get("walk"), walk] as [Any],
             "layout": layout, "paint": plainLine.merging(paint) { _, b in b }]
        }
        func bead(_ id: String, radius: [Double], ring: [Double], fill: Any, stroke: Any) -> [String: Any] {
            ["id": "kova-ride-" + id, "type": "circle", "source": stopSource, "slot": "top", "filter": isRole(id),
             "paint": ["circle-radius": zoomed(10, radius[0], 14, radius[1], 18, radius[2]), "circle-color": fill,
                       "circle-stroke-color": stroke, "circle-stroke-width": zoomed(10, ring[0], 14, ring[1], 18, ring[2]),
                       "circle-opacity": faded(0.55), "circle-stroke-opacity": faded(0.55),
                       "circle-color-use-theme": "none", "circle-stroke-color-use-theme": "none", "circle-emissive-strength": 1] as [String: Any]]
        }
        func names(_ id: String, filter: [Any], text: Any, font: [String], size: [Any], gap: Double) -> [String: Any] {
            ["id": "kova-ride-" + id, "type": "symbol", "source": stopSource,
             "filter": ["all", filter, ["!=", get("name"), ""] as [Any]] as [Any],
             "layout": ["text-field": text, "text-font": font, "text-size": size, "text-max-width": 9, "text-line-height": 1.15,
                        "text-variable-anchor": ["left", "right", "bottom-left", "top-left", "bottom-right", "top-right", "top", "bottom"],
                        "text-radial-offset": gap, "text-justify": "auto", "text-padding": 2,
                        "text-rotation-alignment": "viewport", "text-pitch-alignment": "viewport",
                        "icon-image-use-theme": "none"] as [String: Any],
             "paint": ["text-color": ink, "text-halo-color": halo, "text-halo-width": 1.6, "text-emissive-strength": 1, "icon-emissive-strength": 1,
                       "text-opacity": faded(0.6), "text-color-use-theme": "none", "text-halo-color-use-theme": "none"] as [String: Any]]
        }
        let withChange: [Any] = ["case", ["==", get("transfer"), ""] as [Any], ["format", get("name"), [:] as [String: Any]] as [Any],
                                 ["format", get("name"), [:] as [String: Any], "\n", [:] as [String: Any],
                                  ["image", get("transfer")] as [Any], [:] as [String: Any]] as [Any]]
        return [
            // Short flat dashes, dark by day and pale by night.
            line("walks", walk: true, layout: ["line-join": "round", "line-cap": "butt"],
                 paint: ["line-color": isDark ? "#CDD3E6" : "#3F4C66", "line-width": zoomed(10, 3, 14, 4, 18, 6),
                         "line-dasharray": [1.2, 0.65], "line-opacity": faded(0.35)]),
            line("lines", walk: false, layout: round, paint: ["line-color": get("color"), "line-width": width, "line-opacity": faded(0.35)]),
            bead("passing", radius: [2.2, 3.2, 5], ring: [1.5, 2, 2.6], fill: "#FFFFFF", stroke: get("color")),
            bead("board", radius: [3, 4, 6], ring: [2.2, 2.8, 3.6], fill: "#FFFFFF", stroke: get("color")),
            bead("exit", radius: [5.2, 6.6, 9], ring: [1, 1.3, 1.8], fill: get("color"), stroke: "#FFFFFF"),
            names("stop-names", filter: isRole("passing"), text: get("name"), font: medium, size: zoomed(11, 11, 15, 13), gap: 0.9),
            ["id": "kova-ride-badges", "type": "symbol", "source": badgeSource,
             "layout": ["icon-image": get("image"), "icon-size": zoomed(10, 0.8, 15, 1), "icon-allow-overlap": true, "icon-padding": 2,
                        "icon-rotation-alignment": "viewport", "icon-pitch-alignment": "viewport", "icon-image-use-theme": "none"] as [String: Any],
             "paint": ["icon-emissive-strength": 1, "icon-opacity": faded(0.5)] as [String: Any]],
            // Placed last, so first: where you get on and off is never dropped for a stop between.
            names("end-names", filter: ["!", isRole("passing")], text: withChange, font: bold, size: zoomed(10, 13.5, 15, 16), gap: 0.85),
        ]
    }
}
