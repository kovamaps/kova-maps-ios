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

/// A camera warning's background notification comes off the Lock Screen when the warning ends,
/// but never takes a newer alert with it.
@MainActor
final class AlertNotificationClearingTests: XCTestCase {
    func testClearingAnOlderAlertLeavesTheNewerOne() {
        let service = NavigationNotificationService()
        let current = service.alertSequence
        service.clearAlert(ifLatestIs: current - 1)
        XCTAssertEqual(service.alertSequence, current, "an older alert's end changes nothing")
        service.clearAlert(ifLatestIs: current)
        XCTAssertEqual(service.alertSequence, current + 1, "the latest alert's end clears it and voids a post still waiting")
    }
}
