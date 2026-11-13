import CoreLocation
import XCTest
@testable import Waypoint

final class RouteLineMeasureTests: XCTestCase {
    private let line = [
        CLLocationCoordinate2D(latitude: 28.5, longitude: -81.4),
        CLLocationCoordinate2D(latitude: 28.5, longitude: -81.3),
        CLLocationCoordinate2D(latitude: 28.5, longitude: -81.2),
    ]

    func testFractionRunsFromStartToEnd() throws {
        let measure = RouteLineMeasure(line)
        XCTAssertEqual(try XCTUnwrap(measure.match(line[0])).fraction, 0, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(measure.match(line[1])).fraction, 0.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(measure.match(line[2])).fraction, 1, accuracy: 1e-9)
    }

    func testPointBesideTheLineIsMatchedToItsNearestPlace() throws {
        let beside = CLLocationCoordinate2D(latitude: 28.5002, longitude: -81.35)
        let match = try XCTUnwrap(RouteLineMeasure(line).match(beside))
        XCTAssertEqual(match.fraction, 0.25, accuracy: 1e-6)
        XCTAssertEqual(match.metresOff, 22, accuracy: 3)
    }

    /// The cut has to keep up with the dot between GPS fixes: every small step forward moves it.
    func testFollowerAdvancesWithEachStepAndRecoversFromAJump() throws {
        var follower = RouteLineFollower(RouteLineMeasure(line))
        var last = -1.0
        for step in 0...20 {
            let c = CLLocationCoordinate2D(latitude: 28.5, longitude: -81.4 + 0.001 * Double(step))
            let f = try XCTUnwrap(follower.fraction(at: c))
            XCTAssertGreaterThan(f, last)
            last = f
        }
        let far = CLLocationCoordinate2D(latitude: 28.5, longitude: -81.21)
        XCTAssertEqual(try XCTUnwrap(follower.fraction(at: far)), 0.95, accuracy: 1e-6)
    }

    func testEmptyLineHasNoAnswer() {
        XCTAssertNil(RouteLineMeasure([]).match(line[0]))
        XCTAssertNil(RouteLineMeasure([line[0]]).match(line[0]))
    }
}
