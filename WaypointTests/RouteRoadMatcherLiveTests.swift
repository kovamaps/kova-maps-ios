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

extension RouteRoadMatcherLiveTests {
    /// A long trip, Orlando to Miami: the far end is matched too, given a background budget.
    @MainActor
    func testLongTripIsMatchedToTheEnd() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["KOVA_LIVE"] == "1", "live test")
        let destination = MKMapItem(placemark: MKPlacemark(coordinate: .init(latitude: 25.7743, longitude: -80.1937)))
        let routes = try await AppleRoutesService().computeRoutes(
            from: .init(latitude: 28.5383, longitude: -81.3792), to: destination, stops: [], transportType: .automobile)
        let apple = try XCTUnwrap(routes.first)
        let started = Date()
        let matched = await RouteRoadMatcher.matched(apple, budget: 20)
        print("LIVE long: \(Int(RouteRoadMatcher.length(apple.coordinates) / 1000)) km, \(Date().timeIntervalSince(started)) s, pending \(matched.roadMatchPending), changed \(matched.coordinates != apple.coordinates)")
        XCTAssertFalse(matched.roadMatchPending, "every stretch answered")
        // The last stretch came back from Mapbox: not Apple's points as they were.
        XCTAssertNotEqual(matched.coordinates.suffix(200).map(\.latitude), apple.coordinates.suffix(200).map(\.latitude))
    }
}
