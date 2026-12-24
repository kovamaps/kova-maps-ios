import MapboxMaps
import OSLog
import UIKit

/// Draws the Transit map as the map's own layers, so a city's whole network pans and pinches at full
/// rate and the map itself keeps names and badges from printing over each other.
///
/// Where we hold a city's lines (`TransitMapModel`) they are drawn in the operators' colours, side by
/// side where they share a corridor. Everywhere else, and for stops we have no list of, the rails,
/// ferries and stops in Mapbox's street tiles are drawn by kind. Kova Web draws the same way.
///
/// Added by hand rather than as map content, like the camera pins, so nothing else on the screen is
/// rebuilt when the city changes.
@MainActor
final class MapboxTransitLayers {
    private static let lineSource = "kova-transit-lines", stationSource = "kova-transit-stations"
    private static let entranceSource = "kova-transit-entrances", busSource = "kova-transit-buses"
    private static let busRouteSource = "kova-transit-bus-routes"
    private static let streetSource = "kova-transit-streets"
    private static let puckLayerID = "waypoint-puck"

    /// Layers a tap can land on: a station, by its name, bead or badges.
    static let stationLayerIDs = ["kova-transit-names", "kova-transit-beads", "kova-transit-badges", "kova-transit-world-stations"]

    /// Zooms: lines across a region, station beads across a city, badges and names in a borough, bus
    /// routes in a neighbourhood, then entrances and bus stops on a street.
    private enum Zoom {
        static let lines = 7.5, beads = 11.0, badges = 12.4, names = 12.8, trams = 13.5
        static let busRoutes = 13.0, busNumbers = 13.6
        static let entrances = 15.4, buses = 16.0, busNames = 16.8
    }

    /// The five boroughs, whose bus stops come from the MTA with their routes. Drawn down the Hudson,
    /// so New Jersey keeps the tiles' stops.
    static let boroughs: [[Double]] = [
        [-74.262, 40.49], [-74.25, 40.55], [-74.215, 40.56], [-74.205, 40.6], [-74.2, 40.635], [-74.15, 40.645], [-74.08, 40.653],
        [-74.045, 40.68], [-74.026, 40.7], [-74.022, 40.73], [-74.012, 40.765], [-73.965, 40.825], [-73.935, 40.875], [-73.917, 40.918],
        [-73.85, 40.915], [-73.78, 40.89], [-73.75, 40.87], [-73.7, 40.755], [-73.725, 40.72], [-73.725, 40.65], [-73.74, 40.585],
        [-74.0, 40.54], [-74.262, 40.49],
    ]

    private var map: MapboxMap?
    private var content = TransitMapContent()
    private var missingImages: AnyCancelable?
    private var styleLoads: AnyCancelable?

    private static func attempt(_ edit: () throws -> Void, line: Int = #line) {
        do { try edit() } catch { Logger.mapStyle.error("Transit style edit failed (line \(line)): \(error.localizedDescription)") }
    }

    func install(on map: MapboxMap?) {
        guard self.map !== map else { return }
        self.map = map
        // Badges are drawn when the map first needs them: a city has hundreds of different rows, and
        // a screen shows a few dozen.
        missingImages = map?.onStyleImageMissing.observe { [weak map] missing in
            guard let map, let image = TransitBadge.image(named: missing.imageId) else { return }
            let inset = TransitBadge.isPlate(missing.imageId) ? TransitBadge.plateInset : 0
            Self.attempt {
                try map.addImage(image, id: missing.imageId, contentInsets: UIEdgeInsets(top: inset, left: inset, bottom: inset, right: inset))
            }
        }
        // Each style load drops everything added by hand. The first may be over before the map gets
        // here, so it is also drawn now.
        styleLoads = map?.onStyleLoaded.observe { [weak self] _ in self?.draw() }
        if content.isOn { draw() }
    }

    func set(_ content: TransitMapContent) {
        let before = self.content
        guard content != before else { return }
        self.content = content
        guard let map else { return }
        guard content.isOn, before.isOn, content.isDark == before.isDark, map.sourceExists(withId: Self.lineSource) else { return draw() }
        if content.railRevision != before.railRevision {
            update(Self.lineSource, content.rail.lines)
            update(Self.stationSource, content.rail.stations)
            update(Self.entranceSource, content.rail.entrances)
        }
        if content.busRevision != before.busRevision { update(Self.busSource, content.buses) }
        if content.busRouteRevision != before.busRouteRevision { update(Self.busRouteSource, content.busRoutes) }
        showFallbacks()
    }

