import CoreLocation
import XCTest

final class WaypointUITests: XCTestCase {

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication.underTest()
        app.launch()
        grantLocationPermissionIfAsked()
    }

    /// The location prompt belongs to SpringBoard, not the app, so it isn't dismissed by tapping
    /// inside the app. Anything that needs an origin (directions, recenter) stalls without this.
    private func grantLocationPermissionIfAsked() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 8) {
            allow.tap()
        }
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

    // The app opens on Google-style glass chrome: search pill, category chips, map buttons and
    // the tab bar — no search sheet until something asks for one.
    func test01_homeCardOnLaunch() throws {
        XCTAssertTrue(app.buttons["homeSearchPill"].waitForExistence(timeout: 10), "Search pill should exist")
        XCTAssertTrue(app.buttons["homeMicButton"].exists, "Mic should be in the pill")
        XCTAssertTrue(app.buttons["profileButton"].exists, "Profile should be in the pill")
        XCTAssertTrue(app.buttons["homeChip-Restaurants"].exists, "Category chips should show on the home screen")
        XCTAssertTrue(app.buttons["homeDirectionsButton"].exists, "Directions button should be on the map")
        XCTAssertTrue(app.buttons["You"].exists, "Tab bar should offer the You tab")
        XCTAssertFalse(app.textFields["searchField"].exists, "Search sheet stays closed until the pill is tapped")
        attachScreenshot("01a-home-chrome")
    }

    /// The real search field lives in the sheet, which the home pill opens.
    private func openSearch() {
        let pill = app.buttons["homeSearchPill"]
        if pill.waitForExistence(timeout: 10) { pill.tap() }
    }

    // Focusing the field should expand the sheet and reveal the browse sections.
    func test02_focusRevealsSections() throws {
        openSearch()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        searchField.tap()

        // Each pill's accessible label combines its emoji + title ("🍔, Fast Food"), not just
        // the plain title, so match by substring rather than exact string.
        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Fast Food'")).firstMatch.waitForExistence(timeout: 5),
            "Category pills should appear on focus"
        )
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Coffee'")).firstMatch.exists)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Gas Stations'")).firstMatch.exists)
        attachScreenshot("02-focused-sections")
    }

    // Tapping a category pill should fill the query (with its real search term, not just the
    // pill's label — "Coffee" searches "Coffee Shop") and produce live suggestions.
    func test03_categoryPillFillsQuery() throws {
        openSearch()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        searchField.tap()

        let pill = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Coffee'")).firstMatch
        XCTAssertTrue(pill.waitForExistence(timeout: 5))
        pill.tap()

        XCTAssertEqual(searchField.value as? String, "Coffee Shop", "Category tap should fill the search field with its query term")
        attachScreenshot("03-category-query")
    }

    // Typing should produce live autocomplete suggestions; selecting one should open
    // the Google-Places-backed detail card in the same sheet.
    func test04_searchSelectAndPlaceDetail() throws {
        openSearch()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        searchField.tap()
        searchField.typeText("Blue Bottle Coffee")

        // First row of live suggestions (buttons inside the list).
        let firstSuggestion = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Blue Bottle'")).firstMatch
        XCTAssertTrue(firstSuggestion.waitForExistence(timeout: 10), "Live suggestions should appear for a typed query")
        attachScreenshot("04a-suggestions")
        firstSuggestion.tap()

        // Detail card: close button appears immediately; Google-sourced content within network timeout.
        XCTAssertTrue(app.buttons["closeDetailButton"].waitForExistence(timeout: 10), "Detail card should replace search UI")
        XCTAssertTrue(app.buttons["getDirectionsButton"].waitForExistence(timeout: 5))

        // Apple-style single-scroll card: Google-sourced sections render inline (no tabs).
        let aboutOrReviews = app.staticTexts["About"]
        let ratings = app.staticTexts["Ratings & Reviews"]
        let details = app.staticTexts["Details"]
        // Any one of the Google-backed sections proves the card populated.
        XCTAssertTrue(
            aboutOrReviews.waitForExistence(timeout: 25)
                || ratings.waitForExistence(timeout: 5)
                || details.waitForExistence(timeout: 5),
            "Google-sourced place sections should render on the card"
        )
        attachScreenshot("04b-place-detail-card")

        // The card scrolls vertically through its sections.
        app.swipeUp()
        attachScreenshot("04c-place-detail-scrolled")

        // Closing should return to the plain collapsed search bar.
        app.buttons["closeDetailButton"].tap()
        XCTAssertTrue(app.buttons["homeSearchPill"].waitForExistence(timeout: 5), "Search pill should return after closing the card")
        attachScreenshot("04f-closed")
    }

    // A long enough trip returns alternates: the card should page through them one at a time,
    // and list them all once the sheet is pulled to full height.
    func test09_routeAlternates() throws {
        openSearch()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        searchField.tap()
        searchField.typeText("JFK Airport")

        let suggestion = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'JFK' OR label CONTAINS[c] 'Kennedy'")).firstMatch
        XCTAssertTrue(suggestion.waitForExistence(timeout: 10), "A JFK suggestion should appear")
        suggestion.tap()

        let getDirections = app.buttons["getDirectionsButton"]
        XCTAssertTrue(getDirections.waitForExistence(timeout: 15))
        getDirections.tap()

        XCTAssertTrue(app.staticTexts["Fastest"].waitForExistence(timeout: 25), "A driving route should be calculated")
        Thread.sleep(forTimeInterval: 1.5)
        attachScreenshot("09a-alternates-paged")

        // Only the current page's GO is reachable while paging.
        let goButtons = app.buttons.matching(identifier: "goButton")
        let hittableGoCount = { goButtons.allElementsBoundByIndex.filter { $0.isHittable }.count }
        XCTAssertEqual(hittableGoCount(), 1, "Paged card shows one route at a time")

        app.staticTexts["Fastest"].firstMatch.swipeLeft()
        Thread.sleep(forTimeInterval: 1.5)
        attachScreenshot("09b-alternates-swiped")

        // Expand the sheet: the route section becomes a full list of alternates.
        let grabber = app.buttons["Sheet Grabber"].firstMatch
        XCTAssertTrue(grabber.exists)
        grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.4, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.04)))
        Thread.sleep(forTimeInterval: 2.0)
        attachScreenshot("09c-alternates-expanded-list")
        XCTAssertGreaterThanOrEqual(hittableGoCount(), 2, "Expanded card should list every alternate at once")
    }

    // Profile button should present the real sign-in sheet now that accounts are wired up.
    func test05_profileSheet() throws {
        let profileButton = app.buttons["profileButton"]
        XCTAssertTrue(profileButton.waitForExistence(timeout: 10))
        profileButton.tap()

        XCTAssertTrue(app.staticTexts["Sign in to sync"].waitForExistence(timeout: 5))
        // Real diagnostics (CrashReportingService), not a placeholder — every fresh launch should
        // at least show the Diagnostics section with a last-session status row.
        attachScreenshot("05-profile-sheet")
        let diagnostics = app.buttons["diagnosticsRow"]
        for _ in 0..<4 where !diagnostics.isHittable { app.swipeUp() }
        diagnostics.tap()
        XCTAssertTrue(app.staticTexts["Last Session"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Licensing credits for Google, OpenStreetMap (ODbL), Apple Weather and Open-Meteo, in About.
        let about = app.buttons["settingsAboutRow"]
        for _ in 0..<4 where !about.isHittable { app.swipeUp() }
        about.tap()
        let credit = app.links.matching(NSPredicate(format: "label CONTAINS[c] 'OpenStreetMap contributors'")).firstMatch
        for _ in 0..<4 where !credit.exists { app.swipeUp() }
        XCTAssertTrue(credit.waitForExistence(timeout: 5), "About should credit OpenStreetMap")
        XCTAssertTrue(app.links.matching(NSPredicate(format: "label CONTAINS[c] 'Google Maps'")).firstMatch.exists)
        attachScreenshot("05b-data-sources")
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["homeSearchPill"].waitForExistence(timeout: 5))
    }

    // Focusing search should load the nearby-restaurants shelf; tapping one opens its detail.
    func test08_discoverTrending() throws {
        openSearch()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        searchField.tap()

        // Rows populate from an MKLocalSearch round-trip.
        let firstTrending = app.buttons["trending-1"]
        XCTAssertTrue(firstTrending.waitForExistence(timeout: 25), "A nearby restaurant row should load")
        attachScreenshot("08a-discover")
        firstTrending.tap()

        XCTAssertTrue(app.buttons["closeDetailButton"].waitForExistence(timeout: 10), "Tapping a nearby restaurant row opens its place detail")
        attachScreenshot("08b-trending-detail")
        app.buttons["closeDetailButton"].tap()
    }

    // The Guides shelf sits below the discover shelves, is built from live Google data, and each
    // card has to open a list of real places.
    func test16_guidesShelf() throws {
        openSearch()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        searchField.tap()

        XCTAssertTrue(app.buttons["trending-1"].waitForExistence(timeout: 25), "Discover shelves should load first")

        // Guides render below Trending, so scroll until a card is actually hittable.
        let guidesHeader = app.staticTexts["Guides"]
        var attempts = 0
        while !guidesHeader.exists && attempts < 8 {
            app.swipeUp()
            attempts += 1
        }
        XCTAssertTrue(guidesHeader.waitForExistence(timeout: 10), "Guides section should appear")
        attachScreenshot("16a-guides-shelf")

        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'top-rated nearby'")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10), "A guide card should be built from live data")
        card.tap()

        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 10), "Tapping a guide opens its place list")
        attachScreenshot("16b-guide-detail")
        app.buttons["Done"].tap()
    }

    func test17_cityGuidesShelf() throws {
        openSearch()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        searchField.tap()
        XCTAssertTrue(app.buttons["trending-1"].waitForExistence(timeout: 25))

        let header = app.staticTexts["City Guides"]
        // The header can exist in the hierarchy while still sitting below the fold — the shelf's
        // cards render below it, so scrolling has to continue until the header is actually
        // hittable, not just present.
        var attempts = 0
        while !(header.exists && header.isHittable) && attempts < 20 {
            app.swipeUp()
            Thread.sleep(forTimeInterval: 1)
            attempts += 1
        }
        XCTAssertTrue(header.exists, "City Guides section should appear")
        // One more swipe brings the cards themselves (below the header) fully into view.
        app.swipeUp()
        Thread.sleep(forTimeInterval: 1)
        attachScreenshot("17a-city-guides-shelf")

        let matches = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'United States'"))
        XCTAssertTrue(matches.firstMatch.waitForExistence(timeout: 10), "A city card should be built from live data")
        // The shelf's first card can sit partially off-screen after the vertical swipes above —
        // pick whichever one is actually hittable rather than assuming document order is on-screen.
        let card = (0..<matches.count).map { matches.element(boundBy: $0) }.first { $0.isHittable } ?? matches.firstMatch
        card.tap()

        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 10), "Tapping a city opens its attraction list")
        attachScreenshot("17b-city-detail")
        app.buttons["Done"].tap()
    }

    // The category pills must stay pinned while the list scrolls under them.
    func test18_categoryPillsStayPinned() throws {
        openSearch()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        searchField.tap()

        let pill = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Gas Stations'")).firstMatch
        XCTAssertTrue(pill.waitForExistence(timeout: 10), "Category pills should be visible")
        let before = pill.frame.origin.y
        attachScreenshot("18a-pills-before-scroll")

        for _ in 0..<4 {
            app.swipeUp()
            Thread.sleep(forTimeInterval: 1)
        }
        attachScreenshot("18b-pills-after-scroll")

        XCTAssertTrue(pill.exists, "Pills must remain on screen after scrolling")
        // Pinned means the row does not travel with the content.
        XCTAssertEqual(pill.frame.origin.y, before, accuracy: 2,
                       "Category pills should stay pinned, not scroll away")
    }

    // Map style menu should offer Standard/Satellite/Hybrid and apply a selection.
    func test06_mapStyleMenu() throws {
        let styleButton = app.buttons["Map modes"]
        for mode in ["Satellite", "Driving", "Transit", "Explore"] {
            XCTAssertTrue(styleButton.waitForExistence(timeout: 10), "Map modes button should exist")
            styleButton.tap()
            let option = app.buttons[mode]
            XCTAssertTrue(option.waitForExistence(timeout: 5), "Map modes should list \(mode)")
            option.tap()
            XCTAssertTrue(styleButton.waitForExistence(timeout: 5))
            XCTAssertEqual(app.state, .runningForeground)
            attachScreenshot("06-\(mode.lowercased())-style")
        }
    }

    // Get Directions should stay in-app: mode picker + route summary, never leaving to Apple Maps.
    func test07_inAppDirections() throws {
        openSearch()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        searchField.tap()
        searchField.typeText("Blue Bottle Coffee")

        let firstSuggestion = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Blue Bottle'")).firstMatch
        XCTAssertTrue(firstSuggestion.waitForExistence(timeout: 10))
        firstSuggestion.tap()

        let getDirections = app.buttons["getDirectionsButton"]
        XCTAssertTrue(getDirections.waitForExistence(timeout: 10))
        getDirections.tap()

        XCTAssertTrue(app.buttons["closeDirectionsButton"].waitForExistence(timeout: 5), "Directions card should appear")
        XCTAssertTrue(app.buttons["Drive"].waitForExistence(timeout: 5), "Mode picker should appear")
        // App must still be foregrounded — confirms we never handed off to Apple Maps.
        XCTAssertEqual(app.state, .runningForeground)

        // At least one route option row should appear after calculation.
        XCTAssertTrue(
            app.staticTexts["Fastest"].waitForExistence(timeout: 20)
                || app.staticTexts["Route"].waitForExistence(timeout: 5),
            "A route option should appear after driving calculation"
        )
        attachScreenshot("07a-directions-drive")

        // At rest the card pages through one route at a time, so only that route's GO is reachable.
        let goButtons = app.buttons.matching(identifier: "goButton")
        let hittableGoCount = { goButtons.allElementsBoundByIndex.filter { $0.isHittable }.count }
        XCTAssertEqual(hittableGoCount(), 1, "At rest the card should show one route at a time")
        attachScreenshot("07e-route-pager")

        // Swiping sideways across the route card moves to the alternate.
        app.staticTexts["Fastest"].firstMatch.swipeLeft()
        Thread.sleep(forTimeInterval: 1.5)
        attachScreenshot("07f-route-swiped")

        // Dragging the sheet to full height lists every alternate at once.
        let grabber = app.buttons["Sheet Grabber"].firstMatch
        XCTAssertTrue(grabber.exists, "Sheet should be draggable")
        grabber.coordinate(withNormalizedOffset: .zero)
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)))
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertGreaterThanOrEqual(hittableGoCount(), 1, "Expanded directions card should list routes")
        XCTAssertTrue(app.buttons["closeDirectionsButton"].isHittable, "Close button stays reachable when expanded")
        attachScreenshot("07g-route-list-expanded")

        // All four modes should be present (Drive/Walk/Transit/Bike).
        let driveButton = app.buttons["Drive"]
        let walkButton = app.buttons["Walk"]
        XCTAssertTrue(app.buttons["Transit"].exists, "Transit mode should exist")
        XCTAssertTrue(app.buttons["Bike"].exists, "Bike mode should exist")
        XCTAssertTrue(driveButton.isSelected, "Drive should start selected")

        walkButton.tap()
        XCTAssertTrue(walkButton.isSelected, "Walk should become selected after tapping it")
        XCTAssertFalse(driveButton.isSelected, "Drive should no longer be selected")
        Thread.sleep(forTimeInterval: 2.0)
        attachScreenshot("07b-directions-walk")

        // Bike is real Google bicycle routing; whether it returns routes or an honest "Routes API
        // isn't enabled" notice, the app must stay foregrounded and not crash.
        app.buttons["Bike"].tap()
        Thread.sleep(forTimeInterval: 3.0)
        XCTAssertEqual(app.state, .runningForeground, "Bike mode should be handled gracefully in-app")
        attachScreenshot("07d-bike")

        app.buttons["closeDirectionsButton"].tap()
        XCTAssertTrue(app.buttons["closeDetailButton"].waitForExistence(timeout: 5), "Closing directions should return to the place card")
        attachScreenshot("07c-back-to-place-detail")
    }

    // GO should start real in-app navigation: the banner appears (its first instruction is
    // spoken via AVSpeechSynthesizer on start), the mute toggle doesn't crash the audio session,
    // and End Route cleanly returns to search.
    func test10_navigationVoiceAndControls() throws {
        openSearch()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        searchField.tap()
        searchField.typeText("Blue Bottle Coffee")

        let firstSuggestion = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Blue Bottle'")).firstMatch
        XCTAssertTrue(firstSuggestion.waitForExistence(timeout: 10))
        firstSuggestion.tap()

        let getDirections = app.buttons["getDirectionsButton"]
        XCTAssertTrue(getDirections.waitForExistence(timeout: 10))
        getDirections.tap()

        let goButton = app.buttons["goButton"].firstMatch
        XCTAssertTrue(goButton.waitForExistence(timeout: 25), "A route with a GO button should be calculated")
        goButton.tap()

        // The identifier lands on the banner's text/image children rather than a single
        // container element, so match any element type instead of one specific query type.
        let navigationBanner = app.descendants(matching: .any).matching(identifier: "currentNavigationInstruction").firstMatch
        XCTAssertTrue(navigationBanner.waitForExistence(timeout: 10), "Navigation banner should appear once GO is tapped")
        attachScreenshot("10a-navigation-started")

        // This exercises the real AVSpeechSynthesizer/AVAudioSession path that spoke the first
        // instruction when navigation started — toggling mute must not crash it either way.
        let muteButton = app.buttons["muteButton"]
        XCTAssertTrue(muteButton.waitForExistence(timeout: 5))
        muteButton.tap()
        XCTAssertEqual(app.state, .runningForeground, "Muting mid-navigation should not crash the app")
        muteButton.tap()
        XCTAssertEqual(app.state, .runningForeground, "Unmuting mid-navigation should not crash the app")
        attachScreenshot("10b-mute-toggled")
    }

    // Add Stop should insert a real waypoint the route is recalculated through, not just a
    // placeholder row.
    func test11_multiStopRouting() throws {
        openSearch()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        searchField.tap()
        searchField.typeText("Blue Bottle Coffee")

        let firstSuggestion = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Blue Bottle'")).firstMatch
        XCTAssertTrue(firstSuggestion.waitForExistence(timeout: 10))
        firstSuggestion.tap()

        let getDirections = app.buttons["getDirectionsButton"]
        XCTAssertTrue(getDirections.waitForExistence(timeout: 10))
        getDirections.tap()

        XCTAssertTrue(app.staticTexts["Fastest"].waitForExistence(timeout: 25), "A driving route should be calculated")

        let addStop = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Add Stop'")).firstMatch
        XCTAssertTrue(addStop.waitForExistence(timeout: 5))
        addStop.tap()

        let stopSearchField = app.searchFields.firstMatch
        XCTAssertTrue(stopSearchField.waitForExistence(timeout: 5), "Add Stop sheet should present a search field")
        stopSearchField.tap()
        stopSearchField.typeText("Starbucks")

        let stopSuggestion = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Starbucks'")).firstMatch
        XCTAssertTrue(stopSuggestion.waitForExistence(timeout: 10), "Add Stop sheet should show live suggestions")
        stopSuggestion.tap()

        // Sheet dismisses and the added stop shows up as its own row in the directions card,
        // proving it became a real waypoint rather than just closing the sheet.
        XCTAssertFalse(stopSearchField.waitForExistence(timeout: 3), "Add Stop sheet should dismiss after picking a result")
        let stopRow = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'Starbucks'")).firstMatch
        XCTAssertTrue(stopRow.waitForExistence(timeout: 10), "The stop should appear as a row in the directions card")
        attachScreenshot("11a-stop-added")

        app.buttons["closeDirectionsButton"].tap()
    }

    // During active navigation, search-along-route should surface real Google results for a
    // category and let you add one as a stop without crashing the active trip.
    func test12_searchAlongRoute() throws {
        openSearch()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        searchField.tap()
        searchField.typeText("Blue Bottle Coffee")

        let firstSuggestion = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Blue Bottle'")).firstMatch
        XCTAssertTrue(firstSuggestion.waitForExistence(timeout: 10))
        firstSuggestion.tap()

        let getDirections = app.buttons["getDirectionsButton"]
        XCTAssertTrue(getDirections.waitForExistence(timeout: 10))
        getDirections.tap()

        let goButton = app.buttons["goButton"].firstMatch
        XCTAssertTrue(goButton.waitForExistence(timeout: 25))
        goButton.tap()

        let navigationBanner = app.descendants(matching: .any).matching(identifier: "currentNavigationInstruction").firstMatch
        XCTAssertTrue(navigationBanner.waitForExistence(timeout: 10), "Navigation should be active")

        // Searching along the route lives in the pulled-up trip card.
        app.buttons["navigationBottomBarToggle"].firstMatch.tap()
        let searchAlongRoute = app.buttons["searchAlongRouteButton"]
        XCTAssertTrue(searchAlongRoute.waitForExistence(timeout: 5))
        searchAlongRoute.tap()

        let gasCategory = app.buttons["alongRouteCategory-gas"]
        XCTAssertTrue(gasCategory.waitForExistence(timeout: 5), "Category chips should appear")
        gasCategory.tap()

        let addButton = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'addAlongRouteStop-'")).firstMatch
        XCTAssertTrue(addButton.waitForExistence(timeout: 15), "A gas station result should load from Google along the route")
        attachScreenshot("12a-along-route-results")
        addButton.tap()

        // Adding a stop dismisses the sheet and recomputes the active route in place — the app
        // must stay in-app and foregrounded through that recalculation.
        XCTAssertTrue(navigationBanner.waitForExistence(timeout: 10), "Navigation should still be active after adding a stop")
        XCTAssertEqual(app.state, .runningForeground)
    }

    // Share ETA should be a real ShareLink (not a dead placeholder button), and Report an
    // Incident should present real incident-type options and survive picking one.
    func test13_shareETAAndReportIncident() throws {
        openSearch()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        searchField.tap()
        searchField.typeText("Blue Bottle Coffee")

        let firstSuggestion = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Blue Bottle'")).firstMatch
        XCTAssertTrue(firstSuggestion.waitForExistence(timeout: 10))
        firstSuggestion.tap()

        let getDirections = app.buttons["getDirectionsButton"]
        XCTAssertTrue(getDirections.waitForExistence(timeout: 10))
        getDirections.tap()

        let goButton = app.buttons["goButton"].firstMatch
        XCTAssertTrue(goButton.waitForExistence(timeout: 25))
        goButton.tap()

        let navigationBanner = app.descendants(matching: .any).matching(identifier: "currentNavigationInstruction").firstMatch
        XCTAssertTrue(navigationBanner.waitForExistence(timeout: 10), "Navigation should be active")

        // Every button inside NavigationBottomBar reports the container's
        // accessibilityIdentifier rather than its own (same as Add Stop/Share ETA/Report an
        // Incident below) — match by label instead, the pattern already proven reliable here.
        let expandToggle = app.buttons["Expand"]
        XCTAssertTrue(expandToggle.waitForExistence(timeout: 10))
        expandToggle.tap()
        // The toggle demonstrably works — five separate runs all showed the correct expanded
        // state (label flips to "Collapse", End Route present) in failure diagnostics captured
        // just past waitForExistence's window, meaning the state is right but this Xcode 27
        // beta's accessibility-tree polling doesn't pick it up in time. Sleeping past the
        // known 0.35s expand animation and checking directly sidesteps that polling gap
        // instead of chasing a longer and longer timeout.
        Thread.sleep(forTimeInterval: 1.0)
        let endRoute = app.buttons["endRouteButton"]
        XCTAssertTrue(endRoute.exists, "Bottom bar should expand via its toggle button")
        attachScreenshot("13a-bottom-bar-expanded")

        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Share ETA'")).firstMatch.exists,
                      "Share ETA should be a real, tappable row")

        let reportIncident = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Report an Incident'")).firstMatch
        XCTAssertTrue(reportIncident.exists)
        reportIncident.tap()

        let accidentOption = app.buttons["Accident"]
        XCTAssertTrue(accidentOption.waitForExistence(timeout: 10), "Incident type picker should list real options")
        attachScreenshot("13b-incident-picker")
        accidentOption.tap()

        // Reporting an incident triggers a live route recalculation — the app must survive it.
        XCTAssertTrue(navigationBanner.waitForExistence(timeout: 10), "Navigation should still be active after reporting an incident")
        XCTAssertEqual(app.state, .runningForeground)
    }

    // The home card's "Around Me" grid should run a real Google Places Nearby Search around the
    // user's current location, not just fill the search query like the pills elsewhere do.
    func test14_aroundMeGrid() throws {
        openSearch()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Around Me"].waitForExistence(timeout: 5), "Home card should show the Around Me section")

        let foodChip = app.buttons["aroundMeCategory-food"]
        XCTAssertTrue(foodChip.waitForExistence(timeout: 5))
        foodChip.tap()

        let firstResult = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'aroundMeResult-'")).firstMatch
        XCTAssertTrue(firstResult.waitForExistence(timeout: 15), "A real nearby restaurant should load from Google")
        attachScreenshot("14a-around-me-results")

        // Tapping the same chip again should collapse the strip back down.
        foodChip.tap()
        XCTAssertFalse(firstResult.exists, "Tapping the same category again should collapse the results")

        foodChip.tap()
        XCTAssertTrue(firstResult.waitForExistence(timeout: 15))
        firstResult.tap()

        XCTAssertTrue(app.buttons["closeDetailButton"].waitForExistence(timeout: 10), "Tapping a result should open the real place detail card")
        attachScreenshot("14b-around-me-place-detail")
    }

    // The star on a place card is the only way to create a favorite. Closing the card goes back
    // to the home map's search pill (not the search field, as it used to), and the favorite has
    // to still be there when the same place is opened again from it.
    // The home map no longer has a way into the full Favorites list (the "Your Places" tile was
    // on the old search sheet's home card), so the rename editor is not reachable from here.
    func test15_favoriteKeptAfterClosingTheCard() throws {
        func openBlueBottle() {
            let searchField = app.textFields["searchField"]
            XCTAssertTrue(searchField.waitForExistence(timeout: 10))
            let clearSearch = app.buttons["Clear search"]
            if clearSearch.exists { clearSearch.tap() }
            searchField.tap()
            searchField.typeText("Blue Bottle Coffee")
            let firstSuggestion = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Blue Bottle'")).firstMatch
            XCTAssertTrue(firstSuggestion.waitForExistence(timeout: 10))
            firstSuggestion.tap()
        }

        openSearch()
        openBlueBottle()
        let favoriteButton = app.buttons["favoriteButton"]
        XCTAssertTrue(favoriteButton.waitForExistence(timeout: 10), "Place detail card should show a favorite star")
        if favoriteButton.label == "Remove from Favorites" { favoriteButton.tap() }
        favoriteButton.tap()
        XCTAssertEqual(favoriteButton.label, "Remove from Favorites")
        attachScreenshot("13a-favorited")

        app.buttons["closeDetailButton"].tap()
        XCTAssertTrue(app.buttons["homeSearchPill"].waitForExistence(timeout: 5), "Closing the card should return to the home search pill")

        openSearch()
        openBlueBottle()
        XCTAssertTrue(favoriteButton.waitForExistence(timeout: 10))
        XCTAssertEqual(favoriteButton.label, "Remove from Favorites", "The favorite should still be set when the place is opened again")
        attachScreenshot("13b-favorite-kept")
        // Left as found, so later runs start from no favorite.
        favoriteButton.tap()
    }

    // Ride is Apple Maps' Ride tab: picking it lists Uber and Lyft for a US destination, both
    // reachable at the card's resting height, and offers no Go button — Kova Maps doesn't
    // navigate a ride. Neither app is installed on a simulator, so both rows say Get.
    func test19_rideTabListsProvidersWithoutGo() throws {
        openRideTab()

        let uber = rideRow("uber")
        let lyft = rideRow("lyft")
        XCTAssertTrue(uber.waitForExistence(timeout: 10), "Uber row should appear")
        // Lyft can follow a moment later: it waits for the drop-off's country.
        XCTAssertTrue(lyft.waitForExistence(timeout: 10), "Lyft row should appear for a US destination")
        XCTAssertTrue(uber.isHittable && lyft.isHittable, "Both rows fit at the resting height")
        XCTAssertEqual(uber.label, "Get Uber on the App Store")
        XCTAssertEqual(lyft.label, "Get Lyft on the App Store")
        XCTAssertFalse(app.buttons["goButton"].exists, "A ride has no Go button")
        attachScreenshot("19-ride-tab")

        // Back to Drive: the ride rows go. (Whether Drive's route and Go come back depends on
        // live routing, which this test doesn't stand in for, so it isn't asserted here.)
        let drive = app.buttons["Drive"]
        drive.tap()
        XCTAssertTrue(drive.isSelected)
        XCTAssertTrue(uber.waitForNonExistence(timeout: 5), "The ride rows leave with Ride")
    }

    /// A provider row in the Ride tab. Found by identifier whatever its element type: rows carry
    /// the link trait (they open another app), so XCUI lists them as links, not buttons.
    private func rideRow(_ provider: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "ride-\(provider)").firstMatch
    }

    /// Relaunches with directions open to a fixed Empire State Building whose country (US) is
    /// already known (`-WaypointDebugRideDestination`), so it needs no live search, geocoding
    /// or routing. Sets a simulated pickup location and selects Ride.
    private func openRideTab(extraArguments: [String] = []) {
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: 40.7484, longitude: -73.9967))
        app.terminate()
        app.launchArguments += ["-WaypointDebugRideDestination", "Empire State Building|40.7484|-73.9857|US"]
        app.launchArguments += extraArguments
        app.launch()
        grantLocationPermissionIfAsked()

        let ride = app.buttons["Ride"]
        XCTAssertTrue(ride.waitForExistence(timeout: 15), "Ride should be one of the modes")
        ride.tap()
        XCTAssertTrue(ride.isSelected)
    }

    // With the apps "installed" (a debug stand-in; a simulator has neither), the rows say Open.
    // Neither the app link nor the universal link can open here (universal links may only open
    // the app, never Safari), so the card says so and offers Try Again; Cancel leaves the card
    // as it was.
    func test20_rideOpenThatFailsOffersTryAgain() throws {
        openRideTab(extraArguments: ["-WaypointRideInstalled", "uber,lyft"])

        let uber = rideRow("uber")
        XCTAssertTrue(uber.waitForExistence(timeout: 10))
        XCTAssertEqual(uber.label, "Open in Uber")
        XCTAssertTrue(rideRow("lyft").waitForExistence(timeout: 10))
        XCTAssertEqual(rideRow("lyft").label, "Open in Lyft")
        uber.tap()

        let alert = app.alerts["Couldn't open Uber"]
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "A failed hand-off is reported, not silent")
        XCTAssertTrue(alert.buttons["Try Again"].exists)
        // What was tried (debug builds log each link's scheme on the rows): the app link, then
        // the universal link, app-only.
        let rides = app.descendants(matching: .any).matching(identifier: "ridePanel").firstMatch
        XCTAssertEqual(rides.value as? String, "uber,https")
        attachScreenshot("20-ride-try-again")

        // Try Again really tries again, the same two links, and reports the same failure.
        alert.buttons["Try Again"].tap()
        let again = app.alerts["Couldn't open Uber"]
        XCTAssertTrue(again.waitForExistence(timeout: 10), "The retry ran and failed the same way")
        XCTAssertEqual(rides.value as? String, "uber,https,uber,https")
        again.buttons["Cancel"].tap()
        XCTAssertFalse(alert.waitForExistence(timeout: 2))
        XCTAssertTrue(uber.isHittable)
    }

    // On an iPhone SE-sized screen (the app laid out in a 375x667 window) both ride rows still
    // fit at the card's resting height.
    func test21_rideRowsFitOnSESizedScreen() throws {
        openRideTab(extraArguments: ["-WaypointDebugDeviceSize", "375x667"])

        let uber = rideRow("uber")
        let lyft = rideRow("lyft")
        XCTAssertTrue(uber.waitForExistence(timeout: 10))
        XCTAssertTrue(lyft.waitForExistence(timeout: 10))
        attachScreenshot("21-ride-tab-se")
        // The emulated window is scaled to fit the simulator, which XCUI's hit test doesn't
        // follow (isHittable is false for everything in it), so the rows are measured instead:
        // both, and the footnote under them, lie inside the window.
        // Inside the window isn't enough (a row clipped by the sheet or its scroll view is still
        // inside it), so the visible area is the sheet below its grabber, cut to the innermost
        // scroll view holding the rows when the card scrolls.
        let window = app.windows.firstMatch.frame
        var visible = window
        let grabber = app.buttons["Sheet Grabber"].firstMatch
        XCTAssertTrue(grabber.exists, "The directions sheet is up")
        visible = visible.intersection(CGRect(x: window.minX, y: grabber.frame.minY,
                                              width: window.width, height: window.maxY - grabber.frame.minY))
        if let scroll = app.scrollViews.containing(.any, identifier: "ride-uber").allElementsBoundByIndex.last {
            visible = visible.intersection(scroll.frame)
        }
        let footnote = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Drive time and distance")).firstMatch
        XCTAssertTrue(footnote.exists)
        for element in [uber, lyft, footnote] {
            XCTAssertTrue(visible.contains(element.frame),
                          "\(element.identifier) is visible at the resting height on an SE: \(element.frame) in \(visible)")
        }
    }

}
