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

    func testOnlyAirportsMapboxMapsInsideKeepOurPlanOff() {
        let center = CLLocationCoordinate2D(latitude: 26.0721, longitude: -80.144)
        var fll = KnownVenue(name: "Fort Lauderdale", shortName: "FLL", center: center, radius: 900, kind: .airport)
        XCTAssertTrue(fll.usesMapboxPlan)            // not told either way: as before
        fll.hasMapboxPlan = false
        XCTAssertFalse(fll.usesMapboxPlan)           // listed as OpenStreetMap only: ours draws
        fll.hasMapboxPlan = true
        XCTAssertTrue(fll.usesMapboxPlan)
        var mall = KnownVenue(name: "Mall", shortName: "Mall", center: center, radius: 200, kind: .mall)
        mall.hasMapboxPlan = true
        XCTAssertFalse(mall.usesMapboxPlan)          // only airports have Mapbox plans
    }

    func testSmallestVenueWinsWhereTheyOverlap() {
        let big = KnownVenue(name: "Big", shortName: "Big", center: CLLocationCoordinate2D(latitude: 40.7, longitude: -74), radius: 1_000, kind: .mall)
        let small = KnownVenue(name: "Small", shortName: "Small", center: CLLocationCoordinate2D(latitude: 40.7005, longitude: -74), radius: 100, kind: .station)
        let found = KnownVenue.at(CLLocationCoordinate2D(latitude: 40.7005, longitude: -74), in: [big, small])
        XCTAssertEqual(found?.shortName, "Small")
        XCTAssertNil(KnownVenue.at(CLLocationCoordinate2D(latitude: 41, longitude: -74), in: [big, small]))
    }

    /// Royal Hawaiian Center and International Market Place are 260 m apart on Kalakaua Avenue:
    /// each mall's edge nearest the other (inside its OpenStreetMap outline) is still that mall.
    func testNeighbouringWaikikiMallsEachKeepTheirOwnOutline() {
        let venues = KnownVenue.bundled
        let royalHawaiianEastEnd = CLLocationCoordinate2D(latitude: 21.27765, longitude: -157.82752)
        let marketPlaceWestEdge = CLLocationCoordinate2D(latitude: 21.27869, longitude: -157.82720)
        XCTAssertEqual(KnownVenue.at(royalHawaiianEastEnd, in: venues)?.name, "Royal Hawaiian Center")
        XCTAssertEqual(KnownVenue.at(marketPlaceWestEdge, in: venues)?.name, "International Market Place")
    }
}
