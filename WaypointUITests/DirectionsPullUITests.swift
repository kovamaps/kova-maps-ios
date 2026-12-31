import CoreLocation
import XCTest

/// Pulls on the full-height Directions card: one that moves the card never fires the button it
/// began on, and a list that isn't at its top scrolls back instead of taking the card down. Each
/// runs on the closed iPhone Duo's own card and on an ordinary iPhone's system sheet.
final class DirectionsPullUITests: XCTestCase {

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

    // MARK: Pulls that begin on a button

    func testPullFromGoNeverStartsNavigationOnDuo() { pullFromGo(phone: false) }
    func testPullFromGoNeverStartsNavigationOnPhone() { pullFromGo(phone: true) }

    /// One route fits the card, so there is no scroll to take the touch from the button.
    private func pullFromGo(phone: Bool) {
        for press in [0.05, 0.15] {
            openExpanded(routes: 1, phone: phone)
            pull(go, by: phone ? 300 : 120, press: press)
            assertStillPlanning()
            XCTAssertTrue(waitForCard(expanded: false), "The pull should bring the card down")
            app.terminate()
        }
    }

    func testPullFromModeNeverSwitchesModeOnDuo() { pullFromMode(phone: false) }
    func testPullFromModeNeverSwitchesModeOnPhone() { pullFromMode(phone: true) }

    private func pullFromMode(phone: Bool) {
        openExpanded(routes: 0, phone: phone)
        XCTAssertTrue(app.buttons["Drive"].waitForSelected())
        if !phone {
            // Too short to bring the card down, with the finger resting at both ends.
            pull(app.buttons["Walk"], by: 30, press: 0.15)
            XCTAssertTrue(waitForCard(expanded: true))
            XCTAssertTrue(app.buttons["Drive"].isSelected, "A short pull from Walk must leave the mode alone")
        }
        pull(app.buttons["Walk"], by: phone ? 300 : 120)
        XCTAssertTrue(waitForCard(expanded: false), "The pull should bring the card down")
        XCTAssertTrue(app.buttons["Drive"].isSelected, "A pull from Walk must leave the mode alone")
        XCTAssertFalse(app.buttons["Walk"].isSelected)
    }

    // MARK: Scrolled lists

    func testScrolledListScrollsBackOnDuo() { scrolledListScrollsBack(phone: false, scroll: 83) }
    func testScrolledListScrollsBackOnPhone() { scrolledListScrollsBack(phone: true, scroll: 83) }
    func testBarelyScrolledListScrollsBackOnDuo() { scrolledListScrollsBack(phone: false, scroll: 6) }

    private func scrolledListScrollsBack(phone: Bool, scroll: CGFloat) {
        openExpanded(routes: 8, phone: phone)
        let top = go.frame.minY
        scrollList(by: scroll)
        let scrolled = go.frame.minY
        XCTAssertLessThan(scrolled, top - 2, "The list should have scrolled")
        if scroll < 10 { XCTAssertGreaterThan(scrolled, top - 15, "The list should have scrolled only a little") }
        pull(go, by: 65)
        assertStillPlanning()
        XCTAssertTrue(waitForCard(expanded: true), "A scrolled list goes back up before the card comes down")
        XCTAssertGreaterThan(go.frame.minY, scrolled + 2, "The list should have scrolled back")
        if scroll < 10 {
            // At its top again: the next pull is the card's.
            pull(go, by: phone ? 300 : 120)
            assertStillPlanning()
            XCTAssertTrue(waitForCard(expanded: false), "The next pull should bring the card down")
        }
    }

    func testShortPullFromGoOnScrolledListOnDuo() { shortPullOnScrolledList(phone: false) }
    func testShortPullFromGoOnScrolledListOnPhone() { shortPullOnScrolledList(phone: true) }

    private func shortPullOnScrolledList(phone: Bool) {
        openExpanded(routes: 8, phone: phone)
        // The finger rests on Go long enough to press it, then pulls the list, down and up.
        for distance in [50.0, 50, -50] {
            if distance > 0 {
                let top = go.frame.minY
                scrollList(by: 60)
                XCTAssertLessThan(go.frame.minY, top - 10, "The list should have scrolled")
                XCTAssertTrue(go.isHittable)
            }
            pull(go, by: distance, press: 0.15, speed: 500, rest: 0)
            assertStillPlanning()
            XCTAssertTrue(waitForCard(expanded: true))
        }
        // And the guard lets the next tap through.
        go.tap()
        XCTAssertTrue(guidance.waitForExistence(timeout: 10), "A tap after a pull starts navigation")
    }

