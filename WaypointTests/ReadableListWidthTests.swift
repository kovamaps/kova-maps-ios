import XCTest
@testable import Waypoint

final class ReadableListWidthTests: XCTestCase {
    func testPhonesAndOpenDuoPortraitKeepSystemMargins() {
        XCTAssertNil(readableListMargin(forWidth: 375))   // iPhone SE
        XCTAssertNil(readableListMargin(forWidth: 440))   // Pro Max
        XCTAssertNil(readableListMargin(forWidth: 669))   // Duo open, portrait
    }

    func testOpenDuoLandscapeCentresAReadableColumn() {
        let margin = readableListMargin(forWidth: 951)
        XCTAssertEqual(margin, 156)
        XCTAssertEqual(951 - 2 * (margin ?? 0), readableListMaxWidth, accuracy: 1)
    }
}
