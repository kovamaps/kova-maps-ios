import CoreLocation
import MapKit

struct SearchResult: Identifiable, Equatable {
    let id = UUID()
    let mapItem: MKMapItem

    static func == (lhs: SearchResult, rhs: SearchResult) -> Bool {
        lhs.id == rhs.id
    }

    var title: String {
        mapItem.name ?? "Unknown Place"
    }

    var subtitle: String {
        mapItem.streetAndCity ?? ""
    }

    var coordinate: CLLocationCoordinate2D {
        mapItem.coordinate
    }
}
