import CoreLocation
import XCTest
@testable import Waypoint

final class CarPlayMapViewControllerTests: XCTestCase {
    func testBearingUsesHeadingWhenValid() {
        let bearing = CarPlayMapViewController.resolvedBearing(heading: 120, course: -1, fallbackBearing: 45)
        XCTAssertEqual(bearing, 120)
    }

    func testBearingPrefersHeadingOverCourseWhenBothValid() {
        let bearing = CarPlayMapViewController.resolvedBearing(heading: 180, course: 90, fallbackBearing: 0)
        XCTAssertEqual(bearing, 180)
    }

    func testBearingUsesCourseWhenHeadingIsNil() {
        let bearing = CarPlayMapViewController.resolvedBearing(heading: nil, course: 85, fallbackBearing: 200)
        XCTAssertEqual(bearing, 85)
    }

    func testBearingUsesCourseWhenHeadingIsNegative() {
        let bearing = CarPlayMapViewController.resolvedBearing(heading: -1, course: 270, fallbackBearing: 10)
        XCTAssertEqual(bearing, 270)
    }

    func testBearingPreservesFallbackWhenHeadingAndCourseAreInvalid() {
        // When stationary or stopped, course is -1 and heading may be unavailable.
        // It must NOT snap to North (0), but rather maintain the current camera bearing.
        let bearing = CarPlayMapViewController.resolvedBearing(heading: nil, course: -1, fallbackBearing: 315)
        XCTAssertEqual(bearing, 315)
    }

    func testBearingPreservesFallbackWhenHeadingIsNegativeAndCourseIsNegative() {
        let bearing = CarPlayMapViewController.resolvedBearing(heading: -1, course: -1, fallbackBearing: 142)
        XCTAssertEqual(bearing, 142)
    }

    func testBearingAllowsDueNorthZeroHeading() {
        let bearing = CarPlayMapViewController.resolvedBearing(heading: 0, course: 90, fallbackBearing: 180)
        XCTAssertEqual(bearing, 0)
    }
}
