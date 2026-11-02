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

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var displayTitle: String {
        guard let customTitle, !customTitle.isEmpty else { return title }
        return customTitle
    }
}

extension FavoritePlace {
    /// The saved place a spoken name refers to. Exact names only (after dropping "my" and "the"),
    /// so "Trader Joe's in Boston" still goes to a map search instead of the saved store.
    static func bestMatch(for spoken: String, in favorites: [FavoritePlace]) -> FavoritePlace? {
        func normalized(_ text: String) -> String {
            text.lowercased()
                .replacingOccurrences(of: "’", with: "'")
                .split(separator: " ")
                .filter { $0 != "my" && $0 != "the" }
                .joined(separator: " ")
        }
        let target = normalized(spoken)
        guard !target.isEmpty else { return nil }
        return favorites.first { normalized($0.displayTitle) == target }
            ?? favorites.first { normalized($0.title) == target }
    }
}
