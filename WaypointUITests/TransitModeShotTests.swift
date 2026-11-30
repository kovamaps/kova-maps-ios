import CoreLocation
import XCTest

/// Opens Transit mode over Williamsburg and saves what it looks like.
/// Needs location authorised first: xcrun simctl privacy <device> grant location-always com.danielguzman.waypoint.mapbox
final class TransitModeShotTests: XCTestCase {
    func testTransitModeDrawsColouredLines() {
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: 40.7090, longitude: -73.9570))
        let app = XCUIApplication.underTest()
        app.launch()
        let modes = app.buttons["mapModesButton"]
        XCTAssertTrue(modes.waitForExistence(timeout: 20))
        modes.tap()
        let transit = app.buttons["mapMode-transit"]
        XCTAssertTrue(transit.waitForExistence(timeout: 5))
        transit.tap()
        Thread.sleep(forTimeInterval: 4)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "transit"
        shot.lifetime = .keepAlways
        add(shot)
        try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "/tmp/simtools/transit.png"))
    }
}
