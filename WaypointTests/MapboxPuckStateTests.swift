import CoreLocation
import XCTest
@testable import Waypoint

final class MapboxPuckStateTests: XCTestCase {
    private func state(bearing: Double? = 90, navigating: Bool = false, headingAccuracy: Double = 20,
                       accuracy: Double = 10, timestamp: Date = .distantPast, speed: Double = -1) -> MapboxPuckState {
        MapboxPuckState(coordinate: CLLocationCoordinate2D(latitude: 40.7, longitude: -74), bearing: bearing,
                        isNavigating: navigating, headingAccuracy: headingAccuracy, accuracyMetres: accuracy,
                        timestamp: timestamp, speed: speed)
    }

    func testKind() {
        XCTAssertEqual(state(navigating: true).kind, .navigation)
        XCTAssertEqual(state().kind, .browsing)
        XCTAssertEqual(state(bearing: nil).kind, .dot)
    }

    func testTimestampAndSpeedAloneDoNotChangeWhatIsDrawn() {
        // A fresh fix in the same place mustn't make the feed rewrite the map's layers.
        let a = state(), b = state(timestamp: Date(), speed: 4)
        XCTAssertNotEqual(a, b)
        XCTAssertTrue(a.rendersSame(as: b))
    }

    /// Heading-up: the arrow is pinned straight up the screen only while the camera really is
    /// near its bearing, so the feed still has to hear about a new bearing; entering or leaving
    /// the mode is a render change too.
    func testLockedUprightStillTracksBearingAndTheModeChange() {
        var a = state(bearing: 90, navigating: true), b = state(bearing: 140, navigating: true)
        XCTAssertFalse(a.rendersSame(as: b))
        a.isLockedUpright = true
        b.isLockedUpright = true
        XCTAssertFalse(a.rendersSame(as: b))
        b.bearing = 90
        XCTAssertTrue(a.rendersSame(as: b))
        b.isLockedUpright = false
        XCTAssertFalse(a.rendersSame(as: b))
    }

    func testConeSpreadChangeIsARenderChange() {
        XCTAssertEqual(state(headingAccuracy: 5).coneSpread, 20)
        XCTAssertEqual(state(headingAccuracy: 200).coneSpread, 70)
        XCTAssertFalse(state(headingAccuracy: 20).rendersSame(as: state(headingAccuracy: 45)))
    }

    func testAccuracyRingHiddenUnder25Metres() {
        XCTAssertTrue(state(accuracy: 5).rendersSame(as: state(accuracy: 12)))
        XCTAssertFalse(state(accuracy: 30).rendersSame(as: state(accuracy: 40)))
        XCTAssertEqual(MapboxPuckState.shownAccuracy(24.9), 0)
    }
}
