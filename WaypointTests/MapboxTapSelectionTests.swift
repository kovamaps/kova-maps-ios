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

    func testSlabCarriesTheVenueName() {
        let ring = [(40.0, -74.0), (40.0, -73.999), (40.001, -73.999), (40.001, -74.0), (40.0, -74.0)]
            .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        let outline = IndoorFeature(id: 1, kind: .footprint, name: "Atlantic Center", levels: [0], coordinates: ring, isArea: true)
        // Named after the venue, not after its largest outline (the Oculus, not Chambers Street).
        let slab = IndoorPlanLayers.venueFeatures([outline], name: "Atlantic Terminal").first { $0.properties?["role"]??.string == "slab" }
        XCTAssertEqual(slab?.properties?["name"]??.string, "Atlantic Terminal")
        let unnamed = IndoorPlanLayers.venueFeatures([outline]).first { $0.properties?["role"]??.string == "slab" }
        XCTAssertNil(unnamed?.properties?["name"] ?? nil)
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

    /// On every screen, from an iPhone SE to an iPad, and at every latitude the app is used at,
    /// the outline has a full zoom level of taps after the plan loads before it is entered.
    func testTheVenueOutlineIsReachableOnEveryScreenAndLatitude() {
        for latitude in [40.71, 25.76, 1.35, 59.33] {          // NYC, Miami, Singapore, Stockholm
            for height in [667.0, 812, 874, 932, 956, 1366] {   // SE ... Pro Max, iPad
                let load = IndoorPlanLayers.loadZoom(latitude: latitude, height: height)
                XCTAssertFalse(IndoorPlanLayers.isEntered(drawsPlan: true, zoom: load, loadZoom: load),
                               "entered on arrival at \(latitude), \(height)pt")
                XCTAssertFalse(IndoorPlanLayers.isEntered(drawsPlan: true, zoom: load + 0.99, loadZoom: load))
                XCTAssertTrue(IndoorPlanLayers.isEntered(drawsPlan: true, zoom: max(load + 1, 16.0), loadZoom: load))
            }
        }
    }

    func testAPlanNotDrawnIsNeverEntered() {
        XCTAssertFalse(IndoorPlanLayers.isEntered(drawsPlan: false, zoom: 20, loadZoom: 15))
    }

    func testAPlaceholderNameLosesToTheAddress() {
        let at = CLLocationCoordinate2D(latitude: 40.68, longitude: -73.97)
        let item = MapboxTapSelection.buildingItem(at: at, found: BuildingAddress(
            name: "Unknown Location", address: "625 Atlantic Ave", coordinate: at))
        XCTAssertEqual(item?.name, "625 Atlantic Ave")
    }

    func testANearZeroAreaOutlineFallsBackToTheTap() {
        // A sliver: three corners in a line.
        let line = [(40.0, -73.0), (40.0, -72.9999), (40.0, -72.9998), (40.0, -73.0)]
            .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        let tap = CLLocationCoordinate2D(latitude: 40.00001, longitude: -72.99995)
        let at = MapboxTapSelection.buildingAnchor(of: .polygon(Polygon([line])), tappedAt: tap)
        XCTAssertEqual(at.latitude, tap.latitude)
        XCTAssertEqual(at.longitude, tap.longitude)
    }

    /// A long wing whose middle is far off, and a small block whose middle is near but whose
    /// wall is further: the tap goes to the wing it is right at.
    func testANearMissGoesToThePartWhoseWallIsNearest() {
        let wing = [(0, 0), (0, 10), (0.2, 10), (0.2, 0), (0, 0)].map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        let block = [(0.6, 0.6), (0.6, 1.0), (1.0, 1.0), (1.0, 0.6), (0.6, 0.6)].map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        let tap = CLLocationCoordinate2D(latitude: 0.25, longitude: 0.8)
        let at = MapboxTapSelection.buildingAnchor(of: .multiPolygon(MultiPolygon([[wing], [block]])), tappedAt: tap)
        XCTAssertTrue(MapboxTapSelection.contains([wing], at), "\(at) is not in the wing")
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
    /// Fires once a late answer has come back out of the lookup.
    let returned = TestSignal()
    var cancelled: Bool { lock.withLock { _cancelled } }
    var asked: Int { lock.withLock { _asked } }

    func address(at coordinate: CLLocationCoordinate2D) async -> BuildingAddress? {
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.withLock { _asked += 1; self.continuation = continuation }
                installed.fire()
            }
        } onCancel: {
            lock.withLock { _cancelled = true }
        }
        returned.fire()
        return answer
    }

    func answer(_ address: BuildingAddress?) {
        lock.withLock { () -> CheckedContinuation<BuildingAddress?, Never>? in
            defer { continuation = nil }
            return continuation
        }?.resume(returning: address)
    }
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
        let deadline = TestSignal()
        model.buildingDeadline = { _ in await deadline.wait() }
        let lookup = await tap(model, geocoder)
        // The time is up; the geocoder still hasn't answered, and the lookup ends anyway.
        deadline.fire()
        await lookup?.value
        XCTAssertTrue(geocoder.cancelled)
        XCTAssertNil(model.selectedResult)
        // Its late answer comes out and changes nothing.
        geocoder.answer(BuildingAddress(name: "Late", address: nil, coordinate: at))
        await geocoder.returned.wait()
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

    func testTappingTheSelectedPinKeepsItsCard() async {
        let geocoder = HeldGeocoder()
        let model = model(geocoder)
        let lookup = await tap(model, geocoder)
        geocoder.answer(BuildingAddress(name: nil, address: "625 Atlantic Ave", coordinate: at))
        await lookup?.value
        let card = try? XCTUnwrap(model.selectedResult)
        model.selectMapItem(card!.mapItem)
        XCTAssertEqual(model.selectedResult?.id, card?.id)
        XCTAssertEqual(model.selectedResult?.isAddress, true)
    }

    func testASavedAddressKeepsItsFullAddressAndPlace() {
        let model = SearchViewModel()
        let saved = FavoritePlace(id: UUID(), title: "100 Main St", subtitle: "", latitude: 40.68, longitude: -73.97,
                                  isAddress: true, address: "100 Main St, Brooklyn, NY 11201")
        model.selectFavorite(saved)
        XCTAssertEqual(model.selectedResult?.mapItem.address?.fullAddress, "100 Main St, Brooklyn, NY 11201")
        XCTAssertEqual(model.selectedResult?.isAddress, true)
    }

    func testTwoMainStreetsInTwoTownsAreTwoFavorites() {
        func result(_ lat: Double) -> SearchResult {
            let item = MKMapItem(location: CLLocation(latitude: lat, longitude: -73.97), address: nil)
            item.name = "100 Main St"
            return SearchResult(mapItem: item, isAddress: true)
        }
        let saved = FavoritePlace(id: UUID(), title: "100 Main St", subtitle: "", latitude: 40.68, longitude: -73.97, isAddress: true)
        XCTAssertTrue(FavoritesStore.matches(saved, result(40.68)))
        XCTAssertFalse(FavoritesStore.matches(saved, result(41.2)))
    }

    func testANamelessMapItemOpensNoCard() {
        let model = SearchViewModel()
        model.selectMapItem(MKMapItem(location: CLLocation(latitude: 40.7, longitude: -73.9), address: nil))
        XCTAssertNil(model.selectedResult)
        XCTAssertEqual(model.queryText, "")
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

/// A unit two floors high is two shops, one above the other.
@MainActor
final class FloorTenantTests: XCTestCase {
    private let ring = [(40.0, -73.0), (40.0, -72.999), (40.001, -72.999), (40.001, -73.0), (40.0, -73.0)]
        .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }

    private func shop(_ id: String, level: Double) -> IndoorPOI {
        IndoorPOI(id: id, name: id, category: .shop, level: level,
                  coordinate: CLLocationCoordinate2D(latitude: 40.0005, longitude: -72.9995))
    }

    func testEachFloorOfAUnitOpensItsOwnTenant() {
        let unit = IndoorFeature(id: 7, kind: .room, name: nil, levels: [0, 1, 2], coordinates: ring, isArea: true)
        let content = IndoorPlanLayers.content(features: [unit], pois: [shop("ground", level: 0), shop("upstairs", level: 1)],
                                               isAirport: false, isDark: false, key: "k", prefix: "p")
        let shape = content.shapes.first { $0.identifier == .string("7") }
        XCTAssertEqual(shape?.properties?[IndoorPlanLayers.tenantKey(0)]??.string, "ground")
        XCTAssertEqual(shape?.properties?[IndoorPlanLayers.tenantKey(1)]??.string, "upstairs")
        // Its third floor has no shop: nothing to open there.
        XCTAssertNil(shape?.properties?[IndoorPlanLayers.tenantKey(2)] ?? nil)
    }
}
