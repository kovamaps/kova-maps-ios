import MapboxMaps
import MapKit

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
}
