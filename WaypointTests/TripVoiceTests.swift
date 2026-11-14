import XCTest
@testable import Waypoint

final class TripVoiceTests: XCTestCase {
    func testTheTwoSwitchesReadAsOneOfThreeChoices() {
        XCTAssertEqual(NavigationBottomBar.Voice.current(isMuted: false, alertsOnly: false), .on)
        XCTAssertEqual(NavigationBottomBar.Voice.current(isMuted: false, alertsOnly: true), .alertsOnly)
        // Muted wins: nothing is spoken, whatever the alerts switch says.
        XCTAssertEqual(NavigationBottomBar.Voice.current(isMuted: true, alertsOnly: true), .off)
        XCTAssertEqual(NavigationBottomBar.Voice.current(isMuted: true, alertsOnly: false), .off)
        XCTAssertEqual(NavigationBottomBar.Voice.allCases.map(\.title), ["Sound Off", "Alerts Only", "Sound On"])
    }
}
