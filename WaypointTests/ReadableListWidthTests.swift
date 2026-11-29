import XCTest
@testable import Waypoint

final class ReadableListWidthTests: XCTestCase {
    func testPhonesAndOpenDuoPortraitKeepSystemMargins() {
        XCTAssertNil(readableListMargin(for: CGSize(width: 375, height: 667)))   // iPhone SE
        XCTAssertNil(readableListMargin(for: CGSize(width: 440, height: 956)))   // Pro Max
        XCTAssertNil(readableListMargin(for: CGSize(width: 669, height: 951)))   // Duo open, portrait
    }

    func testOrdinaryIPhonesInLandscapeKeepSystemMargins() {
        XCTAssertNil(readableListMargin(for: CGSize(width: 956, height: 440)))   // Pro Max, whole window
        XCTAssertNil(readableListMargin(for: CGSize(width: 832, height: 419)))   // Pro Max, inside the notch insets
        XCTAssertNil(readableListMargin(for: CGSize(width: 667, height: 375)))   // iPhone SE
    }

    func testOpenDuoLandscapeCentresAReadableColumn() {
        let margin = readableListMargin(for: CGSize(width: 951, height: 649))
        XCTAssertEqual(margin, 156)
        XCTAssertEqual(951 - 2 * (margin ?? 0), readableListMaxWidth, accuracy: 1)
    }

    func testNoSizeYetKeepsSystemMargins() {
        XCTAssertNil(readableListMargin(for: .zero))
    }
}
