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
