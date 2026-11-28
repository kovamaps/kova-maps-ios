import XCTest
@testable import Waypoint

/// The app ships only the core indoor cells; the rest are on R2, and empty cells are an index.
final class IndoorCellBundleTests: XCTestCase {
    override func setUp() {
        IndoorMapService.cacheDirectoryOverride = FileManager.default.temporaryDirectory
            .appendingPathComponent("IndoorCellBundleTests-\(UUID().uuidString)")
    }

    override func tearDown() { IndoorMapService.cacheDirectoryOverride = nil }

    func testCoreCellsShipInTheApp() {
        // JFK Terminal 4 is in the New York core.
        XCTAssertNotNil(Bundle.main.url(forResource: "indoor_6774_-12297", withExtension: "json"))
        // Seattle isn't: the app doesn't carry it, the test bundle does.
        XCTAssertNil(Bundle.main.url(forResource: "indoor_7907_-20384", withExtension: "json"))
        XCTAssertNotNil(IndoorMapService.bundledURL(for: .init(row: 7907, column: -20384)))
    }

    func testIndexedEmptyCellIsAnsweredWithoutAsking() throws {
        XCTAssertGreaterThan(IndoorMapService.emptyCells.count, 100)
        let key = try XCTUnwrap(IndoorMapService.emptyCells.sorted().first)
        let parts = key.split(separator: "_").compactMap { Int($0) }
        let cell = IndoorMapService.Cell(row: parts[0], column: parts[1])
        XCTAssertNil(Bundle.main.url(forResource: "indoor_\(key)", withExtension: "json"), "empty cells aren't shipped as files")
        let stored = try XCTUnwrap(IndoorMapService.stored(cell))
        XCTAssertTrue(stored.features.isEmpty)
        XCTAssertTrue(stored.answersLandside, "complete: not upgraded from Overpass")
    }

    func testR2ComesBeforeThePagesCopy() {
        XCTAssertEqual(IndoorMapService.r2PlansBaseURL.absoluteString, "https://tiles.kovamaps.com/indoor/v1/")
        XCTAssertEqual(IndoorMapService.publishedPlansBaseURL.absoluteString, "https://kovamaps.com/indoor/",
                       "builds 3 and 4 read the Pages copy: keep it")
    }
}
