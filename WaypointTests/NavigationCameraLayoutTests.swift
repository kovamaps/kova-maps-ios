import XCTest
@testable import Waypoint

final class NavigationCameraLayoutTests: XCTestCase {
    func testPuckIsCenteredAndClearOfCardsAcrossScreenSizes() {
        for height in [667.0, 852, 956, 1024] {
            for card in [120.0, 300] {
                let padding = NavigationCameraLayout.padding(height: height, topCoverage: 200, bottomCoverage: card)
                let projectedY = (padding.top + height - padding.bottom) / 2
                XCTAssertGreaterThan(projectedY, 200)
                XCTAssertLessThan(projectedY, height - min(card, height * 0.4))
                XCTAssertEqual(padding.left, padding.right)
            }
        }
    }
    func testExpandedCardMovesDriverUpIntoRemainingMap() {
        let collapsed = NavigationCameraLayout.padding(height: 956, topCoverage: 200, bottomCoverage: 120)
        let expanded = NavigationCameraLayout.padding(height: 956, topCoverage: 200, bottomCoverage: 350)
        XCTAssertLessThan((expanded.top + 956 - expanded.bottom) / 2,
                          (collapsed.top + 956 - collapsed.bottom) / 2)
    }
}
