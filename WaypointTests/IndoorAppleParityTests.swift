import CoreLocation
import MapboxMaps
import XCTest
@testable import Waypoint

final class IndoorAppleParityTests: XCTestCase {
    func testBannerNamesTheFloor() {
        XCTAssertEqual(IndoorFloorBanner.title(for: IndoorLevel(value: 3)), "Level 3")
        XCTAssertEqual(IndoorFloorBanner.title(for: IndoorLevel(value: -1)), "Level B1")
        XCTAssertEqual(IndoorFloorBanner.title(for: IndoorLevel(value: 2.5, name: "M")), "Level M")
        XCTAssertEqual(IndoorFloorBanner.title(for: nil), "Level")
    }

    func testTerminalsReplaceTheirAirportsLookInside() {
        let jfk = KnownVenue.bundled.first { $0.shortName == "JFK" }!
        let t4 = MapboxIndoorStructure(id: "t4", name: "JFK Terminal 4",
                                       center: CLLocationCoordinate2D(latitude: 40.6442, longitude: -73.7826))
        let parking = MapboxIndoorStructure(id: "p", name: "JFK Blue Parking", center: t4.center)
        let spots = IndoorLookInsideLayer.spots(venues: [jfk], structures: [t4, parking])
        XCTAssertEqual(spots.map(\.name), ["Terminal 4"])
        XCTAssertEqual(IndoorLookInsideLayer.spots(venues: [jfk], structures: []).map(\.name), ["JFK"])
    }

    func testPlacesCarryTheirDotColour() {
        let poi = IndoorPOI(id: "a", name: "Cafe", category: .food, level: 0,
                            coordinate: CLLocationCoordinate2D(latitude: 40.75, longitude: -73.97))
        let content = IndoorPlanLayers.content(features: [], pois: [poi], isAirport: false, isDark: false,
                                               key: "k", prefix: "p", everyFloor: true)
        XCTAssertEqual(content.places.first?.properties?["dot"] ?? nil, .string("#E2874D"))
    }
}
