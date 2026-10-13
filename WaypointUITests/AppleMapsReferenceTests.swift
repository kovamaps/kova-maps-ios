import CoreLocation
import XCTest

/// Captures Apple Maps' own indoor views as the reference Waypoint's indoor maps are compared
/// against. Not a pass/fail check: it saves screenshots and the visible labels to /tmp/simtools.
/// Run on its own: -only-testing:WaypointUITests/AppleMapsReferenceTests
final class AppleMapsReferenceTests: XCTestCase {
    private let venues: [(String, String)] = [
        ("gct", "maps://?ll=40.7527,-73.9772&z=19"),
        ("gct-close", "maps://?ll=40.7524,-73.9772&z=20.5"),
        ("jfk4", "maps://?ll=40.6440,-73.7826&z=18"),
        ("oculus", "maps://?ll=40.7114,-74.0112&z=19"),
    ]

    func testCaptureAppleIndoorViews() throws {
        let maps = XCUIApplication(bundleIdentifier: "com.apple.Maps")
        maps.launch()
        dismissPrompts(in: maps)
        for (name, link) in venues {
            XCUIDevice.shared.system.open(URL(string: link)!)
            Thread.sleep(forTimeInterval: 3)
            dismissPrompts(in: maps)
            Thread.sleep(forTimeInterval: 9)
            save(maps, name)
        }
    }

    func testCaptureAppleNavigationControls() throws {
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: 40.7039, longitude: -73.9435))
        let maps = XCUIApplication(bundleIdentifier: "com.apple.Maps")
        maps.launch()
        dismissPrompts(in: maps)
        XCUIDevice.shared.system.open(try XCTUnwrap(URL(string: "maps://?daddr=40.7104,-74.0095&dirflg=d")))
        let go = maps.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] 'Go'")).firstMatch
        guard go.waitForExistence(timeout: 15) else {
            let tree = XCTAttachment(string: maps.debugDescription)
            tree.name = "apple-navigation-controls"
            tree.lifetime = .keepAlways
            add(tree)
            let shot = XCTAttachment(screenshot: maps.screenshot())
            shot.name = "apple-navigation-unavailable"
            shot.lifetime = .keepAlways
            add(shot)
            throw XCTSkip("Apple Maps did not expose a Go button for this route")
        }
        go.tap()
        Thread.sleep(forTimeInterval: 3)
        let shot = XCTAttachment(screenshot: maps.screenshot())
        shot.name = "apple-navigation-reference"
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func dismissPrompts(in app: XCUIApplication) {
        for _ in 0..<6 {
            var tapped = false
            for label in ["Not Now", "Continue", "Allow While Using App", "Done", "OK", "Close", "Allow Once"] {
                let button = app.buttons[label]
                if button.exists && button.isHittable { button.tap(); tapped = true; Thread.sleep(forTimeInterval: 1) }
            }
            let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            for label in ["Allow While Using App", "Allow", "Open"] where springboard.buttons[label].exists {
                springboard.buttons[label].tap(); tapped = true
            }
            if !tapped { return }
        }
    }

    private func save(_ app: XCUIApplication, _ name: String) {
        try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "/tmp/simtools/apple-\(name).png"))
        try? app.debugDescription.write(toFile: "/tmp/simtools/apple-\(name).txt", atomically: true, encoding: .utf8)
    }
}
