import CoreLocation
import MapKit
import SwiftUI
import XCTest
@testable import Waypoint

/// Numbers out of map data that can't be what they claim, and the arithmetic behind the gestures.
@MainActor
final class SmoothnessAndCrashTests: XCTestCase {
    // MARK: Map data

    func testImpossibleFloorsAreDropped() {
        XCTAssertEqual(IndoorMapParsing.levels(from: "1e20"), [])
        XCTAssertEqual(IndoorMapParsing.levels(from: "-1e300;2"), [2])
        // Adding 1 to 1e20 changes nothing: this range never ended.
        XCTAssertEqual(IndoorMapParsing.levels(from: "1e20-1e20"), [])
        XCTAssertEqual(IndoorMapParsing.levels(from: "100"), [100], "a tower's floors stay")
    }

    func testAnyFloorHasALabel() {
        XCTAssertEqual(IndoorLevel(value: 3).label, "3")
        XCTAssertEqual(IndoorLevel(value: -2).label, "B2")
        XCTAssertEqual(IndoorLevel(value: 0.5).label, "0.5")
        for value in [1e20, -1e20, .infinity, .nan] as [Double] {
            XCTAssertFalse(IndoorLevel(value: value).label.isEmpty)
            XCTAssertFalse(IndoorPlanLayers.floorToken(value).isEmpty)
            XCTAssertNotNil(StatedFloor.label(for: [value], countsFromZero: false))
        }
    }

    func testImpossibleSpeedLimitsAreUnknown() {
        XCTAssertNil(SpeedLimitService.parseMaxspeed("9223372036854775807 mph"))
        XCTAssertNil(SpeedLimitService.parseMaxspeed("99999"))
        XCTAssertNil(SpeedLimitService.parseMaxspeed("0"))
        XCTAssertEqual(SpeedLimitService.parseMaxspeed("25 mph"), 40)
        XCTAssertEqual(SpeedLimitService.parseMaxspeed("130"), 130)
    }

    // MARK: Search

    private final class Answers {
        var waiting: [CheckedContinuation<MKMapItem?, any Error>] = []
    }

    nonisolated private static func item(_ name: String) -> sending MKMapItem {
        let item = MKMapItem(location: CLLocation(latitude: 40.7, longitude: -74), address: nil)
        item.name = name
        return item
    }

    private func pending(_ model: SearchViewModel, _ answers: Answers, count: Int) async {
        for _ in 0..<200 where answers.waiting.count < count { await Task.yield() }
        XCTAssertEqual(answers.waiting.count, count)
    }

    func testASlowPickDoesNotReplaceANewerOne() async {
        let model = SearchViewModel(), answers = Answers()
        model.resolveSuggestion = { _ in try await withCheckedThrowingContinuation { answers.waiting.append($0) } }
        let first = Task { await model.select(MKLocalSearchCompletion())?.title }
        await pending(model, answers, count: 1)
        let second = Task { await model.select(MKLocalSearchCompletion())?.title }
        await pending(model, answers, count: 2)
        answers.waiting[1].resume(returning: Self.item("Second"))
        let opened = await second.value
        XCTAssertEqual(opened, "Second")
        answers.waiting[0].resume(returning: Self.item("First"))
        let late = await first.value
        XCTAssertNil(late)
        XCTAssertEqual(model.selectedResult?.title, "Second")
        XCTAssertFalse(model.isSearching)
    }

    func testAPickOutlivedByItsSearchOpensNothing() async {
        let model = SearchViewModel(), answers = Answers()
        model.resolveSuggestion = { _ in try await withCheckedThrowingContinuation { answers.waiting.append($0) } }
        let pick = Task { await model.select(MKLocalSearchCompletion())?.title }
        await pending(model, answers, count: 1)
        model.clearCategory(clearingQuery: true)   // what closing search does
        answers.waiting[0].resume(returning: Self.item("Late"))
        let late = await pick.value
        XCTAssertNil(late)
        XCTAssertNil(model.selectedResult)
        XCTAssertFalse(model.isSearching)
    }

    func testSearchingAgainOutdatesAPickButACorrectionDoesNot() async {
        let model = SearchViewModel(), answers = Answers()
        model.resolveSuggestion = { _ in try await withCheckedThrowingContinuation { answers.waiting.append($0) } }
        model.queryText = "cof"
        let pick = Task { await model.select(MKLocalSearchCompletion())?.title }
        await pending(model, answers, count: 1)
        model.outdateSuggestion()   // the field again
        model.queryText = "pizza"
        answers.waiting[0].resume(returning: Self.item("Coffee"))
        let late = await pick.value
        XCTAssertNil(late)
        XCTAssertEqual(model.queryText, "pizza")

        let corrected = Task { await model.select(MKLocalSearchCompletion())?.title }
        await pending(model, answers, count: 2)
        model.queryText = "Pizza"   // autocorrect, as the field lets go
        answers.waiting[1].resume(returning: Self.item("Pizza Place"))
        let opened = await corrected.value
        XCTAssertEqual(opened, "Pizza Place")
    }

