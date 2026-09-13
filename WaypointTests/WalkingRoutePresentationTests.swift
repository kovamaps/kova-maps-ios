import CoreLocation
import XCTest
@testable import Waypoint

@MainActor
final class WalkingRoutePresentationTests: XCTestCase {
    func testWalkingIsDottedAndDrivingStaysSolid() {
        let coordinates = (0..<20).map {
            CLLocationCoordinate2D(latitude: 40.7 + Double($0) * 0.001, longitude: -73.9)
        }
        let route = RouteOption(coordinates: coordinates, travelTime: 600,
                                distanceMeters: 2100, summary: "Test", transitSteps: [])
        for walking in [true, false] {
            let model = NavigationViewModel()
            model.isWalking = walking
            model.start(route: route, destinationName: "End", destinationCoordinate: coordinates.last!)
            model.update(with: CLLocation(latitude: coordinates[5].latitude, longitude: coordinates[5].longitude))
            XCTAssertFalse(model.drawableSegments.isEmpty)
            XCTAssertTrue(model.drawableSegments.contains { $0.isTraveled })
            XCTAssertTrue(model.drawableSegments.contains { !$0.isTraveled })
            for segment in model.drawableSegments {
                XCTAssertEqual(segment.strokeStyle.dash.isEmpty, !walking)
            }
        }
    }
}
