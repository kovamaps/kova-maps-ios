import CoreLocation
import MapboxMaps
import MapKit
import XCTest
@testable import Waypoint

final class MapboxTapSelectionTests: XCTestCase {
    private let square = Geometry.polygon(Polygon([[
        CLLocationCoordinate2D(latitude: 40.0, longitude: -74.0),
        CLLocationCoordinate2D(latitude: 40.0, longitude: -73.0),
        CLLocationCoordinate2D(latitude: 41.0, longitude: -73.0),
        CLLocationCoordinate2D(latitude: 41.0, longitude: -74.0),
        CLLocationCoordinate2D(latitude: 40.0, longitude: -74.0),
    ]]))

    func testLandmarkOpensAtItsPointWithItsName() throws {
        let at = CLLocationCoordinate2D(latitude: 40.7484, longitude: -73.9857)
        let item = try XCTUnwrap(MapboxTapSelection.landmarkItem(name: " Empire State Building ", shortName: nil,
                                                                 geometry: .point(Point(at))))
        XCTAssertEqual(item.name, "Empire State Building")
        XCTAssertEqual(item.location.coordinate.latitude, at.latitude, accuracy: 1e-9)
    }

    func testLandmarkFallsBackToShortNameAndNeedsOne() {
        XCTAssertEqual(MapboxTapSelection.landmarkItem(name: "  ", shortName: "ESB", geometry: square)?.name, "ESB")
        XCTAssertNil(MapboxTapSelection.landmarkItem(name: nil, shortName: nil, geometry: square))
    }

    func testLandmarkOutlineOpensAtItsMiddle() throws {
        let item = try XCTUnwrap(MapboxTapSelection.landmarkItem(name: "Park", shortName: nil, geometry: square))
        XCTAssertEqual(item.location.coordinate.latitude, 40.5, accuracy: 1e-9)
        XCTAssertEqual(item.location.coordinate.longitude, -73.5, accuracy: 1e-9)
    }

    func testVenueSlabOpensItsNamedVenue() throws {
        let item = try XCTUnwrap(MapboxTapSelection.venueItem(properties: ["role": .string("slab"), "name": .string("Atlantic Terminal")],
                                                              geometry: square))
        XCTAssertEqual(item.name, "Atlantic Terminal")
        XCTAssertEqual(item.location.coordinate.latitude, 40.5, accuracy: 1e-9)
    }

    func testUnnamedVenueSlabLetsTheTapThrough() {
        XCTAssertNil(MapboxTapSelection.venueItem(properties: ["role": .string("slab")], geometry: square))
    }

    func testSlabCarriesTheVenueName() {
        let ring = [(40.0, -74.0), (40.0, -73.999), (40.001, -73.999), (40.001, -74.0), (40.0, -74.0)]
            .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        let outline = IndoorFeature(id: 1, kind: .footprint, name: "Atlantic Center", levels: [0], coordinates: ring, isArea: true)
        let slab = IndoorPlanLayers.venueFeatures([outline]).first { $0.properties?["role"]??.string == "slab" }
        XCTAssertEqual(slab?.properties?["name"]??.string, "Atlantic Center")
    }

    func testBuildingUsesTheGeocodedAddressOrABareItem() {
        let at = CLLocationCoordinate2D(latitude: 40.68, longitude: -73.97)
        let found = MKMapItem(location: CLLocation(latitude: 40.68, longitude: -73.97), address: nil)
        found.name = "625 Atlantic Ave"
        XCTAssertEqual(MapboxTapSelection.buildingItem(at: at, found: found).name, "625 Atlantic Ave")
        let bare = MapboxTapSelection.buildingItem(at: at, found: nil)
        XCTAssertEqual(bare.location.coordinate.latitude, 40.68, accuracy: 1e-9)
    }
}