    /// What a slow Siri answer is checked against: a pick counts from the tap, not its answer.
    func testAPickCountsBeforeItsLookupAnswers() async {
        let model = SearchViewModel(), answers = Answers()
        model.resolveSuggestion = { _ in try await withCheckedThrowingContinuation { answers.waiting.append($0) } }
        let before = model.picks
        let pick = Task { await model.select(MKLocalSearchCompletion())?.title }
        await pending(model, answers, count: 1)
        XCTAssertNil(model.selectedResult)
        XCTAssertNotEqual(model.picks, before)
        let during = model.picks
        answers.waiting[0].resume(returning: Self.item("Bakery"))
        _ = await pick.value
        XCTAssertEqual(model.picks, during, "the answer isn't another pick")
        model.showGuide(ActiveGuide(id: "g", title: "Guide", subtitle: "", symbol: "map", footer: "", places: [], photoURL: { _, _ in nil }))
        XCTAssertNotEqual(model.picks, during)
        for pick in [{ model.guideFocusID = "another stop" }, { model.pickedOnMap() }] {
            let before = model.picks
            pick()
            XCTAssertNotEqual(model.picks, before)
        }
        let open = model.picks
        model.closeGuide()
        XCTAssertEqual(model.picks, open, "closing one chooses nothing")
    }

    /// A recent opened and closed while Siri looks something up leaves no place selected, as
    /// before it: it still counts, so Siri's late answer stays out of the way (#135).
    func testAPlaceOpenedAndClosedStillCounts() {
        let model = SearchViewModel()
        let recent = RecentSearch(id: UUID(), title: "Bakery", subtitle: "", latitude: 40.7, longitude: -74, date: .now)
        let bakery = SearchViewModel.reopened(recent)
        for open in [{ model.selectRecent(recent) },
                     { model.selectResult(bakery) }, { model.selectResult(bakery) }] {
            let before = model.selections
            open()
            model.clearSelection()
            XCTAssertNil(model.selectedResult)
            XCTAssertEqual(model.selections, before + 1, "opened once; closing isn't a choice")
        }
    }

    /// Look Around opens the street under the tap: a coast coming to rest doesn't call it off,
    /// moving on afterwards does (#135).
    func testALookAroundTapOutlivesOnlyItsOwnCoast() {
        let settled = CLLocationCoordinate2D(latitude: 40.7000, longitude: -74), live = CLLocationCoordinate2D(latitude: 40.7100, longitude: -74)
        let coastEnd = LookAroundTap.key(.init(latitude: 40.7150, longitude: -74)), next = LookAroundTap.key(.init(latitude: 40.72, longitude: -74))
        var coasting = LookAroundTap(at: live, settled: settled)
        XCTAssertTrue(coasting.survives(settlingAt: coastEnd))
        XCTAssertFalse(coasting.survives(settlingAt: next))
        var still = LookAroundTap(at: settled, settled: settled)
        XCTAssertFalse(still.survives(settlingAt: coastEnd))
        // In a flight the tap is for where it lands.
        var flying = LookAroundTap(at: live, settled: settled)
        XCTAssertTrue(flying.survives(settlingAt: LookAroundTap.key(live)))
        // The last scene opens only for where it was found, not half a block on.
        XCTAssertTrue(LookAroundTap.isSameSpot(settled, settled))
        let halfBlock = CLLocationCoordinate2D(latitude: 40.7004, longitude: -74)
        XCTAssertEqual(LookAroundTap.key(halfBlock), LookAroundTap.key(settled))
        XCTAssertFalse(LookAroundTap.isSameSpot(settled, halfBlock))
    }

    func testAPhotoLetGoIsSimplyBackWithReduceMotion() {
        XCTAssertNil(PhotoLightbox.springBack(reduceMotion: true))
        XCTAssertNotNil(PhotoLightbox.springBack(reduceMotion: false))
    }

    /// Siri asked, a building tapped or a trip begun after a pick: whichever answers first, the
    /// older pick stays out of it.
    func testNothingPickedBeforeASiriRequestLandsOverIt() async {
        let model = SearchViewModel(), answers = Answers()
        model.resolveSuggestion = { _ in try await withCheckedThrowingContinuation { answers.waiting.append($0) } }
        for (index, newer) in [{ model.dropPendingPicks() }, { model.routeDidStart() },
                               { model.selectBuilding(at: CLLocationCoordinate2D(latitude: 40.7, longitude: -74)) }].enumerated() {
            let pick = Task { await model.select(MKLocalSearchCompletion())?.title }
            await pending(model, answers, count: index + 1)
            newer()
            answers.waiting[index].resume(returning: Self.item("Older"))
            let late = await pick.value
            XCTAssertNil(late)
            XCTAssertNil(model.selectedResult)
        }
        model.cancelBuildingLookup()
    }

