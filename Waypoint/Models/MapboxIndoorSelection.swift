import MapboxMaps
import MapKit
import os

/// Converts an indoor label into the same place-card input as a standard Mapbox POI.
enum MapboxIndoorSelection {
    static func mapItem(for feature: Feature) -> MKMapItem? {
        guard case .point(let point) = feature.geometry,
              CLLocationCoordinate2DIsValid(point.coordinates),
              let name = name(in: feature.properties) else { return nil }
        // Use the label's location, not the finger's location: names can extend across a concourse.
        let item = MKMapItem(location: CLLocation(latitude: point.coordinates.latitude,
                                                 longitude: point.coordinates.longitude), address: nil)
        item.name = name
        return item
    }

    /// Whether the place is part of the building rather than a business someone would look up:
    /// everything but shops, eateries, lounges, hotels and services with a counter. A lounge with no
    /// type of its own is known by its name, as its badge is (`MapboxIndoorLayers.Kind`).
    static func isFacility(_ properties: JSONObject?) -> Bool {
        let type = properties?["type"]??.string ?? "", kind = properties?["class"]??.string ?? ""
        if ["atm", "restrooms"].contains(type) { return true }
        if (properties?["name"]??.string ?? "").contains("Lounge") { return false }
        return !["restaurants", "retail", "services", "experiences", "uncategorized"].contains(kind)
            && !["airport_lounges", "lodging"].contains(type)
    }

