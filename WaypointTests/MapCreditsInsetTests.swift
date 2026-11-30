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
                                                      hasDockedCard: true, measuredCardEdge: 0,
                                                      fallbackCardEdge: 666), 674)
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
        // The card spans the bottom on every window, wide or not (an iPhone on its side too).
        XCTAssertEqual(MapOrnamentLayout.tripCreditsBottom(isWide: true, windowWidth: 951, tripBarWidth: 520,
                                                           transitCardTop: 170), 178)
        XCTAssertEqual(MapOrnamentLayout.tripCreditsBottom(isWide: false, windowWidth: 956, tripBarWidth: 520,
                                                           transitCardTop: 170), 178)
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
                                                         windowWidth: 951), 652)
    }

    func testCardOnTheRightReachesFromItsLeadingEdge() {
        // Right to left, if frames come back in physical space: the same card on the right.
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 299, y: 0, width: 640, height: 600),
                                                         windowWidth: 951), 652)
    }

    func testABadReadingNeverCoversMostOfTheMap() {
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 0, y: 0, width: 951, height: 600),
                                                         windowWidth: 951), 712)
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: .zero, windowWidth: 951), 0)
        XCTAssertEqual(MapOrnamentLayout.dockedCardReach(frame: CGRect(x: 0, y: 0, width: 300, height: 600),
                                                         windowWidth: 0), 0)
    }
}
