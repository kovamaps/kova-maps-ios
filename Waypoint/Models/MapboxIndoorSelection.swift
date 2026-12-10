import MapboxMaps
import MapKit

/// Converts an indoor label into the same place-card input as a standard Mapbox POI.
enum MapboxIndoorSelection {
    static func mapItem(for feature: Feature) -> MKMapItem? {
        guard case .point(let point) = feature.geometry,
              CLLocationCoordinate2DIsValid(point.coordinates),
              let rawName = feature.properties?["name"]??.rawValue as? String else { return nil }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        // Use the label's location, not the finger's location: names can extend across a concourse.
        let item = MKMapItem(location: CLLocation(latitude: point.coordinates.latitude,
                                                 longitude: point.coordinates.longitude), address: nil)
        item.name = name
        return item
    }
}
