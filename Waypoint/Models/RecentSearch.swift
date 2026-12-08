import CoreLocation
import Foundation

struct RecentSearch: Identifiable, Codable, Hashable {
    let id: UUID
    let title: String
    let subtitle: String
    let latitude: Double
    let longitude: Double
    let date: Date

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    /// The same place: the same name and subtitle, and where it is. A recent keeps no address
    /// flag, and an address's subtitle is empty, so the name alone would take "100 Main St" in
    /// one town for the one in another.
    func isSamePlace(as other: RecentSearch) -> Bool {
        title == other.title && subtitle == other.subtitle
            && CLLocation(latitude: latitude, longitude: longitude)
                .distance(from: CLLocation(latitude: other.latitude, longitude: other.longitude)) <= PlaceIdentity.sameAddressWithin
    }
}
