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