    private func update(_ source: String, _ features: [Feature]) {
        map?.updateGeoJSONSource(withId: source, geoJSON: .featureCollection(FeatureCollection(features: features)))
    }

    private func showFallbacks() {
        guard let map else { return }
        for (id, isShown) in Self.kindLayers.map({ ($0, content.showsKinds) }) + [("kova-transit-plain-buses", content.showsPlainBuses)]
        where map.layerExists(withId: id) {
            Self.attempt { try map.setLayerProperty(for: id, property: "visibility", value: isShown ? "visible" : "none") }
        }
    }

    private static let kindLayers = ["kova-transit-rails", "kova-transit-world-ferries", "kova-transit-world-stations"]

    private func draw() {
        // Not on, and nothing of ours to take off: a style load in any other mode has no work here.
        guard let map, content.isOn || map.sourceExists(withId: Self.lineSource) || map.sourceExists(withId: Self.streetSource) else { return }
        let specs = Self.layers(isDark: content.isDark, cities: content.isOn ? TransitAtlas.shared.entries.map(\.box) : [])
        for id in specs.compactMap({ $0["id"] as? String }) where map.layerExists(withId: id) {
            Self.attempt { try map.removeLayer(withId: id) }
        }
        let sources = [(Self.lineSource, content.rail.lines), (Self.stationSource, content.rail.stations),
                       (Self.entranceSource, content.rail.entrances), (Self.busSource, content.buses),
                       (Self.busRouteSource, content.busRoutes)]
        guard content.isOn else {
            for id in sources.map(\.0) + [Self.streetSource] where map.sourceExists(withId: id) {
                Self.attempt { try map.removeSource(withId: id) }
            }
            return
        }
        if !map.sourceExists(withId: Self.streetSource) {
            var streets = VectorSource(id: Self.streetSource)
            streets.url = "mapbox://mapbox.mapbox-streets-v8"
            // No style yet: `onStyleLoaded` draws when there is.
            do { try map.addSource(streets) } catch { return }
        }
        for (id, features) in sources {
            if map.sourceExists(withId: id) { update(id, features); continue }
            var source = GeoJSONSource(id: id)
            source.data = .featureCollection(FeatureCollection(features: features))
            Self.attempt { try map.addSource(source) }
        }
        // Under the dot.
        let position: LayerPosition? = map.layerExists(withId: Self.puckLayerID) ? .below(Self.puckLayerID) : nil
        for spec in specs {
            Self.attempt { try map.addLayer(with: spec, layerPosition: spec["slot"] as? String == "top" ? position : nil) }
        }
        showFallbacks()
    }

    // MARK: The layers, in Mapbox's own style language

