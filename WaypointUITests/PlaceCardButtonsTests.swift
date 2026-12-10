import XCTest

/// The place card's floating header buttons sit over the hero photo, which is itself a button
/// that opens the photo viewer; the viewer's close button sits over a paging photo view. Both
/// headers have to win their taps over what's underneath them.
final class PlaceCardButtonsTests: XCTestCase {

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.buttons["Allow While Using App"]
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

    /// Opens the card for a place Google has photos of, and waits for the hero photo.
    private func openPlaceWithPhotos() throws -> XCUIElement {
        let pill = app.buttons["homeSearchPill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 10))
        pill.tap()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        searchField.tap()
        searchField.typeText("Blue Bottle Coffee")
        let suggestion = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Blue Bottle'")).firstMatch
        XCTAssertTrue(suggestion.waitForExistence(timeout: 10), "Live suggestions should appear")
        suggestion.tap()

        let hero = app.buttons["placeHeroPhoto"]
        guard hero.waitForExistence(timeout: 25) else {
            // Photos further down mean the place has them and the hero went missing: that's a
            // regression, not a data gap.
            XCTAssertFalse(app.staticTexts["All Photos"].exists, "The place has photos but no hero photo button")
            throw XCTSkip("The place loaded without photos (network or quota), so there is no hero to cover the buttons")
        }
        XCTAssertTrue(app.buttons["closeDetailButton"].exists)
        // Let the card finish settling into its detent before tapping anything in it.
        Thread.sleep(forTimeInterval: 1)
        return hero
    }

    /// Tapping the X dead-centre closes the card — it used to open the photo viewer instead.
    func testCloseButtonOverHeroClosesCard() throws {
        _ = try openPlaceWithPhotos()
        attachScreenshot("card-open")
        app.buttons["closeDetailButton"].tap()

        XCTAssertFalse(app.buttons["closeLightboxButton"].waitForExistence(timeout: 2),
                       "The X over the hero photo must not open the photo viewer")
        XCTAssertTrue(app.buttons["homeSearchPill"].waitForExistence(timeout: 5),
                      "Closing should return to the home search pill")
    }

    /// The star over the hero toggles the favourite and doesn't open the photo viewer.
    func testFavoriteButtonOverHeroDoesNotOpenViewer() throws {
        _ = try openPlaceWithPhotos()
        let star = app.buttons["favoriteButton"]
        let before = star.label
        star.tap()
        // Put the favourite back even if an assertion below stops the test.
        addTeardownBlock { [app] in
            guard let app else { return }
            let star = app.buttons["favoriteButton"]
            if star.exists, star.label != before { star.tap() }
        }
        XCTAssertFalse(app.buttons["closeLightboxButton"].waitForExistence(timeout: 2),
                       "The star over the hero photo must not open the photo viewer")
        XCTAssertNotEqual(star.label, before, "The star should toggle the favourite")
    }

    /// Below the X's circle, inside its 44pt target: on the old 34pt-only target this spot was
    /// bare photo, and the tap opened the viewer. The photo is still within a fingertip's reach
    /// of this point, so the X has to win with the photo nearby, not merely absent.
    func testCloseButtonWinsJustBelowItsCircle() throws {
        _ = try openPlaceWithPhotos()
        app.buttons["closeDetailButton"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .withOffset(CGVector(dx: 0, dy: 19)).tap()
        XCTAssertFalse(app.buttons["closeLightboxButton"].waitForExistence(timeout: 2),
                       "A tap on the X's target must not reach the hero photo")
        XCTAssertTrue(app.buttons["homeSearchPill"].waitForExistence(timeout: 5),
                      "A tap just below the X's circle should close the card")
    }

    /// The same for the star, which keeps the card open.
    func testFavoriteButtonWinsJustBelowItsCircle() throws {
        _ = try openPlaceWithPhotos()
        let star = app.buttons["favoriteButton"]
        let before = star.label
        star.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: 0, dy: 19)).tap()
        addTeardownBlock { [app] in
            guard let app else { return }
            let star = app.buttons["favoriteButton"]
            if star.exists, star.label != before { star.tap() }
        }
        XCTAssertFalse(app.buttons["closeLightboxButton"].waitForExistence(timeout: 2),
                       "A tap on the star's target must not reach the hero photo")
        XCTAssertNotEqual(star.label, before, "A tap just below the star's circle should toggle it")
    }

    /// The outer ring of the X's 44pt target, outside its 34pt circle, closes the card.
    func testCloseButtonAnswersAcrossItsFullTarget() throws {
        _ = try openPlaceWithPhotos()
        // 19pt above the X's centre: past the 17pt circle, inside the 22pt half-target.
        app.buttons["closeDetailButton"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .withOffset(CGVector(dx: 0, dy: -19)).tap()
        XCTAssertFalse(app.buttons["closeLightboxButton"].waitForExistence(timeout: 2))
        XCTAssertTrue(app.buttons["homeSearchPill"].waitForExistence(timeout: 5),
                      "A tap on the edge of the X's target should close the card")
    }

    /// Scrolled up, the action row passes under the controls; the X still wins its taps.
    func testCloseButtonWinsOverScrolledContent() throws {
        _ = try openPlaceWithPhotos()
        let close = app.buttons["closeDetailButton"]
        // Pull the card to full height, then drag the action row up to the X's height, slowly
        // and held so it stops there rather than flinging past.
        app.buttons["placeHeroPhoto"].swipeUp()
        Thread.sleep(forTimeInterval: 1)
        let website = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Website'")).firstMatch
        XCTAssertTrue(website.waitForExistence(timeout: 5), "The action row should offer Website")
        let lift = website.frame.midY - close.frame.midY
        // Started off Website's centre so the press is a drag on the row, never a tap on it.
        let from = website.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: -60, dy: 0))
        from.press(forDuration: 0.1, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -lift)),
                   withVelocity: .slow, thenHoldForDuration: 0.5)
        Thread.sleep(forTimeInterval: 1)
        attachScreenshot("scrolled-under-controls")
        // `close.frame` is the 34pt circle's layout frame; 19pt around it is the target plus a bit.
        let ring = close.frame.insetBy(dx: -19, dy: -19)
        XCTAssertTrue(website.frame.intersects(ring), "The action row didn't end up under the X (\(website.frame) vs \(close.frame))")

        // Just below the X's circle: on the X's target, with Website within a fingertip.
        close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: 0, dy: 19)).tap()
        XCTAssertFalse(app.buttons["closeLightboxButton"].waitForExistence(timeout: 2),
                       "The X must not hand its tap to the action row scrolled under it")
        XCTAssertTrue(app.buttons["homeSearchPill"].waitForExistence(timeout: 5),
                      "The X should close the card with the action row under it")
    }

    /// The photo itself still opens the viewer, and the viewer's X closes it again.
    func testHeroOpensViewerAndCloseButtonDismissesIt() throws {
        let hero = try openPlaceWithPhotos()
        // Low on the photo, far from any control: a hole that swallowed the photo shows up here.
        hero.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.85)).tap()

        let close = app.buttons["closeLightboxButton"]
        XCTAssertTrue(close.waitForExistence(timeout: 5), "Tapping the photo should open the viewer")
        Thread.sleep(forTimeInterval: 1)
        attachScreenshot("viewer-open")
        close.tap()

        XCTAssertTrue(close.waitForNonExistence(timeout: 5), "The viewer's X should dismiss it")
        XCTAssertTrue(app.buttons["closeDetailButton"].waitForExistence(timeout: 5),
                      "Dismissing the viewer should land back on the place card")
        attachScreenshot("viewer-closed")
    }
}
