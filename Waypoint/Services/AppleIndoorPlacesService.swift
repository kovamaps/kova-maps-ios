import CoreLocation
import MapKit

/// Apple's own places inside a venue — restrooms, escalators, check-in desks, shops — from
/// MapKit's points-of-interest search, which third-party apps may use even though Apple's indoor
/// floor plans are not public. These are the same places Apple Maps draws on its indoor maps.
enum AppleIndoorPlacesService {
    /// Most requests a venue may spend. MapKit throttles an app at roughly 50 searches a minute,
    /// and routing and search still need theirs.
    static let maxRequests = 24

    /// One request caps out around 50 results, so the building is covered by a grid of small
    /// searches sized to its outline — a 900m terminal needs far more than a station hall.
    static func places(covering ring: [CLLocationCoordinate2D], around center: CLLocationCoordinate2D) async -> [IndoorPOI] {
        let points = searchCentres(covering: ring, around: center)
        var all: [IndoorPOI] = []
        // A few at a time so a big terminal doesn't burn the whole per-minute allowance at once.
        for batch in stride(from: 0, to: points.count, by: 6).map({ Array(points[$0..<min($0 + 6, points.count)]) }) {
            if Task.isCancelled { break }
            let results = await withTaskGroup(of: [IndoorPOI].self) { group in
                for point in batch {
                    group.addTask { await search(at: point.coordinate, radius: point.radius) }
                }
                var found: [IndoorPOI] = []
                for await items in group { found += items }
                return found
            }
            all += results
        }
        var seen = Set<String>()
        return all.filter { seen.insert($0.id).inserted }
    }

    /// Search centres on a grid over the outline's bounding box, skipping cells that fall wholly
    /// outside the building (an L-shaped terminal leaves a lot of apron in its box).
    static func searchCentres(
        covering ring: [CLLocationCoordinate2D],
        around center: CLLocationCoordinate2D
    ) -> [(coordinate: CLLocationCoordinate2D, radius: Double)] {
        guard ring.count >= 3 else { return [(center, 200)] }
        let lats = ring.map(\.latitude), lons = ring.map(\.longitude)
        let south = lats.min()!, north = lats.max()!, west = lons.min()!, east = lons.max()!
        let metresPerDegreeLat = 111_320.0
        let metresPerDegreeLon = 111_320.0 * cos(center.latitude * .pi / 180)
        let height = (north - south) * metresPerDegreeLat
        let width = (east - west) * metresPerDegreeLon

        var spacing = 170.0
        func grid(_ spacing: Double) -> [(CLLocationCoordinate2D, Double)] {
            let rows = max(1, Int((height / spacing).rounded(.up)))
            let columns = max(1, Int((width / spacing).rounded(.up)))
            let radius = spacing * 0.75
            var points: [(CLLocationCoordinate2D, Double)] = []
            for row in 0..<rows {
                for column in 0..<columns {
                    let point = CLLocationCoordinate2D(
                        latitude: south + (Double(row) + 0.5) * (north - south) / Double(rows),
                        longitude: west + (Double(column) + 0.5) * (east - west) / Double(columns))
                    // Keep a cell if the building is anywhere within its search circle.
                    let reaches = IndoorViewModel.contains(ring, point) || ring.contains {
                        CLLocation(latitude: $0.latitude, longitude: $0.longitude)
                            .distance(from: CLLocation(latitude: point.latitude, longitude: point.longitude)) < radius
                    }
                    if reaches { points.append((point, radius)) }
                }
            }
            return points
        }
        var points = grid(spacing)
        while points.count > maxRequests {
            spacing *= 1.25
            points = grid(spacing)
        }
        return points.isEmpty ? [(center, 200)] : points.map { (coordinate: $0.0, radius: $0.1) }
    }

    /// Apple's places around one point, for naming a street's storefronts outside any venue. Nil
    /// when the search failed (refused, offline, throttled), so it can be tried again rather
    /// than taken for a street with nothing on it.
    static func places(around point: CLLocationCoordinate2D, radius: Double) async -> [IndoorPOI]? {
        await searchOrFail(at: point, radius: radius)
    }

    private static func search(at point: CLLocationCoordinate2D, radius: Double) async -> [IndoorPOI] {
        await searchOrFail(at: point, radius: radius) ?? []
    }

    private static func searchOrFail(at point: CLLocationCoordinate2D, radius: Double) async -> [IndoorPOI]? {
        let request = MKLocalPointsOfInterestRequest(center: point, radius: radius)
        // Converted here: MKMapItem isn't Sendable, the plain values are.
        let items: [MKMapItem]
        do {
            items = try await MKLocalSearch(request: request).start().mapItems
        } catch let error as MKError where error.code == .placemarkNotFound {
            items = []          // MapKit's way of saying "nothing here", not a failure
        } catch {
            return nil
        }
        return items.compactMap { item in
            guard let name = item.name, !name.isEmpty else { return nil }
            let coordinate = item.location.coordinate
            let key = "\(name)|\((coordinate.latitude * 20_000).rounded())|\((coordinate.longitude * 20_000).rounded())"
            return IndoorPOI(
                id: "apple:" + key,
                name: name,
                category: IndoorPOI.category(appleRawCategory: item.pointOfInterestCategory?.rawValue, name: name),
                level: nil,
                coordinate: coordinate,
                hint: item.pointOfInterestCategory?.rawValue,
                statedFloor: StatedFloor.floor(in: item.address?.fullAddress) ?? StatedFloor.floor(in: name))
        }
    }
}
