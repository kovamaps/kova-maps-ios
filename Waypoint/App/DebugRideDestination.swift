#if DEBUG
import CoreLocation
import Foundation

/// `-WaypointDebugRideDestination "Name|lat|lon|CC"`: a fixed destination, with its country, that
/// the Ride UI tests open directions to instead of searching. Debug builds only.
struct DebugRideDestination {
    let name: String
    let coordinate: CLLocationCoordinate2D
    let countryCode: String

    static var launch: DebugRideDestination? {
        parse(UserDefaults.standard.string(forKey: "WaypointDebugRideDestination"))
    }

    static func parse(_ text: String?) -> DebugRideDestination? {
        guard let parts = text?.split(separator: "|").map(String.init), parts.count == 4,
              let latitude = Double(parts[1]), let longitude = Double(parts[2]),
              !parts[0].isEmpty, parts[3].count == 2 else { return nil }
        return DebugRideDestination(name: parts[0],
                                    coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                                    countryCode: parts[3].uppercased())
    }
}
#endif
