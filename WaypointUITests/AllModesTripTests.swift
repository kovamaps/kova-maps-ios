import CoreLocation
import XCTest

/// One short trip in every mode, previewed, started and moved along, with a screenshot at each
/// stage so the result can be held up against Apple Maps side by side.
/// Needs location authorised first: xcrun simctl privacy <device> grant location-always com.danielguzman.waypoint
final class AllModesTripTests: XCTestCase {
    /// Crown Heights, a short hop from Barclays Center by every mode.
    private let start = CLLocation(latitude: 40.6746, longitude: -73.9446)

    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.location = XCUILocation(location: start)
    }

    func testDrive() { trip(mode: "Drive") }
    func testTransit() { trip(mode: "Transit") }
    func testWalk() { trip(mode: "Walk") }
    func testBike() { trip(mode: "Bike") }

    private func trip(mode: String) {
        let app = XCUIApplication()
        app.launch()

        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 20), "search field never appeared")
        searchField.tap()
        searchField.typeText("Barclays Center")
        let suggestion = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Barclays'")).firstMatch
        XCTAssertTrue(suggestion.waitForExistence(timeout: 15), "no Barclays suggestion")
        suggestion.tap()
        Thread.sleep(forTimeInterval: 2)
        capture(app, "\(mode)-0-place")

        let directions = app.buttons["getDirectionsButton"]
        XCTAssertTrue(directions.waitForExistence(timeout: 15))
        directions.tap()

        let modeButton = app.buttons[mode].firstMatch
        XCTAssertTrue(modeButton.waitForExistence(timeout: 10), "no \(mode) mode button")
        modeButton.tap()

        let go = app.buttons["goButton"].firstMatch
        XCTAssertTrue(go.waitForExistence(timeout: 30), "a \(mode) route should come back")
        Thread.sleep(forTimeInterval: 2.5)
        capture(app, "\(mode)-1-preview")
        go.tap()

        // Transit opens the ride's itinerary first, the way Apple's does; the others go straight to turn-by-turn.
        let started = mode == "Transit"
            ? app.buttons["Done"].firstMatch.waitForExistence(timeout: 15)
            : app.staticTexts.matching(identifier: "navigationBanner").firstMatch.waitForExistence(timeout: 15)
        Thread.sleep(forTimeInterval: 3)
        capture(app, "\(mode)-2-started")
        XCTAssertTrue(started, "\(mode) navigation never started")

        // Walk the fix a few hundred metres toward Barclays so the camera, banner and progress move.
        for step in 1...5 {
            let t = Double(step) / 12
            let lat = start.coordinate.latitude + (40.6826 - start.coordinate.latitude) * t
            let lon = start.coordinate.longitude + (-73.9754 - start.coordinate.longitude) * t
            XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: lat, longitude: lon))
            Thread.sleep(forTimeInterval: 1.5)
        }
        Thread.sleep(forTimeInterval: 2)
        capture(app, "\(mode)-3-moving")

        let toggle = app.buttons["navigationBottomBarToggle"].firstMatch
        if toggle.exists {
            toggle.tap()
            Thread.sleep(forTimeInterval: 1.5)
            capture(app, "\(mode)-4-expanded")
        }
        XCTAssertEqual(app.state, .runningForeground)
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
