import CoreLocation
import XCTest

/// Pulls on the full-height Directions card: one that moves the card never fires the button it
/// began on, and a list that isn't at its top scrolls back instead of taking the card down. Each
/// runs on the closed iPhone Duo's own card and on an ordinary iPhone's system sheet.
final class ReviewProbeUITests: XCTestCase {

    private var app: XCUIApplication!
    /// Screen points per point of the app: below 1 when the app is laid out as a larger phone.
    private var scale: CGFloat = 1

    private var go: XCUIElement { app.buttons["goButton"] }
    private var close: XCUIElement { app.buttons["closeDirectionsButton"] }

    private var guidance: XCUIElement { app.descendants(matching: .any)["currentNavigationInstruction"].firstMatch }

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: 40.588927, longitude: -73.965361))
    }

    override func tearDownWithError() throws {
        app?.terminate()
    }


    private var grabber: XCUIElement { app.descendants(matching: .any)["Sheet Grabber"].firstMatch }
    private func shot(_ n: String) { let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = n; a.lifetime = .keepAlways; add(a) }
    private func selectedRow(_ id: String) -> Int {
        let q = app.buttons.matching(identifier: id).allElementsBoundByIndex
        return q.firstIndex { $0.isSelected } ?? -1
    }

    // Stale top flag: scroll, collapse by the grabber, raise, pull from Go.
    func testStaleTopAfterGrabberCollapse() {
        openExpanded(routes: 8, phone: false)
        scrollList(by: 83)
        pull(grabber, by: 300)
        print("PROBE grabber collapsed:", waitForCard(expanded: false)); shot("collapsed")
        settle()
        pull(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'To '")).firstMatch, by: -300)
        XCTAssertTrue(waitForCard(expanded: true)); settle(); shot("reraised")
        print("PROBE go y after re-raise", go.frame)
        pull(go, by: 120)
        assertStillPlanning()
        XCTAssertTrue(waitForCard(expanded: false), "pull after re-raise should collapse")
    }

    // Same but mode changed while scrolled.
    func testStaleTopAfterModeSwitch() {
        openExpanded(routes: 8, phone: false)
        scrollList(by: 60)
        app.buttons["Walk"].tap()
        XCTAssertTrue(app.buttons["Walk"].waitForSelected()); sleep(3); shot("walk")
        pull(app.buttons["Walk"], by: 120)
        XCTAssertTrue(waitForCard(expanded: false), "pull after a mode switch should collapse")
    }

    func testSidewaysExpandedDuo() { sidewaysExpanded(phone: false) }
    func testSidewaysExpandedPhone() { sidewaysExpanded(phone: true) }
    private func sidewaysExpanded(phone: Bool) {
        openExpanded(routes: 3, phone: phone)
        let before = selectedRow("routeAlternateRow")
        let s = go.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5))
        s.press(forDuration: 0.05, thenDragTo: s.withOffset(CGVector(dx: -120 * scale, dy: 5)), withVelocity: 400, thenHoldForDuration: 0)
        settle()
        let after = selectedRow("routeAlternateRow")
        print("PROBE sideways expanded", phone, before, after); shot("sideways")
        assertStillPlanning()
        XCTAssertTrue(waitForCard(expanded: true))
        XCTAssertNotEqual(before, after)
        app.buttons.matching(identifier: "routeAlternateRow").element(boundBy: 0).tap()
        settle(); print("PROBE row tap", selectedRow("routeAlternateRow")); XCTAssertEqual(selectedRow("routeAlternateRow"), 0)
    }

    private func swipeLeft(_ e: XCUIElement, dx: CGFloat, speed: XCUIGestureVelocity) {
        let s = e.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5))
        s.press(forDuration: 0.05, thenDragTo: s.withOffset(CGVector(dx: -120, dy: dx)), withVelocity: speed, thenHoldForDuration: 0); settle()
    }
    /// At rest from the start, never expanded.
    func testRestSwipeFresh() { restSwipes(expandFirst: false) }
    func testRestSwipeAfterExpand() { restSwipes(expandFirst: true) }
    func testRestSwipeAfterGrabber() { restSwipes(expandFirst: true, byGrabber: true) }
    private func restSwipes(expandFirst: Bool, byGrabber: Bool = false) {
        if byGrabber { openExpanded(routes: 3, phone: false); pull(grabber, by: 300); XCTAssertTrue(waitForCard(expanded: false)) }
        else if expandFirst { openExpanded(routes: 3, phone: false); pull(go, by: 120); XCTAssertTrue(waitForCard(expanded: false)) }
        else {
            launchWith(["-WaypointDebugCameraDrive", "preview", "-WaypointDebugCameraRoutes", "3"])
            XCTAssertTrue(close.waitForExistence(timeout: 30))
        }
        settle(); settle()
        let arrive = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Arrive '")).firstMatch
        for (n, e, dy, v) in [("go", go, 0.0, 400.0), ("arrive", arrive, 0, 400)] {
            swipeLeft(e, dx: dy, speed: XCUIGestureVelocity(rawValue: v))
            print("PROBE restswipe expandFirst=\(expandFirst) grabber=\(byGrabber) \(n) ->", selectedRow("routeAlternateChip"), "planning", go.exists)
            let c = app.buttons.matching(identifier: "routeAlternateChip").element(boundBy: 0); if c.exists { c.tap(); settle() }
        }
    }

    func testSidewaysAndTapsRestDuo() { rest(phone: false) }
    func testSidewaysAndTapsRestPhone() { rest(phone: true) }
    private func rest(phone: Bool) {
        openExpanded(routes: 3, phone: phone)
        pull(go, by: phone ? 300 : 120); XCTAssertTrue(waitForCard(expanded: false)); settle()
        let before = selectedRow("routeAlternateChip")
        let s = go.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5))
        s.press(forDuration: 0.05, thenDragTo: s.withOffset(CGVector(dx: -120 * scale, dy: 5)), withVelocity: 400, thenHoldForDuration: 0)
        settle()
        let after = selectedRow("routeAlternateChip")
        print("PROBE sideways rest", phone, before, after); shot("rest")
        assertStillPlanning(); XCTAssertNotEqual(before, after)
        app.buttons["Walk"].tap(); XCTAssertTrue(app.buttons["Walk"].waitForSelected())
    }

    func testTwoFingersDuo() { twoFingers(phone: false) }
    func testTwoFingersPhone() { twoFingers(phone: true) }
    private func twoFingers(phone: Bool) {
        openExpanded(routes: 1, phone: phone)
        go.twoFingerTap(); settle()
        print("PROBE two finger tap still planning", go.exists)
        assertStillPlanning()
        app.pinch(withScale: 0.6, velocity: -1); settle(); shot("pinch")
        assertStillPlanning()
        print("PROBE after pinch expanded", waitForCard(expanded: true))
        go.tap()
        XCTAssertTrue(guidance.waitForExistence(timeout: 10), "tap after two fingers")
    }

    // Flick from Go, an immediate tap after a short pull, a wandering tap, a held tap.
    func testFlickWanderHoldDuo() { flick(phone: false) }
    func testFlickWanderHoldPhone() { flick(phone: true) }
    private func flick(phone: Bool) {
        openExpanded(routes: 1, phone: phone)
        let c = go.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        c.press(forDuration: 0.02, thenDragTo: c.withOffset(CGVector(dx: 0, dy: 90 * scale)), withVelocity: 1500, thenHoldForDuration: 0)
        settle(); assertStillPlanning(); print("PROBE flick collapsed", phone, waitForCard(expanded: false))
        app.terminate()
        openExpanded(routes: 1, phone: phone)
        let d = go.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        d.press(forDuration: 0.1, thenDragTo: d.withOffset(CGVector(dx: 3, dy: 5 * scale)), withVelocity: 200, thenHoldForDuration: 0)
        XCTAssertTrue(guidance.waitForExistence(timeout: 10), "A tap that wanders 5 pt should count")
        app.terminate()
        openExpanded(routes: 1, phone: phone)
        go.press(forDuration: 0.8)
        XCTAssertTrue(guidance.waitForExistence(timeout: 10), "A long press then lift should count")
    }

    // Close, stop editor and Add Stop still take taps; the editor's pull doesn't fire them.
    func testOtherButtonsDuo() { others(phone: false) }
    func testOtherButtonsPhone() { others(phone: true) }
    private func others(phone: Bool) {
        openExpanded(routes: 3, phone: phone)
        app.buttons["directionsTripRow"].tap(); settle(); shot("editor")
        XCTAssertTrue(app.buttons["addStopButton"].waitForExistence(timeout: 5))
        app.buttons["directionsTripRow"].tap(); settle()
        XCTAssertFalse(app.buttons["addStopButton"].exists)
        shot("editorClosed")
        close.tap(); settle()
        XCTAssertFalse(close.exists)
        shot("closed")
    }

    func testCameraScope() {
        openExpanded(routes: 3, phone: false)
        pull(go, by: 120); sleep(3); shot("cam-preview-drive")
        app.buttons["Walk"].tap(); sleep(3); shot("cam-preview-walk")
        app.buttons["Drive"].tap(); sleep(3); shot("cam-back-to-drive")
        close.tap(); sleep(4); shot("cam-closed")
    }

    private func launchWith(_ args: [String]) {
        app = XCUIApplication.underTest()
        app.launchArguments += args + ["-waypoint.voiceMuted", "YES", "-waypoint.turnNotifications", "NO"]
        LocationPrompt.watch(in: self); app.launch(); LocationPrompt.answer()
    }
    func testCameraExplore() {
        launchWith([]); sleep(8); shot("cam-explore")
        let m = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        m.doubleTap(); sleep(3); shot("cam-explore-zoom1")
        m.doubleTap(); sleep(3); shot("cam-explore-zoom2")
    }
    func testCameraActive() {
        launchWith(["-WaypointDebugCameraDrive", "150"]); sleep(6)
        for i in 0..<5 { shot("cam-active-\(i)"); sleep(3) }
    }

    // MARK: Helpers

    /// The debug driving preview, voice off, with its card pulled up to full height.
    private func openExpanded(routes: Int, phone: Bool) {
        app = XCUIApplication.underTest()
        app.launchArguments += ["-WaypointDebugCameraDrive", "preview", "-WaypointDebugCameraRoutes", "\(routes)",
                                "-waypoint.voiceMuted", "YES", "-waypoint.turnNotifications", "NO"]
        if phone { app.launchArguments += ["-WaypointDebugDeviceSize", "402x874"] }
        LocationPrompt.watch(in: self)
        app.launch()
        LocationPrompt.answer()
        // Just after an install, the first launch can be iOS bringing back the last run without
        // these arguments: launched again, it has them.
        if !close.waitForExistence(timeout: 12) { app.launch() }
        XCTAssertTrue(close.waitForExistence(timeout: 20), "The preview should open")
        let screen = XCUIApplication(bundleIdentifier: "com.apple.springboard").frame
        scale = phone ? min(screen.width / 402, screen.height / 874, 1) : 1
        settle()
        pull(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'To '")).firstMatch, by: -300)
        XCTAssertTrue(waitForCard(expanded: true), "The card should reach full height")
        settle()
    }

    private func settle() { Thread.sleep(forTimeInterval: 0.8) }

    /// A slow pull that rests before it lifts, so no flick is added to its length.
    /// `press` is how long the finger rests first: from about 0.15 s the button has the press.
    private func pull(_ element: XCUIElement, by distance: CGFloat, press: TimeInterval = 0.05,
                      speed: XCUIGestureVelocity = 200, rest: TimeInterval = 0.2) {
        XCTAssertTrue(element.waitForExistence(timeout: 5))
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: press, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance * scale)),
                    withVelocity: speed, thenHoldForDuration: rest)
        settle()
    }

    /// Scrolls by about `distance`, allowing for the few points a pan takes to begin.
    private func scrollList(by distance: CGFloat) { pull(go, by: -(distance + 10)) }

    private func waitForCard(expanded: Bool) -> Bool {
        let limit = app.frame.minY + app.frame.height * 0.3
        let inPlace = NSPredicate { [close] _, _ in close.exists && (close.frame.minY < limit) == expanded }
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: inPlace, object: nil)], timeout: 4) == .completed
    }

    private func assertStillPlanning(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(close.exists && go.exists, "A pull from Go must not start navigation", file: file, line: line)
    }
}
