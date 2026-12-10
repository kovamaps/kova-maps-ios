import CoreLocation
import MapboxMaps
import MapKit
import XCTest
@testable import Waypoint

final class MapboxTapSelectionTests: XCTestCase {
    private let square = Geometry.polygon(Polygon([[
        CLLocationCoordinate2D(latitude: 40.0, longitude: -74.0),
        CLLocationCoordinate2D(latitude: 40.0, longitude: -73.0),
        CLLocationCoordinate2D(latitude: 41.0, longitude: -73.0),
        CLLocationCoordinate2D(latitude: 41.0, longitude: -74.0),
        CLLocationCoordinate2D(latitude: 40.0, longitude: -74.0),
    ]]))

    func testLandmarkOpensAtItsPointWithItsName() throws {
        let at = CLLocationCoordinate2D(latitude: 40.7484, longitude: -73.9857)
        let item = try XCTUnwrap(MapboxTapSelection.landmarkItem(name: " Empire State Building ", shortName: nil,
                                                                 geometry: .point(Point(at))))
        XCTAssertEqual(item.name, "Empire State Building")
        XCTAssertEqual(item.location.coordinate.latitude, at.latitude, accuracy: 1e-9)
    }

    func testLandmarkFallsBackToShortNameAndNeedsOne() {
        XCTAssertEqual(MapboxTapSelection.landmarkItem(name: "  ", shortName: "ESB", geometry: square)?.name, "ESB")
        XCTAssertNil(MapboxTapSelection.landmarkItem(name: nil, shortName: nil, geometry: square))
    }

    func testLandmarkOutlineOpensAtItsMiddle() throws {
        let item = try XCTUnwrap(MapboxTapSelection.landmarkItem(name: "Park", shortName: nil, geometry: square))
        XCTAssertEqual(item.location.coordinate.latitude, 40.5, accuracy: 1e-9)
        XCTAssertEqual(item.location.coordinate.longitude, -73.5, accuracy: 1e-9)
    }

    func testVenueSlabOpensItsNamedVenue() throws {
        let item = try XCTUnwrap(MapboxTapSelection.venueItem(properties: ["role": .string("slab"), "name": .string("Atlantic Terminal")],
                                                              geometry: square))
        XCTAssertEqual(item.name, "Atlantic Terminal")
        XCTAssertEqual(item.location.coordinate.latitude, 40.5, accuracy: 1e-9)
    }

    func testUnnamedVenueSlabLetsTheTapThrough() {
        XCTAssertNil(MapboxTapSelection.venueItem(properties: ["role": .string("slab")], geometry: square))
    }

    /// A loaded list blocks a building or venue only right at one of its pins, not everywhere.
    func testOnlyANearMissOnAResultPinBlocksATap() {
        let screen = CGRect(x: 0, y: 0, width: 402, height: 874)
        let pins = [CGPoint(x: 100, y: 100), CGPoint(x: 300, y: 500)]
        XCTAssertTrue(MapboxTapSelection.isNearPin(CGPoint(x: 110, y: 112), pins: pins, visible: screen))
        XCTAssertFalse(MapboxTapSelection.isNearPin(CGPoint(x: 200, y: 300), pins: pins, visible: screen))
        XCTAssertFalse(MapboxTapSelection.isNearPin(CGPoint(x: 110, y: 112), pins: [], visible: screen))
        // An off-screen pin comes back from Mapbox as about (-1,-1): not one to miss.
        XCTAssertFalse(MapboxTapSelection.isNearPin(CGPoint(x: 5, y: 5), pins: [CGPoint(x: -1, y: -1)], visible: screen))
    }

    /// A building tap goes: near a pin, then the plan, then the venue, then the building.
    func testABuildingTapIsDecidedInOrder() {
        XCTAssertEqual(MapboxTapSelection.buildingTap(nearPin: true, inPlan: true, venue: "Mall"), .nearPin)
        XCTAssertEqual(MapboxTapSelection.buildingTap(nearPin: false, inPlan: true, venue: "Mall"), .plan)
        XCTAssertEqual(MapboxTapSelection.buildingTap(nearPin: false, inPlan: false, venue: "Mall"), .venue("Mall"))
        XCTAssertEqual(MapboxTapSelection.buildingTap(nearPin: false, inPlan: false, venue: nil), .building)
    }

