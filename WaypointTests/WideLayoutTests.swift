import SwiftUI
import XCTest
@testable import Waypoint

/// The wide layout asks for iPhone Duo's status rail and the narrow one for the horizontal bar,
/// so the bar must never change the answer: when it did, the app froze in landscape (#187).
final class WideLayoutTests: XCTestCase {
    private func isWide(content: CGFloat, leading: CGFloat = 0, trailing: CGFloat = 0) -> Bool {
        WideLayout.isWide(windowWidth: WideLayout.windowWidth(
            contentWidth: content, safeAreaInsets: EdgeInsets(top: 0, leading: leading, bottom: 0, trailing: trailing)))
    }

    /// Closed Duo on its side, as measured on the iOS 27.3 simulator.
    func testStatusRailDoesNotChangeTheLayoutOfAClosedDuoInLandscape() {
        XCTAssertTrue(isWide(content: 678), "Horizontal bar")
        XCTAssertTrue(isWide(content: 594, leading: 84), "Rail on the leading side")
        XCTAssertTrue(isWide(content: 594, trailing: 84), "Rail on the trailing side")
    }

    func testStatusRailDoesNotChangeTheLayoutOfAClosedDuoUpright() {
        XCTAssertFalse(isWide(content: 466))
        XCTAssertFalse(isWide(content: 382, trailing: 84))
    }

    func testOtherWindows() {
        XCTAssertTrue(isWide(content: 669), "Open Duo upright")
        XCTAssertTrue(isWide(content: 951), "Open Duo on its side")
        XCTAssertTrue(isWide(content: 750, leading: 62, trailing: 62), "iPhone 17 in landscape")
        XCTAssertFalse(isWide(content: 440), "Largest iPhone upright")
    }
}