    /// The label's name, else what its badge shows: a restroom or a lift is drawn whether or not
    /// it's named (`MapboxIndoorLayers.Tier.isNamed`), so a tap on one opens too.
    static func name(in properties: JSONObject?) -> String? {
        func text(_ key: String) -> String {
            (properties?[key]??.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // The tiles spell this one as a single word.
        if text("type") == "wheelchairlift" { return "Wheelchair Lift" }
        let name = text("name")
        guard name.isEmpty else { return name }
        return switch text("type") {
        case "restrooms": "Restroom"
        case "elevator": "Elevator"
        case "escalator": "Escalator"
        case "stairs": "Stairs"
        default: nil
        }
    }
}

/// The rooms Apple shades dark: a building's small back rooms. Mapbox tags those "inaccessible", and
/// tags the rest of a floor the same, as one shape of up to 71,000 m² (Newark's Terminal C), which
/// Apple leaves in the units' colour. Only size tells them apart, and a style expression can't measure.
enum MapboxIndoorBackRooms {
    /// The largest dark room in Apple's LaGuardia is some 600 m².
    static let largest = 900.0

    /// The back rooms in the loaded tiles, by id. A shape cut by a tile's edge comes in pieces, which
    /// are added up.
    static func ids(in shapes: [(id: String, geometry: Geometry)]) -> Set<String> {
        var areas: [String: Double] = [:]
        for shape in shapes { areas[shape.id, default: 0] += area(of: shape.geometry) }
        return Set(areas.filter { $0.value > 0 && $0.value <= largest }.keys)
    }

    static func area(of geometry: Geometry) -> Double {
        switch geometry {
        case .polygon(let polygon): area(of: polygon.coordinates)
        case .multiPolygon(let polygons): polygons.coordinates.reduce(0) { $0 + area(of: $1) }
        default: 0
        }
    }

    /// Flat square metres, holes taken out: exact enough for a building.
    private static func area(of rings: [[CLLocationCoordinate2D]]) -> Double {
        guard let origin = rings.first?.first else { return 0 }
        let north = 111_320.0, east = north * cos(origin.latitude * .pi / 180)
        let areas = rings.map { ring -> Double in
            let points = ring.map { (x: ($0.longitude - origin.longitude) * east, y: ($0.latitude - origin.latitude) * north) }
            var twice = 0.0
            for (a, b) in zip(points, points.dropFirst() + points.prefix(1)) { twice += a.x * b.y - b.x * a.y }
            return abs(twice) / 2
        }
        return max(0, (areas.first ?? 0) - areas.dropFirst().reduce(0, +))
    }

    private static let reads = ReadTurns()

    @MainActor
    static func read(from map: MapboxMap, report: (@MainActor (Set<String>) -> Void)?) {
        let turn = reads.next()
        guard let report, map.cameraState.zoom >= IndoorPlanLayers.fadeIn.start else { return }
        let options = SourceQueryOptions(sourceLayerIds: ["indoor_floorplan"], filter: ["==", ["get", "class"], "inaccessible"])
        map.querySourceFeatures(for: MapboxIndoor.sourceID, options: options) { result in
            // The map has settled somewhere else since: that read answers for it.
            guard reads.isLatest(turn) else { return }
            let shapes = ((try? result.get()) ?? []).compactMap { found -> (id: String, geometry: Geometry)? in
                let feature = found.queriedFeature.feature
                guard let id = feature.properties?["id"]??.string, let geometry = feature.geometry else { return nil }
                return (id, geometry)
            }
            let rooms = ids(in: shapes)
            DispatchQueue.main.async { MainActor.assumeIsolated { if reads.isLatest(turn) { report(rooms) } } }
        }
    }
}

/// Whose answer counts when one read of the map overtakes another: the last to start. Asked from
/// the map's own threads, so a read nobody waits for stops before its next step.
final class ReadTurns: Sendable {
    private let last = OSAllocatedUnfairLock(initialState: 0)

    func next() -> Int { last.withLock { $0 += 1; return $0 } }
    func isLatest(_ turn: Int) -> Bool { last.withLock { $0 == turn } }
}

extension MapboxIndoorSharedFeature {
    /// From the tiles, which cut a room into a piece for each it reaches.
    static func merged(_ features: [Feature]) -> [MapboxIndoorSharedFeature] {
        var all: [String: MapboxIndoorSharedFeature] = [:]
        for feature in features {
            guard let id = feature.properties?["id"]??.string, let floorID = feature.properties?["floor_id"]??.string else { continue }
            // A ring ends on the corner it starts from: counted once.
            let points: [CLLocationCoordinate2D] = switch feature.geometry {
            case .point(let point): [point.coordinates]
            case .polygon(let polygon): Array(polygon.coordinates.first?.dropLast() ?? [])
            case .multiPolygon(let polygons): polygons.coordinates.flatMap { $0.first?.dropLast() ?? [] }
            default: []
            }
            all[id, default: MapboxIndoorSharedFeature(id: id, floorID: floorID, points: [])].points += points
        }
        return Array(all.values)
    }
}

/// Finds a directory row among Mapbox's indoor labels (`MapboxIndoorPlaceQuery`).
enum MapboxIndoorPlaceSearch {
    /// Plain JSON, not an `Exp`: a source query hands its filter straight to the renderer, which
    /// throws an Objective-C exception (a crash) at anything else.
    static func filter(for names: [String]) -> [Any] {
        ["in", ["downcase", ["to-string", ["get", "name"]]], ["literal", names]]
    }

    /// The labels in the loaded tiles with the row's name, on whatever floor, drawn or not.
    @MainActor
    static func find(_ query: MapboxIndoorPlaceQuery?, on map: MapboxMap,
                     answer: ((MapboxIndoorPlaceQuery, [MapboxIndoorPlaceMatch]) -> Void)?) {
        guard let query, let answer else { return }
        map.querySourceFeatures(for: MapboxIndoor.sourceID,
                                options: SourceQueryOptions(sourceLayerIds: ["indoor_label"], filter: filter(for: query.names))) { result in
            let matches = ((try? result.get()) ?? []).compactMap { found -> MapboxIndoorPlaceMatch? in
                let feature = found.queriedFeature.feature
                guard case .point(let point) = feature.geometry,
                      let floorID = feature.properties?["floor_id"]??.string else { return nil }
                return MapboxIndoorPlaceMatch(floorID: floorID, coordinate: point.coordinates)
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { answer(query, matches) } }
        }
    }

    /// Every named place in the loaded tiles, for the directory's floors.
    @MainActor
    static func readLabels(on map: MapboxMap, report: (([MapboxIndoorLabel]) -> Void)?) {
        guard let report else { return }
        map.querySourceFeatures(for: MapboxIndoor.sourceID,
                                options: SourceQueryOptions(sourceLayerIds: ["indoor_label"], filter: ["!=", ["to-string", ["get", "name"]], ""])) { result in
            guard let found = try? result.get() else { return }
            let labels = found.compactMap { found -> MapboxIndoorLabel? in
                let feature = found.queriedFeature.feature
                guard case .point(let point) = feature.geometry, let name = feature.properties?["name"]??.string,
                      let floorID = feature.properties?["floor_id"]??.string else { return nil }
                return MapboxIndoorLabel(name: name, floorID: floorID, structureID: feature.properties?["structure_id"]??.string,
                                         coordinate: point.coordinates)
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { report(labels) } }
        }
    }
}
