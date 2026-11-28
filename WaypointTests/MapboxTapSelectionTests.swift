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
    var cancelled: Bool { lock.withLock { _cancelled } }
    var asked: Int { lock.withLock { _asked } }

    func address(at coordinate: CLLocationCoordinate2D) async -> BuildingAddress? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.withLock { _asked += 1; self.continuation = continuation }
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

    func waitUntilAsked() async {
        while asked == 0 { await Task.yield() }
    }
}

@MainActor
final class BuildingSelectionTests: XCTestCase {
    private let at = CLLocationCoordinate2D(latitude: 40.6826, longitude: -73.9754)

    /// Long enough for the lookup's task, its timeout race and the hop back to the main actor.
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(200))
    }

    func testAnAddressOpensTheBuildingsCard() async {
        let model = SearchViewModel()
        let geocoder = HeldGeocoder()
        model.buildingGeocoder = geocoder
        model.selectBuilding(at: at)
        await geocoder.waitUntilAsked()
        geocoder.answer(BuildingAddress(name: nil, address: "625 Atlantic Ave", coordinate: at))
        await settle()
        XCTAssertEqual(model.selectedResult?.title, "625 Atlantic Ave")
    }

    func testAMissOpensNothing() async {
        let model = SearchViewModel()
        let geocoder = HeldGeocoder()
        model.buildingGeocoder = geocoder
        model.selectBuilding(at: at)
        await geocoder.waitUntilAsked()
        geocoder.answer(nil)
        await settle()
        XCTAssertNil(model.selectedResult)
    }

    func testAnAddressArrivingAfterANewerSelectionIsDropped() async {
        let model = SearchViewModel()
        let geocoder = HeldGeocoder()
        model.buildingGeocoder = geocoder
        model.selectBuilding(at: at)
        await geocoder.waitUntilAsked()
        let other = MKMapItem(location: CLLocation(latitude: 40.7, longitude: -73.9), address: nil)
        other.name = "Brooklyn Museum"
        model.selectMapItem(other)
        geocoder.answer(BuildingAddress(name: "Atlantic Terminal", address: nil, coordinate: at))
        await settle()
        XCTAssertEqual(model.selectedResult?.title, "Brooklyn Museum")
        XCTAssertTrue(geocoder.cancelled, "the lookup itself is cancelled")
    }

    func testATapJustAfterACardClosedLooksNothingUp() async {
        let model = SearchViewModel()
        let geocoder = HeldGeocoder()
        model.buildingGeocoder = geocoder
        model.clearSelection()
        model.selectBuilding(at: at)
        await settle()
        XCTAssertEqual(geocoder.asked, 0)
    }

    func testALookupThatTakesTooLongIsGivenUp() async throws {
        let model = SearchViewModel()
        let geocoder = HeldGeocoder()
        model.buildingGeocoder = geocoder
        model.buildingLookupTimeout = .milliseconds(50)
        model.selectBuilding(at: at)
        await geocoder.waitUntilAsked()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(geocoder.cancelled)
        geocoder.answer(BuildingAddress(name: "Late", address: nil, coordinate: at))
        await settle()
        XCTAssertNil(model.selectedResult)
    }

    func testABuildingsAddressCardSkipsGoogleAndRecents() async {
        let model = SearchViewModel()
        let geocoder = HeldGeocoder()
        model.buildingGeocoder = geocoder
        let before = model.recentsStore.recents.count
        model.selectBuilding(at: at)
        await geocoder.waitUntilAsked()
        geocoder.answer(BuildingAddress(name: nil, address: "625 Atlantic Ave", coordinate: at))
        await settle()
        XCTAssertEqual(model.selectedResult?.isAddress, true)
        XCTAssertEqual(model.selectedResult?.keepsCamera, true)
        XCTAssertEqual(model.recentsStore.recents.count, before)
    }

    func testANamelessMapItemOpensNoCard() {
        let model = SearchViewModel()
        model.selectMapItem(MKMapItem(location: CLLocation(latitude: 40.7, longitude: -73.9), address: nil))
        XCTAssertNil(model.selectedResult)
        XCTAssertEqual(model.queryText, "")
    }

    func testADismissOrTeardownDropsTheLookup() async {
        let model = SearchViewModel()
        let geocoder = HeldGeocoder()
        model.buildingGeocoder = geocoder
        model.selectBuilding(at: at)
        await geocoder.waitUntilAsked()
        model.cancelBuildingLookup()
        geocoder.answer(BuildingAddress(name: "Atlantic Terminal", address: nil, coordinate: at))
        await settle()
        XCTAssertNil(model.selectedResult)
        XCTAssertTrue(geocoder.cancelled)
    }
}
