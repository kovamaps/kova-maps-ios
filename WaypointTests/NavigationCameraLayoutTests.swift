import CoreLocation
import XCTest
@testable import Waypoint

final class NavigationCameraLayoutTests: XCTestCase {
    func testCameraCommandsBypassSleepingGlideUntilFirstFix() {
        for hasFix in [false, true] {
            XCTAssertEqual(MapboxGlideLifecycle.canFollow(hasFix: hasFix, tracking: true, userControlled: false,
                                                         reduceMotion: false, transit: false), hasFix)
        }
    }

    #if DEBUG
    @MainActor func testCameraCanFollowBeforeFirstFixWithoutInventingProgress() throws {
        let nav = NavigationViewModel()
        let route = DebugNavigationFixture.route
        nav.start(route: route, destinationName: "Bike", destinationCoordinate: route.coordinates.last!, mode: .cycling)
        let start = try XCTUnwrap(nav.cameraLocation(device: nil))
        XCTAssertEqual(start.coordinate.latitude, route.coordinates[0].latitude)
        XCTAssertEqual(start.coordinate.longitude, route.coordinates[0].longitude)
        XCTAssertNil(nav.currentLocation)
        XCTAssertFalse(nav.hasFreshFix(at: Date()))
        let fix = CLLocation(latitude: 40, longitude: -73)
        XCTAssertTrue(nav.cameraLocation(device: fix) === fix)
        nav.end()
        XCTAssertNil(nav.cameraLocation(device: nil))
    }
    #endif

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

    /// The smallest phone with an open live camera picture on a drive: the car stays above it.
    func testAnOpenCameraPictureLeavesTheCarInView() {
        let height = 667.0, covered = 372.0
        let padding = NavigationCameraLayout.padding(height: height, topCoverage: 160, bottomCoverage: covered,
                                                     bottomLimit: NavigationCameraLayout.pictureBottomLimit)
        let driverY = (Double(padding.top) + height - Double(padding.bottom)) / 2
        XCTAssertLessThan(driverY, height - covered - 20)
    }
}
