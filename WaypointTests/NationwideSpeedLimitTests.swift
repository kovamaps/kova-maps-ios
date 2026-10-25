import CoreLocation
import XCTest
@testable import Waypoint

/// Speed limits have to work outside New York: the NYC DOT source must stay in the city, and the
/// Mapbox Map Matching reply must turn into limits in the right units without misaligning.
final class NationwideSpeedLimitTests: XCTestCase {

    private func coordinate(_ lat: Double, _ lon: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    func testNYCSourceOnlyAppliesInsideNYC() {
        XCTAssertTrue(SpeedLimitService.isWithinNYC(coordinate(40.7052, -73.9385)))
        let elsewhere = [
            coordinate(34.0522, -118.2437),  // Los Angeles
            coordinate(41.8781, -87.6298),   // Chicago
            coordinate(31.0, -100.0),        // rural Texas
            coordinate(42.3601, -71.0589)    // Boston
        ]
        for place in elsewhere { XCTAssertFalse(SpeedLimitService.isWithinNYC(place)) }
    }

    func testMapboxURLBuiltOnlyWithTokenAndEnoughPoints() {
        let points = [coordinate(34.05, -118.24), coordinate(34.06, -118.25)]
        let url = SpeedLimitService.mapboxMatchingURL(for: points, token: "pk.test")
        XCTAssertNotNil(url)
        XCTAssertTrue(url?.absoluteString.contains("annotations=maxspeed") == true)
        XCTAssertTrue(url?.absoluteString.contains("-118.240000,34.050000;-118.250000,34.060000") == true)
        XCTAssertNil(SpeedLimitService.mapboxMatchingURL(for: points, token: ""))
        XCTAssertNil(SpeedLimitService.mapboxMatchingURL(for: points, token: "$(MAPBOX_ACCESS_TOKEN)"))
        XCTAssertNil(SpeedLimitService.mapboxMatchingURL(for: [points[0]], token: "pk.test"))
    }

    func testMapboxURLCapsAtHundredCoordinates() {
        let points = (0..<250).map { coordinate(31.0 + Double($0) * 0.001, -100.0) }
        let url = SpeedLimitService.mapboxMatchingURL(for: points, token: "pk.test")?.absoluteString ?? ""
        let path = url.components(separatedBy: "/driving/").last?.components(separatedBy: "?").first ?? ""
        XCTAssertEqual(path.components(separatedBy: ";").count, 100)
    }

    func testParsesMphAndKphAndSkipsUnknown() throws {
        let json = """
        {"matchings":[{"geometry":{"coordinates":[[-118.0,34.0],[-118.001,34.0],[-118.002,34.0],[-118.003,34.0]]},
        "legs":[{"annotation":{"maxspeed":[{"speed":35,"unit":"mph"},{"unknown":true},{"speed":50,"unit":"km/h"}]}}]}]}
        """
        let segments = SpeedLimitService.parseMapboxMatching(Data(json.utf8))
        XCTAssertEqual(segments.map(\.kph), [56, 50])
        XCTAssertEqual(segments.first?.coordinates.first?.longitude, -118.0)
    }

    func testMisalignedAnnotationsAreDropped() {
        let json = """
        {"matchings":[{"geometry":{"coordinates":[[-118.0,34.0],[-118.001,34.0],[-118.002,34.0]]},
        "legs":[{"annotation":{"maxspeed":[{"speed":35,"unit":"mph"}]}}]}]}
        """
        XCTAssertTrue(SpeedLimitService.parseMapboxMatching(Data(json.utf8)).isEmpty)
    }

    func testGarbageAndErrorRepliesYieldNothing() {
        XCTAssertTrue(SpeedLimitService.parseMapboxMatching(Data("{\"message\":\"Not Authorized\"}".utf8)).isEmpty)
        XCTAssertTrue(SpeedLimitService.parseMapboxMatching(Data("nope".utf8)).isEmpty)
    }

    func testMaxspeedTagParsing() {
        XCTAssertEqual(SpeedLimitService.parseMaxspeed("25 mph"), 40)
        XCTAssertEqual(SpeedLimitService.parseMaxspeed("50"), 50)
        XCTAssertNil(SpeedLimitService.parseMaxspeed("US:urban"))
        XCTAssertNil(SpeedLimitService.parseMaxspeed("none"))
        XCTAssertNil(SpeedLimitService.parseMaxspeed("30 knots"))
    }
}
