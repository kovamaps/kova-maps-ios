import XCTest
@testable import Waypoint

/// #214 the trip card under a finger, and #213 the buttons under the Duo's status column.
@MainActor
final class TripCardPullTests: XCTestCase {
    private let list: CGFloat = 400
    private func place(_ pull: CGFloat, expanded: Bool = false) -> TripCardPlace { .init(pull: pull, isExpanded: expanded, listHeight: list) }

    func testTheCardGrowsByWhatTheFingerMoved() {
        // The card's height is its list, less what the summary's foot gives up on the way.
        func height(_ place: TripCardPlace) -> CGFloat { place.list - TripCardPlace.slack * place.progress }
        XCTAssertEqual(place(0), place(0))
        XCTAssertEqual(height(place(0)), 0)
        for pull in stride(from: CGFloat(0), through: -380, by: -20) {
            XCTAssertEqual(height(place(pull)), -pull, accuracy: 0.01)
        }
        XCTAssertEqual(height(place(100, expanded: true)), list - TripCardPlace.slack - 100, accuracy: 0.01)
    }

    func testBothEndsMeetWhereTheCardSettles() {
        XCTAssertEqual(place(0, expanded: true).progress, 1)
        XCTAssertEqual(place(0, expanded: true).list, list, accuracy: 0.01)
        let travel = list - TripCardPlace.slack
        XCTAssertEqual(place(-travel), place(0, expanded: true), "letting go at the top changes nothing on screen")
        XCTAssertEqual(place(travel, expanded: true), place(0))
    }

    func testThePullGivesPastEitherEndWithoutRunningAway() {
        let down = place(200)
        XCTAssertEqual(down.progress, 0)
        XCTAssertGreaterThan(down.sink, 0)
        XCTAssertLessThan(down.sink, 100)
        let up = place(-200, expanded: true)
        XCTAssertEqual(up.progress, 1)
        XCTAssertGreaterThan(up.list, list)
        XCTAssertLessThan(up.list, list + 100)
    }

    func testAFlickBackBeatsHowFarThePullWent() {
        XCTAssertEqual(NavigationBottomBar.opens(translation: -200, predicted: 40), false)
        XCTAssertEqual(NavigationBottomBar.opens(translation: 200, predicted: -40), true)
        XCTAssertNil(NavigationBottomBar.opens(translation: 10, predicted: 12))
    }

    func testWhatIsAboveTheCardStaysHiddenWhileItIsUp() {
        XCTAssertEqual(FadesUnderTripList.opacity(pull: 0, isExpanded: false), 1)
        XCTAssertEqual(FadesUnderTripList.opacity(pull: -70, isExpanded: false), 0.5, accuracy: 0.001)
        XCTAssertEqual(FadesUnderTripList.opacity(pull: -300, isExpanded: false), 0)
        XCTAssertEqual(FadesUnderTripList.opacity(pull: 30, isExpanded: false), 1)
        XCTAssertEqual(FadesUnderTripList.opacity(pull: 0, isExpanded: true), 0, "no flash of the banner on letting go")
    }

    // MARK: The Duo's status column, as iOS 27.3 reports it

    private func column(_ regions: [CGRect], _ width: CGFloat, _ height: CGFloat) -> [CGFloat]? {
        StatusColumnReader.column(in: regions, window: .init(width: width, height: height)).map { [$0.top, $0.bottom] }
    }

    func testFindsTheStatusColumnOnTheTrailingEdge() {
        let camera = CGRect(x: 399.7, y: 29.3, width: 37, height: 37)
        XCTAssertEqual(column([camera, .init(x: 382, y: 0, width: 84, height: 174)], 466, 678), [0, 174])
        XCTAssertEqual(column([.init(x: 867, y: 0, width: 84, height: 124)], 951, 669), [0, 124])
        XCTAssertEqual(column([.init(x: 596, y: 266, width: 82, height: 200)], 678, 466), [266, 466], "at the foot of the window")
        XCTAssertNil(column([.init(x: 525, y: 0, width: 144, height: 82)], 669, 951), "open in portrait: a bar")
        XCTAssertNil(column([.init(x: 0, y: 0, width: 84, height: 200)], 678, 466), "the other side")
        XCTAssertNil(column([camera], 466, 678))
        XCTAssertNil(column([], 402, 874))
        // iPhone 18 Pro: the status bar and the Dynamic Island, both inside the safe area.
        XCTAssertNil(column([.init(x: 0, y: 0, width: 402, height: 62), .init(x: 142.3, y: 0, width: 117.3, height: 62)], 402, 874))
    }

    func testTheLastReadingStandsUntilTheWindowChangesShape() {
        let closed = CGSize(width: 466, height: 678)
        let last = StatusColumnReader.reading((0, 174), window: closed, last: nil)
        XCTAssertEqual(last?.bottom, 174)
        XCTAssertEqual(StatusColumnReader.reading(nil, window: closed, last: last), last, "the column is a bar while the card is up")
        XCTAssertEqual(StatusColumnReader.reading((0, 210), window: closed, last: last)?.bottom, 210)
        XCTAssertNil(StatusColumnReader.reading(nil, window: .init(width: 678, height: 466), last: last))
    }

