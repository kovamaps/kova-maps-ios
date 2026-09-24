import CoreLocation
import MapKit

/// The iOS 26 replacements for `MKPlacemark`, in the two shapes this app actually needs.
extension MKMapItem {
    /// A bare map item at a point, for routing to a coordinate that has no place behind it.
    convenience init(coordinate: CLLocationCoordinate2D) {
        self.init(location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude), address: nil)
    }

    var coordinate: CLLocationCoordinate2D { location.coordinate }

    /// "620 Atlantic Ave, Brooklyn" — street and city, formatted by MapKit for the place's region.
    var streetAndCity: String? {
        addressRepresentations?.fullAddress(includingRegion: false, singleLine: true) ?? address?.shortAddress
    }
}
