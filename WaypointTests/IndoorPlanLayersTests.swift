import CoreLocation
import MapboxMaps
import XCTest
@testable import Waypoint

/// The floor plan as native layers: every floor in one source, the floor shown a filter, places
/// tiered by zoom, gates on top, rooms tinted by what they are.
@MainActor
final class IndoorPlanLayersTests: XCTestCase {
    private func square(_ id: Int64, kind: IndoorFeature.Kind, levels: [Double], subtype: String? = nil,
                        name: String? = nil) -> IndoorFeature {
        let ring = [(40.0, -73.0), (40.0, -72.999), (40.001, -72.999), (40.001, -73.0), (40.0, -73.0)]
            .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        return IndoorFeature(id: id, kind: kind, name: name, levels: levels, coordinates: ring, isArea: kind != .wall,
                             subtype: subtype)
    }

    private func place(_ id: String, _ category: IndoorPOI.Category, level: Double?, name: String? = nil) -> IndoorPOI {
        IndoorPOI(id: id, name: name ?? id, category: category, level: level,
                  coordinate: CLLocationCoordinate2D(latitude: 40.0005, longitude: -72.9995))
    }

    private func property(_ feature: Feature, _ key: String) -> JSONValue? { feature.properties?[key] ?? nil }

    func testEveryFloorIsInTheSourceAndTheFloorIsAFilterToken() {
        let content = IndoorPlanLayers.content(
            features: [square(1, kind: .footprint, levels: []), square(2, kind: .room, levels: [0, 1]),
                       square(3, kind: .corridor, levels: [-1])],
            pois: [place("a", .shop, level: 2), place("gate", .gate, level: nil, name: "B22")],
            isAirport: true, isDark: false, key: "k", prefix: "p")
        XCTAssertEqual(content.shapes.count, 3)
        XCTAssertEqual(content.shapes.map { property($0, "floors")?.string }, ["*", ",0,1,", ",-1,"])
        XCTAssertEqual(content.places.map { property($0, "floors")?.string }, [",2,", "*"])
        XCTAssertEqual(IndoorPlanLayers.floorToken(-1), ",-1,")
        XCTAssertEqual(IndoorPlanLayers.floorToken(0.5), ",0.5,")
        // ",1," is not found inside ",-1,": a floor never matches its basement twin.
        XCTAssertFalse(",-1,".contains(IndoorPlanLayers.floorToken(1)))
    }

    func testAFloorChangeCrossFadesBetweenTheTwoLayerSets() {
        var phase = IndoorPlanLayers.Phase(current: 0)
        XCTAssertTrue(phase.front)
        phase.show(1)
        XCTAssertEqual(phase.current, 1)
        XCTAssertEqual(phase.previous, 0)
        XCTAssertFalse(phase.front)
        phase.show(1)
        XCTAssertFalse(phase.front, "showing the same floor again changes nothing")
        phase.show(2)
        XCTAssertEqual(phase.previous, 1)
        XCTAssertTrue(phase.front)
    }

    func testPlacesAreTieredByWhatPeopleComeFor() {
        XCTAssertEqual(IndoorPlanLayers.Tier.of(place("s", .shop, level: 0, name: "Hudson")), .wanted)
        XCTAssertEqual(IndoorPlanLayers.Tier.of(place("r", .restroom, level: 0)), .amenities)
        XCTAssertEqual(IndoorPlanLayers.Tier.of(place("x", .service, level: 0)), .services)
        // A generic "Escalator" named like a shop is not what people browse for.
        XCTAssertEqual(IndoorPlanLayers.Tier.of(place("e", .shop, level: 0, name: "Escalator")), .amenities)
        XCTAssertLessThan(IndoorPlanLayers.Tier.wanted.minZoom, IndoorPlanLayers.Tier.amenities.minZoom)
        XCTAssertLessThan(IndoorPlanLayers.Tier.amenities.minZoom, IndoorPlanLayers.Tier.services.minZoom)
        // Gates first, then food and shops, then restrooms; a known floor before a guessed one.
        var guessed = place("g", .food, level: 0, name: "Cafe")
        guessed.floorIsGuess = true
        let ranks = [place("gate", .gate, level: 1), place("f", .food, level: 0, name: "Cafe"), guessed,
                     place("r", .restroom, level: 0)].map(IndoorPlanLayers.rank)
        XCTAssertEqual(ranks, ranks.sorted())
    }

    func testRoomsAreTintedByWhatTheyAre() {
        let palette = IndoorPlanPalette.light
        func fill(_ feature: IndoorFeature) -> String? {
            IndoorPlanLayers.shapeStyle(feature, isAirport: true, palette: palette)?.fill
        }
        XCTAssertEqual(fill(square(1, kind: .amenity, levels: [0], subtype: "restaurant")), palette.room(for: .food).fill)
        XCTAssertEqual(fill(square(2, kind: .shop, levels: [0], subtype: "clothes")), palette.room(for: .shop).fill)
        XCTAssertEqual(fill(square(3, kind: .amenity, levels: [0], subtype: "toilets")), palette.room(for: .restroom).fill)
        XCTAssertEqual(fill(square(4, kind: .room, levels: [0], name: "TSA Checkpoint 2")), palette.room(for: .security).fill)
        XCTAssertEqual(fill(square(5, kind: .room, levels: [0])), palette.plainRoom.fill)
        XCTAssertEqual(fill(square(6, kind: .corridor, levels: [0])), palette.corridor)
        XCTAssertNil(IndoorPlanLayers.shapeStyle(square(7, kind: .landside, levels: []), isAirport: true, palette: palette))
        // Every tinted category stands apart from a plain room, in both palettes.
        for palette in [IndoorPlanPalette.light, .dark] {
            for category in [IndoorPOI.Category.food, .shop, .restroom, .security, .lounge] {
                XCTAssertNotEqual(palette.room(for: category).fill, palette.plainRoom.fill)
            }
        }
    }

