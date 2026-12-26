import SwiftUI
import XCTest
@testable import Waypoint

/// Where the bottom-left Mapbox wordmark and (i) sit on a wide window (iPhone Duo open, or an
/// iPhone on its side): past the search panel or a docked card, and above a keyboard.
final class MapCreditsInsetTests: XCTestCase {
    // MARK: Keyboard lift

    func testNoKeyboardNoLift() {
        XCTAssertEqual(MapOrnamentLayout.keyboardLift(bottomInset: 21, keyboardFreeBottomInset: 21,
                                                      isWide: true, isNavigating: false), 0)
    }

    func testKeyboardOnAWideWindowLiftsTheCreditsClearOfIt() {
        // Keyboard 330pt tall over a 21pt home-indicator inset: the inset grows to 330.
        XCTAssertEqual(MapOrnamentLayout.keyboardLift(bottomInset: 330, keyboardFreeBottomInset: 21,
                                                      isWide: true, isNavigating: false), 317)
    }

    func testNarrowWindowsAndTripsIgnoreTheKeyboard() {
        XCTAssertEqual(MapOrnamentLayout.keyboardLift(bottomInset: 330, keyboardFreeBottomInset: 34,
                                                      isWide: false, isNavigating: false), 0)
        XCTAssertEqual(MapOrnamentLayout.keyboardLift(bottomInset: 330, keyboardFreeBottomInset: 21,
                                                      isWide: true, isNavigating: true), 0)
    }

    func testRoundingNoiseIsNotALift() {
        XCTAssertEqual(MapOrnamentLayout.keyboardLift(bottomInset: 21.5, keyboardFreeBottomInset: 21,
                                                      isWide: true, isNavigating: false), 0)
    }

    // MARK: Leading inset

    func testSearchPanelPushesTheCreditsPastIt() {
        XCTAssertEqual(MapOrnamentLayout.leadingInset(isWide: true, isNavigating: false, searchPanelWidth: 570,
                                                      hasDockedCard: false, measuredCardEdge: 0,
                                                      fallbackCardEdge: 666), 586)
    }

    func testDockedCardUsesItsMeasuredWidth() {
        XCTAssertEqual(MapOrnamentLayout.leadingInset(isWide: true, isNavigating: false, searchPanelWidth: nil,
                                                      hasDockedCard: true, measuredCardEdge: 660,
                                                      fallbackCardEdge: 666), 668)
    }

    func testDockedCardBeforeItIsMeasuredUsesTheFallback() {
        XCTAssertEqual(MapOrnamentLayout.leadingInset(isWide: true, isNavigating: false, searchPanelWidth: nil,
                                                      hasDockedCard: true, measuredCardEdge: nil,
                                                      fallbackCardEdge: 666), 674)
        // Measured, and not docked after all (a full-width sheet): nothing to step past.
        XCTAssertEqual(MapOrnamentLayout.leadingInset(isWide: true, isNavigating: false, searchPanelWidth: nil,
                                                      hasDockedCard: true, measuredCardEdge: 0,
                                                      fallbackCardEdge: 666), 0)
    }

    func testNarrowWindowsTripsAndTheBareMapStayAtTheEdge() {
        XCTAssertEqual(MapOrnamentLayout.leadingInset(isWide: false, isNavigating: false, searchPanelWidth: 570,
                                                      hasDockedCard: true, measuredCardEdge: 660,
                                                      fallbackCardEdge: 666), 0)
        XCTAssertEqual(MapOrnamentLayout.leadingInset(isWide: true, isNavigating: true, searchPanelWidth: 570,
                                                      hasDockedCard: true, measuredCardEdge: 660,
                                                      fallbackCardEdge: 666), 0)
        XCTAssertEqual(MapOrnamentLayout.leadingInset(isWide: true, isNavigating: false, searchPanelWidth: nil,
                                                      hasDockedCard: false, measuredCardEdge: 660,
                                                      fallbackCardEdge: 666), 0)
    }

    // MARK: Trip credits

    func testTransitCardKeepsTheCreditsAboveIt() {
        // The card spans the bottom of a phone, and nearly all of a wide window with no room
        // left beside it.
        XCTAssertEqual(MapOrnamentLayout.tripCreditsBottom(isWide: true, windowWidth: 640, tripBarWidth: 520,
                                                           transitCardTop: 170), 178)
        XCTAssertEqual(MapOrnamentLayout.tripCreditsBottom(isWide: false, windowWidth: 956, tripBarWidth: 520,
                                                           transitCardTop: 170), 178)
    }

