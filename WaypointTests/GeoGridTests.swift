import CoreLocation
import Testing
@testable import Waypoint

struct GeoGridTests {
    private struct Point { let coordinate: CLLocationCoordinate2D }

    @Test func findsAnItemWithinRadius() {
        let target = CLLocationCoordinate2D(latitude: 40.7128, longitude: -74.0060)
        let grid = GeoGrid(items: [Point(coordinate: target)]) { $0.coordinate }
        let hits = grid.items(within: 500, of: CLLocationCoordinate2D(latitude: 40.7130, longitude: -74.0060))
        #expect(hits.count == 1)
    }

    @Test func rejectsAnItemOutsideRadius() {
        let farAway = CLLocationCoordinate2D(latitude: 40.9, longitude: -73.9)
        let grid = GeoGrid(items: [Point(coordinate: farAway)]) { $0.coordinate }
        let hits = grid.items(within: 500, of: CLLocationCoordinate2D(latitude: 40.7128, longitude: -74.0060))
        #expect(hits.isEmpty)
    }

    @Test func findsItemsAcrossACellBoundary() {
        // Straddling two adjacent 0.01deg cells is exactly the case a naive single-cell lookup
        // (rather than searching neighbours) would miss.
        let near = CLLocationCoordinate2D(latitude: 40.700, longitude: -74.0001)
        let grid = GeoGrid(items: [Point(coordinate: near)], cellSize: 0.01) { $0.coordinate }
        let hits = grid.items(within: 100, of: CLLocationCoordinate2D(latitude: 40.700, longitude: -73.9999))
        #expect(hits.count == 1)
    }

    @Test func matchesALinearScanOverRandomPoints() {
        var points: [Point] = []
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<500 {
            points.append(Point(coordinate: CLLocationCoordinate2D(
                latitude: Double.random(in: 40.5...40.9, using: &generator),
                longitude: Double.random(in: -74.1...(-73.7), using: &generator)
            )))
        }
        let center = CLLocationCoordinate2D(latitude: 40.75, longitude: -73.95)
        let grid = GeoGrid(items: points) { $0.coordinate }
        let radius: CLLocationDistance = 2_000

        let centerLocation = CLLocation(latitude: center.latitude, longitude: center.longitude)
        let expected = points.filter {
            centerLocation.distance(from: CLLocation(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude)) <= radius
        }.count

        #expect(grid.items(within: radius, of: center).count == expected)
    }
}