    func testGateTagsShowTheirFloorStateAndPlacesGetAnIcon() {
        let content = IndoorPlanLayers.content(
            features: [], pois: [place("known", .gate, level: 1, name: "A1"), place("unknown", .gate, level: nil, name: "A2"),
                                 place("cafe", .food, level: 1, name: "Starbucks")],
            isAirport: true, isDark: true, key: "k", prefix: "kova-indoor")
        let icons = content.places.compactMap { property($0, "icon")?.string }
        XCTAssertEqual(icons, ["kova-indoor-gate", "kova-indoor-gate-unfloored", "kova-indoor-disc-food-cup.and.saucer.fill"])
        XCTAssertEqual(Set(content.images.map(\.id)), Set(icons))
        XCTAssertEqual(content.places.map { property($0, "gate")?.boolean }, [true, true, false])
        // The gate's plate stretches around its text: only its middle may stretch.
        let plate = try? XCTUnwrap(content.images.first { $0.id == "kova-indoor-gate" })
        XCTAssertGreaterThan(plate?.image.capInsets.left ?? 0, 0)
    }

    func testEveryFloorModePutsPlacesOnAllFloors() {
        let content = IndoorPlanLayers.content(features: [], pois: [place("a", .parking, level: 2)], isAirport: true,
                                               isDark: false, key: "k", prefix: "kova-ground", everyFloor: true)
        XCTAssertEqual(content.places.first.flatMap { property($0, "floors")?.string }, "*")
    }

    func testContentCompareByKeyOnly() {
        let a = IndoorPlanLayers.content(features: [], pois: [place("a", .shop, level: 1)], isAirport: false,
                                         isDark: false, key: "same", prefix: "p")
        let b = IndoorPlanLayers.content(features: [], pois: [], isAirport: false, isDark: false, key: "same", prefix: "p")
        XCTAssertEqual(a, b)
        let dark = IndoorPlanLayers.content(features: [], pois: [], isAirport: false, isDark: true, key: "same", prefix: "p")
        XCTAssertNotEqual(a, dark)
    }

    func testFloorButtonStepsToTheNextFloor() {
        let levels = [-1.0, 0, 1, 2].map(IndoorLevel.init(value:))
        XCTAssertEqual(IndoorFloorButton.neighbour(of: 0, in: levels, step: 1), 1)
        XCTAssertEqual(IndoorFloorButton.neighbour(of: 0, in: levels, step: -1), -1)
        XCTAssertNil(IndoorFloorButton.neighbour(of: 2, in: levels, step: 1))
        XCTAssertNil(IndoorFloorButton.neighbour(of: -1, in: levels, step: -1))
    }

    func testAFollowingCameraStillEntersAndLeavesVenues() {
        // Following the dot, the map never settles: the live camera feed must still reach the
        // model, throttled, and at once when it crosses into or out of indoor range.
        StubURLProtocol.reset()
        StubURLProtocol.respond = { _ in #"{"elements":[]}"# }
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        let grandCentral = CLLocationCoordinate2D(latitude: 40.7527, longitude: -73.9772)
        let start = Date(timeIntervalSince1970: 1_000)
        model.cameraMoving(center: grandCentral, distance: 5_000, now: start)
        XCTAssertNil(model.browseTitle)
        model.cameraMoving(center: grandCentral, distance: 600, now: start.addingTimeInterval(0.05))
        XCTAssertEqual(model.browseTitle, "Grand Central", "crossing into range is passed on at once")
        model.cameraMoving(center: grandCentral, distance: 5_000, now: start.addingTimeInterval(0.1))
        XCTAssertNil(model.browseTitle, "and so is crossing out of it")
        model.cameraMoving(center: grandCentral, distance: 5_500, now: start.addingTimeInterval(0.15))
        model.cameraMoving(center: grandCentral, distance: 6_000, now: start.addingTimeInterval(0.6))
        XCTAssertNil(model.browseTitle)
    }

    func testPlacesAndRoomsWithNoFloorStayOffThePlan() {
        let content = IndoorPlanLayers.content(
            features: [square(1, kind: .footprint, levels: []), square(2, kind: .room, levels: []),
                       square(3, kind: .room, levels: [1])],
            pois: [place("nofloor", .shop, level: nil), place("gate", .gate, level: nil), place("cafe", .food, level: 1)],
            isAirport: true, isDark: false, key: "k", prefix: "p")
        XCTAssertEqual(content.shapes.compactMap { property($0, "floors")?.string }, ["*", ",1,"], "the outline, and the room on floor 1")
        XCTAssertEqual(content.places.compactMap { property($0, "id")?.string }, ["gate", "cafe"])
        let everywhere = IndoorPlanLayers.content(features: [], pois: [place("nofloor", .shop, level: nil)], isAirport: false,
                                                  isDark: false, key: "k", prefix: "p", everyFloor: true)
        XCTAssertEqual(everywhere.places.count, 1, "a mall with no plan names every place")
    }
}
