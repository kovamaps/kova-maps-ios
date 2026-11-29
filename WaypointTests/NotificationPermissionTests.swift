import XCTest
@testable import Waypoint

/// A backgrounded turn notification waits on iOS's permission lookup, which a fresh simulator
/// never answered: the wait has to end on time whether or not iOS replies.
final class NotificationPermissionTests: XCTestCase {
    func testPermissionLookupReturnsWithinItsTimeout() async {
        let start = ContinuousClock.now
        _ = await NavigationNotificationService.authorizationStatus(within: .milliseconds(200))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
    }

    func testTimeoutIsTheSettingsPagesThreeSeconds() {
        XCTAssertEqual(NavigationNotificationService.permissionTimeout, .seconds(3))
    }
}
