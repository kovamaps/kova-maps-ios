import CoreLocation
import XCTest
@testable import Waypoint

/// Baselines for the work that runs on every GPS fix during navigation. A cross-borough route is
/// thousands of polyline points, and `update(with:)` runs on the main actor while the map is
/// trying to animate — so this is measured rather than assumed.
@MainActor
final class NavigationPerformanceTests: XCTestCase {

    /// A long, dense route, roughly what a cross-Brooklyn drive decodes to.
    private func longRoute(points: Int = 4_000) -> RouteOption {
        let coordinates = (0..<points).map { index in
            CLLocationCoordinate2D(
                latitude: 40.700 + Double(index) * 0.00002,
                longitude: -73.950 + Double(index) * 0.00001
            )
        }
        return RouteOption(
            coordinates: coordinates,
            travelTime: 3_600,
            distanceMeters: 12_000,
            summary: "Long route",
            transitSteps: []
        )
    }

    /// Simulates driving the route: a fix every few points, the way a real trip arrives.
    func testUpdateThroughputOnALongRoute() {
        let route = longRoute()
        let navigation = NavigationViewModel()
        navigation.start(
            route: route,
            destinationName: "Far side",
            destinationCoordinate: route.coordinates.last!
        )

        let fixes = stride(from: 0, to: route.coordinates.count, by: 20).map { index in
            CLLocation(
                latitude: route.coordinates[index].latitude,
                longitude: route.coordinates[index].longitude
            )
        }

        measure {
            for fix in fixes {
                navigation.update(with: fix)
            }
        }
    }
}
