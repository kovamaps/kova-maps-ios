import MapKit
import SwiftUI
import XCTest
@testable import Waypoint

/// A route fit reaches the map exactly once: a new framing through the position, a repeat of
/// the same framing (pulling the card down after a pan) through the fit revision.
@MainActor
final class RouteFitRevisionTests: XCTestCase {
    private let route = MKMapRect(x: 100, y: 200, width: 3_000, height: 2_000)

    func testNewFramingChangesThePositionOnly() {
        let model = MapViewModel()
        model.fitCamera(toRoute: route)
        XCTAssertEqual(model.cameraPosition, .rect(route))
        XCTAssertEqual(model.fitRevision, 0)
    }

    func testSameFramingAgainBumpsTheRevision() {
        let model = MapViewModel()
        model.fitCamera(toRoute: route)
        model.fitCamera(toRoute: route)
        XCTAssertEqual(model.cameraPosition, .rect(route))
        XCTAssertEqual(model.fitRevision, 1)
    }

    func testADifferentRouteAfterwardsIsANewFraming() {
        let model = MapViewModel()
        model.fitCamera(toRoute: route)
        let other = MKMapRect(x: 500, y: 500, width: 1_000, height: 1_000)
        model.fitCamera(toRoute: other)
        XCTAssertEqual(model.cameraPosition, .rect(other))
        XCTAssertEqual(model.fitRevision, 0)
    }
}
