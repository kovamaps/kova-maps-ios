import XCTest

/// The drive HUD end to end: getting in, every rail control, the tabs, and getting back out.
final class DriveModeUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 8) { allow.tap() }
    }

    override func tearDownWithError() throws {
        app.terminate()
    }

    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testDriveModeControls() throws {
        let driveButton = app.buttons["driveModeButton"]
        XCTAssertTrue(driveButton.waitForExistence(timeout: 10), "Drive mode button should be on the map")
        driveButton.tap()

        let perspective = app.buttons["drivePerspectiveButton"]
        XCTAssertTrue(perspective.waitForExistence(timeout: 5), "Side rail should appear in drive mode")
        XCTAssertTrue(app.buttons["driveLayersButton"].exists)
        XCTAssertTrue(app.buttons["driveLocationButton"].exists)
        XCTAssertTrue(app.buttons["driveSearchButton"].exists)
        // Give the map a moment to settle on the car and the cameras to load.
        sleep(6)
        attachScreenshot("drive-01-top-down")

        XCTAssertEqual(perspective.label, "Switch to 3D view")
        perspective.tap()
        sleep(2)
        XCTAssertEqual(perspective.label, "Switch to top-down view", "The 2D/3D button should flip once tilted")
        attachScreenshot("drive-02-cockpit")

        app.buttons["driveLocationButton"].tap()
        sleep(3)
        attachScreenshot("drive-03-heading-follow")

        app.buttons["driveLayersButton"].tap()
        let satellite = app.buttons["driveLayer-satellite"]
        XCTAssertTrue(satellite.waitForExistence(timeout: 5), "Layer sheet should offer 3D satellite")
        satellite.tap()
        sleep(4)
        attachScreenshot("drive-04-satellite")

        app.buttons["driveTab-cameras"].tap()
        XCTAssertTrue(app.buttons["reportSpeedTrapButton"].waitForExistence(timeout: 5), "Cameras panel should open")
        attachScreenshot("drive-05-cameras-panel")

        app.buttons["driveTab-settings"].tap()
        XCTAssertTrue(app.switches["driveCameraType-redLight"].waitForExistence(timeout: 5), "Alerts panel should open")
        attachScreenshot("drive-06-alerts-panel")

        app.buttons["driveTab-drive"].tap()
        app.buttons["driveSearchButton"].tap()
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 5), "Search sheet should open")
        app.buttons["driveSearchCancel"].tap()

        app.buttons["driveEndButton"].tap()
        XCTAssertTrue(driveButton.waitForExistence(timeout: 5), "Ending the drive should return to the main map")
    }
}
