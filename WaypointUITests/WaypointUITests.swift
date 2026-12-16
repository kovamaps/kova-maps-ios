import CoreLocation
import XCTest

final class WaypointUITests: XCTestCase {

    private var app: XCUIApplication!

    /// Where every test stands: Midtown Manhattan, a few blocks from the Empire State Building.
    /// Set here rather than left to the simulator, whose simulated location ends with the test
    /// session that set it; without a fix, directions sit on "Finding your location…".
    static let testLocation = CLLocation(latitude: 40.7484, longitude: -73.9967)

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.location = XCUILocation(location: Self.testLocation)
        app = XCUIApplication.underTest()
        LocationPrompt.watch(in: self)
        app.launch()
        LocationPrompt.answer()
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
        XCTAssertTrue(pill.waitForExistence(timeout: 10))
        pill.tap()
    }

    /// Opens a Blue Bottle from search: the first one listed, or the one whose suggestion reads
    /// `label` (title and address). Returns the label of the suggestion it tapped. The order
    /// follows the map's area, which the first card moves, so "the first one" twice in a test
    /// can be two different cafés.
    @discardableResult
    private func openBlueBottle(label: String? = nil) -> String {
        openSearch()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        let clear = app.buttons["Clear search"]
        if clear.exists { clear.tap() }
        searchField.tap()
        searchField.typeText("Blue Bottle Coffee")
        let predicate = label.map { NSPredicate(format: "label == %@", $0) }
            ?? NSPredicate(format: "label CONTAINS[c] 'Blue Bottle'")
        let suggestion = app.buttons.matching(predicate).firstMatch
        XCTAssertTrue(suggestion.waitForExistence(timeout: 10))
        let tapped = suggestion.label
        suggestion.tap()
        return tapped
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

    // Tapping a category chip browses that category the way Apple's do: by Google place type
    // (coffee_shop), not by pushing a word through autocomplete. The chip is marked, the field
    // shows the category's name as Apple's does, and real nearby places load as photo cards.
    func test03_categoryPillFillsQuery() throws {
        openSearch()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        searchField.tap()

        let pill = app.buttons["homeChip-Coffee"]
        XCTAssertTrue(pill.waitForExistence(timeout: 5))
        pill.tap()

        XCTAssertTrue(pill.waitForSelected(), "The tapped chip should be marked as the active category")
        XCTAssertEqual(searchField.value as? String, "Coffee", "Browsing a category puts its name in the field")
        let result = app.buttons["categoryResultCard"].firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 20), "Nearby coffee shops should load")
        attachScreenshot("03-category-query")

        // Tapping the active chip again leaves the category.
        pill.tap()
        XCTAssertTrue(result.waitForNonExistence(timeout: 5), "Tapping the active chip again should leave the category")
        XCTAssertFalse(pill.isSelected)
    }

    // Typing should produce live autocomplete suggestions; selecting one should open
    // the place detail card.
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

        // Detail card: close button appears immediately; place details within network timeout.
        XCTAssertTrue(app.buttons["closeDetailButton"].waitForExistence(timeout: 10), "Detail card should replace search UI")
        XCTAssertTrue(app.buttons["getDirectionsButton"].waitForExistence(timeout: 5))

        // MapKit fallback cards have Details, while a full card can also have About and reviews.
        let section = app.staticTexts.matching(NSPredicate(
            format: "label IN %@", ["About", "Ratings & Reviews", "Details"]
        )).firstMatch
        XCTAssertTrue(section.waitForExistence(timeout: 35), "A populated place section should render")
        attachScreenshot("04b-place-detail-card")

        // The card scrolls vertically through its sections.
        app.swipeUp()
        attachScreenshot("04c-place-detail-scrolled")

        // Closing should return to the plain collapsed search bar.
        app.buttons["closeDetailButton"].tap()
        XCTAssertTrue(app.buttons["homeSearchPill"].waitForExistence(timeout: 5), "Search pill should return after closing the card")
        attachScreenshot("04f-closed")
    }

    // A long enough trip returns alternates. At rest the card shows the chosen route with its one
    // Go button and a row of chips to switch routes; pulled to full height it lists every route.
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
        let chips = app.buttons.matching(identifier: "routeAlternateChip")
        XCTAssertTrue(chips.element(boundBy: 1).waitForExistence(timeout: 10), "An airport run should return alternates")
        attachScreenshot("09a-alternates-paged")

        // One route at a time: only its Go is reachable, and the first chip is the chosen one.
        let goButtons = app.buttons.matching(identifier: "goButton")
        let hittableGoCount = { goButtons.allElementsBoundByIndex.filter { $0.isHittable }.count }
        XCTAssertEqual(hittableGoCount(), 1, "The resting card shows one route at a time")
        XCTAssertTrue(chips.element(boundBy: 0).isSelected, "The fastest route starts selected")

        // Swipe the route hero, then return to the first route via its chip.
        // The facts strip scrolls horizontally itself. Drag across the arrival time above it.
        let arrival = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Arrive '")).firstMatch
        XCTAssertTrue(arrival.waitForExistence(timeout: 5))
        arrival.swipeLeft()
        XCTAssertTrue(chips.element(boundBy: 1).waitForSelected(), "Swiping should advance one route")
        chips.element(boundBy: 0).tap()
        XCTAssertTrue(chips.element(boundBy: 0).waitForSelected())

        // A chip switches the chosen route.
        chips.element(boundBy: 1).tap()
        XCTAssertTrue(chips.element(boundBy: 1).waitForSelected(), "Tapping an alternate's chip selects it")
        XCTAssertFalse(chips.element(boundBy: 0).isSelected)
        attachScreenshot("09b-alternates-switched")

        // Expand the sheet: the chips become a full list of every route, the chosen one marked.
        let routeCount = chips.count
        let grabber = app.buttons["Sheet Grabber"].firstMatch
        XCTAssertTrue(grabber.exists)
        grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.4, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.04)))
        XCTAssertTrue(app.staticTexts["All routes"].waitForExistence(timeout: 5), "The sheet should expand")
        let rows = app.buttons.matching(identifier: "routeAlternateRow")
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5), "The expanded card should list the routes")
        attachScreenshot("09c-alternates-expanded-list")
        XCTAssertEqual(rows.count, routeCount, "Expanded card should list every alternate at once")
        XCTAssertTrue(rows.element(boundBy: 1).isSelected, "The list marks the route chosen from the chips")
        XCTAssertEqual(hittableGoCount(), 1, "Still one Go, for the chosen route")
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
        XCTAssertTrue(backButton.waitForExistence(timeout: 5), "Diagnostics should offer a way back")
        backButton.tap()
        XCTAssertTrue(app.staticTexts["Last Session"].waitForNonExistence(timeout: 5), "Back should leave Diagnostics")

        // Licensing credits for Google, OpenStreetMap (ODbL), Apple Weather and Open-Meteo, in About.
        let about = app.buttons["settingsAboutRow"]
        for _ in 0..<4 where !about.isHittable { app.swipeUp() }
        about.tap()
        let credit = app.links.matching(NSPredicate(format: "label CONTAINS[c] 'OpenStreetMap contributors'")).firstMatch
        for _ in 0..<4 where !credit.exists { app.swipeUp() }
        XCTAssertTrue(credit.waitForExistence(timeout: 5), "About should credit OpenStreetMap")
        XCTAssertTrue(app.links.matching(NSPredicate(format: "label CONTAINS[c] 'Google Maps'")).firstMatch.exists)
        attachScreenshot("05b-data-sources")
        // Done sits on the sheet's top page, so back out of About first.
        backButton.tap()
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()
        XCTAssertTrue(app.buttons["homeSearchPill"].waitForExistence(timeout: 5))
    }

    /// The back button of a page pushed onto a navigation stack. Found by its identifier whatever
    /// its type: on the iOS 27.1 simulator XCUITest (27.2 SDK) types the bar button as Other
    /// rather than Button ("automation type mismatch"), so `navigationBars.buttons` finds nothing.
    /// On iPhone Duo the system also draws it in the status rail, outside the navigation bar.
    private var backButton: XCUIElement {
        app.descendants(matching: .any).matching(identifier: "BackButton").firstMatch
    }

    // Start above the keyboard. A whole-app swipe can begin on the keyboard's
    // suggestion strip instead of the browse list on short displays.
    private func scrollSearchResults() {
        let list = app.scrollViews.containing(.staticText, identifier: "Find your next stop").firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        let keyboard = app.keyboards.firstMatch
        let top = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
        // The predictive text strip sits above the keyboard's reported frame.
        let bottom = keyboard.exists ? keyboard.frame.minY : list.frame.maxY
        let start = top.withOffset(CGVector(dx: 0, dy: (bottom - list.frame.minY) * 0.55))
        start.press(forDuration: 0.05, thenDragTo: top.withOffset(CGVector(dx: 0, dy: -90)),
                    withVelocity: .fast, thenHoldForDuration: 0)
    }

    // The search page's browse content loads the "Trending nearby" restaurants;
    // tapping one closes search and opens its place card.
    func test08_discoverTrending() throws {
        openSearch()
        let searchField = app.textFields["searchField"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))

        // These grids are lazy. On a narrow phone the six Near you cards can put the
        // entire Trending shelf outside the accessibility tree until we scroll to it.
        XCTAssertTrue(app.staticTexts["Trending nearby"].waitForExistence(timeout: 25))
        let firstTrending = app.buttons.matching(identifier: "searchTrendingCard").firstMatch
        for _ in 0..<8 {
            if firstTrending.exists && firstTrending.isHittable { break }
            scrollSearchResults()
        }
        XCTAssertTrue(firstTrending.waitForExistence(timeout: 5))
        XCTAssertTrue(firstTrending.isHittable, "A trending restaurant card should be reachable")
        attachScreenshot("08a-discover")
        firstTrending.tap()

        XCTAssertTrue(app.buttons["closeDetailButton"].waitForExistence(timeout: 10), "Tapping a nearby restaurant card opens its place detail")
        XCTAssertFalse(searchField.exists, "Picking a place closes the search page")
        attachScreenshot("08b-trending-detail")
        app.buttons["closeDetailButton"].tap()
    }

    /// The Discover tab: the trending, suggested, guide and city-guide shelves that used to sit
    /// behind the search field.
    ///
    /// Guides are assembled from Google nearby searches, and a UI-test run never reaches Google
    /// (`GoogleCallGate` refuses every call in a test run, by design, to keep test runs off the
    /// bill). So the app is relaunched with `-WaypointDebugGuidesFixture`, which answers those
    /// searches with made-up places; how the shelves are built from them, and everything after,
    /// is the app's real code.
    private func openDiscoverTabWithFixtureGuides() {
        app.terminate()
        app.launchArguments += ["-WaypointDebugGuidesFixture", "YES"]
        app.launch()
        let tab = app.buttons["Discover"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 10), "The tab bar should offer Discover")
        tab.tap()
    }

    /// Opens the first card whose identifier starts with `prefix` from a Discover shelf, checks
    /// its page lists real places, and closes it.
    private func openGuide(prefix: String, header: String, shot: String) {
        let headerText = app.staticTexts[header]
        XCTAssertTrue(headerText.waitForExistence(timeout: 30), "\(header) section should appear")
        let card = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).firstMatch
        for _ in 0..<8 where !card.isHittable { app.swipeUp() }
        XCTAssertTrue(card.isHittable, "A \(header) card should be built from the nearby results")
        attachScreenshot("\(shot)a-shelf")
        card.tap()

        XCTAssertTrue(app.buttons["guideShowOnMap"].waitForExistence(timeout: 10), "Tapping a card opens its place list")
        XCTAssertTrue(app.buttons["guidePlaceRow"].firstMatch.waitForExistence(timeout: 5), "The list should hold the guide's places")
        attachScreenshot("\(shot)b-detail")
        app.buttons["Close guide"].firstMatch.tap()
        XCTAssertTrue(app.buttons["guideShowOnMap"].waitForNonExistence(timeout: 5), "Close should leave the guide")
    }

    // Guides are themed collections of nearby places (not editorial), and each card opens its
    // list of places.
    func test16_guidesShelf() throws {
        openDiscoverTabWithFixtureGuides()
        openGuide(prefix: "guideCard-guide-", header: "Guides", shot: "16")
    }

    // City Guides: nearby major cities, each opening to that city's top-rated attractions.
    func test17_cityGuidesShelf() throws {
        openDiscoverTabWithFixtureGuides()
        openGuide(prefix: "guideCard-city-", header: "City Guides", shot: "17")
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

        let heading = app.staticTexts["Find your next stop"]
        XCTAssertTrue(heading.isHittable)
        scrollSearchResults()
        XCTAssertFalse(heading.isHittable, "The content under the pills must actually scroll")
        attachScreenshot("18b-pills-after-scroll")

        XCTAssertTrue(pill.exists, "Pills must remain on screen after scrolling")
        // Pinned means the row does not travel with the content.
        XCTAssertEqual(pill.frame.origin.y, before, accuracy: 2,
                       "Category pills should stay pinned, not scroll away")
    }

    // The Map Modes card lists every mode, applies a pick and closes on it, and opens again with
    // that mode marked. Found by identifier: "Explore" is also the name of the map's tab.
    func test06_mapStyleMenu() throws {
        let styleButton = app.buttons["mapModesButton"]
        for mode in ["satellite", "driving", "transit", "explore"] {
            XCTAssertTrue(styleButton.waitForExistence(timeout: 10), "Map modes button should exist")
            styleButton.tap()
            let option = app.buttons["mapMode-\(mode)"]
            XCTAssertTrue(option.waitForExistence(timeout: 5), "Map modes should list \(mode)")
            option.tap()
            XCTAssertTrue(option.waitForNonExistence(timeout: 5), "Picking a mode closes the card")
            XCTAssertEqual(app.state, .runningForeground)
            attachScreenshot("06-\(mode)-style")

            styleButton.tap()
            XCTAssertTrue(option.waitForExistence(timeout: 5))
            XCTAssertTrue(option.isSelected, "The card should mark \(mode) as the current mode")
            app.buttons["Close map modes"].tap()
            XCTAssertTrue(option.waitForNonExistence(timeout: 5))
        }
    }

    // Get Directions should stay in-app: mode picker + route summary, never leaving to Apple Maps.
    func test07_inAppDirections() throws {
        openBlueBottle()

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

        // At rest the card shows one route at a time, so only that route's Go is reachable.
        let goButtons = app.buttons.matching(identifier: "goButton")
        let hittableGoCount = { goButtons.allElementsBoundByIndex.filter { $0.isHittable }.count }
        XCTAssertEqual(hittableGoCount(), 1, "At rest the card should show one route at a time")
        attachScreenshot("07e-route-pager")

        // Switching between alternates (chips at rest, a list when expanded) is test09's: a short
        // trip like this one doesn't always come back with more than one route.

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
        XCTAssertTrue(walkButton.waitForSelected(), "Walk should become selected after tapping it")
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
        openBlueBottle()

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
        openBlueBottle()

        let getDirections = app.buttons["getDirectionsButton"]
        XCTAssertTrue(getDirections.waitForExistence(timeout: 10))
        getDirections.tap()

        XCTAssertTrue(app.staticTexts["Fastest"].waitForExistence(timeout: 25), "A driving route should be calculated")

        // Add Stop lives in the stops editor, which the trip row ("My Location → …") opens.
        let tripRow = app.buttons["directionsTripRow"]
        XCTAssertTrue(tripRow.waitForExistence(timeout: 5), "The card should show the trip row")
        tripRow.tap()
        let addStop = app.buttons["addStopButton"]
        XCTAssertTrue(addStop.waitForExistence(timeout: 5), "The trip row should open the stops editor with Add Stop")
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
        XCTAssertTrue(stopSearchField.waitForNonExistence(timeout: 5), "Add Stop sheet should dismiss after picking a result")
        let stopRow = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'Starbucks'")).firstMatch
        XCTAssertTrue(stopRow.waitForExistence(timeout: 10), "The stop should appear as a row in the directions card")
        XCTAssertTrue(tripRow.label.hasSuffix(", 1 stop"), "The trip row should count the added stop: \(tripRow.label)")
        attachScreenshot("11a-stop-added")

        app.buttons["closeDirectionsButton"].tap()
    }

    // Below full height a pull anywhere on the inline card moves the card, and the button the
    // pull started on must not fire when the finger lifts (a ride row would open Uber).
    func test22_pullStartingOnADirectionsButtonDoesNotTapIt() throws {
        openBlueBottle()
        let getDirections = app.buttons["getDirectionsButton"]
        XCTAssertTrue(getDirections.waitForExistence(timeout: 10))
        getDirections.tap()

        let drive = app.buttons["Drive"]
        let walk = app.buttons["Walk"]
        XCTAssertTrue(walk.waitForExistence(timeout: 10), "Mode picker should appear")
        XCTAssertTrue(drive.waitForSelected(), "Drive should start selected")
        // Let the card settle at rest, where a pull anywhere drags it.
        Thread.sleep(forTimeInterval: 1)

        // Shorter than the 50pt that moves the card a stop, so it settles back where it was.
        let start = walk.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 24)),
                    withVelocity: .slow, thenHoldForDuration: 0.05)
        Thread.sleep(forTimeInterval: 1)
        attachScreenshot("22-pull-from-walk")
        XCTAssertFalse(walk.isSelected, "A pull that starts on Walk must not select it")
        XCTAssertTrue(drive.isSelected, "Drive should still be selected")

        // A tap still works.
        walk.tap()
        XCTAssertTrue(walk.waitForSelected(), "Tapping Walk should select it")
    }

    // During active navigation, search-along-route should surface nearby results for a
    // category and let you add one as a stop without crashing the active trip.
    func test12_searchAlongRoute() throws {
        openBlueBottle()

        let getDirections = app.buttons["getDirectionsButton"]
        XCTAssertTrue(getDirections.waitForExistence(timeout: 10))
        getDirections.tap()

        let goButton = app.buttons["goButton"].firstMatch
        XCTAssertTrue(goButton.waitForExistence(timeout: 25))
        goButton.tap()

        let navigationBanner = app.descendants(matching: .any).matching(identifier: "currentNavigationInstruction").firstMatch
        XCTAssertTrue(navigationBanner.waitForExistence(timeout: 10), "Navigation should be active")

        // Searching along the route lives in the pulled-up trip card.
        expandNavigationBar()
        let searchAlongRoute = app.buttons["Add Stop"]
        XCTAssertTrue(searchAlongRoute.waitForExistence(timeout: 5))
        searchAlongRoute.tap()

        let gasCategory = app.buttons["alongRouteCategory-gas"]
        XCTAssertTrue(gasCategory.waitForExistence(timeout: 5), "Category chips should appear")
        gasCategory.tap()

        let addButton = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'addAlongRouteStop-'")).firstMatch
        XCTAssertTrue(addButton.waitForExistence(timeout: 15), "A gas station result should load along the route")
        attachScreenshot("12a-along-route-results")
        addButton.tap()

        // Adding a stop dismisses the sheet and recomputes the active route in place — the app
        // must stay in-app and foregrounded through that recalculation.
        XCTAssertTrue(navigationBanner.waitForExistence(timeout: 10), "Navigation should still be active after adding a stop")
        XCTAssertEqual(app.state, .runningForeground)
    }

    private func expandNavigationBar() {
        let toggle = app.buttons["Expand"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.tap()
        XCTAssertTrue(app.buttons["Collapse"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["End Route"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["End Route"].isHittable)
    }

    // Share ETA should be a real ShareLink (not a dead placeholder button), and Report an
    // Incident should present real incident-type options and survive picking one.
    func test13_shareETAAndReportIncident() throws {
        openBlueBottle()

        let getDirections = app.buttons["getDirectionsButton"]
        XCTAssertTrue(getDirections.waitForExistence(timeout: 10))
        getDirections.tap()

        let goButton = app.buttons["goButton"].firstMatch
        XCTAssertTrue(goButton.waitForExistence(timeout: 25))
        goButton.tap()

        let navigationBanner = app.descendants(matching: .any).matching(identifier: "currentNavigationInstruction").firstMatch
        XCTAssertTrue(navigationBanner.waitForExistence(timeout: 10), "Navigation should be active")

        expandNavigationBar()
        attachScreenshot("13a-bottom-bar-expanded")

        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Share ETA'")).firstMatch.isHittable,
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

    // The home map's category chips replaced the old home card's "Around Me" grid: a chip runs a
    // nearby search around you (by place type, not autocomplete) and opens the
    // results; one of them opens its place card.
    func test14_aroundMeGrid() throws {
        let foodChip = app.buttons["homeChip-Restaurants"]
        XCTAssertTrue(foodChip.waitForExistence(timeout: 10), "The home map should offer category chips")
        foodChip.tap()

        let firstResult = app.buttons["categoryResultCard"].firstMatch
        XCTAssertTrue(firstResult.waitForExistence(timeout: 20), "A nearby restaurant should load")
        XCTAssertEqual(app.textFields["searchField"].value as? String, "Restaurants", "The results page should say what it's browsing")
        attachScreenshot("14a-around-me-results")

        // Back leaves the category and returns to the map; the chip runs the search afresh.
        app.buttons["searchBackButton"].tap()
        XCTAssertTrue(app.buttons["homeSearchPill"].waitForExistence(timeout: 5))
        XCTAssertFalse(foodChip.isSelected, "Back should leave the category")
        foodChip.tap()
        XCTAssertTrue(firstResult.waitForExistence(timeout: 20), "The chip should open its results again")
        firstResult.tap()

        XCTAssertTrue(app.buttons["closeDetailButton"].waitForExistence(timeout: 10), "Tapping a result should open the real place detail card")
        attachScreenshot("14b-around-me-place-detail")
    }

    // The star on a place card is the only way to create a favorite. Closing the card goes back
    // to the home map's search pill (not the search field, as it used to), and the favorite has
    // to still be there when the same place is opened again from it.
    func test15_favoriteKeptAfterClosingTheCard() throws {
        let place = openBlueBottle()
        let favoriteButton = app.buttons["favoriteButton"]
        XCTAssertTrue(favoriteButton.waitForExistence(timeout: 10), "Place detail card should show a favorite star")
        if favoriteButton.label == "Remove from Favorites" { favoriteButton.tap() }
        favoriteButton.tap()
        XCTAssertEqual(favoriteButton.label, "Remove from Favorites")
        attachScreenshot("15a-favorited")

        app.buttons["closeDetailButton"].tap()
        XCTAssertTrue(app.buttons["homeSearchPill"].waitForExistence(timeout: 5), "Closing the card should return to the home search pill")

        openBlueBottle(label: place)
        XCTAssertTrue(favoriteButton.waitForExistence(timeout: 10))
        XCTAssertEqual(favoriteButton.label, "Remove from Favorites", "The favorite should still be set when the place is opened again")
        attachScreenshot("15b-favorite-kept")

        app.buttons["closeDetailButton"].tap()
        let you = app.buttons["You"]
        XCTAssertTrue(you.waitForExistence(timeout: 5))
        you.tap()
        let saved = app.buttons.matching(identifier: "savedPlaceRow")
        let coffee = saved.matching(NSPredicate(format: "label CONTAINS[c] 'Blue Bottle'")).firstMatch
        XCTAssertTrue(coffee.waitForExistence(timeout: 5))
        revealSwipeActions(coffee)
        let edit = app.buttons["Edit"].firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        attachScreenshot("15c-swipe-actions")
        edit.tap()
        let title = app.textFields["editFavoriteTitleField"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        title.tap()
        title.typeText(" Morning")
        attachScreenshot("15d-edit-favorite")
        app.buttons["Save"].tap()
        let renamed = saved.matching(NSPredicate(format: "label CONTAINS 'Morning'")).firstMatch
        XCTAssertTrue(renamed.waitForExistence(timeout: 5))
        revealSwipeActions(renamed)
        let remove = app.buttons["Remove"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.tap()
        XCTAssertTrue(renamed.waitForNonExistence(timeout: 5))
    }

    /// Opens a row's swipe actions without running the first one. A full swipe removes the place,
    /// as in Mail, and `swipeLeft()` travels far and fast enough to count as one; a slow drag
    /// across part of the row only reveals Edit and Remove.
    private func revealSwipeActions(_ row: XCUIElement) {
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
            .press(forDuration: 0.05,
                   thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)),
                   withVelocity: .slow, thenHoldForDuration: 0.1)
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
        LocationPrompt.answer()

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
