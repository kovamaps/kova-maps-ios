import CoreLocation
import MapKit
import XCTest
@testable import Waypoint

/// Against the live services: Apple's route down Florida's Turnpike past US-27, where Apple's
/// line ran on the northbound carriageway for 2.4 km (seen on a drive, 2026-11-18). Runs only
/// with `TEST_RUNNER_KOVA_LIVE=1`.
final class RouteRoadMatcherLiveTests: XCTestCase {
    @MainActor
    func testTurnpikeLandsOnTheSouthboundCarriageway() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["KOVA_LIVE"] == "1", "live test")
        let destination = MKMapItem(placemark: MKPlacemark(coordinate: .init(latitude: 28.3706, longitude: -81.5194)))
        let routes = try await AppleRoutesService().computeRoutes(
            from: .init(latitude: 28.6560, longitude: -81.8040), to: destination, stops: [], transportType: .automobile)
        let apple = try XCTUnwrap(routes.first)
        let started = Date()
        let matched = await RouteRoadMatcher.matched(apple, budget: 10)
        print("LIVE took \(Date().timeIntervalSince(started)) s for \(apple.coordinates.count) points")
        // Mapbox's own route here is on the southbound carriageway; these points are on it.
        let southbound = [CLLocationCoordinate2D(latitude: 28.637215, longitude: -81.78095),
                          CLLocationCoordinate2D(latitude: 28.634177, longitude: -81.775926)]
        func worst(_ line: [CLLocationCoordinate2D]) -> Double {
            southbound.map { RouteRoadMatcher.distance(from: $0, to: line) }.max() ?? .infinity
        }
        print("LIVE apple \(worst(apple.coordinates)) m, matched \(worst(matched.coordinates)) m")
        XCTAssertLessThan(worst(matched.coordinates), 5)
    }
}
