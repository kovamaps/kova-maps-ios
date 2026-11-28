import MapboxMaps
import MapKit

/// What a tap on one of Mapbox Standard's own features, or on our venue's outline, opens: the
/// place card for it, as Apple Maps opens one for a landmark, a building or a mall.
enum MapboxTapSelection {
    /// A landmark icon (a library, a tower): its name, where it stands.
    static func landmarkItem(name: String?, shortName: String?, geometry: Geometry) -> MKMapItem? {
        guard let title = [name, shortName].lazy.compactMap(trimmed).first,
              let at = MapboxBaseMapQuery.anchor(of: geometry) else { return nil }
        return item(named: title, at: at)
    }

    /// Our venue's slab (`IndoorPlanLayers.venueFeatures`): the venue's name, at its middle.
    /// An unnamed outline lets the tap through to whatever is under it.
    static func venueItem(properties: JSONObject, geometry: Geometry) -> MKMapItem? {
        guard let name = trimmed(properties["name"]??.string),
              let at = MapboxBaseMapQuery.anchor(of: geometry) else { return nil }
        return item(named: name, at: at)
    }

    /// A building has no name in Standard, so its card is the address found at its middle; the
    /// geocoder's own item is used when it has a name, else a bare item there.
    static func buildingItem(at coordinate: CLLocationCoordinate2D, found: MKMapItem?) -> MKMapItem {
        if let found, trimmed(found.name) != nil { return found }
        return MKMapItem(location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude), address: nil)
    }

    private static func item(named name: String, at at: CLLocationCoordinate2D) -> MKMapItem? {
        guard CLLocationCoordinate2DIsValid(at) else { return nil }
        let item = MKMapItem(location: CLLocation(latitude: at.latitude, longitude: at.longitude), address: nil)
        item.name = name
        return item
    }

    private static func trimmed(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}
