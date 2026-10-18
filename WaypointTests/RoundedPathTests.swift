import CoreLocation
import XCTest
@testable import Waypoint

final class RoundedPathTests: XCTestCase {
    private func meters(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        CLLocation(latitude: a.latitude, longitude: a.longitude).distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }

    func testStraightLinesAreLeftAlone() {
        let line = (0..<5).map { CLLocationCoordinate2D(latitude: 34.0 + Double($0) * 0.001, longitude: -118.3) }
        XCTAssertEqual(RoundedPath.rounded(line).count, line.count)
    }

    /// A right-angle turn becomes a curve: more points, none further from the corner than the cut.
    func testRightAngleCornerBecomesACurveNearTheCorner() {
        let corner = CLLocationCoordinate2D(latitude: 34.001, longitude: -118.3)
        let line = [
            CLLocationCoordinate2D(latitude: 34.0, longitude: -118.3),
            corner,
            CLLocationCoordinate2D(latitude: 34.001, longitude: -118.299),
        ]
        let rounded = RoundedPath.rounded(line)

        XCTAssertGreaterThan(rounded.count, line.count)
        let curve = rounded.dropFirst().dropLast()
        XCTAssertTrue(curve.allSatisfy { meters($0, corner) <= RoundedPath.maxCutMeters + 0.5 })
        // The curve cuts the corner: it never passes through the elbow itself.
        XCTAssertTrue(curve.allSatisfy { meters($0, corner) > 1 })
    }

    func testEndpointsNeverMove() {
        let line = [
            CLLocationCoordinate2D(latitude: 34.0, longitude: -118.3),
            CLLocationCoordinate2D(latitude: 34.0005, longitude: -118.3),
            CLLocationCoordinate2D(latitude: 34.0005, longitude: -118.2995),
            CLLocationCoordinate2D(latitude: 34.001, longitude: -118.2995),
        ]
        let rounded = RoundedPath.rounded(line)
        XCTAssertEqual(rounded.first?.latitude, line.first?.latitude)
        XCTAssertEqual(rounded.last?.longitude, line.last?.longitude)
    }

    /// Short segments limit the curve so neighbouring corners can't cross over each other.
    func testCurvesStayWithinShortSegments() {
        let line = [
            CLLocationCoordinate2D(latitude: 34.0, longitude: -118.3),
            CLLocationCoordinate2D(latitude: 34.00005, longitude: -118.3), // ~5.5m
            CLLocationCoordinate2D(latitude: 34.00005, longitude: -118.29994),
        ]
        let rounded = RoundedPath.rounded(line)
        XCTAssertTrue(rounded.dropFirst().dropLast().allSatisfy { meters($0, line[1]) <= 5.6 * 0.45 + 0.2 })
    }

    @MainActor
    func testCacheReturnsTheSameGeometry() {
        let line = [
            CLLocationCoordinate2D(latitude: 34.0, longitude: -118.3),
            CLLocationCoordinate2D(latitude: 34.001, longitude: -118.3),
            CLLocationCoordinate2D(latitude: 34.001, longitude: -118.299),
        ]
        let first = RoundedPathCache.rounded(line)
        let second = RoundedPathCache.rounded(line)
        XCTAssertEqual(first.map(\.latitude), second.map(\.latitude))
    }
}
