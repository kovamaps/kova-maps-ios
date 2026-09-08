import CoreLocation
import XCTest
@testable import Waypoint

/// Laying Google's traffic readings onto a route MapKit chose is the one place in this app where
/// being approximately right is worse than saying nothing — a red stretch on the wrong street
/// sends someone round a diversion they didn't need. These pin down both that it colours the road
/// when the two services agree, and that it stays quiet when they don't.
final class CongestionMatcherTests: XCTestCase {
    /// A straight run of points heading east along one latitude, `spacing` metres apart.
    private func line(
        from start: CLLocationCoordinate2D,
        count: Int,
        spacingMetres: Double = 20
    ) -> [CLLocationCoordinate2D] {
        let degreesPerMetre = 1.0 / (111_320 * cos(start.latitude * .pi / 180))
        return (0..<count).map {
            CLLocationCoordinate2D(
                latitude: start.latitude,
                longitude: start.longitude + Double($0) * spacingMetres * degreesPerMetre
            )
        }
    }

    private func samples(
        _ coordinates: [CLLocationCoordinate2D],
        _ level: CongestionLevel
    ) -> [CongestionSample] {
        coordinates.map {
            CongestionSample(latitude: $0.latitude, longitude: $0.longitude, level: level)
        }
    }

    private let brooklyn = CLLocationCoordinate2D(latitude: 40.7000, longitude: -73.9500)

    // MARK: Colouring the road

    func testPaintsAJamThatSitsOnOurRoute() {
        let route = line(from: brooklyn, count: 40)
        // Google routed the same street, so its readings sit on our points.
        let spans = CongestionMatcher.spans(onRoute: route, from: samples(route, .jam))

        XCTAssertEqual(spans.count, 1)
        XCTAssertEqual(spans.first?.level, .jam)
        XCTAssertEqual(spans.first?.coordinates.count, route.count)
    }

    /// Clear road is the absence of a warning, not a third colour, so nothing is emitted for it.
    func testDrawsNothingWhereTrafficIsMoving() {
        let route = line(from: brooklyn, count: 40)
        XCTAssertTrue(CongestionMatcher.spans(onRoute: route, from: samples(route, .normal)).isEmpty)
    }

    func testSplitsTheRouteWhereTheTrafficChanges() {
        let route = line(from: brooklyn, count: 40)
        let readings = samples(Array(route[0..<20]), .normal) + samples(Array(route[20...]), .jam)

        let spans = CongestionMatcher.spans(onRoute: route, from: readings)
        XCTAssertEqual(spans.count, 1, "only the jam half should be drawn")
        XCTAssertEqual(spans.first?.level, .jam)
        // Starts on the last clear point, so the colour meets the blue line with no gap.
        XCTAssertLessThan(spans.first?.coordinates.count ?? 0, route.count)
        XCTAssertGreaterThan(spans.first?.coordinates.count ?? 0, 1)
    }

    func testAmberAndRedAreDrawnSeparately() {
        let route = line(from: brooklyn, count: 60)
        let readings = samples(Array(route[0..<20]), .slow)
            + samples(Array(route[20..<40]), .normal)
            + samples(Array(route[40...]), .jam)

        let spans = CongestionMatcher.spans(onRoute: route, from: readings)
        XCTAssertEqual(Set(spans.map(\.level)), [.slow, .jam])
    }

    // MARK: Refusing to guess

    /// The whole reason the coverage bar exists. Google sent back a jam on a street one block
    /// north; none of it belongs on the road we're actually driving.
    func testIgnoresTrafficOnAParallelStreet() {
        let route = line(from: brooklyn, count: 40)
        let oneBlockNorth = line(
            from: CLLocationCoordinate2D(latitude: brooklyn.latitude + 0.0012, longitude: brooklyn.longitude),
            count: 40
        )
        XCTAssertTrue(
            CongestionMatcher.spans(onRoute: route, from: samples(oneBlockNorth, .jam)).isEmpty,
            "traffic on a road we aren't on must not be painted onto the one we are"
        )
    }

    /// A route that only briefly overlaps Google's — they share a junction and then diverge.
    /// The overlap alone shouldn't licence colouring the rest.
    func testThrowsAwayThePartialMatch() {
        let route = line(from: brooklyn, count: 100)
        let overlapping = Array(route[0..<20])
        XCTAssertTrue(
            CongestionMatcher.spans(onRoute: route, from: samples(overlapping, .jam)).isEmpty,
            "a fifth of the route matching is not enough to trust the rest"
        )
    }

    func testHandlesNoReadingsAtAll() {
        let route = line(from: brooklyn, count: 40)
        XCTAssertTrue(CongestionMatcher.spans(onRoute: route, from: []).isEmpty)
    }

    func testHandlesARouteTooShortToDraw() {
        XCTAssertTrue(CongestionMatcher.spans(onRoute: [brooklyn], from: []).isEmpty)
    }

    // MARK: Reading Google's vocabulary

    func testUnderstandsGoogleSpeedNames() {
        XCTAssertEqual(CongestionLevel(googleSpeed: "NORMAL"), .normal)
        XCTAssertEqual(CongestionLevel(googleSpeed: "SLOW"), .slow)
        XCTAssertEqual(CongestionLevel(googleSpeed: "TRAFFIC_JAM"), .jam)
    }

    /// Unknown and unspecified are not "clear" — a reading we can't interpret has to stay unread,
    /// or a future speed value would quietly start painting roads green.
    func testRefusesToGuessAtUnknownSpeeds() {
        XCTAssertNil(CongestionLevel(googleSpeed: "SPEED_UNSPECIFIED"))
        XCTAssertNil(CongestionLevel(googleSpeed: ""))
    }

    func testOnlyTroubleGetsAColour() {
        XCTAssertNil(CongestionLevel.normal.overlayColor)
        XCTAssertNotNil(CongestionLevel.slow.overlayColor)
        XCTAssertNotNil(CongestionLevel.jam.overlayColor)
    }
}
