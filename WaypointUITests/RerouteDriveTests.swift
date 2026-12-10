import CoreLocation
import XCTest

/// Starts a real drive, then moves the phone well off the route and checks navigation carries on with a new one.
/// Needs location authorised first: xcrun simctl privacy <device> grant location-always com.danielguzman.waypoint.mapbox
final class RerouteDriveTests: XCTestCase {
    private let start = CLLocation(latitude: 40.6746, longitude: -73.9446)

    override func setUp() {
        continueAfterFailure = false
        addUIInterruptionMonitor(withDescription: "Location permission") { alert in
            let allow = alert.buttons["Allow While Using App"]
            guard allow.exists else { return false }
            allow.tap()
            return true
        }
        XCUIDevice.shared.location = XCUILocation(location: start)
    }

    func testDrivingOffTheRouteBringsBackANewRoute() {
        let app = XCUIApplication.underTest()
        app.launch()

        let searchPill = app.buttons["homeSearchPill"]
        XCTAssertTrue(searchPill.waitForExistence(timeout: 20))
        searchPill.tap()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 20), "search field never appeared")
        searchField.tap()
        searchField.typeText("Barclays Center")
        let suggestion = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Barclays'")).firstMatch
        XCTAssertTrue(suggestion.waitForExistence(timeout: 15), "no Barclays suggestion")
        suggestion.tap()

        let directions = app.buttons["getDirectionsButton"]
        XCTAssertTrue(directions.waitForExistence(timeout: 15))
        directions.tap()
        let go = app.buttons["goButton"].firstMatch
        XCTAssertTrue(go.waitForExistence(timeout: 30), "a driving route should come back")
        Thread.sleep(forTimeInterval: 2)
        capture(app, "1-route-preview")
        go.tap()

        let banner = app.descendants(matching: .any).matching(identifier: "currentNavigationInstruction").firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 15), "navigation never started")
        Thread.sleep(forTimeInterval: 4)
        capture(app, "2-navigating")
        let instructionBefore = banner.label

        // Nudged each time so CoreLocation sees fresh fixes; two past the 45m line trigger a reroute.
        for step in 0..<6 {
            let north = start.coordinate.latitude + 0.016 + Double(step) * 0.0002
            XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: north, longitude: -73.9446))
            Thread.sleep(forTimeInterval: 2)
        }

        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, banner.label == instructionBefore {
            Thread.sleep(forTimeInterval: 1)
        }
        Thread.sleep(forTimeInterval: 3)
        capture(app, "3-after-reroute")

        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertTrue(banner.exists, "navigation should still be running after going off route")
        XCTAssertNotEqual(banner.label, instructionBefore, "a new route should replace the old instruction")
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
