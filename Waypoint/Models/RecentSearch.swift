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

    /// As a saved place: a recent keeps no address flag or full address.
    var identity: PlaceIdentity {
        PlaceIdentity(title: title, subtitle: subtitle, isAddress: false, address: nil, latitude: latitude, longitude: longitude)
    }

    /// The same place, for a guest import's skip only (`PlaceIdentity.isSameSavedPlace`): a result
    /// the geocoder renamed at the same spot is one recent there, and the skipped guest copy stays.
    func isSamePlace(as other: RecentSearch) -> Bool { identity.isSameSavedPlace(as: other.identity) }

    /// The same place under the same name: what a sync merge collapses
    /// (`PlaceIdentity.isSameNamedPlace`). Two names at one spot are two recents.
    func isSameNamedPlace(as other: RecentSearch) -> Bool { identity.isSameNamedPlace(as: other.identity) }

    /// This exact place: what lets an import clear a guest copy (`PlaceIdentity.isExactly`).
    func isExactly(_ other: RecentSearch) -> Bool { identity.isExactly(other.identity) }
}
