import CoreLocation
import MapKit
@_spi(Experimental) import MapboxMaps
import SwiftUI
import XCTest
@testable import Waypoint

final class MapboxIndoorSelectionTests: XCTestCase {
    @MainActor
    func testIndoorCardRejectsAnotherTenantAndDistantNamesake() {
        func item(_ name: String, latitude: Double = 25.9578) -> MKMapItem {
            let item = MKMapItem(location: CLLocation(latitude: latitude, longitude: -80.1425), address: nil)
            item.name = name
            return item
        }
        let selected = SearchResult(mapItem: item("Genuine Pizza"), isIndoors: true)
        let wrong = item("Sobewff")
        wrong.url = URL(string: "https://example.org")
        let card = selected.cardDetails(DetailedPlace(mapItem: wrong))
        XCTAssertEqual(card.displayName?.text, selected.title)
        XCTAssertNil(card.websiteUri)
        XCTAssertFalse(selected.acceptsDetails(name: selected.title, at: item(selected.title, latitude: 26).location.coordinate))
        XCTAssertTrue(selected.acceptsDetails(name: "GENUINE PIZZA", at: selected.coordinate))
        XCTAssertTrue(SearchResult(mapItem: wrong).acceptsDetails(name: "Other", at: nil))
    }

    private func label(name: String?, coordinate: CLLocationCoordinate2D = CLLocationCoordinate2D(latitude: 40.643, longitude: -73.781)) -> Feature {
        var feature = Feature(geometry: .point(Point(coordinate)))
        if let name { feature.properties = ["name": .string(name)] }
        return feature
    }

    func testNamedLabelPreservesItsLocationAndTrimsName() throws {
        let item = try XCTUnwrap(MapboxIndoorSelection.mapItem(for: label(name: "  Coffee Bar\n")))
        XCTAssertEqual(item.name, "Coffee Bar")
        XCTAssertEqual(item.location.coordinate.latitude, 40.643, accuracy: 0.000001)
        XCTAssertEqual(item.location.coordinate.longitude, -73.781, accuracy: 0.000001)
    }

    func testGateNameIsPreserved() {
        XCTAssertEqual(MapboxIndoorSelection.mapItem(for: label(name: "B42"))?.name, "B42")
    }

    func testUnnamedAndBlankLabelsDoNotConsumeATap() {
        XCTAssertNil(MapboxIndoorSelection.mapItem(for: label(name: nil)))
        XCTAssertNil(MapboxIndoorSelection.mapItem(for: label(name: " \n ")))
    }

    func testAnUnnamedRestroomOrLiftOpensByWhatItsBadgeShows() {
        for (type, name) in [("restrooms", "Restroom"), ("elevator", "Elevator"), ("stairs", "Stairs"), ("escalator", "Escalator")] {
            var feature = label(name: nil)
            feature.properties = ["type": .string(type)]
            XCTAssertEqual(MapboxIndoorSelection.mapItem(for: feature)?.name, name)
            feature.properties = ["type": .string(type), "name": .string(" ")]
            XCTAssertEqual(MapboxIndoorSelection.mapItem(for: feature)?.name, name)
        }
    }

    func testAWheelchairLiftIsTwoWords() {
        var feature = label(name: "Wheelchairlift")
        feature.properties = ["type": .string("wheelchairlift"), "name": .string("Wheelchairlift")]
        XCTAssertEqual(MapboxIndoorSelection.mapItem(for: feature)?.name, "Wheelchair Lift")
    }

    func testOnlyBusinessesAreLookedUp() {
        func isFacility(_ kind: String, _ type: String) -> Bool {
            MapboxIndoorSelection.isFacility(["class": .string(kind), "type": .string(type)])
        }
        for (kind, type) in [("venue_services", "restrooms"), ("connector", "elevator"), ("travel", "gates"), ("security", "security"),
                             ("travel", "baggage_carousels"), ("travel", "ticketing"), ("venue_services", "atm"), ("healthcare", "healthcare")] {
            XCTAssertTrue(isFacility(kind, type), type)
        }
        for (kind, type) in [("restaurants", "bar"), ("retail", "retail"), ("travel", "airport_lounges"), ("travel", "lodging"), ("services", "salons_and_spas")] {
            XCTAssertFalse(isFacility(kind, type), type)
        }
        XCTAssertFalse(MapboxIndoorSelection.isFacility(["class": .string("travel"), "type": .string("travel"), "name": .string("Primeclass Lounge")]))
        // Our own plan's, by the same rule.
        func own(_ category: IndoorPOI.Category, _ hint: String?) -> Bool {
            IndoorPOI(id: "", name: "", category: category, level: nil, coordinate: .init(), hint: hint).isFacility
        }
        for hint in ["elevator", "atm", "dog_toilet"] { XCTAssertTrue(own(.service, hint), hint) }
        XCTAssertTrue(own(.gate, nil))
        // Apple's word for a cash machine, whatever category a mapped twin gave it; a bank isn't one.
        for category in [IndoorPOI.Category.service, .shop, .other] { XCTAssertTrue(own(category, "MKPOICategoryATM"), category.rawValue) }
        XCTAssertFalse(own(.service, "MKPOICategoryBank"))
        XCTAssertFalse(own(.service, "salon"))
        XCTAssertFalse(own(.food, nil))
    }