    /// On its side a phone hid every trip button while driving: they needed room between the
    /// banner and the card, which stand one over the other on the leading side.
    func testOnItsSideTheButtonsStandBesideTheCard() {
        func beside(_ width: CGFloat, isWide: Bool = true) -> Bool {
            MapOrnamentLayout.tripButtonsBesideBar(isWide: isWide, windowWidth: width, tripBarWidth: 520, buttonColumnWidth: 60)
        }
        XCTAssertTrue(beside(750), "iPhone 18 Pro on its side, inside its safe area")
        XCTAssertTrue(beside(594), "the closed Duo on its side: just the button and a narrower margin")
        XCTAssertFalse(beside(591))
        XCTAssertEqual(MapOrnamentLayout.tripButtonsBesideBarTrailing(windowWidth: 594, tripBarWidth: 520, buttonColumnWidth: 60), 14)
        XCTAssertEqual(MapOrnamentLayout.tripButtonsBesideBarTrailing(windowWidth: 750, tripBarWidth: 520, buttonColumnWidth: 60), 16)
        XCTAssertFalse(beside(402, isWide: false))
        // Three buttons over the credits, inside the shortest of those screens.
        XCTAssertLessThan(MapOrnamentLayout.tripButtonsBesideBarBottom(creditsBeside: true) + 198, 381)
    }

    private func reading(_ top: CGFloat, _ bottom: CGFloat) -> StatusColumnReader.Reading {
        .init(window: .init(width: 466, height: 678), top: top, bottom: bottom)
    }

    /// The closed Duo's column: idle, with music, and with a Live Activity and the location arrow.
    func testButtonsFollowTheColumnAsTheIslandFills() {
        XCTAssertEqual(StatusColumnReader.buttonsTop(under: nil, least: 172), 172)
        XCTAssertEqual(StatusColumnReader.buttonsTop(under: reading(0, 120), least: 172), 172)
        for bottom: CGFloat in [174, 245, 259, 330] {
            XCTAssertEqual(StatusColumnReader.buttonsTop(under: reading(0, bottom), least: 172), bottom)
        }
        XCTAssertEqual(StatusColumnReader.buttonsTop(under: reading(266, 466), least: 124), 124, "at the foot: nothing above to clear")
    }

    func testButtonsInTheCornerStayOffAColumnAtTheFoot() {
        func top(_ columnTop: CGFloat?) -> CGFloat? {
            StatusColumnReader.buttonsTop(above: columnTop.map { reading($0, 466) }, height: 198, margin: 12)
        }
        XCTAssertEqual(top(nil), 12)
        XCTAssertEqual(top(292), 12, "idle: where they always stood")
        XCTAssertEqual(top(207), 5, "music: closer to the edge")
        XCTAssertNil(top(200), "no room left in the corner")
        XCTAssertEqual(StatusColumnReader.buttonsTop(above: reading(0, 174), height: 198, margin: 12), 12)
    }

    private func spot(_ column: StatusColumnReader.Reading?, least: CGFloat = 124, buttons: CGFloat = 2,
                      foot: CGFloat, isWide: Bool = true) -> StatusColumnReader.TripButtonsSpot {
        StatusColumnReader.tripButtons(column: column, least: least, safeTop: 0, height: buttons * 69 - 9, foot: foot, isWide: isWide)
    }

    /// The closed Duo on its side on a transit trip: no column is reported, and the card is within
    /// the credits' 24pt of the buttons. They moved in over the destination's name (#245 review).
    func testButtonsStayWhereTheColumnHasNotGrown() {
        XCTAssertEqual(spot(nil, foot: 280), .init(top: 124))
        XCTAssertEqual(spot(reading(0, 124), foot: 280), .init(top: 124))
        // Upright and idle: 174 reported for the 172 they always kept, whatever the card does.
        for foot: CGFloat in stride(from: 340, through: 440, by: 1) {
            XCTAssertFalse(spot(reading(0, 174), least: 172, buttons: 3, foot: foot, isWide: false).isCrowded, "card at \(foot)")
        }
    }

    func testOnlyAGrownColumnMovesTheButtonsAside() {
        func upright(_ bottom: CGFloat, foot: CGFloat = 510) -> StatusColumnReader.TripButtonsSpot {
            spot(reading(0, bottom), least: 172, buttons: 3, foot: foot, isWide: false)
        }
        XCTAssertEqual(upright(259), .init(top: 259))
        XCTAssertEqual(upright(290), .init(top: 290, isCrowded: true), "fits, but on the Mapbox credits")
        XCTAssertEqual(upright(330), .init(top: 330, fits: false, isCrowded: true))
        XCTAssertEqual(upright(259, foot: 390), .init(top: 259, fits: false, isCrowded: true),
                       "the card already within the credits' room: aside, not hidden")
        XCTAssertEqual(upright(259, foot: 300), .init(top: 259, fits: false), "the raised card's doing, not the column's")
    }

    func testButtonsGoToTheCornerRatherThanReachAColumnAtTheFoot() {
        XCTAssertEqual(spot(reading(266, 466), foot: 280), .init(top: 124), "idle: where they always stood")
        XCTAssertEqual(spot(reading(207, 466), foot: 280), .init(top: 12))
        XCTAssertEqual(spot(reading(207, 466), buttons: 3, foot: 280), .init(top: 5))
        XCTAssertEqual(spot(nil, buttons: 3, foot: 280), .init(top: 12), "driving, camera only")
        XCTAssertTrue(spot(reading(130, 466), foot: 280).isCrowded, "no room left in the corner")
    }

    func testControlsInLineWithTheColumnStopUnderIt() {
        XCTAssertEqual(StatusColumnReader.topClearance(under: reading(0, 209), safeTop: 0), 217)
        XCTAssertEqual(StatusColumnReader.topClearance(under: reading(0, 209), safeTop: 62), 155)
        XCTAssertEqual(StatusColumnReader.topClearance(under: reading(207, 466), safeTop: 0), 0)
        XCTAssertEqual(StatusColumnReader.topClearance(under: nil, safeTop: 62), 0)
    }
}