    /// A tap doesn't cancel the building lookup its own handler just started; moving the map does.
    func testOnlyGesturesThatMoveTheMapOutdateABuildingLookup() {
        XCTAssertFalse(MapboxTapSelection.movesMap(.singleTap))
        XCTAssertTrue(MapboxTapSelection.movesMap(.pan))
        XCTAssertTrue(MapboxTapSelection.movesMap(.pinch))
    }

    func testBuildingUsesItsNameElseItsAddressElseNothing() {
        let at = CLLocationCoordinate2D(latitude: 40.68, longitude: -73.97)
        XCTAssertEqual(MapboxTapSelection.buildingItem(at: at, found: BuildingAddress(name: "Barclays Center", address: "620 Atlantic Ave", coordinate: at))?.name, "Barclays Center")
        XCTAssertEqual(MapboxTapSelection.buildingItem(at: at, found: BuildingAddress(name: " ", address: "625 Atlantic Ave", coordinate: at))?.name, "625 Atlantic Ave")
        XCTAssertNil(MapboxTapSelection.buildingItem(at: at, found: BuildingAddress(name: nil, address: nil, coordinate: at)))
        XCTAssertNil(MapboxTapSelection.buildingItem(at: at, found: nil))
    }

    /// An L: its corners average to a point in the notch, outside the building.
    private let lShape: [CLLocationCoordinate2D] = [(0, 0), (0, 3), (1, 3), (1, 1), (3, 1), (3, 0), (0, 0)]
        .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }

    func testATapInsideTheBuildingIsItsPoint() {
        let tap = CLLocationCoordinate2D(latitude: 0.5, longitude: 2.5)
        let at = MapboxTapSelection.buildingAnchor(of: .polygon(Polygon([lShape])), tappedAt: tap)
        XCTAssertEqual(at.latitude, tap.latitude)
        XCTAssertEqual(at.longitude, tap.longitude)
    }

    func testATapJustOutsideAnLLandsInsideIt() {
        // In the notch, where the corners' average also falls.
        let tap = CLLocationCoordinate2D(latitude: 2, longitude: 2)
        XCTAssertFalse(MapboxTapSelection.contains([lShape], tap))
        let at = MapboxTapSelection.buildingAnchor(of: .polygon(Polygon([lShape])), tappedAt: tap)
        XCTAssertTrue(MapboxTapSelection.contains([lShape], at), "\(at) is outside the L")
    }

    func testBuildingAnchorIsInTheTappedPartOfAMultiPolygon() {
        let east = [(0, 10), (0, 11), (1, 11), (1, 10), (0, 10)].map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        let tap = CLLocationCoordinate2D(latitude: 0.5, longitude: 10.2)
        let at = MapboxTapSelection.buildingAnchor(of: .multiPolygon(MultiPolygon([[lShape], [east]])), tappedAt: tap)
        XCTAssertTrue(MapboxTapSelection.contains([east], at))
    }

    func testBuildingAnchorAvoidsACourtyard() {
        let outer = [(0, 0), (0, 3), (3, 3), (3, 0), (0, 0)].map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        let court = [(1, 1), (2, 1), (2, 2), (1, 2), (1, 1)].map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        // Tapped in the courtyard itself (a hit radius can do that).
        let at = MapboxTapSelection.buildingAnchor(of: .polygon(Polygon([outer, court])), tappedAt: .init(latitude: 1.5, longitude: 1.5))
        XCTAssertTrue(MapboxTapSelection.contains([outer, court], at), "\(at) is in the courtyard")
    }

    func testATapOutsideEveryPartLandsInTheNearestOne() {
        let east = [(0, 10), (0, 11), (1, 11), (1, 10), (0, 10)].map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        // Just west of the east block, far from the L.
        let tap = CLLocationCoordinate2D(latitude: 0.5, longitude: 9.9)
        let at = MapboxTapSelection.buildingAnchor(of: .multiPolygon(MultiPolygon([[lShape], [east]])), tappedAt: tap)
        XCTAssertTrue(MapboxTapSelection.contains([east], at), "\(at) is not in the nearest part")
    }

    /// A 10 m square building in Brooklyn: at real coordinates the old sums lost its area.
    private let brooklyn10m: [CLLocationCoordinate2D] = {
        let lat = 40.682_6, lon = -73.975_4
        let dLat = 10 / 111_320.0, dLon = 10 / (111_320.0 * cos(lat * .pi / 180))
        return [(0, 0), (0, 1), (1, 1), (1, 0), (0, 0)]
            .map { CLLocationCoordinate2D(latitude: lat + $0.0 * dLat, longitude: lon + $0.1 * dLon) }
    }()

    func testA10MetreBuildingHasAnInteriorPointAtRealScale() throws {
        let point = try XCTUnwrap(MapboxTapSelection.interiorPoint(of: [brooklyn10m]))
        XCTAssertTrue(MapboxTapSelection.contains([brooklyn10m], point))
        // Its middle, to well under a metre.
        let middle = CLLocation(latitude: (brooklyn10m[0].latitude + brooklyn10m[2].latitude) / 2,
                                longitude: (brooklyn10m[0].longitude + brooklyn10m[2].longitude) / 2)
        XCTAssertLessThan(CLLocation(latitude: point.latitude, longitude: point.longitude).distance(from: middle), 0.5)
    }

    func testANearMissOnA10MetreBuildingLandsInsideIt() {
        // 3 m east of its east wall.
        let tap = CLLocationCoordinate2D(latitude: brooklyn10m[0].latitude + 5 / 111_320.0,
                                         longitude: brooklyn10m[2].longitude + 3 / (111_320.0 * cos(40.68 * .pi / 180)))
        let at = MapboxTapSelection.buildingAnchor(of: .polygon(Polygon([brooklyn10m])), tappedAt: tap)
        XCTAssertTrue(MapboxTapSelection.contains([brooklyn10m], at))
    }

    func testTheAddressCardCarriesTheFullAddress() throws {
        let at = CLLocationCoordinate2D(latitude: 40.68, longitude: -73.97)
        let item = try XCTUnwrap(MapboxTapSelection.buildingItem(at: at, found: BuildingAddress(
            name: "Barclays Center", address: "620 Atlantic Ave", coordinate: at,
            fullAddress: "620 Atlantic Ave, Brooklyn, NY 11217")))
        XCTAssertEqual(item.name, "Barclays Center")
        XCTAssertEqual(item.address?.fullAddress, "620 Atlantic Ave, Brooklyn, NY 11217")
        let place = DetailedPlace(mapItem: item, addressLine: item.address?.fullAddress)
        XCTAssertEqual(place.formattedAddress, "620 Atlantic Ave, Brooklyn, NY 11217")
    }

    func testABuildingDoesNotOpenOverACardOrOnATrip() {
        XCTAssertTrue(MapboxTapSelection.buildingOpens(hasOpenCard: false, allowsBuildingTaps: true))
        XCTAssertFalse(MapboxTapSelection.buildingOpens(hasOpenCard: true, allowsBuildingTaps: true))
        XCTAssertFalse(MapboxTapSelection.buildingOpens(hasOpenCard: false, allowsBuildingTaps: false))
    }

    func testTheVenueOpensOnlyFromOutsideItsPlan() {
        // The outline's target stops taking taps before the plan's floor starts to show.
        XCTAssertLessThanOrEqual(MapboxTapSelection.venueTapMaxZoom, IndoorPlanLayers.fadeIn.start)
    }

    func testATapBesideALongWingPicksTheWingNotTheShedNextDoor() {
        // A 100 m wing running east, and a 4 m shed south of its east end. Taps just outside
        // the wing's wall, by that end.
        let lat = 40.70, lon = -74.00
        let m = 1 / 111_320.0, mLon = 1 / (111_320.0 * cos(lat * .pi / 180))
        func box(_ south: Double, _ west: Double, _ north: Double, _ east: Double) -> [CLLocationCoordinate2D] {
            [(south, west), (south, east), (north, east), (north, west), (south, west)]
                .map { CLLocationCoordinate2D(latitude: lat + $0.0 * m, longitude: lon + $0.1 * mLon) }
        }
        let wing = box(0, 0, 20, 100)
        let shed = box(-14, 94, -10, 98)
        let tap = CLLocationCoordinate2D(latitude: lat + 23 * m, longitude: lon + 96 * mLon)
        // 3 m south of the wing's wall: nearer the shed's middle (9 m) than the wing's (48 m)…
        let tapSouth = CLLocationCoordinate2D(latitude: lat - 3 * m, longitude: lon + 96 * mLon)
        let at = MapboxTapSelection.buildingAnchor(of: .multiPolygon(MultiPolygon([[wing], [shed]])), tappedAt: tapSouth)
        // …but 3 m from the wing's wall and 7 m from the shed's: the wing.
        XCTAssertTrue(MapboxTapSelection.contains([wing], at), "\(at) is not in the wing")
        let north = MapboxTapSelection.buildingAnchor(of: .multiPolygon(MultiPolygon([[wing], [shed]])), tappedAt: tap)
        XCTAssertTrue(MapboxTapSelection.contains([wing], north))
    }

    func testAnUnknownLocationNameStillOpensItsAddress() {
        let at = CLLocationCoordinate2D(latitude: 40.68, longitude: -73.97)
        let item = MapboxTapSelection.buildingItem(at: at, found: BuildingAddress(
            name: "Unknown Location", address: "625 Atlantic Ave", coordinate: at))
        XCTAssertEqual(item?.name, "625 Atlantic Ave")
    }

    func testAVenueTargetOpensAtTheVenuesListedCentre() throws {
        let venue = KnownVenue(name: "Brookfield Place", shortName: "Brookfield Pl",
                               center: CLLocationCoordinate2D(latitude: 40.7128, longitude: -74.0155), radius: 200, kind: .mall)
        let target = VenueTapTargets.feature(venue: venue, ring: VenueTapTargets.farTarget(for: venue, outline: nil), reach: "far")
        let item = try XCTUnwrap(MapboxTapSelection.venueItem(properties: target.properties ?? [:], geometry: target.geometry!))
        XCTAssertEqual(item.name, "Brookfield Place")
        XCTAssertEqual(item.location.coordinate.latitude, venue.center.latitude, accuracy: 1e-9)
    }

    func testBuildingAnchorFallsBackToTheTap() {
        let tap = CLLocationCoordinate2D(latitude: 40.1, longitude: -73.1)
        let at = MapboxTapSelection.buildingAnchor(of: .point(Point(.init(latitude: 1, longitude: 1))), tappedAt: tap)
        XCTAssertEqual(at.latitude, tap.latitude)
        XCTAssertEqual(at.longitude, tap.longitude)
    }
}

