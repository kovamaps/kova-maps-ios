import CoreLocation
import XCTest
@testable import Waypoint

@MainActor
final class WalkingRoutePresentationTests: XCTestCase {
    func testWalkingIsDotted() {
        let coordinates = (0..<20).map {
            CLLocationCoordinate2D(latitude: 40.7 + Double($0) * 0.001, longitude: -73.9)
        }
        let route = RouteOption(coordinates: coordinates, travelTime: 600,
                                distanceMeters: 2100, summary: "Test", transitSteps: [])
        let model = NavigationViewModel()
        model.isWalking = true
        model.start(route: route, destinationName: "End", destinationCoordinate: coordinates.last!)
        model.update(with: CLLocation(latitude: coordinates[5].latitude, longitude: coordinates[5].longitude))
        XCTAssertFalse(model.drawsLiveRouteLine)
        XCTAssertFalse(model.drawableSegments.isEmpty)
        XCTAssertTrue(model.drawableSegments.contains { $0.isTraveled })
        XCTAssertTrue(model.drawableSegments.contains { !$0.isTraveled })
        for segment in model.drawableSegments {
            XCTAssertFalse(segment.strokeStyle.dash.isEmpty)
        }
    }

    /// A drive's solid line is `MapboxLiveRouteLine`'s (cut at the dot every frame); the
    /// once-a-fix pieces aren't built for it at all (see `RouteWorkPerFixTests`).
    func testDrivingIsLeftToTheLiveLine() {
        let coordinates = (0..<20).map {
            CLLocationCoordinate2D(latitude: 40.7 + Double($0) * 0.001, longitude: -73.9)
        }
        let route = RouteOption(coordinates: coordinates, travelTime: 600,
                                distanceMeters: 2100, summary: "Test", transitSteps: [])
        let model = NavigationViewModel()
        model.isWalking = false
        model.start(route: route, destinationName: "End", destinationCoordinate: coordinates.last!)
        model.update(with: CLLocation(latitude: coordinates[5].latitude, longitude: coordinates[5].longitude))
        XCTAssertTrue(model.drawsLiveRouteLine)
        XCTAssertTrue(model.drawableSegments.isEmpty)
    }
}
