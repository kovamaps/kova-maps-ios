import XCTest

/// Navigation & Voice names the alerts section "Driver Alerts" and, outside the countries where
/// camera warnings are illegal (the simulator sits in California), offers the Speed Cameras switch.
final class DriverAlertsSettingsTests: XCTestCase {
    func testDriverAlertsHeaderAndSwitches() throws {
        continueAfterFailure = false
        let app = XCUIApplication.underTest()
        app.launch()
        defer { app.terminate() }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 8) { allow.tap() }

        let profile = app.buttons["profileButton"]
        XCTAssertTrue(profile.waitForExistence(timeout: 10))
        profile.tap()
        // The sheet opens at half height; its settings rows load as it's scrolled.
        XCTAssertTrue(app.navigationBars["Profile"].waitForExistence(timeout: 5))
        let row = app.buttons["settingsNavigationRow"]
        for _ in 0..<8 where !(row.exists && row.isHittable) { app.swipeUp() }
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Navigation & Voice is in the Profile sheet")
        row.tap()

        let header = app.staticTexts["Driver Alerts"]
        for _ in 0..<6 where !header.exists || !header.isHittable { app.swipeUp() }
        XCTAssertTrue(header.waitForExistence(timeout: 5), "The section is called Driver Alerts")
        XCTAssertFalse(app.staticTexts["Alerts"].exists, "The old header is gone")
        XCTAssertTrue(app.switches["speedCameraAlertsToggle"].exists, "Speed Cameras is offered where warnings are legal")
        let footer = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'Overpass servers'")).firstMatch
        for _ in 0..<4 where !footer.exists { app.swipeUp() }
        XCTAssertTrue(footer.exists, "The footer names where camera and toll lookups go")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'spoken when Voice Guidance is on'")).firstMatch.exists)

        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "driver-alerts-section"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
