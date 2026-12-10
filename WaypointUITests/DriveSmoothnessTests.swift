import CoreLocation
import XCTest

/// Replays a real driving path one fix per second and leaves the screen recording to the caller,
/// so the location dot's motion can be judged against the camera frame by frame.
/// Reads the path from the file named in `WAYPOINT_DRIVE_PATH` (one "lat,lon" per line).
/// Needs location authorised first: xcrun simctl privacy <device> grant location-always com.danielguzman.waypoint.mapbox
final class DriveSmoothnessTests: XCTestCase {
    private let pathFile = "/tmp/simtools/route.txt"
    private let speedMetresPerSecond = 13.0   // ~30mph
    /// Long enough to cover a turn or two; the full 3.6km replay takes minutes.
    private let maxFixes = 30

    override func setUp() {
        continueAfterFailure = false
        addUIInterruptionMonitor(withDescription: "Location permission") { alert in
            let allow = alert.buttons["Allow While Using App"]
            guard allow.exists else { return false }
            allow.tap()
            return true
        }
    }

    func testDriveToBarclaysCenter() throws {
        let text = try String(contentsOfFile: pathFile, encoding: .utf8)
        let path = text.split(separator: "\n").compactMap { line -> CLLocationCoordinate2D? in
            let parts = line.split(separator: ",").compactMap { Double($0) }
            return parts.count == 2 ? CLLocationCoordinate2D(latitude: parts[0], longitude: parts[1]) : nil
        }
        XCTAssertGreaterThan(path.count, 2)
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: path[0].latitude, longitude: path[0].longitude))

        let app = XCUIApplication.underTest()
        app.launch()
        let searchPill = app.buttons["homeSearchPill"]
        XCTAssertTrue(searchPill.waitForExistence(timeout: 20))
        searchPill.tap()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 20))
        searchField.tap()
        searchField.typeText("Barclays Center")
        let suggestion = app.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] %@", "Barclays Center")
        ).firstMatch
        XCTAssertTrue(suggestion.waitForExistence(timeout: 15), "no Barclays Center suggestion")
        suggestion.tap()
        let directions = app.buttons["getDirectionsButton"]
        XCTAssertTrue(directions.waitForExistence(timeout: 15))
        directions.tap()
        let go = app.buttons["goButton"].firstMatch
        XCTAssertTrue(go.waitForExistence(timeout: 30), "a driving route should come back")
        Thread.sleep(forTimeInterval: 2)
        go.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "currentNavigationInstruction").firstMatch.waitForExistence(timeout: 15))
        Thread.sleep(forTimeInterval: 3)
        try? "go".write(toFile: "/tmp/simtools/drive-started", atomically: true, encoding: .utf8)

        // One fix per second, walking the path at a steady speed.
        var sent = 0
        for (a, b) in zip(path, path.dropFirst()) where sent < maxFixes {
            let from = CLLocation(latitude: a.latitude, longitude: a.longitude)
            let to = CLLocation(latitude: b.latitude, longitude: b.longitude)
            let steps = max(1, Int(from.distance(from: to) / speedMetresPerSecond))
            for i in 1...steps where sent < maxFixes {
                sent += 1
                let t = Double(i) / Double(steps)
                XCUIDevice.shared.location = XCUILocation(location: CLLocation(
                    latitude: a.latitude + (b.latitude - a.latitude) * t,
                    longitude: a.longitude + (b.longitude - a.longitude) * t))
                Thread.sleep(forTimeInterval: 1)
            }
        }
        Thread.sleep(forTimeInterval: 3)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "arrived"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
