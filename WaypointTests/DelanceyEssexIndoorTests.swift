import CoreLocation
import XCTest
@testable import Waypoint

/// Delancey Street–Essex Street's bundled cell (issue #69, docs/INDOOR.md "Manhattan subway
/// stations"): the app finds the station as a venue and lists the two floors OpenStreetMap maps.
final class DelanceyEssexIndoorTests: XCTestCase {
    @MainActor func testBundledStationIsAVenueWithItsTwoFloors() throws {
        // App bundle only: the core cell must ship in the app, not just the test target.
        IndoorMapService.bundledFromAppOnly = true
        defer { IndoorMapService.bundledFromAppOnly = false }
        let url = try XCTUnwrap(IndoorMapService.bundledURL(for: .init(row: 6786, column: -12332)),
                                "Delancey–Essex ships in the app bundle")
        let response = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(contentsOf: url))
        XCTAssertEqual(response.landside, true, "a complete importer cell, not a partial extract")

        let venue = try XCTUnwrap(IndoorViewModel.selectVenue(in: response.features,
            around: .init(latitude: 40.7185, longitude: -73.9882), radius: 220))
        XCTAssertEqual(venue.footprint.id, 812_691_071)
        XCTAssertEqual(venue.footprint.name, "Delancey Street–Essex Street")
        XCTAssertEqual(IndoorViewModel.floorValues(in: venue.contents), [-2, -1])
        let areas = venue.contents.filter { $0.kind == .area }
        XCTAssertEqual(Set(areas.map(\.id)), [514_021_979, 514_021_982])
    }
}
