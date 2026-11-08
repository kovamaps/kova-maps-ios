import CoreLocation
import XCTest
@testable import Waypoint

final class KnownVenueTests: XCTestCase {
    func testAirportIsReadFromMapboxStructureName() {
        let center = CLLocationCoordinate2D(latitude: 28.4148, longitude: -81.3135)
        let venue = KnownVenue.airport(fromStructureName: "MCO Terminal C", center: center)
        XCTAssertEqual(venue?.shortName, "MCO")
        XCTAssertEqual(venue?.kind, .airport)
        XCTAssertTrue(venue?.isAirport ?? false)
        XCTAssertNil(KnownVenue.airport(fromStructureName: "Parking", center: center))
        XCTAssertNil(KnownVenue.airport(fromStructureName: "Terminal 4", center: center))
    }

    func testSmallestVenueWinsWhereTheyOverlap() {
        let big = KnownVenue(name: "Big", shortName: "Big", center: CLLocationCoordinate2D(latitude: 40.7, longitude: -74), radius: 1_000, kind: .mall)
        let small = KnownVenue(name: "Small", shortName: "Small", center: CLLocationCoordinate2D(latitude: 40.7005, longitude: -74), radius: 100, kind: .station)
        let found = KnownVenue.at(CLLocationCoordinate2D(latitude: 40.7005, longitude: -74), in: [big, small])
        XCTAssertEqual(found?.shortName, "Small")
        XCTAssertNil(KnownVenue.at(CLLocationCoordinate2D(latitude: 41, longitude: -74), in: [big, small]))
    }
}
