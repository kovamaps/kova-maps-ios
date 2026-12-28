import CoreLocation
import MapKit

struct SearchResult: Identifiable, Equatable {
    let id = UUID()
    let mapItem: MKMapItem
    /// A building's address from Apple's reverse lookup, not a business: its card shows the
    /// address as it is, with no Google lookup to pay for.
    var isAddress = false
    /// A private, exact pin. Never resolve it to a nearby business or preview it on CarPlay.
    var isParkedCar = false
    /// Tapped where the map already shows it (a building, the venue): the camera stays put.
    var keepsCamera = false
    /// Tapped on a floor plan: the map stays inside, at the zoom it's at, and only slides the
    /// place into view above its card.
    var isIndoors = false
    /// Part of a building, not a business (a restroom, a lift, a gate, a checkpoint): its card is
    /// its name and place, with no lookup. Searched for by name, a restroom at Newark came back
    /// with NJ Transit's website.
    var isFacility = false
    /// Tapped inside an airport: what it is and where, for its marker and the card's second line.
    var airportSpot: AirportSpot? = nil
    /// The subtitle a favorite or recent was saved with, for one reopened from its list: its map
    /// item is built from the saved position alone, so without this the subtitle would be empty
    /// and the star couldn't tell it is the saved place (`PlaceIdentity`).
    var savedSubtitle: String? = nil
    /// GBFS supplies the exact dock name and position for this local card.
    var isBikeStation = false

    var nycPlace: NYCPlace? = nil

    static func == (lhs: SearchResult, rhs: SearchResult) -> Bool {
        lhs.id == rhs.id
    }

    /// An indoor search can return another tenant in the same building. Never attach
    /// its name, website or directions to the selected unit, even at the same coordinate.
    func acceptsDetails(name: String?, at point: CLLocationCoordinate2D?) -> Bool {
        guard isIndoors else { return true }
        guard let name, let point, IndoorViewModel.sameName(title, name) else { return false }
        return IndoorViewModel.metres(from: coordinate, to: point) <= 50
    }

    func cardDetails(_ candidate: DetailedPlace) -> DetailedPlace {
        acceptsDetails(name: candidate.displayName?.text, at: candidate.coordinate)
            ? candidate : DetailedPlace(mapItem: mapItem)
    }

    var title: String {
        mapItem.name ?? "Unknown Place"
    }

    var subtitle: String {
        if let savedSubtitle, !savedSubtitle.isEmpty { return savedSubtitle }
        let placemark = mapItem.placemark
        var components: [String] = []
        if let subThoroughfare = placemark.subThoroughfare, let thoroughfare = placemark.thoroughfare {
            components.append("\(subThoroughfare) \(thoroughfare)")
        } else if let thoroughfare = placemark.thoroughfare {
            components.append(thoroughfare)
        }
        if let locality = placemark.locality {
            components.append(locality)
        }
        return components.joined(separator: ", ")
    }

    var coordinate: CLLocationCoordinate2D {
        mapItem.placemark.coordinate
    }

    /// The full address the item carries (a tapped building's, a saved address's), if any.
    var addressLine: String? {
        guard let line = mapItem.address?.fullAddress.trimmingCharacters(in: .whitespacesAndNewlines),
              !line.isEmpty else { return nil }
        return line
    }
}

/// A place inside an airport's terminals.
struct AirportSpot {
    /// Its badge, and its id on the floor plan.
    let place: IndoorPOI
    /// "JFK Terminal 4, Level 3".
    let whereabouts: String?

    init(place: IndoorPOI, whereabouts: String?) {
        self.place = place
        self.whereabouts = whereabouts
    }

    /// A place of our own plan, on the floor its directory row says. Terminals go by their number here:
    /// "JFK Terminal 4", as Mapbox's buildings are named.
    init(place: IndoorPOI, airport: String?, directory: [IndoorPOI], countsFromZeroSettled: Bool?) {
        let countsFromZero = IndoorDirectoryView.countsFromZero(in: directory, settled: countsFromZeroSettled)
        self.init(place: place, whereabouts: [
            place.terminal.map { [airport, $0].compactMap { $0 }.joined(separator: " ") },
            IndoorDirectoryView.floorLabel(for: place, countsFromZero: countsFromZero),
        ].compactMap { $0 }.joined(separator: ", "))
    }

    /// "Gate 42" for the plate that says "42".
    func title(_ name: String) -> String {
        place.category == .gate && !name.localizedCaseInsensitiveContains("gate") ? "Gate \(name)" : name
    }

    /// "Shop · JFK Terminal 4, Level 3", with the place's own kind once it's looked up. "Place" is
    /// what a lookup says of one it has no kind for, such as a restroom (`DetailedPlace`).
    func subtitle(kind: String?) -> String {
        [place.category == .gate ? nil : (kind == "Place" ? nil : kind) ?? place.category.singular, whereabouts].compactMap { $0 }.joined(separator: " · ")
    }
}
