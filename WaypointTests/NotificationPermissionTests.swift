import CoreLocation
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
    func testClosingGateWithoutALocalCameraClearsOnlySharedTrapReports() {
        let service = NavigationNotificationService()
        let center = CameraAlertCenter(navigation: NavigationViewModel(), notifications: service)
        let region = CameraWarningRegion(mirrorsGlobal: true)
        // Inaccurate fixes change the gate synchronously without starting a live lookup.
        func move(to coordinate: CLLocationCoordinate2D) {
            region.update(with: CLLocation(coordinate: coordinate, altitude: 0, horizontalAccuracy: 1_500,
                                           verticalAccuracy: -1, timestamp: .now))
        }
        let wasAllowed = region.allowsEnforcementWarnings
        defer { if wasAllowed { move(to: CameraWarningRegionTests.newYork) } }
        move(to: CameraWarningRegionTests.newYork)
        let before = service.sequence(of: .speedTrapReport)
        // A banner waiting for CarPlay dismissal and a notification waiting for
        // permission must consult the current gate even if created while it was open.
        let banner = NavigationAlert.camera(.redLight)
        let shared = NavigationAlert.speedTrapReport
        let toll = NavigationAlert.camera(.tollGantry)
        let tollAllowed = toll.isAllowed
        XCTAssertTrue(banner.isAllowed)
        XCTAssertTrue(shared.isAllowed)
        move(to: CameraWarningRegionTests.paris)
        XCTAssertFalse(banner.isAllowed)
        XCTAssertFalse(shared.isAllowed)
        XCTAssertEqual(toll.isAllowed, tollAllowed)
        XCTAssertTrue(NavigationAlert.road.isAllowed)
        XCTAssertNil(center.current)
        XCTAssertEqual(service.sequence(of: .speedTrapReport), before + 1)
        XCTAssertEqual(service.sequence(of: .camera), 0)
        XCTAssertEqual(service.sequence(of: .roadAlert), 0)
        XCTAssertEqual(service.sequence(of: .turn), 0)
    }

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
