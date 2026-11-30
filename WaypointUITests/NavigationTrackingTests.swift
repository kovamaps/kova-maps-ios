import CoreLocation
import XCTest

final class NavigationTrackingTests: XCTestCase {
    func testNavigationPanOverviewAndRecenter() {
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: 40.7039, longitude: -73.9435))
        let app = XCUIApplication.underTest()
        app.launchArguments += ["-WaypointDebugNavigation", "YES"]
        app.launch()
        let location = app.buttons["navigationLocationButton"]
        XCTAssertTrue(location.waitForExistence(timeout: 15))
        XCTAssertEqual(location.label, "Following route")
        capture(app, "navigation-following")
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: end)
        XCTAssertEqual(location.label, "Recenter on route")
        location.tap()
        XCTAssertEqual(location.label, "Following route")
        app.buttons["routeOverviewButton"].tap()
        XCTAssertEqual(location.label, "Recenter on route")
        Thread.sleep(forTimeInterval: 1)
        capture(app, "navigation-overview")
        location.tap()
        XCTAssertEqual(location.label, "Following route")
        for index in 1...15 {
            XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: 40.7039, longitude: -73.9435 + Double(index) * 0.0001))
            Thread.sleep(forTimeInterval: 1)
        }
        capture(app, "navigation-moving")
        for index in 1...8 {
            XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: 40.7039 + Double(index) * 0.0001, longitude: -73.9420))
            Thread.sleep(forTimeInterval: 1)
        }
        capture(app, "navigation-after-turn")
    }
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