/// A geocoder whose answer arrives when the test says, noting whether it was cancelled.
private final class HeldGeocoder: BuildingGeocoder, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<BuildingAddress?, Never>?
    private var _cancelled = false
    private var _asked = 0
    /// Fires once the lookup has started and its answer can be given.
    let installed = TestSignal()
    var cancelled: Bool { lock.withLock { _cancelled } }
    var asked: Int { lock.withLock { _asked } }

    func address(at coordinate: CLLocationCoordinate2D) async -> BuildingAddress? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.withLock { _asked += 1; self.continuation = continuation }
                installed.fire()
            }
        } onCancel: {
            lock.withLock { _cancelled = true }
        }
    }

    func answer(_ address: BuildingAddress?) {
        lock.withLock { () -> CheckedContinuation<BuildingAddress?, Never>? in
            defer { continuation = nil }
            return continuation
        }?.resume(returning: address)
    }
}

private final class MemoryKeyValueStore: KeyValueStore {
    private var storage: [String: Data] = [:]
    func data(forKey defaultName: String) -> Data? { storage[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { storage[defaultName] = value as? Data }
}

@MainActor
private final class Flag {
    var value = true
}

@MainActor
final class BuildingSelectionTests: XCTestCase {
    private let at = CLLocationCoordinate2D(latitude: 40.6826, longitude: -73.9754)

    private func model(_ geocoder: HeldGeocoder) -> SearchViewModel {
        let model = SearchViewModel()
        model.buildingGeocoder = geocoder
        // No clock in these tests: the lookup's time is up only when a test says so, so a slow
        // machine can't end one early. (Cancelled, it returns at once.)
        model.buildingLookupDeadline = { try? await Task.sleep(for: .seconds(86_400)) }
        return model
    }

    /// Taps a building and waits until its lookup is in the geocoder's hands.
    private func tap(_ model: SearchViewModel, _ geocoder: HeldGeocoder) async -> Task<Void, Never>? {
        model.selectBuilding(at: at)
        let lookup = model.buildingLookup
        await geocoder.installed.wait()
        return lookup
    }

    func testAnAddressOpensTheBuildingsCard() async {
        let geocoder = HeldGeocoder()
        let model = model(geocoder)
        let lookup = await tap(model, geocoder)
        geocoder.answer(BuildingAddress(name: nil, address: "625 Atlantic Ave", coordinate: at))
        await lookup?.value
        XCTAssertEqual(model.selectedResult?.title, "625 Atlantic Ave")
        XCTAssertEqual(model.selectedResult?.isAddress, true)
        XCTAssertEqual(model.selectedResult?.keepsCamera, true)
    }

    /// A category search started while a building's address is on its way: the late address
    /// doesn't replace the search.
    func testACategorySearchOutdatesABuildingLookup() async {
        let geocoder = HeldGeocoder()
        let model = model(geocoder)
        let lookup = await tap(model, geocoder)
        model.browseCategory(title: "Coffee", symbol: "cup.and.saucer", includedTypes: ["cafe"], near: at)
        geocoder.answer(BuildingAddress(name: nil, address: "625 Atlantic Ave", coordinate: at))
        await lookup?.value
        XCTAssertNil(model.selectedResult)
        XCTAssertEqual(model.activeCategory, "Coffee")
        model.clearCategory()
    }

    /// Typing a search while a building's address is on its way: the address doesn't land.
    func testTypingASearchOutdatesABuildingLookup() async {
        let geocoder = HeldGeocoder()
        let model = model(geocoder)
        let lookup = await tap(model, geocoder)
        model.queryText = "cof"
        geocoder.answer(BuildingAddress(name: nil, address: "625 Atlantic Ave", coordinate: at))
        await lookup?.value
        XCTAssertNil(model.selectedResult)
        XCTAssertEqual(model.queryText, "cof")
    }

    func testAMissOpensNothing() async {
        let geocoder = HeldGeocoder()
        let model = model(geocoder)
        let lookup = await tap(model, geocoder)
        geocoder.answer(nil)
        await lookup?.value
        XCTAssertNil(model.selectedResult)
    }

    func testAnUnknownLocationAnswerOpensNothing() async {
        let geocoder = HeldGeocoder()
        let model = model(geocoder)
        let lookup = await tap(model, geocoder)
        geocoder.answer(BuildingAddress(name: "Unknown Location", address: nil, coordinate: at))
        await lookup?.value
        XCTAssertNil(model.selectedResult)
        XCTAssertEqual(model.queryText, "")
    }

    func testAnAddressArrivingAfterANewerSelectionIsDropped() async {
        let geocoder = HeldGeocoder()
        let model = model(geocoder)
        let lookup = await tap(model, geocoder)
        let other = MKMapItem(location: CLLocation(latitude: 40.7, longitude: -73.9), address: nil)
        other.name = "Brooklyn Museum"
        model.selectMapItem(other)
        geocoder.answer(BuildingAddress(name: "Atlantic Terminal", address: nil, coordinate: at))
        await lookup?.value
        XCTAssertEqual(model.selectedResult?.title, "Brooklyn Museum")
        XCTAssertTrue(geocoder.cancelled, "the lookup itself is cancelled")
    }

    func testNavigationStartingDuringTheLookupDropsIt() async {
        let geocoder = HeldGeocoder()
        let model = model(geocoder)
        let routing = Flag()
        model.allowsBuildingSelection = { routing.value }
        let lookup = await tap(model, geocoder)
        // The trip starts while the geocoder still holds the answer.
        routing.value = false
        model.routeDidStart()
        geocoder.answer(BuildingAddress(name: "Atlantic Terminal", address: nil, coordinate: at))
        await lookup?.value
        XCTAssertNil(model.selectedResult)
        XCTAssertTrue(geocoder.cancelled)
    }

    func testAnAnswerLandingAsARouteStartsIsDropped() async {
        // The route began but nothing cancelled the lookup: the check before opening catches it.
        let geocoder = HeldGeocoder()
        let model = model(geocoder)
        let routing = Flag()
        model.allowsBuildingSelection = { routing.value }
        let lookup = await tap(model, geocoder)
        routing.value = false
        geocoder.answer(BuildingAddress(name: "Atlantic Terminal", address: nil, coordinate: at))
        await lookup?.value
        XCTAssertNil(model.selectedResult)
    }

    func testNoLookupDuringARoute() {
        let geocoder = HeldGeocoder()
        let model = model(geocoder)
        model.allowsBuildingSelection = { false }
        model.selectBuilding(at: at)
        XCTAssertNil(model.buildingLookup)
        XCTAssertEqual(geocoder.asked, 0)
    }

    func testATapJustAfterACardClosedLooksNothingUp() {
        let geocoder = HeldGeocoder()
        let model = model(geocoder)
        model.clearSelection()
        model.selectBuilding(at: at)
        XCTAssertNil(model.buildingLookup)
        XCTAssertEqual(geocoder.asked, 0)
    }

    /// `HeldGeocoder` ignores cancellation (it answers only when told): the lookup must still
    /// end at its deadline rather than wait for it.
    func testATimeoutAnswersAtTheDeadlineWithoutWaitingForTheGeocoder() async {
        let geocoder = HeldGeocoder()
        let model = model(geocoder)
        let timeUp = TestSignal()
        model.buildingLookupDeadline = { await timeUp.wait() }
        let lookup = await tap(model, geocoder)
        // The geocoder never answers; the deadline passes and the lookup still ends.
        timeUp.fire()
        await lookup?.value
        XCTAssertTrue(geocoder.cancelled)
        XCTAssertNil(model.selectedResult)
        geocoder.answer(BuildingAddress(name: "Late", address: nil, coordinate: at))
        XCTAssertNil(model.selectedResult)
    }

    func testABuildingsAddressCardSkipsRecents() async {
        let geocoder = HeldGeocoder()
        let model = model(geocoder)
        let before = model.recentsStore.recents.count
        let lookup = await tap(model, geocoder)
        geocoder.answer(BuildingAddress(name: nil, address: "625 Atlantic Ave", coordinate: at))
        await lookup?.value
        XCTAssertEqual(model.recentsStore.recents.count, before)
    }

    func testASavedAddressReopensAsOne() {
        let model = SearchViewModel()
        let saved = FavoritePlace(id: UUID(), title: "625 Atlantic Ave", subtitle: "", latitude: 40.68, longitude: -73.97, isAddress: true)
        model.selectFavorite(saved)
        XCTAssertEqual(model.selectedResult?.isAddress, true)
        let place = FavoritePlace(id: UUID(), title: "Brooklyn Museum", subtitle: "", latitude: 40.67, longitude: -73.96)
        model.selectFavorite(place)
        XCTAssertEqual(model.selectedResult?.isAddress, false)
    }

    func testAnOlderFavoriteWithoutTheFlagStillDecodes() throws {
        let old = Data(#"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","title":"Home","subtitle":"","latitude":1,"longitude":2}"#.utf8)
        let decoded = try JSONDecoder().decode(FavoritePlace.self, from: old)
        XCTAssertNil(decoded.isAddress)
        let roundTrip = try JSONDecoder().decode(FavoritePlace.self, from: JSONEncoder().encode(
            FavoritePlace(id: UUID(), title: "625 Atlantic Ave", subtitle: "", latitude: 1, longitude: 2, isAddress: true)))
        XCTAssertEqual(roundTrip.isAddress, true)
    }

    func testANamelessMapItemOpensNoCard() {
        let model = SearchViewModel()
        model.selectMapItem(MKMapItem(location: CLLocation(latitude: 40.7, longitude: -73.9), address: nil))
        XCTAssertNil(model.selectedResult)
        XCTAssertEqual(model.queryText, "")
    }

    func testTappingTheOpenCardsOwnPinKeepsItsCard() async {
        let geocoder = HeldGeocoder()
        let model = model(geocoder)
        let lookup = await tap(model, geocoder)
        geocoder.answer(BuildingAddress(name: nil, address: "625 Atlantic Ave", coordinate: at,
                                        fullAddress: "625 Atlantic Ave, Brooklyn, NY 11217"))
        await lookup?.value
        let shown = try? XCTUnwrap(model.selectedResult)
        // The pin drawn for it is tapped: the same place, still an address (no Google lookup),
        // with the camera left where it is.
        model.selectMapItem(shown!.mapItem)
        XCTAssertTrue(model.selectedResult?.mapItem === shown?.mapItem)
        XCTAssertEqual(model.selectedResult?.isAddress, true)
        XCTAssertEqual(model.selectedResult?.keepsCamera, true)
        XCTAssertEqual(model.queryText, "625 Atlantic Ave")
    }

    func testTheSameAddressWrittenAnotherWayIsStillTheFavorite() {
        let store = FavoritesStore(store: MemoryKeyValueStore())
        let at = CLLocationCoordinate2D(latitude: 40.6826, longitude: -73.9754)
        func result(_ full: String) -> SearchResult {
            SearchResult(mapItem: SearchViewModel.addressItem(title: "625 Atlantic Ave", address: full, coordinate: at), isAddress: true)
        }
        store.toggle(result("625 Atlantic Ave, Brooklyn, NY 11217"))
        XCTAssertTrue(store.isFavorite(result("625 Atlantic Ave, Brooklyn, NY 11217, United States")))
        store.toggle(result("625 Atlantic Ave, Brooklyn, NY 11217, United States"))
        XCTAssertTrue(store.favorites.isEmpty, "the toggle removed it rather than adding a second")
    }

    func testASavedAddressReopensWithItsStreetLine() {
        let model = SearchViewModel()
        let saved = FavoritePlace(id: UUID(), title: "625 Atlantic Ave", subtitle: "", latitude: 40.68, longitude: -73.97,
                                  isAddress: true, address: "625 Atlantic Ave, Brooklyn, NY 11217")
        model.selectFavorite(saved)
        let result = model.selectedResult
        XCTAssertEqual(result?.isAddress, true)
        XCTAssertEqual(result?.title, "625 Atlantic Ave")
        XCTAssertEqual(result?.addressLine, "625 Atlantic Ave, Brooklyn, NY 11217")
        let place = result.map { DetailedPlace(mapItem: $0.mapItem, addressLine: $0.addressLine) }
        XCTAssertEqual(place?.formattedAddress, "625 Atlantic Ave, Brooklyn, NY 11217")
    }

    func testTheSameShortAddressInTwoCitiesIsTwoFavorites() {
        let store = FavoritesStore(store: MemoryKeyValueStore())
        func address(_ full: String, _ lat: Double, _ lon: Double) -> SearchResult {
            SearchResult(mapItem: SearchViewModel.addressItem(title: "100 Main St", address: full,
                                                              coordinate: .init(latitude: lat, longitude: lon)),
                         isAddress: true)
        }
        let springfield = address("100 Main St, Springfield, IL 62701", 39.80, -89.64)
        let burlington = address("100 Main St, Burlington, VT 05401", 44.48, -73.21)
        store.toggle(springfield)
        XCTAssertTrue(store.isFavorite(springfield))
        XCTAssertFalse(store.isFavorite(burlington))
        store.toggle(burlington)
        XCTAssertEqual(store.favorites.count, 2, "the second didn't remove the first")
        XCTAssertEqual(Set(store.favorites.compactMap(\.address)),
                       ["100 Main St, Springfield, IL 62701", "100 Main St, Burlington, VT 05401"])
        // A named place called the same is not the address.
        let place = MKMapItem(location: CLLocation(latitude: 39.80, longitude: -89.64), address: nil)
        place.name = "100 Main St"
        XCTAssertFalse(store.isFavorite(SearchResult(mapItem: place)))
    }

    func testADismissDropsTheLookup() async {
        let geocoder = HeldGeocoder()
        let model = model(geocoder)
        let lookup = await tap(model, geocoder)
        model.cancelBuildingLookup()
        geocoder.answer(BuildingAddress(name: "Atlantic Terminal", address: nil, coordinate: at))
        await lookup?.value
        XCTAssertNil(model.selectedResult)
        XCTAssertTrue(geocoder.cancelled)
    }
}