    func testARoadOffTheGlobeIsSkipped() throws {
        let rows = Data(#"[{"mph":25,"path":[[-74,40.7],[1e20,40.7]]},{"mph":25,"path":[[-74,40.7],[-74.01,40.7]]}]"#.utf8)
        XCTAssertEqual(try XCTUnwrap(SpeedLimitService.parseKovaRows(rows)).segments.count, 1)
    }

    func testReorderedStopsAreAChoice() {
        let model = DirectionsViewModel()
        model.addStop(Self.item("A"))
        model.addStop(Self.item("B"))
        let before = model.choices
        XCTAssertEqual(model.choices, before)
        model.moveStops(fromOffsets: IndexSet(integer: 0), toOffset: 2)
        XCTAssertNotEqual(model.choices, before)
        XCTAssertFalse(model.hasRoute(to: CLLocationCoordinate2D(latitude: 40.7, longitude: -74)))
    }

    // MARK: Route line

    func testNewTrafficIsTheSameLine() {
        let line = [CLLocationCoordinate2D(latitude: 40, longitude: -74), CLLocationCoordinate2D(latitude: 40.01, longitude: -74)]
        let id = UUID()
        let clear = MapboxLiveRoute(routeID: id, coordinates: line, spans: [], geometryRevision: 1)
        let jammed = MapboxLiveRoute(routeID: id, coordinates: line, spans: [.init(start: 0, end: 1, level: .jam)], geometryRevision: 1)
        XCTAssertNotEqual(clear, jammed)
        XCTAssertTrue(clear.hasSameLine(as: jammed), "recoloured in place")
        XCTAssertFalse(clear.hasSameLine(as: MapboxLiveRoute(routeID: id, coordinates: line, spans: [], geometryRevision: 2)))
        // A step expression with no step in it is refused by the map.
        XCTAssertEqual(MapboxLiveRouteLine.gradient([], tint: { $0 }).count, 5)
        XCTAssertEqual(MapboxLiveRouteLine.gradient([(0.2, .red), (0.4, nil)], tint: { $0 }).count, 7)
    }

    // MARK: Gestures

    func testRubberBandGivesLessTheHarderItIsPulled() {
        XCTAssertEqual(RubberBand.height(200, in: 78...500), 200)
        let little = RubberBand.height(520, in: 78...500) - 500, lots = RubberBand.height(900, in: 78...500) - 500
        XCTAssertGreaterThan(little, 0)
        XCTAssertGreaterThan(lots, little)
        XCTAssertLessThan(lots, RubberBand.reach)
        XCTAssertLessThan(RubberBand.height(0, in: 78...500), 78)
        XCTAssertEqual(RubberBand.give(-40), -RubberBand.give(40))
    }

    #if DEBUG
    func testRouteSwipeAfterReturningFromFullHeight() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        let region = RouteSwipeRegion()
        let model = DirectionsViewModel(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let start = CLLocation(latitude: 40.72, longitude: -73.98)
        let end = CLLocation(latitude: 40.71, longitude: -73.98)
        func route(_ time: Double) -> RouteOption {
            RouteOption(coordinates: [start.coordinate, end.coordinate], travelTime: time,
                        distanceMeters: 1200, summary: "Trip \(time)", transitSteps: [])
        }
        let first = route(600)
        let second = route(900)
        model.debugShow(first, alternates: [second], to: MKMapItem(location: end, address: nil), from: start, mode: .transit)

        func card(_ detent: PresentationDetent) -> some View {
            DirectionsCard(viewModel: model, detent: .constant(detent), contentHeight: .constant(0),
                           onClose: {}, onStartNavigation: { _ in }, onAddStop: {},
                           onShowSteps: { _ in }, onShowConnectionLab: {})
                .environment(\.routeSwipeRegion, region)
                .coordinateSpace(.named(RouteSwipeRegion.coordinateSpace))
        }
        let host = UIHostingController(rootView: card(.directionsRest))
        window.rootViewController = host
        window.isHidden = false
        // Wait for the outgoing registration to disappear before accepting a new one.
        // Otherwise the old frame can satisfy the check before SwiftUI processes either update.
        func waitForRegistration(_ registered: Bool) async {
            let ready = NSPredicate { _, _ in
                MainActor.assumeIsolated {
                    registered ? !region.frame.isEmpty : region.frame.isNull
                }
            }
            let expectation = XCTNSPredicateExpectation(predicate: ready, object: nil)
            await fulfillment(of: [expectation], timeout: 5)
        }

        await waitForRegistration(true)
        let center = CGPoint(x: region.frame.midX, y: region.frame.midY)
        host.rootView = card(.large)
        await waitForRegistration(false)
        host.rootView = card(.directionsRest)
        await waitForRegistration(true)

        XCTAssertTrue(region.handleDragEnd(start: center, translation: CGSize(width: -80, height: 4)))
        XCTAssertEqual(model.selectedRouteID, second.id)
        XCTAssertFalse(region.handleDragEnd(start: center, translation: CGSize(width: 40, height: 80)))
        XCTAssertEqual(model.selectedRouteID, second.id)
        XCTAssertTrue(region.handleDragEnd(start: center, translation: CGSize(width: 80, height: 4)))
        XCTAssertEqual(model.selectedRouteID, first.id)
    }
    #endif

    func testRouteSwipeNeedsDistanceOrAFlick() {
        XCTAssertEqual(SidewaysPanRecognizer.step(translation: -40, velocity: 0), true)
        XCTAssertEqual(SidewaysPanRecognizer.step(translation: 40, velocity: 0), false)
        XCTAssertEqual(SidewaysPanRecognizer.step(translation: -12, velocity: -900), true)
        XCTAssertNil(SidewaysPanRecognizer.step(translation: -12, velocity: 900), "turned back")
        XCTAssertNil(SidewaysPanRecognizer.step(translation: 12, velocity: 100))
    }

    func testTripBarOpensOnAPullOrAFlick() {
        XCTAssertEqual(NavigationBottomBar.opens(translation: -60, predicted: -60), true)
        XCTAssertEqual(NavigationBottomBar.opens(translation: 60, predicted: 60), false)
        XCTAssertEqual(NavigationBottomBar.opens(translation: -20, predicted: -200), true)
        XCTAssertNil(NavigationBottomBar.opens(translation: -20, predicted: -40))
    }

    func testZoomedPhotoStopsAtItsEdges() {
        let screen = CGSize(width: 400, height: 800)
        XCTAssertEqual(PhotoZoom.room(fitted: CGSize(width: 400, height: 300), scale: 1, in: screen), .zero)
        XCTAssertEqual(PhotoZoom.room(fitted: CGSize(width: 400, height: 300), scale: 3, in: screen), CGSize(width: 400, height: 50))
        XCTAssertEqual(PhotoZoom.held(CGSize(width: 900, height: -90), within: CGSize(width: 400, height: 50)), CGSize(width: 400, height: -50))
    }

    // MARK: Indoors

    func testTwinsAreFoundAsBefore() {
        func poi(_ id: String, _ name: String, _ latitude: Double) -> IndoorPOI {
            IndoorPOI(id: id, name: name, category: .shop, level: 1,
                      coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: -73.78), additionalLevels: [1])
        }
        let mapped = [poi("far", "Hudson", 40.6410), poi("near", "Hudson", 40.6403), poi("other", "Eataly", 40.6400)]
        XCTAssertEqual(IndoorViewModel.mappedTwin(of: poi("a", "Hudson", 40.6400), among: mapped)?.id, "near")
        XCTAssertNil(IndoorViewModel.mappedTwin(of: poi("a", "Hudson", 40.6390), among: mapped))
        // As a whole plan is matched: by name first, a gate without its terminal.
        let named = IndoorViewModel.twinsByName(mapped + [poi("gate", "Gate 1 · Terminal 7", 40.6400)])
        XCTAssertEqual(named[IndoorViewModel.nameKey("HUDSON")]?.map(\.id), ["far", "near"])
        XCTAssertEqual(named[IndoorViewModel.nameKey("Gate 1")]?.map(\.id), ["gate"])
        XCTAssertEqual(IndoorViewModel.deduplicated([poi("1", "–", 40.64), poi("2", "–", 40.64)]).count, 2, "no name to compare")
        XCTAssertEqual(IndoorViewModel.deduplicated([poi("1", "Hudson", 40.6400), poi("2", "Hudson", 40.64005), poi("3", "Hudson", 40.6403)]).map(\.id), ["1", "3"])
    }

    /// 60 m due north, by the measure the app uses, is never ruled out by latitude alone.
    func testLatitudeCheckNeverRulesOutANearPair() {
        for latitude in stride(from: -80.0, through: 80, by: 10) {
            let a = CLLocationCoordinate2D(latitude: latitude, longitude: 10)
            var b = a
            while IndoorViewModel.metres(from: a, to: b) < 60 { b.latitude += 0.000005 }
            b.latitude -= 0.000005
            XCTAssertTrue(IndoorViewModel.isWithin(60, a, b))
        }
    }
}
