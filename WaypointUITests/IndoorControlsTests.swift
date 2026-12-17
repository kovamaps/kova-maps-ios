import XCTest

/// Taps through a venue's indoor controls the way someone would in Apple Maps: open the
/// directory from "Browse", pick a place, then change floor from the floor button.
/// Opens at JFK Terminal 4, which ships bundled, so it doesn't wait on Overpass.
final class IndoorControlsTests: XCTestCase {
    func testAirportArrivalWhileCarOwnsMap() {
        let app = XCUIApplication.underTest()
        app.launchArguments += ["-WaypointDebugCarConnected", "YES", "-WaypointDebugAirportArrival", "YES"]
        app.launch()
        let actions = app.descendants(matching: .any)
        XCTAssertTrue(actions["I parked here"].firstMatch.waitForExistence(timeout: 30))
        // Relaunch with the car still connected and no fixture to supply the arrival.
        app.terminate()
        app.launchArguments = ["-UITests", "YES", "-WaypointDebugCarConnected", "YES"]
        app.launch()
        let dropOff = actions["Dropped off · Find a gate"].firstMatch
        XCTAssertTrue(dropOff.waitForExistence(timeout: 30))
        dropOff.tap()
        XCTAssertTrue(actions["indoorDirectoryRow"].firstMatch.waitForExistence(timeout: 30))
    }

    func testBrowseDirectoryAndFloorButton() {
        let app = XCUIApplication.underTest()
        app.launchArguments += ["-WaypointDebugCamera", "40.6442,-73.7826,600"]
        app.launch()

        let browse = app.buttons["indoorBrowseButton"]
        XCTAssertTrue(browse.waitForExistence(timeout: 60), "the venue's Browse button never appeared")
        save(app, "indoor-1-map")

        browse.tap()
        XCTAssertTrue(app.navigationBars.firstMatch.waitForExistence(timeout: 10), "the directory didn't open")
        Thread.sleep(forTimeInterval: 1)
        save(app, "indoor-2-directory")
        let firstPlace = app.buttons["indoorDirectoryRow"].firstMatch
        XCTAssertTrue(firstPlace.waitForExistence(timeout: 5), "the directory is empty")
        firstPlace.tap()
        XCTAssertTrue(browse.waitForExistence(timeout: 10) && !app.navigationBars.firstMatch.exists,
                      "picking a place should close the directory")
        Thread.sleep(forTimeInterval: 3)
        save(app, "indoor-3-picked")

        let floor = app.buttons["indoorFloorButton"]
        XCTAssertTrue(floor.waitForExistence(timeout: 10), "no floor button")
        let originalFloor = floor.label
        floor.tap()
        Thread.sleep(forTimeInterval: 1)
        save(app, "indoor-4-floor-menu")
        let otherFloor = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'indoorLevel-' AND label != %@", originalFloor)).element(boundBy: 0)
        XCTAssertTrue(otherFloor.waitForExistence(timeout: 5), "the floor menu has no floors")
        let expectedFloor = otherFloor.label
        otherFloor.tap()
        XCTAssertTrue(floor.waitForExistence(timeout: 5))
        XCTAssertEqual(floor.label, expectedFloor, "the selected floor must change")
        Thread.sleep(forTimeInterval: 2)
        save(app, "indoor-5-new-floor")
    }

    private func save(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
