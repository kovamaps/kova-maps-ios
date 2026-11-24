import CoreLocation
import XCTest
@testable import Waypoint

/// Speed limits have to work outside New York: the NYC DOT source must stay in the city, and the
/// Mapbox Map Matching reply must turn into limits in the right units without misaligning.
@MainActor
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

    func testFloridaSourceOnlyAppliesInsideFlorida() {
        XCTAssertTrue(SpeedLimitService.tileTouchesFlorida("2854,-8138"))   // downtown Orlando
        // New York State's highway limits are in the database too, so its tiles ask for them.
        XCTAssertTrue(SpeedLimitService.tileHasKovaLimits("2854,-8138"))    // downtown Orlando
        XCTAssertTrue(SpeedLimitService.tileHasKovaLimits("4265,-7375"))    // Albany
        XCTAssertTrue(SpeedLimitService.tileHasKovaLimits("4070,-7395"))    // Brooklyn
        // The federal highway inventory covers every state, so the whole country asks.
        XCTAssertTrue(SpeedLimitService.tileHasKovaLimits("3374,-8439"))    // Atlanta
        XCTAssertTrue(SpeedLimitService.tileHasKovaLimits("3405,-11824"))   // Los Angeles
        XCTAssertTrue(SpeedLimitService.tileHasKovaLimits("6121,-14990"))   // Anchorage
        XCTAssertTrue(SpeedLimitService.tileHasKovaLimits("2130,-15786"))   // Honolulu
        XCTAssertFalse(SpeedLimitService.tileHasKovaLimits("5150,-12"))     // London
        XCTAssertFalse(SpeedLimitService.tileHasKovaLimits("1943,-9913"))   // Mexico City
        XCTAssertTrue(SpeedLimitService.tileTouchesFlorida("2576,-8020"))   // Miami
        XCTAssertFalse(SpeedLimitService.tileTouchesFlorida("4070,-7395"))  // Brooklyn
        XCTAssertFalse(SpeedLimitService.tileTouchesFlorida("3374,-8439"))  // Atlanta
        XCTAssertTrue(ServiceRegion.isWithinFlorida(CLLocationCoordinate2D(latitude: 30.33, longitude: -81.66)))  // Jacksonville
        XCTAssertTrue(ServiceRegion.isWithinFlorida(CLLocationCoordinate2D(latitude: 27.95, longitude: -82.46)))  // Tampa
    }

    func testParsesStoredFloridaRows() throws {
        let reply = Data(#"""
        [{"mph":40,"path":[[-81.3790,28.5530],[-81.3790,28.5560]]},
         {"mph":30,"path":[[-81.3800,28.5421]]},
         {"mph":0,"path":[[-81.38,28.54],[-81.38,28.55]]}]
        """#.utf8)
        let parsed = try XCTUnwrap(SpeedLimitService.parseKovaRows(reply))
        XCTAssertEqual(parsed.rows, 3)                 // counted before filtering, for the cap check
        XCTAssertEqual(parsed.segments.count, 1)       // a one-point path and a zero limit are dropped
        XCTAssertEqual(parsed.segments[0].kph, 64)     // 40 mph
        XCTAssertEqual(parsed.segments[0].coordinates[1].latitude, 28.5560, accuracy: 1e-9)
        XCTAssertEqual(parsed.segments[0].tier, 2)     // the road owner's record beats OSM
        XCTAssertNil(SpeedLimitService.parseKovaRows(Data(#"{"message":"nope"}"#.utf8)))
    }

    /// County and city street records estimate the posted limit; they rank with OpenStreetMap,
    /// below the state's own record.
    func testCountyStreetRowsAreNotAuthoritative() throws {
        let reply = Data(#"""
        [{"mph":40,"path":[[-81.3790,28.5530],[-81.3790,28.5560]],"authoritative":true},
         {"mph":25,"path":[[-81.3800,28.5421],[-81.3800,28.5431]],"authoritative":false}]
        """#.utf8)
        let parsed = try XCTUnwrap(SpeedLimitService.parseKovaRows(reply))
        XCTAssertEqual(parsed.segments.map(\.isAuthoritative), [true, false])
        XCTAssertEqual(parsed.segments.map(\.tier), [2, 0])
        XCTAssertEqual(parsed.segments[1].kph, 40)     // 25 mph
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