    /// Bottom to top. The map places the last first, so a station's badges win over everything else.
    static func layers(isDark: Bool, cities: [[Double]]) -> [[String: Any]] {
        let ink = isDark ? "#F2F5FA" : "#22303C", halo = isDark ? "#151A26" : "#FFFFFF"
        let font = ["DIN Pro Medium", "Arial Unicode MS Regular"], bold = ["DIN Pro Bold", "Arial Unicode MS Bold"]
        func get(_ key: String) -> [Any] { ["get", key] }
        func zoomed(_ stops: Any...) -> [Any] { ["interpolate", ["linear"], ["zoom"]] + stops }
        func isOne(_ key: String, _ values: [String]) -> [Any] { ["match", get(key), values, true, false] }
        let covered: [String: Any] = ["type": "MultiPolygon", "coordinates": cities.map { b in
            [[[b[1], b[0]], [b[3], b[0]], [b[3], b[2]], [b[1], b[2]], [b[1], b[0]]]]
        }]
        let elsewhere: [Any] = cities.isEmpty ? ["literal", true] : ["!", ["within", covered]]
        let name: [Any] = ["coalesce", get("name_en"), get("name"), ""]

        /// Metros heaviest, then railways, then trams.
        func width(_ metro: [Double], _ rail: [Double], _ tram: [Double]) -> [Any] {
            var stops: [Any] = []
            for (index, zoom) in [Zoom.lines, 12, 15, 18].enumerated() {
                stops += [zoom, ["match", get("mode"), "tram", tram[index], "rail", rail[index], metro[index]] as [Any]] as [Any]
            }
            return ["interpolate", ["linear"], ["zoom"]] + stops
        }
        let lineWidth = width([1.4, 2.8, 4.4, 6.5], [1.1, 2, 3.4, 5], [0.7, 1.2, 2.2, 3.6])
        let casingWidth = width([2.2, 4.4, 6.6, 9.3], [1.8, 3.3, 5.2, 7.4], [0.9, 2, 3.6, 5.4])
        var offsetStops: [Any] = []
        for (zoom, line, tram) in [(Zoom.lines, 1.3, 0.6), (12, 2.8, 1.4), (15, 4.6, 2.7), (18, 6.9, 4.4)] {
            offsetStops += [zoom, ["*", get("side"), ["match", get("mode"), "tram", tram, line] as [Any]] as [Any]] as [Any]
        }
        let offset: [Any] = ["interpolate", ["linear"], ["zoom"]] + offsetStops

        // The map's Transit theme is faded, and its night is dim; a line's colour is its name.
        let plainLine: [String: Any] = ["line-emissive-strength": 1, "line-color-use-theme": "none"]
        let plainSymbol: [String: Any] = ["icon-emissive-strength": 1, "text-emissive-strength": 1, "text-halo-color": halo, "text-halo-width": 1.5]
        let round: [String: Any] = ["line-join": "round", "line-cap": "round"]

        var out: [[String: Any]] = []
        func add(_ id: String, _ type: String, _ source: String, tiles: String? = nil, from: Double, to: Double? = nil, filter: [Any]? = nil,
                 layout: [String: Any] = [:], paint: [String: Any]) {
            var layer: [String: Any] = ["id": "kova-transit-" + id, "type": type, "source": source, "minzoom": from,
                                        "slot": type == "line" ? "middle" : "top", "layout": layout, "paint": paint]
            if type == "symbol" { layer["layout"] = layout.merging(["icon-image-use-theme": "none"]) { a, _ in a } }
            layer["source-layer"] = tiles
            layer["maxzoom"] = to
            layer["filter"] = filter
            out.append(layer)
        }

        // Bus routes, under every rail line and thinner. Told from one at a glance: dashes on a pale
        // band, which lifts them off the street they run along, and square plates where rail lines have
        // round badges. As on Kova Web.
        let busColor = "#" + TransitBadge.busRouteColor(isDark: isDark)
        let fadesIn = zoomed(Zoom.busRoutes, 0, Zoom.busRoutes + 0.4, 1)
        add("bus-casing", "line", busRouteSource, from: Zoom.busRoutes, layout: round,
            paint: plainLine.merging(["line-color": isDark ? "#0D1420" : "#FFFFFF", "line-width": zoomed(13, 2.6, 15, 5, 18, 9), "line-opacity": fadesIn]) { a, _ in a })
        add("bus-routes", "line", busRouteSource, from: Zoom.busRoutes, layout: ["line-join": "round"],
            paint: plainLine.merging(["line-color": busColor, "line-width": zoomed(13, 1.4, 15, 2.8, 18, 5), "line-dasharray": [2.4, 0.9],
                                      "line-opacity": fadesIn]) { a, _ in a })

        // Lines.
        let railTypes: [Any] = ["match", get("type"), "subway", "#" + TransitBadge.plainColor(mode: "metro"),
                                ["light_rail", "tram", "monorail", "funicular"], "#" + TransitBadge.plainColor(mode: "light_rail"),
                                "#" + TransitBadge.plainColor(mode: "rail")]
        add("rails", "line", streetSource, tiles: "road", from: 8.5,
            filter: ["all", isOne("class", ["major_rail", "minor_rail"]), elsewhere], layout: round,
            paint: plainLine.merging(["line-color": railTypes, "line-width": zoomed(9, 1, 13, 2, 17, 3.5), "line-opacity": 0.85]) { a, _ in a })
        add("world-ferries", "line", streetSource, tiles: "road", from: 8.5,
            filter: ["all", isOne("class", ["ferry", "ferry_auto"]), elsewhere],
            paint: plainLine.merging(["line-color": "#" + TransitBadge.plainColor(mode: "ferry"), "line-width": zoomed(9, 1, 14, 2),
                                      "line-dasharray": [3, 2]]) { a, _ in a })
        let isFerry: [Any] = ["==", get("mode"), "ferry"], notFerry: [Any] = ["!=", get("mode"), "ferry"]
        add("ferries", "line", lineSource, from: 9, filter: isFerry, layout: ["line-join": "round"],
            paint: plainLine.merging(["line-color": get("color"), "line-width": zoomed(9, 1, 14, 2.4), "line-dasharray": [3, 2]]) { a, _ in a })
        // An edge parts the lines from the roads they follow. At night a black line gets a pale one.
        let edge: Any = isDark ? ["case", get("dim"), "#AAB3C5", "#10141D"] as [Any] : "#FFFFFF"
        add("casing", "line", lineSource, from: 9.5, filter: notFerry, layout: round,
            paint: plainLine.merging(["line-color": edge, "line-width": casingWidth, "line-offset": offset, "line-opacity": isDark ? 0.75 : 0.9]) { a, _ in a })
        add("tracks", "line", lineSource, from: Zoom.lines, filter: notFerry,
            layout: round.merging(["line-sort-key": ["match", get("mode"), "metro", 2, "rail", 1, 0] as [Any]]) { a, _ in a },
            paint: plainLine.merging(["line-color": get("color"), "line-width": lineWidth, "line-offset": offset]) { a, _ in a })

        // Which buses, along the street. First of the symbols, so a stop, a station or a rail line's
        // name wins the room.
        add("bus-numbers", "symbol", busRouteSource, from: Zoom.busNumbers, filter: ["!=", get("label"), ""],
            layout: ["symbol-placement": "line", "symbol-spacing": 340, "text-field": get("label"), "text-font": bold,
                     "text-size": zoomed(Zoom.busNumbers, 9.5, 17, 12), "text-rotation-alignment": "viewport", "text-pitch-alignment": "viewport",
                     "text-padding": 12, "icon-image": TransitBadge.busPlate(isDark: isDark), "icon-text-fit": "both",
                     "icon-text-fit-padding": [2, 4, 2, 4], "icon-rotation-alignment": "viewport", "icon-pitch-alignment": "viewport", "icon-padding": 12],
            paint: ["text-color": isDark ? "#0D1420" : "#FFFFFF", "text-emissive-strength": 1, "icon-emissive-strength": 1])

        // Bus stops and entrances.
        let blue = isDark ? "#A9CDFB" : "#1F5DA8"
        func beside(_ text: Any, from zoom: Double, size: Double, font: [String]) -> [String: Any] {
            ["text-field": ["step", ["zoom"], "", zoom, text] as [Any], "text-font": font, "text-size": size, "text-anchor": "top",
             "text-offset": [0, 0.8], "text-max-width": 9, "text-optional": true]
        }
        let isStop: [Any] = ["==", ["coalesce", get("stop_type"), "station"] as [Any], "stop"]
        let borough: [String: Any] = ["type": "Polygon", "coordinates": [boroughs]]
        add("plain-buses", "symbol", streetSource, tiles: "transit_stop_label", from: Zoom.buses + 0.4,
            filter: ["all", isStop, ["==", get("mode"), "bus"] as [Any], ["!", ["within", borough]] as [Any]],
            layout: beside(name, from: Zoom.busNames + 0.4, size: 10.5, font: font)
                .merging(["icon-image": TransitBadge.buses([]), "icon-size": zoomed(16, 0.8, 18, 1), "icon-padding": 4]) { a, _ in a },
            paint: plainSymbol.merging(["text-color": blue]) { a, _ in a })
        add("buses", "symbol", busSource, from: Zoom.buses,
            layout: beside(get("name"), from: Zoom.busNames, size: 10.5, font: font)
                .merging(["icon-image": get("badges"), "icon-size": zoomed(15.5, 0.78, 18, 1.05), "icon-padding": 3]) { a, _ in a },
            paint: plainSymbol.merging(["text-color": blue]) { a, _ in a })
        add("plain-entrances", "symbol", streetSource, tiles: "transit_stop_label", from: Zoom.entrances + 0.3,
            filter: ["all", ["==", get("stop_type"), "entrance"] as [Any], elsewhere],
            layout: ["icon-image": TransitBadge.entrance(label: "", isStepFree: false), "icon-size": zoomed(15.7, 0.7, 18, 1.05), "icon-padding": 1],
            paint: plainSymbol)
        add("entrances", "symbol", entranceSource, from: Zoom.entrances,
            layout: ["icon-image": get("icon"), "icon-size": zoomed(15.4, 0.7, 18, 1.1), "icon-padding": 1], paint: plainSymbol)

        // Stations we have no lines for.
        let kind: [Any] = ["match", get("mode"), "metro_rail", TransitBadge.kind(mode: "metro"),
                           ["tram", "light_rail", "funicular", "monorail"], TransitBadge.kind(mode: "tram"),
                           "ferry", TransitBadge.kind(mode: "ferry"), TransitBadge.kind(mode: "rail")]
        add("world-stations", "symbol", streetSource, tiles: "transit_stop_label", from: Zoom.beads,
            filter: ["all", ["!", isOne("mode", ["bus", "bicycle"])] as [Any], ["!=", get("stop_type"), "entrance"] as [Any], elsewhere],
            layout: beside(name, from: 12, size: 11.5, font: bold)
                .merging(["icon-image": kind, "icon-size": zoomed(11, 0.65, 14, 0.85, 17, 1.05), "icon-padding": 1,
                          "symbol-sort-key": ["coalesce", get("filterrank"), 3] as [Any]]) { a, _ in a },
            paint: plainSymbol.merging(["text-color": ink]) { a, _ in a })

        // Which line this is, along it: badges for "A C E", the name for "Babylon".
        add("line-badges", "symbol", lineSource, from: 10.3, to: 15.6, filter: ["all", notFerry, ["!=", get("badges"), ""] as [Any]],
            layout: ["symbol-placement": "line", "symbol-spacing": 260, "icon-image": get("badges"), "icon-size": zoomed(10.3, 0.68, 14, 0.9),
                     "icon-rotation-alignment": "viewport", "icon-pitch-alignment": "viewport", "icon-padding": 10], paint: plainSymbol)
        add("line-names", "symbol", lineSource, from: 11, filter: ["!=", get("name"), ""],
            layout: ["symbol-placement": "line", "symbol-spacing": 420, "text-field": get("name"), "text-font": bold, "text-size": zoomed(11, 10, 16, 12.5),
                     "text-padding": 10, "text-max-angle": 30],
            paint: ["text-color": "#FFFFFF", "text-halo-color": get("color"), "text-halo-width": 2.2, "text-emissive-strength": 1,
                    "text-halo-color-use-theme": "none"])

        // Stations. Trams stop at every corner, so theirs come later.
        let settled: [Any] = ["any", ["!=", get("mode"), "tram"] as [Any], [">=", ["zoom"], Zoom.trams] as [Any]]
        add("beads", "circle", stationSource, from: Zoom.beads, filter: settled,
            paint: ["circle-radius": zoomed(11, 1.7, 13, 3, 16, 5.2), "circle-color": "#FFFFFF", "circle-stroke-color": isDark ? "#0D1017" : "#2A3440",
                    "circle-stroke-width": zoomed(11, 0.8, 16, 1.8), "circle-emissive-strength": 1, "circle-pitch-alignment": "map"])
        add("names", "symbol", stationSource, from: Zoom.names, filter: settled,
            layout: ["symbol-sort-key": get("rank"), "text-field": get("name"), "text-font": bold, "text-size": zoomed(12.8, 10.5, 16, 13.5),
                     "text-anchor": "top", "text-offset": [0, 0.55], "text-max-width": 8, "text-line-height": 1.1, "text-padding": 2],
            paint: plainSymbol.merging(["text-color": ink]) { a, _ in a })
        add("badges", "symbol", stationSource, from: Zoom.badges, filter: settled,
            layout: ["symbol-sort-key": get("rank"),
                     "icon-image": ["case", ["==", get("badges"), ""] as [Any], get("kind"), get("badges")] as [Any],
                     "icon-size": zoomed(12.4, 0.72, 16, 1.08), "icon-anchor": "bottom", "icon-offset": [0, -5], "icon-padding": 2], paint: plainSymbol)
        return out
    }
}
