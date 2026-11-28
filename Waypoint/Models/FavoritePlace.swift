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
    /// True when Settings' Home/Work picker made this entry for the role, rather than the user
    /// saving it. Such an entry goes away with the role. Optional so old saves decode.
    var addedForRole: Bool? = nil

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
}
