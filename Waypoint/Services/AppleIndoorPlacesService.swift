import CoreLocation
import MapKit

/// Apple's own places inside a venue — restrooms, escalators, check-in desks, shops — from
/// MapKit's points-of-interest search, which third-party apps may use even though Apple's indoor
/// floor plans are not public. These are the same places Apple Maps draws on its indoor maps.
enum AppleIndoorPlacesService {
    /// One request caps out around 50 results, so a venue is covered by a 3×3 grid of small ones.
    static func places(around center: CLLocationCoordinate2D) async -> [IndoorPOI] {
        let spacing = 170.0
        let metresPerDegreeLat = 111_320.0
        let metresPerDegreeLon = 111_320.0 * cos(center.latitude * .pi / 180)
        var points: [CLLocationCoordinate2D] = []
        for row in -1...1 {
            for column in -1...1 {
                points.append(CLLocationCoordinate2D(
                    latitude: center.latitude + Double(row) * spacing / metresPerDegreeLat,
                    longitude: center.longitude + Double(column) * spacing / metresPerDegreeLon))
            }
        }
        // Converted inside each task: MKMapItem isn't Sendable, the plain values are.
        let batches = await withTaskGroup(of: [IndoorPOI].self) { group in
            for point in points {
                group.addTask {
                    let request = MKLocalPointsOfInterestRequest(center: point, radius: 130)
                    let items = (try? await MKLocalSearch(request: request).start().mapItems) ?? []
                    return items.compactMap { item in
                        guard let name = item.name, !name.isEmpty else { return nil }
                        let coordinate = item.location.coordinate
                        let key = "\(name)|\((coordinate.latitude * 20_000).rounded())|\((coordinate.longitude * 20_000).rounded())"
                        return IndoorPOI(
                            id: "apple:" + key,
                            name: name,
                            category: IndoorPOI.category(appleRawCategory: item.pointOfInterestCategory?.rawValue, name: name),
                            level: nil,
                            coordinate: coordinate)
                    }
                }
            }
            var all: [[IndoorPOI]] = []
            for await batch in group { all.append(batch) }
            return all
        }
        var seen = Set<String>()
        return batches.joined().filter { seen.insert($0.id).inserted }
    }
}
