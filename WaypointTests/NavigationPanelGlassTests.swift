import XCTest
@testable import Waypoint

final class NavigationPanelGlassTests: XCTestCase {
    /// The map shows through as it is, or nearly, unless the phone's text colour would fail on it.
    func testTheWashIsHeavyOnlyWhereThePhoneAndTheMapDisagree() {
        XCTAssertEqual(NavigationPanel.wash(isDark: false, mapIsDark: false), 0)
        XCTAssertLessThan(NavigationPanel.wash(isDark: true, mapIsDark: true), NavigationPanel.wash(isDark: true, mapIsDark: false))
        for isDark in [false, true] {
            for mapIsDark in [false, true] {
                XCTAssertLessThan(NavigationPanel.wash(isDark: isDark, mapIsDark: mapIsDark), 0.6)
            }
        }
    }
}