    func testWideTransitTripUsesTheEmptyCornerToo() {
        // The transit card is the trip bar's width there, open Duo on its side and upright.
        for width: CGFloat in [951, 669] {
            XCTAssertEqual(MapOrnamentLayout.tripCreditsBottom(isWide: true, windowWidth: width, tripBarWidth: 520,
                                                               transitCardTop: 170), 8)
            XCTAssertTrue(MapOrnamentLayout.tripCreditsBesideBar(isWide: true, windowWidth: width, tripBarWidth: 520))
        }
        XCTAssertFalse(MapOrnamentLayout.tripCreditsBesideBar(isWide: true, windowWidth: 640, tripBarWidth: 520))
        XCTAssertFalse(MapOrnamentLayout.tripCreditsBesideBar(isWide: false, windowWidth: 956, tripBarWidth: 520))
    }

    func testWideDrivingTripUsesTheEmptyCorner() {
        // Open Duo on its side, and upright (669pt: 520 + 8 + 140 just fits).
        XCTAssertEqual(MapOrnamentLayout.tripCreditsBottom(isWide: true, windowWidth: 951, tripBarWidth: 520,
                                                           transitCardTop: nil), 8)
        XCTAssertEqual(MapOrnamentLayout.tripCreditsBottom(isWide: true, windowWidth: 669, tripBarWidth: 520,
                                                           transitCardTop: nil), 8)
    }

    func testWideWindowTooNarrowForTheCornerRidesAboveTheTripBar() {
        XCTAssertNil(MapOrnamentLayout.tripCreditsBottom(isWide: true, windowWidth: 640, tripBarWidth: 520,
                                                         transitCardTop: nil))
    }

    func testNarrowDrivingTripRidesAboveTheBar() {
        XCTAssertNil(MapOrnamentLayout.tripCreditsBottom(isWide: false, windowWidth: 440, tripBarWidth: 520,
                                                         transitCardTop: nil))
    }

    // MARK: Docked card reach

