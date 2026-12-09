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

    /// The same place, for a guest import's skip only (`PlaceIdentity.isSameSavedPlace`): the strict
    /// rule, or a result the geocoder renamed at one spot, whose skipped guest copy stays.
    func isSamePlace(as other: RecentSearch) -> Bool { identity.isSameSavedPlace(as: other.identity) }

    /// The same place by the strict rule (`PlaceIdentity.isSameNamedPlace`): what a recents merge
    /// collapses. Two names at one spot, or an empty subtitle and a filled one, are two recents.
    func isSameNamedPlace(as other: RecentSearch) -> Bool { identity.isSameNamedPlace(as: other.identity) }

    /// This exact place: what lets an import clear a guest copy (`PlaceIdentity.isExactly`).
    func isExactly(_ other: RecentSearch) -> Bool { identity.isExactly(other.identity) }
}