    /// A tap in the terminal keeps the zoom and puts the place in the map above its card.
    @MainActor
    func testATappedPlaceStaysInsideAndClearOfItsCard() {
        let place = CLLocationCoordinate2D(latitude: 40.696, longitude: -74.177)
        let camera = MapCamera(centerCoordinate: place, distance: 300, heading: 90, pitch: 0)
        let uncovered = MapViewModel.centre(showing: place, camera: camera)
        XCTAssertEqual(uncovered.latitude, place.latitude, accuracy: 1e-9)
        let centre = MapViewModel.centre(showing: place, camera: camera, bottom: 0.6)
        XCTAssertEqual(centre.latitude, place.latitude, accuracy: 1e-5, "facing east, down the screen is west")
        XCTAssertEqual(IndoorViewModel.metres(from: centre, to: place), 0.3 * 300 * 2 * tan(.pi / 8), accuracy: 0.5)
        XCTAssertLessThan(centre.longitude, place.longitude)
        // Beside a card docked on the left, facing east: the centre moves north, by half the card.
        let beside = MapViewModel.centre(showing: place, camera: camera, left: 0.8)
        XCTAssertGreaterThan(beside.latitude, place.latitude)
        XCTAssertEqual(IndoorViewModel.metres(from: beside, to: place), 0.4 * 300 * 2 * tan(.pi / 8), accuracy: 0.5)
        XCTAssertLessThan(MapViewModel.centre(showing: place, camera: camera, left: -0.8).latitude, place.latitude, "docked on the right")
        // Tilted, project the place back through the camera: the same spot on the screen.
        let tilted = MapCamera(centerCoordinate: place, distance: 300, heading: 0, pitch: 55)
        let back = IndoorViewModel.metres(from: MapViewModel.centre(showing: place, camera: tilted, bottom: 0.6), to: place)
        let tilt = 55 * Double.pi / 180
        XCTAssertEqual(300 * back * cos(tilt) / (300 + back * sin(tilt)), 0.3 * 300 * 2 * tan(.pi / 8), accuracy: 0.5)
    }

    @MainActor
    func testAFacilitysCardNeedsNoLookupAndIsNoRecent() async {
        let item = MKMapItem(location: CLLocation(latitude: 40.696, longitude: -74.177), address: nil)
        item.name = "Restroom"
        let model = PlaceDetailViewModel()
        await model.load(for: SearchResult(mapItem: item, isIndoors: true, isFacility: true))
        XCTAssertEqual(model.place?.displayName?.text, "Restroom")
        XCTAssertNil(model.place?.websiteUri)
        let search = SearchViewModel()
        let before = search.recentsStore.recents.map(\.id)
        search.selectMapItem(item, isIndoors: true, isFacility: true)
        XCTAssertEqual(search.selectedResult?.isFacility, true)
        XCTAssertEqual(search.recentsStore.recents.map(\.id), before)
    }

    func testInvalidCoordinatesAndNonPointFeaturesAreRejected() {
        XCTAssertNil(MapboxIndoorSelection.mapItem(for: label(name: "Shop", coordinate: CLLocationCoordinate2D(latitude: 100, longitude: 0))))
        var feature = Feature(geometry: .lineString(LineString([
            CLLocationCoordinate2D(latitude: 40.643, longitude: -73.781),
            CLLocationCoordinate2D(latitude: 40.644, longitude: -73.781)
        ])))
        feature.properties = ["name": .string("Concourse")]
        XCTAssertNil(MapboxIndoorSelection.mapItem(for: feature))
        feature.geometry = nil
        XCTAssertNil(MapboxIndoorSelection.mapItem(for: feature))
    }
}
