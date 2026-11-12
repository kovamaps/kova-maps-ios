import CoreLocation
import XCTest
@testable import Waypoint

/// A venue with no floor plan names its places straight on the map.
@MainActor
final class VenuePlacesTests: XCTestCase {
    private func poi(_ name: String, _ category: IndoorPOI.Category, lat: Double = 28.4734, lon: Double = -81.4666) -> IndoorPOI {
        IndoorPOI(id: name, name: name, category: category, level: nil,
                  coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon))
    }

    func testRidesAndShowsAreAttractions() {
        typealias P = IndoorPOI
        XCTAssertEqual(P.category(appleRawCategory: "MKPOICategoryAmusementPark", name: "Hollywood Rip Ride Rockit"), .attraction)
        XCTAssertEqual(P.category(appleRawCategory: "MKPOICategoryMovieTheater", name: "Universal Cinemark"), .attraction)
        XCTAssertEqual(P.category(appleRawCategory: "MKPOICategoryMiniGolf", name: "Hollywood Drive-In Golf"), .attraction)
        XCTAssertEqual(P.category(appleRawCategory: "MKPOICategoryRestaurant", name: "Antojitos"), .food)
        XCTAssertEqual(P.category(appleRawCategory: "MKPOICategoryStore", name: "Universal Studios Store"), .shop)
        XCTAssertTrue(poi("Blue Man Group", .attraction).isProminent)
        XCTAssertEqual(P.Category.attraction.title, "Rides & Attractions")
    }

    func testNamesWhatPeopleComeForAndHoldsServicesUntilClose() {
        let places = [
            poi("Antojitos", .food, lat: 28.4734), poi("Rip Ride Rockit", .attraction, lat: 28.4744),
            poi("Universal Store", .shop, lat: 28.4754), poi("ATM", .service, lat: 28.4764),
            poi("Restroom", .restroom, lat: 28.4774),
        ]
        let far = IndoorViewModel.venueLabels(places, cameraDistance: 600)
        XCTAssertEqual(Set((far.badges + far.dots).map(\.name)), ["Antojitos", "Rip Ride Rockit", "Universal Store"])
        XCTAssertTrue(far.badges.contains { $0.name == "Rip Ride Rockit" })
        let close = IndoorViewModel.venueLabels(places, cameraDistance: 200)
        XCTAssertEqual((close.badges + close.dots).count, 5)
    }

    func testSearchesTheVenueItselfBetweenAPlazaAndAPark() {
        func halfSide(_ radius: Double) -> Double {
            let venue = KnownVenue(name: "V", shortName: "V", center: CLLocationCoordinate2D(latitude: 28, longitude: -81),
                                   radius: radius, kind: .other)
            let area = IndoorViewModel.venueSearchArea(for: venue)
            XCTAssertEqual(area.center.latitude, 28)
            let lats = area.boundary.map(\.latitude)
            return (lats.max()! - lats.min()!) / 2 * 111_320
        }
        XCTAssertEqual(halfSide(291), 291, accuracy: 1)     // CityWalk: its own size
        XCTAssertEqual(halfSide(60), 150, accuracy: 1)      // never smaller than a plaza
        XCTAssertEqual(halfSide(2_500), 800, accuracy: 1)   // never the whole airfield
    }

    /// Outside any venue: storefronts are fetched a square at a time, only at street zoom.
    func testStreetPlacesLoadAtStreetZoomOnlyAndClearWhenLeaving() async throws {
        actor Calls { var count = 0; func add() { count += 1 } }
        let calls = Calls()
        let model = StreetPlacesViewModel(search: { center, _ in
            await calls.add()
            return [IndoorPOI(id: "p\(center.latitude),\(center.longitude)", name: "Cafe", category: .food, level: nil, coordinate: center)]
        })
        let here = CLLocationCoordinate2D(latitude: 28.5383, longitude: -81.3792)
        model.cameraChanged(center: here, distance: 2_000, enabled: true)     // too far out
        model.cameraChanged(center: here, distance: 300, enabled: false)      // in a venue, on a trip
        try await Task.sleep(for: .milliseconds(80))
        var count = await calls.count
        XCTAssertEqual(count, 0)
        XCTAssertTrue(model.places.isEmpty)

        model.cameraChanged(center: here, distance: 300, enabled: true)
        try await Task.sleep(for: .milliseconds(150))
        count = await calls.count
        XCTAssertEqual(count, 1)                                              // the square under the map
        XCTAssertEqual(model.places.count, 1)
        // The allowance: a second search inside the gap is not sent.
        model.cameraChanged(center: here, distance: 300, enabled: true)
        try await Task.sleep(for: .milliseconds(80))
        count = await calls.count
        XCTAssertEqual(count, 1)
        // A map left standing still goes on to its neighbours once the gap has passed.
        try await Task.sleep(for: .milliseconds(Int(StreetPlacesViewModel.minimumGap * 1000) + 300))
        count = await calls.count
        XCTAssertGreaterThanOrEqual(count, 2)

        model.cameraChanged(center: here, distance: 5_000, enabled: true)
        XCTAssertTrue(model.places.isEmpty)
    }

    func testTheSameShopFromTwoSearchesIsNamedOnce() {
        let a = poi("Kres Chophouse", .food, lat: 28.54050), b = poi("KRES Chophouse", .food, lat: 28.54060)
        let far = poi("Kres Chophouse", .food, lat: 28.55000)
        var twin = b; twin = IndoorPOI(id: "other", name: b.name, category: b.category, level: nil, coordinate: b.coordinate)
        XCTAssertEqual(StreetPlacesViewModel.merged([a, twin, far]).count, 2)
    }

    func testStreetSquaresTileAndSearchReachesTheCorners() {
        let cell = StreetPlacesViewModel.Cell(CLLocationCoordinate2D(latitude: 28.5383, longitude: -81.3792))
        XCTAssertEqual(cell.block.count, 9)
        XCTAssertTrue(cell.block.contains(cell))
        XCTAssertEqual(StreetPlacesViewModel.Cell(cell.center), cell)
        let halfDiagonal = StreetPlacesViewModel.cellSize * 111_320 * 0.5 * 2.0.squareRoot()
        XCTAssertGreaterThanOrEqual(StreetPlacesViewModel.searchRadius, halfDiagonal)
    }
}
