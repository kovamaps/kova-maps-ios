import CoreLocation
import XCTest
@testable import Waypoint

/// #84: subway complexes OpenStreetMap maps as platforms on several floors with no station outline.
@MainActor
final class IndoorSubwayComplexTests: XCTestCase {
    private func features(_ file: String) throws -> [IndoorFeature] {
        let url = try XCTUnwrap(Bundle.main.url(forResource: file, withExtension: "json"))
        return try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(contentsOf: url)).features
    }

    func testOutlineLessComplexesBecomeVenuesWithOnlyTheirPlatformFloors() throws {
        for (file, latitude, longitude, name, floors) in [
            ("indoor_6786_-12334", 40.7188, -74.0008, "Canal Street", [-3.0, -2.0, -1.0]),
            ("indoor_6793_-12328", 40.7627, -73.9677, "Lexington Avenue–59th Street", [-4.0, -2.0, -1.0]),
        ] {
            let all = try features(file)
            let venue = try XCTUnwrap(IndoorViewModel.selectVenue(in: all, around: .init(latitude: latitude, longitude: longitude),
                                                                  radius: 220), name)
            XCTAssertEqual(venue.footprint.subtype, "station", name)
            XCTAssertEqual(venue.footprint.name, name)
            XCTAssertLessThan(venue.footprint.id, 0, "a made outline never takes an OpenStreetMap id")
            XCTAssertEqual(IndoorViewModel.floorValues(in: venue.contents), floors, name)
            // The street-level shops and cafés over the station are not its places.
            XCTAssertFalse(venue.contents.contains { $0.kind == .shop || $0.levels.contains { $0 >= 0 } && $0.kind != .stairs
                && $0.subtype != "elevator" }, name)
            XCTAssertTrue(venue.contents.filter { $0.subtype == "platform" }.allSatisfy { $0.name != nil }, name)
        }
    }

    func testLexington53rdIsNotPartOf59th() throws {
        let complexes = IndoorViewModel.subwayComplexes(in: try features("indoor_6793_-12328"), outlines: [])
        XCTAssertEqual(complexes.count, 1)
        XCTAssertFalse(complexes[0].contents.contains { $0.id == 907542974 }, "Lexington Avenue–53rd Street's platform")
    }

    func testAComplexWithAStationOutlineKeepsTheOutline() throws {
        // Delancey Street–Essex Street has a building=train_station outline: no second venue is made.
        let all = try features("indoor_6786_-12332")
        let venue = try XCTUnwrap(IndoorViewModel.selectVenue(in: all, around: .init(latitude: 40.7185, longitude: -73.9882), radius: 220))
        XCTAssertGreaterThan(venue.footprint.id, 0)
    }

    func testTooFewPlatformsOrOneFloorIsNoComplex() {
        func platform(_ id: Int64, level: Double, dLon: Double) -> IndoorFeature {
            let lat = 40.75, lon = -73.98 + dLon
            let ring = [(0.0, 0.0), (0.0002, 0.0), (0.0002, 0.0008), (0.0, 0.0008), (0.0, 0.0)]
                .map { CLLocationCoordinate2D(latitude: lat + $0.0, longitude: lon + $0.1) }
            return IndoorFeature(id: id, kind: .area, name: "P\(id)", levels: [level], coordinates: ring, isArea: true, subtype: "platform")
        }
        let oneFloor = (1...5).map { platform(Int64($0), level: -1, dLon: Double($0) * 0.0002) }
        XCTAssertTrue(IndoorViewModel.subwayComplexes(in: oneFloor, outlines: []).isEmpty)
        let three = (1...3).map { platform(Int64($0), level: -Double($0), dLon: 0) }
        XCTAssertTrue(IndoorViewModel.subwayComplexes(in: three, outlines: []).isEmpty)
        let four = (1...4).map { platform(Int64($0), level: -Double($0 % 2 + 1), dLon: 0) }
        XCTAssertEqual(IndoorViewModel.subwayComplexes(in: four, outlines: []).count, 1)
    }

    func testAPlatformIsATransitPlace() {
        XCTAssertEqual(IndoorPOI.category(osmKind: .area, subtype: "platform"), .transit)
    }
}
