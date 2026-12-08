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
/// but never takes the next camera's with it.
@MainActor
final class AlertNotificationClearingTests: XCTestCase {
    func testClearingAnOlderCameraAlertLeavesTheNewerOne() {
        let service = NavigationNotificationService()
        let current = service.sequence(of: .camera)
        service.clearCameraAlert(ifLatestIs: current - 1)
        XCTAssertEqual(service.sequence(of: .camera), current, "an older camera's end changes nothing")
        service.clearCameraAlert(ifLatestIs: current)
        XCTAssertEqual(service.sequence(of: .camera), current + 1, "the latest camera's end clears it and voids a post still waiting")
    }

    func testClearingACameraLeavesRoadAlertsAndTurnsAlone() {
        let service = NavigationNotificationService()
        let road = service.sequence(of: .roadAlert), turn = service.sequence(of: .turn)
        service.clearCameraAlert(ifLatestIs: service.sequence(of: .camera))
        XCTAssertEqual(service.sequence(of: .roadAlert), road)
        XCTAssertEqual(service.sequence(of: .turn), turn)
    }
}