    private func openFixture(search: Bool = false) {
        app = XCUIApplication.underTest()
        app.launchArguments += search ? ["-WaypointDebugSearchSheet", "YES"] : ["-WaypointDebugTransitTrip", "j-preview"]
        app.launchArguments += ["-waypoint.voiceMuted", "YES", "-waypoint.turnNotifications", "NO"]
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: 40.70026, longitude: -73.94113))
        LocationPrompt.watch(in: self)
        app.launch()
        LocationPrompt.answer()
    }

    private func captureCard(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "card-" + name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testJLineTap() {
        openFixture()
        XCTAssertTrue(close.waitForExistence(timeout: 20))
        let title = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'To New York Stock Exchange' AND label CONTAINS 'Leave now'")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        settle()
        let middle = close.frame.midY
        captureCard("initial")
        pull(title, by: max(180, app.frame.height * 0.3))
        XCTAssertGreaterThan(close.frame.midY, middle + 50)
        captureCard("smallest")
        title.tap()
        settle()
        captureCard("tapped")
        XCTAssertEqual(close.frame.midY, middle, accuracy: 5)
        pull(title, by: -260)
        XCTAssertTrue(waitForCard(expanded: true))
    }

    func testPlaceTap() {
        openFixture()
        XCTAssertTrue(close.waitForExistence(timeout: 20))
        close.tap()
        checkCard("place", anchor: app.buttons["closeDetailButton"])
    }

    func testSearchTap() {
        openFixture(search: true)
        checkCard("search", anchor: app.buttons["cancelSearchButton"])
    }

    private func checkCard(_ name: String, anchor: XCUIElement) {
        XCTAssertTrue(anchor.waitForExistence(timeout: 10))
        let handle = app.descendants(matching: .any).matching(identifier: "Sheet Grabber").firstMatch
        XCTAssertTrue(handle.waitForExistence(timeout: 5))
        func settledY() -> CGFloat { settledTop(of: handle) }
        func drag(_ distance: CGFloat) {
            let start = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)),
                        withVelocity: 250, thenHoldForDuration: 0.2)
        }
        let middle = settledY()
        drag(max(160, app.frame.height * 0.3))
        XCTAssertGreaterThan(settledY(), middle + 50)
        captureCard(name + "-smallest")
        handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .withOffset(CGVector(dx: 0, dy: 32)).tap()
        let tapped = settledY()
        captureCard(name + "-tapped")
        XCTAssertEqual(tapped, middle, accuracy: 5)
        drag(-240)
        XCTAssertLessThan(settledY(), middle - 50)
        captureCard(name + "-full")
    }

    func testCollapsedTap() {
        openExpanded(routes: 3, phone: false)
        let title = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'To '")).firstMatch
        pull(go, by: min(300, app.frame.height * 0.35))
        XCTAssertTrue(waitForCard(expanded: false))
        let middle = close.frame.midY
        pull(title, by: 160)
        XCTAssertGreaterThan(close.frame.midY, middle + 50)

        func capture(_ state: String) {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "directions-\(state)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        capture("smallest")
        title.tap()
        settle()
        capture("tapped")
        XCTAssertEqual(close.frame.midY, middle, accuracy: 5)
        pull(title, by: -300)
        XCTAssertTrue(waitForCard(expanded: true))
    }

    // MARK: Rotation (#187)

    /// Closed iPhone Duo: turning to landscape with a card up froze the app, as the status rail
    /// and the wide layout kept switching each other off.
    func testSearchCardSurvivesLandscape() throws { try survivesLandscape(search: true) }
    func testDirectionsCardSurvivesLandscape() throws { try survivesLandscape(search: false) }

    private func survivesLandscape(search: Bool) throws {
        defer { XCUIDevice.shared.orientation = .portrait }
        openFixture(search: search)
        let card = search ? app.textFields["searchField"] : app.buttons["Close directions"]
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        captureCard(name + "-portrait")

        XCUIDevice.shared.orientation = .landscapeLeft
        // The iOS 27.1 Duo simulator ignores the request, so there is nothing to test there.
        let turned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.frame.width > self.app.frame.height
        }, object: nil)
        try XCTSkipUnless(XCTWaiter().wait(for: [turned], timeout: 10) == .completed, "The simulator did not rotate")
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        XCTAssertTrue(card.isHittable, "The card still answers in landscape")
        captureCard(name + "-landscape")

        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        XCTAssertTrue(card.isHittable, "And back upright")
    }

    /// On its side the card is docked beside the map, and there SwiftUI left the sheet small when
    /// the tap asked for the middle height (#194).
    func testDirectionsTapInLandscape() throws { try tapInLandscape(search: false) }
    func testSearchTapInLandscape() throws { try tapInLandscape(search: true) }

    private func tapInLandscape(search: Bool) throws {
        defer { XCUIDevice.shared.orientation = .portrait }
        openFixture(search: search)
        let handle = app.descendants(matching: .any).matching(identifier: "Sheet Grabber").firstMatch
        XCTAssertTrue(handle.waitForExistence(timeout: 20))
        XCUIDevice.shared.orientation = .landscapeLeft
        let turned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.frame.width > self.app.frame.height
        }, object: nil)
        try XCTSkipUnless(XCTWaiter().wait(for: [turned], timeout: 10) == .completed, "The simulator did not rotate")

        let middle = settledTop(of: handle)
        let start = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: app.frame.height * 0.6)),
                    withVelocity: 250, thenHoldForDuration: 0.2)
        XCTAssertGreaterThan(settledTop(of: handle), middle + 50, "The pull should make the card small")
        captureCard(name + "-smallest")
        // Level with the grabber and well to its left: the card's header, and never a button.
        handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .withOffset(CGVector(dx: -120, dy: search ? 8 : 24)).tap()
        XCTAssertEqual(settledTop(of: handle), middle, accuracy: 5, "The tap should bring it back up")
        captureCard(name + "-tapped")
    }

    private func settledTop(of handle: XCUIElement) -> CGFloat {
        var last = CGFloat.nan
        let stable = NSPredicate { _, _ in
            let y = handle.frame.midY
            defer { last = y }
            return y == last
        }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: stable, object: nil)], timeout: 6), .completed)
        return last
    }

    // MARK: What must keep working

    // Exercise the simulator's native layout without the debug window transform.
    func testRouteSwipeAfterCollapse() {
        openExpanded(routes: 3, phone: false)
        pull(go, by: min(300, app.frame.height * 0.35))
        XCTAssertTrue(waitForCard(expanded: false))
        let chips = app.buttons.matching(identifier: "routeAlternateChip")
        XCTAssertTrue(chips.element(boundBy: 0).waitForSelected())
        let arrival = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Arrive '")).firstMatch
        let hittable = NSPredicate { _, _ in arrival.exists && arrival.isHittable }
        let ready = XCTNSPredicateExpectation(predicate: hittable, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [ready], timeout: 5), .completed)

        func capture(_ name: String) {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }
        capture("173-before")
        arrival.swipeLeft()
        XCTAssertTrue(chips.element(boundBy: 1).waitForSelected())
        capture("173-after")
        arrival.swipeRight()
        XCTAssertTrue(chips.element(boundBy: 0).waitForSelected())
    }

    func testTapsStillWorkOnDuo() { tapsStillWork(phone: false) }
    func testTapsStillWorkOnPhone() { tapsStillWork(phone: true) }

    private func tapsStillWork(phone: Bool) {
        openExpanded(routes: 0, phone: phone)
        app.buttons["Walk"].tap()
        XCTAssertTrue(app.buttons["Walk"].waitForSelected(), "A tap switches the mode")
        app.terminate()
        openExpanded(routes: 1, phone: phone)
        go.tap()
        XCTAssertTrue(guidance.waitForExistence(timeout: 10), "A tap on Go starts navigation")
    }

    func testPullFromTopOfListCollapsesOnDuo() { pullFromTopCollapses(phone: false) }
    func testPullFromTopOfListCollapsesOnPhone() { pullFromTopCollapses(phone: true) }

    private func pullFromTopCollapses(phone: Bool) {
        openExpanded(routes: 8, phone: phone)
        pull(go, by: phone ? 300 : 120)
        assertStillPlanning()
        XCTAssertTrue(waitForCard(expanded: false))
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

    private func settle() {
        // Wait for the sheet to stop moving, including the spring after the finger lifts.
        var previous = CGRect.null
        let stable = NSPredicate { [close] _, _ in
            guard close.exists, close.isHittable else { return false }
            let current = close.frame
            defer { previous = current }
            return !current.isEmpty && current == previous
        }
        let ready = XCTNSPredicateExpectation(predicate: stable, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [ready], timeout: 6), .completed)
    }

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
