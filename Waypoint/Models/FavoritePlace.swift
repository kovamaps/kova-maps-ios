import CoreLocation
import Foundation

struct FavoritePlace: Identifiable, Codable, Hashable {
    let id: UUID
    let title: String
    let subtitle: String
    let latitude: Double
    let longitude: Double
    /// User-chosen overrides, all nil until someone edits the favorite. Optional (rather than
    /// re-deriving a default at save time) so old-format decoded favorites — saved before this
    /// existed — just fall back to the same auto-derived look they always had.
    var customTitle: String? = nil
    var emoji: String? = nil
    var colorHex: String? = nil
    /// Home or Work, the two places Siri, CarPlay and the home sheet can reach without a search.
    /// At most one favorite holds each; `FavoritesStore.setRole` keeps that true.
    var role: Role? = nil
    /// Saved from a tapped building's address card: reopens as one, with no Google lookup.
    /// Optional, so favorites saved before it (and other devices' older builds) still decode.
    var isAddress: Bool? = nil
    /// A saved address's full address (street, city and the rest): its card's street line when
    /// it reopens, and what tells "100 Main St" in one city from the same in another.
    var address: String? = nil

    enum Role: String, Codable, CaseIterable, Identifiable {
        case home, work

        var id: String { rawValue }

        var title: String {
            switch self {
            case .home: "Home"
            case .work: "Work"
            }
        }

        var symbol: String {
            switch self {
            case .home: "house.fill"
            case .work: "briefcase.fill"
            }
        }
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var displayTitle: String {
        guard let customTitle, !customTitle.isEmpty else { return title }
        return customTitle
    }

    /// What makes two favorites the same place: the rule the app uses everywhere
    /// (`PlaceIdentity`), so an import never takes one saved place for another.
    var identity: PlaceIdentity {
        PlaceIdentity(title: title, subtitle: subtitle, isAddress: isAddress == true, address: address,
                      latitude: latitude, longitude: longitude)
    }

    /// The same saved place, for merging lists (`PlaceIdentity.isSameSavedPlace`).
    func isSamePlace(as other: FavoritePlace) -> Bool { identity.isSameSavedPlace(as: other.identity) }

    /// This exact place: what lets an import clear a guest copy (`PlaceIdentity.isExactly`).
    func isExactly(_ other: FavoritePlace) -> Bool { identity.isExactly(other.identity) }
}

/// When two saved places are the same place. A place goes by its name and subtitle. A
/// building's address goes by its full address or by where it is, because "100 Main St" is in
/// every town and an address card's subtitle is empty. Where it is also covers the geocoder
/// writing the same address another way between two taps: two towns' Main Streets are never
/// 100 m apart. An address and a place are never the same.
struct PlaceIdentity {
    let title: String
    let subtitle: String
    let isAddress: Bool
    let address: String?
    let latitude: Double
    let longitude: Double

    static let sameAddressWithin: CLLocationDistance = 100
    /// Closer than this, two saved places are one spot whatever they're called: the geocoder
    /// renaming a result between two saves. Kept small, because next-door shops are other places.
    static let sameSpotWithin: CLLocationDistance = 10
    /// Two saves of exactly this place (coordinates round-tripped through JSON and the server).
    static let exactlyWithin: CLLocationDistance = 1

    func isSame(as other: PlaceIdentity) -> Bool {
        guard title == other.title else { return false }
        guard isAddress || other.isAddress else { return subtitle == other.subtitle }
        guard isAddress, other.isAddress else { return false }
        if let address, let otherAddress = other.address, address == otherAddress { return true }
        return CLLocation(latitude: latitude, longitude: longitude)
            .distance(from: CLLocation(latitude: other.latitude, longitude: other.longitude)) <= Self.sameAddressWithin
    }

    /// Whether it has a real position: finite, on the globe, and not the 0,0 an empty one decodes as.
    var hasCoordinate: Bool {
        latitude.isFinite && longitude.isFinite && abs(latitude) <= 90 && abs(longitude) <= 180
            && !(latitude == 0 && longitude == 0)
    }

    private func distance(to other: PlaceIdentity) -> CLLocationDistance {
        CLLocation(latitude: latitude, longitude: longitude)
            .distance(from: CLLocation(latitude: other.latitude, longitude: other.longitude))
    }

    /// The rule for merging two lists of saved places (a guest import, recents). Where both have a
    /// position, it decides: the same spot (`sameSpotWithin`) is one place whatever its name (a
    /// renamed geocoder result); within `sameAddressWithin` it is one place only under the same
    /// name (an address may be written another way); farther apart, never, so two branches with
    /// one name in different towns are two places. Only without a position do the name and
    /// subtitle (or full address) decide alone. An address and a place are never the same.
    func isSameSavedPlace(as other: PlaceIdentity) -> Bool {
        guard isAddress == other.isAddress else { return false }
        guard hasCoordinate, other.hasCoordinate else {
            guard title == other.title else { return false }
            if isAddress, let address, let otherAddress = other.address { return address == otherAddress }
            return subtitle == other.subtitle
        }
        let apart = distance(to: other)
        if apart <= Self.sameSpotWithin { return true }
        guard apart <= Self.sameAddressWithin, title == other.title else { return false }
        if isAddress { return true }
        return subtitle == other.subtitle
    }

    /// This exact place: the same name, subtitle, kind, full address and position. A nearby or
    /// renamed copy (`isSameSavedPlace`) isn't enough to clear a guest's own entry.
    func isExactly(_ other: PlaceIdentity) -> Bool {
        title == other.title && subtitle == other.subtitle && isAddress == other.isAddress && address == other.address
            && hasCoordinate == other.hasCoordinate
            && (!hasCoordinate || distance(to: other) <= Self.exactlyWithin)
    }
}