    func testCardOnTheLeftReachesToItsTrailingEdge() {
        // Open Duo on its side: a 640pt card 12pt in from the left edge.
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 12, y: 0, width: 640, height: 600),
                                                         windowWidth: 951, windowHeight: 669), 652)
    }

    func testCardOnTheRightReachesFromItsLeadingEdge() {
        // Right to left, if frames come back in physical space: the same card on the right.
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 299, y: 0, width: 640, height: 600),
                                                         windowWidth: 951, windowHeight: 669), 652)
    }

    func testABadReadingNeverCoversMostOfTheMap() {
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                                         windowWidth: 951, windowHeight: 669), 712)
        // A full-width bottom sheet isn't docked down a side.
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 0, y: 0, width: 669, height: 400),
                                                         windowWidth: 669, windowHeight: 951), 0)
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: .zero, windowWidth: 951, windowHeight: 669), 0)
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 0, y: 0, width: 300, height: 600),
                                                         windowWidth: 0, windowHeight: 0), 0)
    }

    func testACentredInsetSheetIsNotDocked() {
        // A bottom sheet inset from both sides on a wide window: centred, so not docked.
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 155, y: 0, width: 640, height: 400),
                                                         windowWidth: 951, windowHeight: 669), 0)
    }

    func testDetentChangesThatGiveTheMapRoomRefitTheRoute() {
        XCTAssertTrue(MapOrnamentLayout.detentChangeRefitsRoute(from: .large, to: .directionsRest))
        XCTAssertTrue(MapOrnamentLayout.detentChangeRefitsRoute(from: .directionsRest, to: .directionsCollapsed))
        XCTAssertTrue(MapOrnamentLayout.detentChangeRefitsRoute(from: .directionsCollapsed, to: .directionsRest))
        XCTAssertFalse(MapOrnamentLayout.detentChangeRefitsRoute(from: .directionsRest, to: .large))
        XCTAssertFalse(MapOrnamentLayout.detentChangeRefitsRoute(from: .directionsRest, to: .directionsRest))
    }

    func testDockedMeansHuggingAnEdge() {
        // 12pt in from the left: docked. 40pt (a safe area and margin): still docked.
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 12, y: 0, width: 640, height: 400),
                                                         windowWidth: 951, windowHeight: 669), 652)
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 40, y: 0, width: 600, height: 400),
                                                         windowWidth: 951, windowHeight: 669), 640)
        // Right to left: hugging the right edge.
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 299, y: 0, width: 640, height: 400),
                                                         windowWidth: 951, windowHeight: 669), 652)
    }

    func testAnOffCentreInsetSheetIsNeverDocked() {
        // Centred, then nudged 4pt either way, and well off centre: inset from both edges.
        for x: CGFloat in [155.5, 151.5, 159.5, 60, 251] {
            XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: x, y: 0, width: 640, height: 400),
                                                             windowWidth: 951, windowHeight: 669), 0, "x \(x)")
        }
    }

    // MARK: Route fit once the sheet settles

    func testADetentFitWaitsForTheSettleHoweverLate() {
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)
        var fit = PendingRouteFit()
        fit.request(.explicit, at: t0)
        // A height reached well after the request still makes the fit, exactly once.
        XCTAssertEqual(fit.settle(measuredAt: t0.addingTimeInterval(0.9)), .explicit)
        XCTAssertNil(fit.settle(measuredAt: t0.addingTimeInterval(1)))
    }

    func testASettleFromBeforeTheRequestDoesNotUseUpTheFit() {
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)
        var fit = PendingRouteFit()
        fit.request(.explicit, at: t0)
        // Reached before the detent changed: the old height, ignored.
        XCTAssertNil(fit.settle(measuredAt: t0.addingTimeInterval(-0.1)))
        XCTAssertEqual(fit.settle(measuredAt: t0.addingTimeInterval(0.2)), .explicit)
    }

    func testARotationRefitsOnceAndAnExplicitAskWins() {
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)
        var fit = PendingRouteFit()
        fit.request(.layout, at: t0)
        XCTAssertEqual(fit.settle(measuredAt: t0), .layout)
        fit.request(.layout, at: t0)
        fit.request(.explicit, at: t0)
        fit.request(.layout, at: t0)
        XCTAssertEqual(fit.settle(measuredAt: t0), .explicit)
        XCTAssertNil(fit.settle(measuredAt: t0))
    }

    func testClosingDirectionsCancelsTheOwedFit() {
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)
        var fit = PendingRouteFit()
        fit.request(.explicit, at: t0)
        fit.cancel()
        XCTAssertNil(fit.settle(measuredAt: t0.addingTimeInterval(1)))
    }

    func testAnUprightIPadStillDocks() {
        XCTAssertTrue(MapOrnamentLayout.windowDocksCards(width: 820, height: 1180))
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 12, y: 0, width: 400, height: 900),
                                                         windowWidth: 820, windowHeight: 1180), 412)
    }

    func testOnlyTheNarrowUprightWideWindowGetsABottomSheet() {
        XCTAssertFalse(MapOrnamentLayout.windowDocksCards(width: 669, height: 951))  // Duo open, upright
        XCTAssertTrue(MapOrnamentLayout.windowDocksCards(width: 951, height: 669))   // Duo open, on its side
        XCTAssertTrue(MapOrnamentLayout.windowDocksCards(width: 956, height: 440))   // Pro Max on its side
    }

    func testAnUprightWindowNeverDocks() {
        // The open Duo held upright: even a narrower card is a bottom sheet there.
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 8, y: 0, width: 560, height: 500),
                                                         windowWidth: 669, windowHeight: 951), 0)
    }

    // MARK: Transit credits beside the trip buttons

    func testTransitCreditsStepPastTheTripButtonColumn() {
        XCTAssertEqual(MapOrnamentLayout.tripCreditsTrailingInset(onTransitCard: true, buttonsBeside: true, buttonColumnWidth: 60), 76)
    }

    func testCreditsStayInTheCornerWithoutButtonsBesideThem() {
        XCTAssertEqual(MapOrnamentLayout.tripCreditsTrailingInset(onTransitCard: true, buttonsBeside: false, buttonColumnWidth: 60), 0)
        XCTAssertEqual(MapOrnamentLayout.tripCreditsTrailingInset(onTransitCard: false, buttonsBeside: true, buttonColumnWidth: 60), 0)
    }

    // MARK: Trailing column: trip buttons and credits

    func testStatusColumnIsTheOneSidedTrailingInset() {
        XCTAssertTrue(MapOrnamentLayout.hasStatusColumn(safeLeading: 0, safeTrailing: 84))   // Duo open, on its side
        XCTAssertTrue(MapOrnamentLayout.hasStatusColumn(safeLeading: 0, safeTrailing: 64))   // Duo closed, upright
        XCTAssertFalse(MapOrnamentLayout.hasStatusColumn(safeLeading: 62, safeTrailing: 62)) // Pro iPhone on its side
        XCTAssertFalse(MapOrnamentLayout.hasStatusColumn(safeLeading: 0, safeTrailing: 0))   // iPhone upright
        XCTAssertFalse(MapOrnamentLayout.hasStatusColumn(safeLeading: 0, safeTrailing: 12))  // a sliver isn't a column
        // A column on the leading side (or right to left, where SwiftUI's trailing is the
        // physical left) isn't taken for one: the buttons stay in the safe area there.
        XCTAssertFalse(MapOrnamentLayout.hasStatusColumn(safeLeading: 84, safeTrailing: 0))
    }

    func testButtonsCentreOnTheStatusColumnHoweverWideItsInset() {
        // The clock and signal ring sit 48pt in: a 60pt button's edge is 18pt in, on the
        // simulator's 84pt column and a real phone's wider one alike.
        for inset: CGFloat in [64, 84, 110] {
            XCTAssertEqual(MapOrnamentLayout.buttonColumnTrailing(statusColumn: true, safeTrailing: inset,
                                                                  buttonSize: 60), 18, "inset \(inset)")
        }
    }

    func testButtonsWithoutAColumnKeepTheIPhoneMargin() {
        XCTAssertEqual(MapOrnamentLayout.buttonColumnTrailing(statusColumn: false, safeTrailing: 0, buttonSize: 60), 16)
        XCTAssertEqual(MapOrnamentLayout.buttonColumnTrailing(statusColumn: false, safeTrailing: 62, buttonSize: 60), 78)
    }

    func testOpenDuoOverlayReachesAcrossTheColumn() {
        XCTAssertEqual(MapOrnamentLayout.statusColumnOverhang(windowWidth: 951, overlayMaxX: 867), 84)
        XCTAssertEqual(MapOrnamentLayout.statusColumnOverhang(windowWidth: 951, overlayMaxX: 951), 0)
        XCTAssertEqual(MapOrnamentLayout.statusColumnOverhang(windowWidth: 951, overlayMaxX: 960), 0)
    }

    /// The (i) glyph's trailing edge, from the window's trailing edge.
    private func glyphEdge(_ margins: (wordmark: CGFloat, attribution: CGFloat), safeTrailing: CGFloat) -> CGFloat {
        margins.attribution + safeTrailing + MapOrnamentLayout.attributionGlyphInset
    }

    func testCreditsLineUpWithTheButtonsOnTheOpenDuo() {
        // Open Duo on its side: buttons 18pt in, so the (i) glyph ends 18pt in too, not ~100.
        let column = MapOrnamentLayout.buttonColumnTrailing(statusColumn: true, safeTrailing: 84, buttonSize: 60)
        let margins = MapOrnamentLayout.cornerCreditsMargins(columnTrailing: column, beside: 0, safeTrailing: 84)
        XCTAssertEqual(glyphEdge(margins, safeTrailing: 84), 18)
        XCTAssertEqual(margins.wordmark - margins.attribution, 46, "the wordmark just past the (i) button")
    }

    func testCreditsLineUpWithTheButtonsOnAnIPhone() {
        for inset: CGFloat in [0, 62] {  // upright, and on its side
            let column = MapOrnamentLayout.buttonColumnTrailing(statusColumn: false, safeTrailing: inset, buttonSize: 60)
            let margins = MapOrnamentLayout.cornerCreditsMargins(columnTrailing: column, beside: 0, safeTrailing: inset)
            XCTAssertEqual(glyphEdge(margins, safeTrailing: inset), column, "inset \(inset)")
        }
    }

    func testCreditsBesideTheButtonsClearTheColumn() {
        // On a transit card, beside the buttons: the (i) button starts past the 60pt column.
        let beside = MapOrnamentLayout.tripCreditsTrailingInset(onTransitCard: true, buttonsBeside: true, buttonColumnWidth: 60)
        let margins = MapOrnamentLayout.cornerCreditsMargins(columnTrailing: 16, beside: beside, safeTrailing: 0)
        XCTAssertGreaterThan(margins.attribution, 16 + 60)
    }

    // MARK: Browsing beside a card: the location and map-mode column

    func testBrowseColumnCentresOnTheStatusColumn() {
        // Open Duo on its side, a card docked: the 48pt pair inside an overlay that stops at the
        // 84pt column, with the overlay's 28pt corner margin. Its trailing edge lands 24pt in,
        // centred on the clock's line 48pt in, as the trip buttons' does.
        for inset: CGFloat in [84, 110] {
            let padding = MapOrnamentLayout.statusColumnPadding(width: 48, overhang: inset, margin: 28)
            XCTAssertEqual(inset + 28 + padding, 24, "inset \(inset)")
            XCTAssertEqual(inset + 28 + padding + 24, MapOrnamentLayout.statusColumnCentreInset)
        }
    }

    func testBrowseCreditsLineUpUnderTheColumn() {
        // Open Duo on its side: the (i) glyph ends 24pt in, under the pair's trailing edge.
        let column = MapOrnamentLayout.buttonColumnTrailing(statusColumn: true, safeTrailing: 84, buttonSize: 48, margin: 28)
        XCTAssertEqual(column, 24)
        XCTAssertEqual(glyphEdge(MapOrnamentLayout.cornerCreditsMargins(columnTrailing: column, beside: 0, safeTrailing: 84),
                                 safeTrailing: 84), 24)
        // An iPhone on its side: the pair 28pt inside the 62pt safe area, credits likewise.
        let phone = MapOrnamentLayout.buttonColumnTrailing(statusColumn: false, safeTrailing: 62, buttonSize: 48, margin: 28)
        XCTAssertEqual(phone, 90)
        XCTAssertEqual(glyphEdge(MapOrnamentLayout.cornerCreditsMargins(columnTrailing: phone, beside: 0, safeTrailing: 62),
                                 safeTrailing: 62), 90)
    }

    func testBrowsingCreditsTakeTheCornerOnlyWhereItIsFree() {
        typealias L = MapOrnamentLayout
        // Open Duo on its side, card docked down the left: the corner is free.
        XCTAssertTrue(L.browsingCreditsInCorner(isWide: true, hasCard: true, dockedLeading: true,
                                                windowDocksCards: L.windowDocksCards(width: 951, height: 669)))
        // Open Duo upright: a bottom sheet across the width, the credits ride on it.
        XCTAssertTrue(L.browsingCreditsInCorner(isWide: true, hasCard: true, dockedLeading: false,
                                                windowDocksCards: L.windowDocksCards(width: 669, height: 951)))
        // iPhone on its side: the card is centred along the bottom and covers the corner.
        XCTAssertFalse(L.browsingCreditsInCorner(isWide: true, hasCard: true, dockedLeading: false,
                                                 windowDocksCards: L.windowDocksCards(width: 874, height: 402)))
        // A card pulled to full height, or the keyboard up: bottom left as before, where the
        // column (hugging the top, or not following the keyboard) can't land on them.
        XCTAssertFalse(L.browsingCreditsInCorner(isWide: true, hasCard: true, dockedLeading: false,
                                                 windowDocksCards: false, fullHeightCard: true))
        XCTAssertFalse(L.browsingCreditsInCorner(isWide: true, hasCard: true, dockedLeading: true,
                                                 windowDocksCards: true, keyboardUp: true))
        // No card (the home screen's tab bar holds the corner), and narrow iPhones: unchanged.
        XCTAssertFalse(L.browsingCreditsInCorner(isWide: true, hasCard: false, dockedLeading: false, windowDocksCards: true))
        XCTAssertFalse(L.browsingCreditsInCorner(isWide: false, hasCard: true, dockedLeading: false,
                                                 windowDocksCards: L.windowDocksCards(width: 402, height: 874)))
    }

    func testTheColumnRisesClearOfTheCornerCredits() {
        // The credits' bottom sits at the column's old bottom; the (i) button's 44pt frame
        // (2pt lower) and the ~22pt wordmark stay under the lifted column.
        XCTAssertGreaterThanOrEqual(MapOrnamentLayout.cornerCreditsLift, 44 - 2)
    }

    func testNarrowTripCreditsSitOnTopOfTheButtons() {
        // iPhone upright: the buttons stand on the trip bar in the corner, so the credits go
        // above the top button instead of under the bottom one.
        XCTAssertEqual(MapOrnamentLayout.tripCreditsBottom(isWide: false, windowWidth: 402, tripBarWidth: 520,
                                                           transitCardTop: nil, buttonColumnTop: 360), 368)
        // Closed Duo: the buttons are up in the status column, so just above the bar.
        XCTAssertNil(MapOrnamentLayout.tripCreditsBottom(isWide: false, windowWidth: 466, tripBarWidth: 520,
                                                         transitCardTop: nil, buttonColumnTop: nil))
    }

    func testWideCornerCreditsIgnoreTheButtons() {
        // Open Duo and an iPhone on its side: the bar keeps to the left, the corner is free.
        XCTAssertEqual(MapOrnamentLayout.tripCreditsBottom(isWide: true, windowWidth: 951, tripBarWidth: 520,
                                                           transitCardTop: nil, buttonColumnTop: 360), 8)
        XCTAssertEqual(MapOrnamentLayout.tripCreditsBottom(isWide: true, windowWidth: 874, tripBarWidth: 520,
                                                           transitCardTop: nil, buttonColumnTop: 360), 8)
        XCTAssertEqual(MapOrnamentLayout.tripCreditsBottom(isWide: true, windowWidth: 640, tripBarWidth: 520,
                                                           transitCardTop: nil, buttonColumnTop: 360), 368)
    }

    // MARK: Route fit padding

    func testFitPaddingKeepsTheDockedCardOnItsSide() {
        let size = CGSize(width: 951, height: 669)
        let ltr = MapOrnamentLayout.fitPadding(top: 80, bottom: 30, side: 40, leading: 652, rightToLeft: false, size: size)
        XCTAssertEqual(ltr.left, 692)
        XCTAssertEqual(ltr.right, 40)
        let rtl = MapOrnamentLayout.fitPadding(top: 80, bottom: 30, side: 40, leading: 652, rightToLeft: true, size: size)
        XCTAssertEqual(rtl.left, 40)
        XCTAssertEqual(rtl.right, 692)
    }

    /// The buttons beside a route framed on a phone, over the map's trailing side only.
    func testFitPaddingKeepsARouteClearOfTheButtonColumn() {
        let size = CGSize(width: 402, height: 874)
        let ltr = MapOrnamentLayout.fitPadding(top: 80, bottom: 400, side: 40, leading: 0, trailing: 48, rightToLeft: false, size: size)
        XCTAssertEqual(ltr.left, 40)
        XCTAssertEqual(ltr.right, 88)
        let rtl = MapOrnamentLayout.fitPadding(top: 80, bottom: 400, side: 40, leading: 0, trailing: 48, rightToLeft: true, size: size)
        XCTAssertEqual(rtl.left, 88)
        XCTAssertEqual(rtl.right, 40)
    }

    func testFitPaddingLeavesABandUnderAFullHeightSheet() {
        // A sheet at .large covers 90% of an 874pt iPhone: 787 + 30 would leave nothing.
        let padding = MapOrnamentLayout.fitPadding(top: 80, bottom: 817, side: 40, leading: 0, rightToLeft: false,
                                                   size: CGSize(width: 402, height: 874))
        XCTAssertEqual(padding.bottom, 674)
        XCTAssertGreaterThanOrEqual(874 - padding.top - padding.bottom, 120)
    }

    func testFitPaddingNeverCoversTheWholeWidth() {
        let padding = MapOrnamentLayout.fitPadding(top: 80, bottom: 30, side: 40, leading: 900, rightToLeft: false,
                                                   size: CGSize(width: 951, height: 669))
        XCTAssertEqual(padding.left, 791)
        XCTAssertGreaterThanOrEqual(951 - padding.left - padding.right, 120)
    }

    func testDetentRuleIgnoresTheHomeCard() {
        XCTAssertFalse(MapOrnamentLayout.detentChangeRefitsRoute(from: .home, to: .directionsRest))
        XCTAssertFalse(MapOrnamentLayout.detentChangeRefitsRoute(from: .large, to: .home))
    }

    func testCarIconNeedsRoom() {
        XCTAssertFalse(CarConnectedPhoneView.showsIcon(height: nil))
        XCTAssertFalse(CarConnectedPhoneView.showsIcon(height: 519))
        XCTAssertTrue(CarConnectedPhoneView.showsIcon(height: 520))
    }

    // MARK: Fable round

    func testProMaxOnItsSideWithTheIslandStillDocks() {
        // 956x440, Dynamic Island inset 62pt: the card starts 72pt in.
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 72, y: 0, width: 400, height: 380),
                                                         windowWidth: 956, windowHeight: 440, sideInset: 62), 472)
        // Without the inset that edge is past the bare tolerance.
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 72, y: 0, width: 400, height: 380),
                                                         windowWidth: 956, windowHeight: 440), 0)
        // Right to left, mirrored.
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 484, y: 0, width: 400, height: 380),
                                                         windowWidth: 956, windowHeight: 440, sideInset: 62), 472)
    }

    func testAnInsetSheetPastTheSafeAreaIsStillNotDocked() {
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 158, y: 0, width: 640, height: 380),
                                                         windowWidth: 956, windowHeight: 440, sideInset: 62), 0)
    }

    func testTheDeadlineWaitsForASettlingHeight() {
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)
        var fit = PendingRouteFit()
        fit.request(.explicit, at: t0)
        fit.heightStartedSettling()
        XCTAssertNil(fit.deadline(at: t0.addingTimeInterval(0.8)))
        XCTAssertEqual(fit.settle(measuredAt: t0.addingTimeInterval(0.9)), .explicit)
    }

    func testTheDeadlineFitsWhenNothingSettles() {
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)
        var fit = PendingRouteFit()
        fit.request(.layout, at: t0)
        XCTAssertEqual(fit.deadline(at: t0.addingTimeInterval(0.8)), .layout)
        XCTAssertNil(fit.settle(measuredAt: t0.addingTimeInterval(1)))
    }

    func testALayoutRefitLeavesAPannedMapAlone() {
        XCTAssertTrue(MapOrnamentLayout.layoutRefitApplies(refits: true, framed: true, followsPuck: false, movedSinceFit: false))
        XCTAssertFalse(MapOrnamentLayout.layoutRefitApplies(refits: true, framed: true, followsPuck: false, movedSinceFit: true))
        XCTAssertFalse(MapOrnamentLayout.layoutRefitApplies(refits: false, framed: true, followsPuck: false, movedSinceFit: false))
    }

    func testAnAbandonedSettleLeavesTheFitToTheDeadline() {
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)
        var fit = PendingRouteFit()
        fit.request(.layout, at: t0)
        fit.heightStartedSettling()
        fit.heightSettleAbandoned()
        XCTAssertEqual(fit.deadline(at: t0.addingTimeInterval(0.8)), .layout)
        XCTAssertNil(fit.pending)
    }

    func testTheDeadlineKeepsWaitingWhileSettlingThenFits() {
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)
        var fit = PendingRouteFit()
        fit.request(.explicit, at: t0)
        fit.heightStartedSettling()
        // Re-armed checks while settling make no fit and keep it owed.
        XCTAssertNil(fit.deadline(at: t0.addingTimeInterval(0.8)))
        XCTAssertNil(fit.deadline(at: t0.addingTimeInterval(1.1)))
        XCTAssertEqual(fit.pending, .explicit)
        fit.heightSettleAbandoned()
        XCTAssertEqual(fit.deadline(at: t0.addingTimeInterval(1.4)), .explicit)
    }

    /// An upright phone mid-trip with the trip buttons on the bar: the credits go bottom left,
    /// above the recenter button and lined up with it. Not on a wide window (the open Duo, a
    /// phone on its side), a transit trip, or with the buttons on the status column.
    func testUprightTripCreditsSitAboveTheRecenterButton() {
        XCTAssertTrue(MapOrnamentLayout.tripCreditsAboveRecenter(isWide: false, onTransitCard: false, buttonsOnBar: true))
        XCTAssertFalse(MapOrnamentLayout.tripCreditsAboveRecenter(isWide: true, onTransitCard: false, buttonsOnBar: true))
        XCTAssertFalse(MapOrnamentLayout.tripCreditsAboveRecenter(isWide: false, onTransitCard: true, buttonsOnBar: true))
        XCTAssertFalse(MapOrnamentLayout.tripCreditsAboveRecenter(isWide: false, onTransitCard: false, buttonsOnBar: false))
        XCTAssertEqual(MapOrnamentLayout.recenterCreditsBottom(buttonBottom: 100), 156)
        XCTAssertEqual(MapOrnamentLayout.recenterCreditsMargins.wordmark, 16)
    }
}
