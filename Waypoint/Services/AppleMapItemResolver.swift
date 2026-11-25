import CoreLocation
import MapKit

/// Turns whatever pin the user tapped into Apple's own record of the place, so the card can
/// show Apple's free place details (`MKMapItemDetailViewController`) instead of Google's.
///
/// A map item that already carries an `identifier` (search results, category lists, MapKit
/// POIs) is looked up directly with `MKMapItemRequest`. A synthetic one — a name and a
/// coordinate we built ourselves, e.g. a Mapbox POI tap — goes through a tight `MKLocalSearch`
/// and is matched by name and distance, so a nearby place with a different name never takes
/// over the card.
enum AppleMapItemResolver {
    /// How far a search hit may sit from the tapped coordinate and still be "this place".
    static let maxMatchDistance: CLLocationDistance = 150
    /// Without a name match, only something practically on top of the pin counts.
    static let maxUnnamedMatchDistance: CLLocationDistance = 30

    struct Candidate: Equatable {
        var name: String
        var coordinate: CLLocationCoordinate2D
        static func == (a: Candidate, b: Candidate) -> Bool {
            a.name == b.name && a.coordinate.latitude == b.coordinate.latitude && a.coordinate.longitude == b.coordinate.longitude
        }
    }

    @MainActor
    static func resolve(_ item: MKMapItem, name: String, coordinate: CLLocationCoordinate2D) async -> MKMapItem? {
        if let id = item.identifier,
           let resolved = try? await MKMapItemRequest(mapItemIdentifier: id).mapItem {
            return resolved
        }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = name
        request.resultTypes = .pointOfInterest
        request.region = MKCoordinateRegion(center: coordinate, latitudinalMeters: 400, longitudinalMeters: 400)
        guard let items = try? await MKLocalSearch(request: request).start().mapItems else { return nil }
        let candidates = items.map { Candidate(name: $0.name ?? "", coordinate: $0.location.coordinate) }
        return bestMatch(name: name, coordinate: coordinate, among: candidates).map { items[$0] }
    }

    /// Index of the candidate that is this place, or nil. Name matches win; among them the
    /// nearest. Pure, for tests.
    static func bestMatch(name: String, coordinate: CLLocationCoordinate2D, among candidates: [Candidate]) -> Int? {
        let here = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let target = normalized(name)
        let scored = candidates.enumerated().map { index, c -> (Int, Bool, CLLocationDistance) in
            let d = here.distance(from: CLLocation(latitude: c.coordinate.latitude, longitude: c.coordinate.longitude))
            let n = normalized(c.name)
            let named = !target.isEmpty && !n.isEmpty && (n == target || n.contains(target) || target.contains(n))
            return (index, named, d)
        }
        if let named = scored.filter({ $0.1 && $0.2 <= maxMatchDistance }).min(by: { $0.2 < $1.2 }) {
            return named.0
        }
        return scored.filter { $0.2 <= maxUnnamedMatchDistance }.min(by: { $0.2 < $1.2 })?.0
    }

    static func normalized(_ s: String) -> String {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .replacingOccurrences(of: "&", with: "and")
        let kept = folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        var out = String(String.UnicodeScalarView(kept))
        if out.hasPrefix("the") && out.count > 6 { out.removeFirst(3) }
        return out
    }
}
