import CoreLocation
import MapboxMaps
import SwiftUI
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

    /// Southdale, Ridgedale: only points inside, and still a floor under them on every level.
    func testAPointOnlyMallStandsOnItsBuildingsFloorPlate() throws {
        let outline = square(1, kind: .footprint, levels: [], subtype: "mall")
        for isDark in [false, true] {
            let content = IndoorPlanLayers.content(features: [outline], pois: [place("Ulta", .shop, level: 0), place("Gap", .shop, level: 1)],
                                                   isAirport: false, isDark: isDark, key: "k", prefix: "p")
            let plate = try XCTUnwrap(content.shapes.first)
            XCTAssertEqual(content.shapes.count, 1, "no store walls are made up")
            XCTAssertEqual(property(plate, "fill")?.string, (isDark ? IndoorPlanPalette.dark : .light).footprint)
            XCTAssertEqual(property(plate, "floors")?.string, IndoorPlanLayers.everyFloor)
            XCTAssertEqual(content.venue.compactMap { property($0, "role")?.string }, ["mask", "slab"])
            XCTAssertEqual(content.places.count, 2)
        }
    }

    /// Oakbrook Center's outline is the property, streets and garages included: never a floor.
    func testAMallsPropertyLineIsNotAFloorPlate() {
        var site = square(1, kind: .footprint, levels: [], subtype: "mall")
        site.isSite = true
        func plan(_ features: [IndoorFeature], buildings: [IndoorFeature] = []) -> IndoorPlanLayers.Content {
            IndoorPlanLayers.content(features: features, pois: [place("Ulta", .shop, level: 0)], isAirport: false, isDark: false,
                                     buildings: buildings, key: "k", prefix: "p")
        }
        let bare = plan([site])
        XCTAssertTrue(bare.venue.isEmpty)
        XCTAssertEqual(bare.shapes.map { property($0, "fill")?.string }, ["rgba(208,221,239,0.4)"])
        // Aventura and Woodfield: the building mapped inside the line is the floor.
        let nested = plan([site, square(2, kind: .room, levels: [0])], buildings: [square(3, kind: .footprint, levels: [], subtype: "mall")])
        XCTAssertTrue(nested.venue.isEmpty)
        let plates = nested.shapes.filter { property($0, "fill")?.string == IndoorPlanPalette.light.footprint }
        XCTAssertEqual(plates.count, 1)
        XCTAssertEqual(plates.first.flatMap { property($0, "context")?.boolean }, true, "the plate takes no taps")
    }

    /// Easton Town Center: stores mapped as units, none of the buildings, and streets between them (#211).
    func testAnOpenAirMallsPropertyIsNotAFloorWhereOnlyItsStoresAreMapped() {
        func plan(unitSide metres: Double, stores count: Int = 20) -> IndoorPlanLayers.Content {
            let center = CLLocationCoordinate2D(latitude: 40.05, longitude: -82.91)
            var site = IndoorFeature(id: 1, kind: .footprint, name: "Town Center", levels: [], coordinates: IndoorViewModel.square(around: center, halfSide: 100), isArea: true, subtype: "mall")
            site.isSite = true
            let stores = (0..<count).map { index in
                IndoorFeature(id: Int64(2 + index), kind: .shop, name: "Gap", levels: [0], coordinates: IndoorViewModel.square(around: center, halfSide: metres), isArea: true)
            }
            return IndoorPlanLayers.content(features: [site] + stores, pois: [place("Gap", .shop, level: 0)], isAirport: false, isDark: false, key: "k", prefix: "p")
        }
        let open = plan(unitSide: 7)   // 20 stores, 10% of the property
        XCTAssertTrue(open.venue.isEmpty, "the streets around it aren't dimmed")
        XCTAssertEqual(open.shapes.first.flatMap { property($0, "fill")?.string }, "rgba(208,221,239,0.4)")
        XCTAssertEqual(open.shapes.count, 21, "its stores are still drawn")
        XCTAssertFalse(plan(unitSide: 7, stores: 19).venue.isEmpty, "too few outlined to say what the rest is (#248)")
        let covered = plan(unitSide: 16)   // 51%: one building with no building tag
        XCTAssertFalse(covered.venue.isEmpty)
        XCTAssertEqual(covered.shapes.first.flatMap { property($0, "fill")?.string }, IndoorPlanPalette.light.footprint)
    }

    /// Carlsbad and Orange: plain buildings on the property line are its floor plates, on every level,
    /// even where a store outline has a floor. None is a venue, a floor or a place.
    func testAnOpenAirMallStandsOnItsBuildings() throws {
        func ring(_ s: Double, _ w: Double, _ n: Double, _ e: Double) -> String {
            "[" + [(s, w), (s, e), (n, e), (n, w), (s, w)].map { #"{"lat":\#($0.0),"lon":\#($0.1)}"# }.joined(separator: ",") + "]"
        }
        let shops = (10..<22).map { #"{"type":"node","id":\#($0),"lat":40.0002,"lon":-72.9998,"tags":{"shop":"gift","name":"Shop \#($0)","level":"0"}}"# }
        let json = """
        {"version":0.6,"generator":"Scripts/fetch_indoor_venues.py","landside":true,"elements":[
        {"type":"way","id":1,"tags":{"shop":"mall","name":"Outlets"},"geometry":\(ring(40, -73, 40.002, -72.998))},
        {"type":"way","id":2,"tags":{"building":"retail","shop":"vacant"},"geometry":\(ring(40.0001, -72.9999, 40.0005, -72.9995))},
        {"type":"way","id":4,"tags":{"building":"yes","shop":"vacant"},"geometry":\(ring(40.0015, -72.9999, 40.0018, -72.9995))},
        {"type":"way","id":3,"tags":{"shop":"shoes","name":"Kiosk","level":"0"},"geometry":\(ring(40.001, -72.999, 40.0011, -72.9989))},
        \(shops.joined(separator: ","))]}
        """
        let mapped = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(json.utf8)).features
        let hood = IndoorViewModel.makeNeighbourhood(from: mapped, revision: 1)
        XCTAssertEqual(hood.venues.map(\.footprint.id), [1], "the building holds twelve shops and is still no venue")
        let venue = try XCTUnwrap(hood.venues.first)
        XCTAssertEqual(IndoorViewModel.floorValues(in: venue.contents), [0])
        func plan(_ context: [IndoorFeature]) -> IndoorPlanLayers.Content {
            IndoorPlanLayers.content(features: [venue.footprint] + venue.contents, pois: [place("Shop 10", .shop, level: 0)],
                                     isAirport: false, isDark: false, context: context, key: "k", prefix: "p")
        }
        let content = plan(hood.planContext)
        XCTAssertEqual(content.shapes.filter { property($0, "context")?.boolean == true }.count, 2)
        let plate = try XCTUnwrap(content.shapes.first { property($0, "context")?.boolean == true })
        XCTAssertEqual(property(plate, "fill")?.string, IndoorPlanPalette.light.footprint)
        XCTAssertEqual(property(plate, "floors")?.string, IndoorPlanLayers.everyFloor)
        let line = try XCTUnwrap(content.shapes.first { property($0, "footprint")?.boolean == true })
        XCTAssertEqual(property(line, "fill")?.string, "rgba(208,221,239,0.4)", "lots and streets keep only the wash")
        // A single plain building is a vacated store (Tanger Kansas City), no floor plate; the lots around it aren't one either (#211).
        let lone = plan(Array(hood.planContext.prefix(1)))
        let ground = try XCTUnwrap(lone.shapes.first { property($0, "footprint")?.boolean == true })
        XCTAssertEqual(property(ground, "fill")?.string, "rgba(208,221,239,0.4)")
        XCTAssertFalse(lone.shapes.contains { property($0, "fill")?.string == IndoorPlanPalette.light.footprint })
    }

    /// By day the units are a muted blue-grey, as light as Apple's: no category is a yellow or an orange.
    func testLightFillsAreMutedBlueGrey() {
        let palette = IndoorPlanPalette.light
        let fills = [palette.footprint, palette.plainRoom.fill] + palette.rooms.values.map(\.fill)
        for fill in fills {
            let rgb = Int(fill.dropFirst(), radix: 16)!
            let (red, green, blue) = (rgb >> 16 & 0xFF, rgb >> 8 & 0xFF, rgb & 0xFF)
            XCTAssertLessThanOrEqual(max(red, green, blue) - min(red, green, blue), 26, "\(fill) is muted")
            XCTAssertGreaterThan(max(blue - red, blue - green), 7, "\(fill) is cool")
        }
    }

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
                     place("r", .restroom, level: 0)].map { IndoorPlanLayers.rank($0) }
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
    }

    func testGateTagsShowTheirFloorStateAndPlacesGetAnIcon() {
        let content = IndoorPlanLayers.content(
            features: [], pois: [place("known", .gate, level: 1, name: "A1"), place("unknown", .gate, level: nil, name: "A2"),
                                 place("cafe", .food, level: 1, name: "Starbucks")],
            isAirport: true, isDark: true, key: "k", prefix: "kova-indoor")
        let icons = content.places.compactMap { property($0, "icon")?.string }
        XCTAssertEqual(icons, ["kova-indoor-gate-night", "kova-indoor-gate-unfloored-night",
                               "kova-indoor-disc-food-cup.and.saucer.fill-night"])
        XCTAssertEqual(Set(content.images.map(\.id)), Set(icons))
        XCTAssertEqual(content.places.map { property($0, "gate")?.boolean }, [true, true, false])
        // The gate's plate stretches around its text: only its middle may stretch.
        let plate = try? XCTUnwrap(content.images.first { $0.id == "kova-indoor-gate-night" })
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

    func testFloorButtonNeedsACurrentFloorAndAnAlternative() {
        let levels = [2.0, -1, 0.5].map(IndoorLevel.init(value:))
        XCTAssertFalse(IndoorFloorButton.canShow(levels: levels, selected: nil))
        XCTAssertFalse(IndoorFloorButton.canShow(levels: levels, selected: 0))
        XCTAssertFalse(IndoorFloorButton.canShow(levels: [levels[0]], selected: 2))
        XCTAssertTrue(IndoorFloorButton.canShow(levels: levels, selected: 0.5))
        XCTAssertEqual(IndoorFloorButton.neighbour(of: 0.5, in: levels, step: 1), 2)
    }

    /// The map screen's column: opening the list brings up the floor banner, which takes some of
    /// the list's room while it is still growing (iPhone Duo, folded).
    private struct FloorColumn: View {
        let levels: [IndoorLevel]
        let selected: Double
        let bannerHeight: CGFloat
        @State private var requested = false
        @State private var isOpen = false

        var body: some View {
            VStack(spacing: 8) {
                Spacer(minLength: 0)
                IndoorFloorButton(levels: levels, selected: .constant(selected),
                                  onExpandedChange: { isOpen = $0 }, openRequested: $requested)
                if isOpen { Color.gray.frame(height: bannerHeight) }
            }
            .frame(width: 80, height: 340)
            .animation(.snappy(duration: 0.25), value: isOpen)
            .task { requested = true }
        }
    }

    /// A list taller than its room opens with the whole of the current floor in view, wherever it is.
    func testLongFloorListOpensOnTheSelectedFloor() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        func list(in view: UIView) -> UIScrollView? {
            (view as? UIScrollView) ?? view.subviews.lazy.compactMap(list).first
        }
        for (count, selected, banner) in [(5, 4, 90), (6, 5, 90), (5, 0, 90), (8, 4, 90), (8, 7, 90), (8, 0, 90), (12, 6, 90), (12, 11, 0), (12, 6, 0), (3, 2, 90)] {
            let window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView: FloorColumn(
                levels: (0..<count).map { IndoorLevel(value: Double($0)) }, selected: Double(selected), bannerHeight: CGFloat(banner)))
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            try await Task.sleep(for: .milliseconds(900))
            let shown = try XCTUnwrap(list(in: window), "the list is open").bounds
            // Highest first: 44-point rows, 2 apart.
            let top = CGFloat(count - 1 - selected) * 46
            let place = "floor \(selected) of \(count), \(banner)-point banner: showing \(shown.minY)...\(shown.maxY)"
            XCTAssertLessThanOrEqual(shown.minY, top + 0.5, place)
            XCTAssertGreaterThanOrEqual(shown.maxY, top + 43.5, place)
        }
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

    /// Each settle of a map zoomed out past any plan used to clear the plan again, and every view
    /// reading it redrew.
    func testAMapWithNoPlanLeavesNothingToRedraw() {
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        let harbour = CLLocationCoordinate2D(latitude: 40.70, longitude: -74.03)
        model.cameraChanged(center: harbour, distance: 9_000)
        let revision = model.planRevision
        nonisolated(unsafe) var redraws = 0
        withObservationTracking {
            _ = (model.features, model.pois, model.levels, model.selectedLevel, model.venueName, model.planRevision)
        } onChange: { redraws += 1 }
        for step in 1...20 {
            model.cameraChanged(center: .init(latitude: 40.70 + Double(step) * 0.01, longitude: -74.03), distance: 9_000)
        }
        XCTAssertEqual(model.planRevision, revision)
        XCTAssertEqual(redraws, 0)
    }

    func testPublishedUnflooredShopIsOnlyBackgroundGeometry() throws {
        let json = """
        {"generator":"Scripts/fetch_indoor_venues.py","elements":[
          {"type":"way","id":81,"tags":{"shop":"department_store","name":"Anchor"},
           "geometry":[{"lat":40,"lon":-73},{"lat":40.001,"lon":-73},{"lat":40,"lon":-72.999},{"lat":40,"lon":-73}]}
        ]}
        """
        let features = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(json.utf8)).features
        let hood = IndoorViewModel.makeNeighbourhood(from: features, revision: 1)
        XCTAssertTrue(hood.features.isEmpty)
        XCTAssertTrue(hood.venues.isEmpty)
        XCTAssertEqual(hood.planContext.count, 1)
        let plan = IndoorPlanLayers.content(features: [], pois: [], isAirport: false, isDark: false,
                                            context: hood.planContext, key: "k", prefix: "p")
        let shape = try XCTUnwrap(plan.shapes.first)
        XCTAssertEqual(property(shape, "fill")?.string, IndoorPlanPalette.light.room(for: .shop).fill)
        XCTAssertNil(IndoorPlanLayers.unitPlace(in: shape.properties ?? [:], level: 0))
        XCTAssertTrue(plan.places.isEmpty)
    }

    func testPlacesAndRoomsWithNoFloorStayOffThePlan() {
        let content = IndoorPlanLayers.content(
            features: [square(1, kind: .footprint, levels: []), square(2, kind: .room, levels: []),
                       square(3, kind: .room, levels: [1])],
            pois: [place("nofloor", .shop, level: nil), place("gate", .gate, level: nil), place("cafe", .food, level: 1)],
            isAirport: true, isDark: false, key: "k", prefix: "p")
        XCTAssertEqual(content.shapes.compactMap { property($0, "floors")?.string }, ["*", ",1,"], "the outline, and the room on floor 1")
        XCTAssertEqual(content.places.compactMap { property($0, "id")?.string }, ["gate", "cafe"])
        // A floor only guessed (Apple's place with nothing to floor it by) is the directory's.
        var guessed = place("guessed", .shop, level: 1)
        guessed.floorIsGuess = true
        let withGuess = IndoorPlanLayers.content(features: [], pois: [guessed, place("cafe", .food, level: 1)],
                                                 isAirport: false, isDark: false, key: "k", prefix: "p")
        XCTAssertEqual(withGuess.places.compactMap { property($0, "id")?.string }, ["cafe"])
        let everywhere = IndoorPlanLayers.content(features: [], pois: [place("nofloor", .shop, level: nil)], isAirport: false,
                                                  isDark: false, key: "k", prefix: "p", everyFloor: true)
        XCTAssertEqual(everywhere.places.count, 1, "a mall with no plan names every place")
    }

    // MARK: The look (indoor/look)

    private func unit(_ id: Int64, south: Double, west: Double, size: Double, levels: [Double], name: String? = nil) -> IndoorFeature {
        let ring = [(south, west), (south, west + size), (south + size, west + size), (south + size, west), (south, west)]
            .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        return IndoorFeature(id: id, kind: .room, name: name, levels: levels, coordinates: ring, isArea: true)
    }

    private func place(_ id: String, _ category: IndoorPOI.Category, at latitude: Double, _ longitude: Double,
                       level: Double = 0) -> IndoorPOI {
        IndoorPOI(id: id, name: id, category: category, level: level,
                  coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
    }

    private func shape(_ content: IndoorPlanLayers.Content, _ id: Int64) -> Feature? {
        content.shapes.first { $0.identifier == .string("\(id)") }
    }

    func testABareRoomTakesTheTintOfTheStoreStandingInIt() {
        // Aventura maps 257 unnamed rooms; Apple's stores stand in them.
        let rooms = [unit(1, south: 40, west: -73, size: 0.0002, levels: [0]),
                     unit(2, south: 40.001, west: -73, size: 0.0002, levels: [0]),
                     unit(3, south: 40.002, west: -73, size: 0.0002, levels: [0], name: "Information Booth")]
        let pois = [place("Restroom", .restroom, at: 40.0001, -72.9999),
                    // On another floor: not in room 2 on floor 0.
                    place("Men's Room", .restroom, at: 40.0011, -72.9999, level: 1),
                    // A named room is something of its own, whatever pin landed in it.
                    place("Women's Room", .restroom, at: 40.0021, -72.9999)]
        let palette = IndoorPlanPalette.light
        let content = IndoorPlanLayers.content(features: rooms, pois: pois, isAirport: false, isDark: false, key: "k", prefix: "p")
        XCTAssertEqual(shape(content, 1).flatMap { property($0, "fill")?.string }, palette.room(for: .restroom).fill)
        XCTAssertEqual(shape(content, 2).flatMap { property($0, "fill")?.string }, palette.plainRoom.fill)
        XCTAssertEqual(shape(content, 3).flatMap { property($0, "fill")?.string }, palette.plainRoom.fill)
    }

    func testAPlaceOnAGuessedFloorDoesNotTintTheUnitUnderIt() {
        let room = unit(1, south: 40, west: -73, size: 0.0002, levels: [0])
        var guessed = place("Restroom", .restroom, at: 40.0001, -72.9999)
        guessed.floorIsGuess = true
        let content = IndoorPlanLayers.content(features: [room], pois: [guessed], isAirport: false, isDark: false, key: "k", prefix: "p")
        XCTAssertEqual(shape(content, 1).flatMap { property($0, "fill")?.string }, IndoorPlanPalette.light.plainRoom.fill)
        XCTAssertTrue(content.places.isEmpty)
    }

    /// A unit mapped on two floors with a different store on each: a tap on the floor shown
    /// opens that floor's store, and a floor with none opens nothing.
    func testStoreLabelUsesInteriorOfItsUnit() throws {
        let room = unit(1, south: 40, west: -73, size: 0.0002, levels: [0])
        let shop = place("Store", .shop, at: 40.00001, -72.99999)
        let plan = IndoorPlanLayers.content(features: [room], pois: [shop], isAirport: false, isDark: false, key: "k", prefix: "p")
        guard case .point(let point) = plan.places.first?.geometry else { return XCTFail("Missing label") }
        XCTAssertEqual(point.coordinates.latitude, 40.0001, accuracy: 0.000001)
        XCTAssertEqual(point.coordinates.longitude, -72.9999, accuracy: 0.000001)
    }

    func testAUnitTapOpensOnlyTheStoreOnTheFloorShown() {
        let room = unit(1, south: 40, west: -73, size: 0.0002, levels: [0, 1, 2])
        let content = IndoorPlanLayers.content(
            features: [room],
            pois: [place("Zara", .shop, at: 40.0001, -72.9999, level: 0), place("Apple", .shop, at: 40.0001, -72.9999, level: 1)],
            isAirport: false, isDark: false, key: "k", prefix: "p")
        let properties = shape(content, 1)?.properties ?? [:]
        XCTAssertEqual(IndoorPlanLayers.unitPlace(in: properties, level: 0), "Zara")
        XCTAssertEqual(IndoorPlanLayers.unitPlace(in: properties, level: 1), "Apple")
        XCTAssertNil(IndoorPlanLayers.unitPlace(in: properties, level: 2), "no store on this floor: nothing")
        XCTAssertNil(IndoorPlanLayers.unitPlace(in: properties, level: nil))
    }

    /// A store mapped on two floors stands in each floor's own unit: the upstairs unit opens it
    /// upstairs even though a smaller unit holds it downstairs.
    func testAStoreOnTwoFloorsOpensFromEachFloorsUnit() {
        let small = unit(1, south: 40, west: -73, size: 0.0002, levels: [0])
        let big = unit(2, south: 40, west: -73, size: 0.0004, levels: [1])
        var store = place("Nordstrom", .shop, at: 40.0001, -72.9999, level: 0)
        store.additionalLevels = [1]
        let content = IndoorPlanLayers.content(features: [small, big], pois: [store], isAirport: false, isDark: false, key: "k", prefix: "p")
        XCTAssertEqual(IndoorPlanLayers.unitPlace(in: shape(content, 1)?.properties ?? [:], level: 0), "Nordstrom")
        XCTAssertEqual(IndoorPlanLayers.unitPlace(in: shape(content, 2)?.properties ?? [:], level: 1), "Nordstrom")
        XCTAssertNil(IndoorPlanLayers.unitPlace(in: shape(content, 2)?.properties ?? [:], level: 0))
    }

    /// Between rooms a tap goes to the footprint's own layer, under Standard's labels and
    /// buildings, and every outline (each wing) is in it, not only the largest.
    func testEveryOutlineTakesTapsBetweenRoomsUnderTheLabels() {
        XCTAssertEqual(IndoorPlanLayers.footprintSlot, .middle)
        // In the venue targets' slot, so it sits above them by being added after them
        // (`MapScreen` mounts `VenueTargetLayers` before the plan): the plan wins a tap between
        // rooms over the venue, and Standard's labels and buildings win over both.
        XCTAssertEqual(IndoorPlanLayers.footprintSlot, VenueTapTargets.slot)
        func outline(_ id: Int64, south: Double) -> IndoorFeature {
            let ring = [(south, -73.0), (south, -72.999), (south + 0.001, -72.999), (south + 0.001, -73.0), (south, -73.0)]
                .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
            return IndoorFeature(id: id, kind: .footprint, name: nil, levels: [0], coordinates: ring, isArea: true)
        }
        let room = unit(9, south: 40.0002, west: -72.9998, size: 0.0002, levels: [0])
        let content = IndoorPlanLayers.content(features: [outline(1, south: 40), outline(2, south: 40.002), room], pois: [],
                                               isAirport: false, isDark: false, key: "k", prefix: "p")
        XCTAssertEqual(shape(content, 1).flatMap { property($0, "footprint") }, .boolean(true))
        XCTAssertEqual(shape(content, 2).flatMap { property($0, "footprint") }, .boolean(true), "the other wing too")
        XCTAssertEqual(shape(content, 9).flatMap { property($0, "footprint") }, .boolean(false))
        // A building tapped inside either wing is the plan's.
        let wing = CLLocationCoordinate2D(latitude: 40.0025, longitude: -72.9995)
        XCTAssertTrue(IndoorViewModel.holds(wing, outlines: [outline(1, south: 40).coordinates, outline(2, south: 40.002).coordinates]))
        XCTAssertFalse(IndoorViewModel.holds(CLLocationCoordinate2D(latitude: 40.0015, longitude: -72.9995),
                                             outlines: [outline(1, south: 40).coordinates, outline(2, south: 40.002).coordinates]))
    }

    /// Between rooms a building tap is the plan's only inside the outlines of the floor shown;
    /// the boundary counts only for a plan with no footprints, and never with under 3 points.
    func testThePlanHoldsOnlyTheFloorShown() {
        func ring(_ south: Double) -> [CLLocationCoordinate2D] {
            [(south, -73.0), (south, -72.999), (south + 0.001, -72.999), (south + 0.001, -73.0), (south, -73.0)]
                .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        }
        let ground = IndoorFeature(id: 1, kind: .footprint, name: nil, levels: [0], coordinates: ring(40), isArea: true)
        let upper = IndoorFeature(id: 2, kind: .footprint, name: nil, levels: [1], coordinates: ring(40.002), isArea: true)
        let wingPoint = CLLocationCoordinate2D(latitude: 40.0025, longitude: -72.9995)
        XCTAssertTrue(IndoorViewModel.holds(wingPoint, outlines: IndoorViewModel.planOutlines(features: [ground, upper], level: 1, boundary: [])))
        XCTAssertFalse(IndoorViewModel.holds(wingPoint, outlines: IndoorViewModel.planOutlines(features: [ground, upper], level: 0, boundary: ring(40.002))))
        XCTAssertEqual(IndoorViewModel.planOutlines(features: [], level: 0, boundary: ring(40)).count, 1)
        XCTAssertTrue(IndoorViewModel.planOutlines(features: [], level: 0, boundary: Array(ring(40).prefix(2))).isEmpty)
        // The tap layer has the same floors.
        let content = IndoorPlanLayers.content(features: [ground, upper], pois: [], isAirport: false, isDark: false, key: "k", prefix: "p")
        XCTAssertEqual(shape(content, 2).flatMap { property($0, "footprintFloors") }, .string(IndoorPlanLayers.floorsValue([1])))
    }

    /// A plan's wings (outlines overlapping the venue's) are part of it; a separate building
    /// nearby and a bigger copy of the venue aren't.
    func testEveryWingOfThePlanReachesTheLivePlan() {
        func ring(_ south: Double, _ west: Double, _ size: Double) -> [CLLocationCoordinate2D] {
            [(south, west), (south, west + size), (south + size, west + size), (south + size, west), (south, west)]
                .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        }
        let venue = IndoorFeature(id: 1, kind: .footprint, name: nil, levels: [0], coordinates: ring(40, -73, 0.002), isArea: true)
        let wing = IndoorFeature(id: 2, kind: .footprint, name: nil, levels: [1], coordinates: ring(40.0015, -73, 0.001), isArea: true)
        let apart = IndoorFeature(id: 3, kind: .footprint, name: nil, levels: [0], coordinates: ring(40.01, -73, 0.001), isArea: true)
        let copy = IndoorFeature(id: 4, kind: .footprint, name: nil, levels: [0], coordinates: ring(39.999, -73.001, 0.004), isArea: true)
        // A neighbour sharing the venue's east wall.
        let neighbour = IndoorFeature(id: 5, kind: .footprint, name: nil, levels: [0], coordinates: ring(40, -72.998, 0.001), isArea: true)
        let plan = IndoorViewModel.planFootprints(of: venue, among: [venue, wing, apart, copy, neighbour])
        XCTAssertEqual(plan.map(\.id), [1, 2])
        // On the wing's floor, a tap in the wing is the plan's.
        let inWing = CLLocationCoordinate2D(latitude: 40.0022, longitude: -72.9995)
        XCTAssertTrue(IndoorViewModel.holds(inWing, outlines: IndoorViewModel.planOutlines(features: plan, level: 1, boundary: [])))
    }

    /// A corridor or common area carries no place, so its room tap falls through (to a Standard
    /// label over it, else the footprint's layer).
    func testARoomWithNoPlaceHasNothingToOpen() {
        let corridor = unit(1, south: 40, west: -73, size: 0.0002, levels: [0])
        let content = IndoorPlanLayers.content(features: [corridor], pois: [], isAirport: false, isDark: false, key: "k", prefix: "p")
        XCTAssertNil(IndoorPlanLayers.unitPlace(in: shape(content, 1)?.properties ?? [:], level: 0))
    }

    func testAStoreBeatsARestroomPinForItsUnitsTint() {
        let room = unit(1, south: 40, west: -73, size: 0.0002, levels: [0])
        let (_, primary) = IndoorPlanLayers.placesInUnits(
            [IndoorPlanLayers.Unit(room)!],
            pois: [place("Restroom", .restroom, at: 40.0001, -72.9999), place("Tory Burch", .shop, at: 40.00002, -72.99998)])
        XCTAssertEqual(primary[0]?.name, "Tory Burch")
    }

    func testAnchorsAreTheStoresInTheBiggestUnits() {
        // ~2,700 m²: a department store; ~11 m²: a kiosk.
        let rooms = [unit(1, south: 40, west: -73, size: 0.0005, levels: [0]),
                     unit(2, south: 40.001, west: -73, size: 0.00003, levels: [0])]
        let content = IndoorPlanLayers.content(
            features: rooms, pois: [place("Macy's", .shop, at: 40.00025, -72.99975), place("Kiosk", .shop, at: 40.001015, -72.999985),
                                    place("Restroom", .restroom, at: 40.0001, -72.9999)],
            isAirport: false, isDark: false, key: "k", prefix: "p")
        let tiers = Dictionary(uniqueKeysWithValues: content.places.compactMap { place -> (String, Double)? in
            guard let id = property(place, "id")?.string, let tier = property(place, "tier")?.number else { return nil }
            return (id, tier)
        })
        XCTAssertEqual(tiers["Macy's"], Double(IndoorPlanLayers.Tier.anchor.rawValue))
        XCTAssertEqual(tiers["Kiosk"], Double(IndoorPlanLayers.Tier.kiosk.rawValue))
        XCTAssertEqual(tiers["Restroom"], Double(IndoorPlanLayers.Tier.amenities.rawValue), "an anchor is a store, not the restroom inside it")
        XCTAssertEqual(IndoorPlanLayers.Tier.placementOrder.last, .anchor, "the last layer is placed first")
        XCTAssertLessThan(IndoorPlanLayers.Tier.anchor.minZoom, IndoorPlanLayers.Tier.wanted.minZoom)
        XCTAssertLessThan(IndoorPlanLayers.rank(place("Big", .shop, at: 0, 0), unitArea: 3_000),
                          IndoorPlanLayers.rank(place("Small", .shop, at: 0, 0), unitArea: 20))
    }

    func testStoresJoinByTheSizeOfTheirUnitAnchorsFirst() {
        // Side by side on one floor: ~2,700 m², ~680 m², ~170 m² and ~11 m² units.
        let sizes = [0.0005, 0.00025, 0.000125, 0.00003]
        let rooms = sizes.enumerated().map { unit(Int64($0.offset + 1), south: 40, west: -73 + Double($0.offset) * 0.001,
                                                  size: $0.element, levels: [0]) }
        let names = ["Macy's", "Zara", "Lush", "Cart"]
        let pois = sizes.enumerated().map { place(names[$0.offset], .shop, at: 40 + $0.element / 2,
                                                  -73 + Double($0.offset) * 0.001 + $0.element / 2) }
        let content = IndoorPlanLayers.content(features: rooms, pois: pois, isAirport: false, isDark: false, key: "k", prefix: "p")
        let tiers = Dictionary(uniqueKeysWithValues: content.places.compactMap { place -> (String, IndoorPlanLayers.Tier)? in
            guard let id = property(place, "id")?.string, let raw = property(place, "tier")?.number,
                  let tier = IndoorPlanLayers.Tier(rawValue: Int(raw)) else { return nil }
            return (id, tier)
        })
        XCTAssertEqual(tiers, ["Macy's": .anchor, "Zara": .wanted, "Lush": .shopfront, "Cart": .kiosk])
        let zooms = names.compactMap { tiers[$0]?.minZoom }
        XCTAssertEqual(zooms, zooms.sorted(), "bigger units are named from further out")
        XCTAssertEqual(Set(IndoorPlanLayers.Tier.placementOrder), Set(IndoorPlanLayers.Tier.allCases), "every tier has a layer")
        // A store with no unit of its own (Hudson Yards) joins with the flagships.
        XCTAssertEqual(IndoorPlanLayers.Tier.of(place("Madewell", .shop, at: 40, -73)), .wanted)
        // An airport's checkpoint, lounge or baggage hall in a small room still shows from afar.
        for category in [IndoorPOI.Category.security, .lounge, .baggage, .checkIn] {
            XCTAssertEqual(IndoorPlanLayers.Tier.of(place("Room", category, at: 40, -73), unitArea: 30), .wanted, "\(category)")
        }
        XCTAssertEqual(IndoorPlanLayers.Tier.of(place("Cart", .food, at: 40, -73), unitArea: 30), .kiosk)
    }

    func testTheVenueIsCutOutOfTheDimmedWorld() throws {
        let footprint = square(1, kind: .footprint, levels: [])
        let venue = IndoorPlanLayers.venueFeatures([footprint])
        XCTAssertEqual(venue.compactMap { property($0, "role")?.string }, ["mask", "slab"])
        guard case .polygon(let mask) = venue[0].geometry, case .polygon(let slab) = venue[1].geometry else {
            return XCTFail("polygons expected")
        }
        XCTAssertEqual(mask.coordinates.count, 2, "the box and the venue as its hole")
        // Opposite windings: Mapbox tells a hole from a second polygon by it.
        XCTAssertGreaterThan(IndoorPlanLayers.signedArea(mask.coordinates[0]), 0)
        XCTAssertLessThan(IndoorPlanLayers.signedArea(mask.coordinates[1]), 0)
        XCTAssertGreaterThan(IndoorPlanLayers.signedArea(slab.coordinates[0]), 0)
        XCTAssertTrue(IndoorPlanLayers.venueFeatures([]).isEmpty)
        // Only the venue plan has an outline: a mall's places and an airport's ground dim nothing.
        let places = IndoorPlanLayers.content(features: [], pois: [place("a", .shop, level: 1)], isAirport: false,
                                              isDark: false, key: "k", prefix: "p", everyFloor: true)
        XCTAssertTrue(places.venue.isEmpty)
        let plan = IndoorPlanLayers.content(features: [footprint], pois: [], isAirport: false, isDark: true, key: "k", prefix: "p")
        XCTAssertEqual(plan.venue.count, 2)
    }

    func testOnlyTheLargestOutlineIsCutOutSoNestedWingsLeaveNoDimmedPatch() throws {
        let wing = square(1, kind: .footprint, levels: [])
        let ring = [(39.999, -73.001), (39.999, -72.998), (40.002, -72.998), (40.002, -73.001), (39.999, -73.001)]
            .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        let building = IndoorFeature(id: 2, kind: .footprint, name: nil, levels: [], coordinates: ring, isArea: true, subtype: nil)
        let venue = IndoorPlanLayers.venueFeatures([wing, building])
        XCTAssertEqual(venue.compactMap { property($0, "role")?.string }, ["mask", "slab"])
        guard case .polygon(let mask) = venue[0].geometry else { return XCTFail("polygon expected") }
        XCTAssertEqual(mask.coordinates.count, 2, "one hole: the building, not the wing inside it")
        XCTAssertEqual(Set(mask.coordinates[1].map(\.latitude)), [39.999, 40.002])
    }

    func testIndoorCategoriesHaveDistinctWallsAndFills() {
        for palette in [IndoorPlanPalette.light, .dark] {
            let categories: [IndoorPOI.Category] = [.shop, .food, .service, .restroom, .security]
            let fills = categories.map { palette.room(for: $0).fill }
            XCTAssertEqual(Set(fills + [palette.plainRoom.fill, palette.corridor]).count, categories.count + 2)
            for category in categories {
                let room = palette.room(for: category)
                XCTAssertNotEqual(room.fill, room.stroke)
            }
        }
    }

    func testBothPalettesTellCorridorsUnitsRestroomsAndCheckpointsApart() {
        for palette in [IndoorPlanPalette.light, .dark] {
            XCTAssertNotEqual(palette.corridor, palette.plainRoom.fill)
            XCTAssertNotEqual(palette.plainRoom.stroke, palette.plainRoom.fill, "units have a wall between them")
            let bases = [palette.corridor, palette.plainRoom.fill]
            for category in [IndoorPOI.Category.restroom, .security] {
                XCTAssertFalse(bases.contains(palette.room(for: category).fill), "\(category) stands out")
            }
            for category in [IndoorPOI.Category.other, .gate] {
                XCTAssertEqual(palette.room(for: category).fill, palette.plainRoom.fill, "\(category) is told by its badge")
            }
        }
    }

    /// A mall, a station and an airport look the same: `isAirport` only decides what rooms are.
    func testEveryVenueHasTheAirportLook() {
        let features = [square(1, kind: .shop, levels: [0], subtype: "clothes"), square(2, kind: .amenity, levels: [0], subtype: "toilets")]
        let pois = [place("cafe", .food, level: 0, name: "Starbucks")]
        for isDark in [false, true] {
            let looks = [true, false].map { isAirport in
                IndoorPlanLayers.content(features: features, pois: pois, isAirport: isAirport, isDark: isDark, key: "k", prefix: "p")
            }
            XCTAssertEqual(looks[0].shapes.map { property($0, "fill")?.string }, looks[1].shapes.map { property($0, "fill")?.string })
            XCTAssertEqual(looks[0].images.map(\.id), looks[1].images.map(\.id))
            XCTAssertEqual(looks[0].places.map { property($0, "text")?.string }, looks[1].places.map { property($0, "text")?.string })
        }
    }
}

/// MapKit's place searches, paced and kept (`ApplePlacesPacer`, `ApplePlacesCache`).
final class ApplePlacesPacingTests: XCTestCase {
    func testAFullMinuteWaitsForTheOldestSearchToAgeOut() async {
        let pacer = ApplePlacesPacer()
        let start = Date(timeIntervalSince1970: 1_000)
        for _ in 0..<ApplePlacesPacer.perMinute {
            let granted = await pacer.reserve(now: { start })
            XCTAssertTrue(granted)
        }
        // A minute later the slots are free again, at once.
        let later = await pacer.reserve(now: { start.addingTimeInterval(ApplePlacesPacer.window + 1) })
        XCTAssertTrue(later)
        // A cancelled wait gives up rather than searching.
        let full = ApplePlacesPacer()
        for _ in 0..<ApplePlacesPacer.perMinute { _ = await full.reserve(now: { start }) }
        let waiting = Task { await full.reserve(now: { start }) }
        waiting.cancel()
        let cancelled = await waiting.value
        XCTAssertFalse(cancelled)
    }

    func testARefusedSearchHoldsTheNextUntilTheBackOffEnds() async {
        let pacer = ApplePlacesPacer()
        let start = Date(timeIntervalSince1970: 1_000)
        await pacer.backOff(seconds: 30, now: start)
        // Still blocked: the wait doesn't end on its own, only by cancelling it.
        let waiting = Task { await pacer.reserve(now: { start.addingTimeInterval(5) }) }
        try? await Task.sleep(for: .milliseconds(150))
        waiting.cancel()
        let blocked = await waiting.value
        XCTAssertFalse(blocked)
        let after = await pacer.reserve(now: { start.addingTimeInterval(31) })
        XCTAssertTrue(after)
    }

    @MainActor
    func testPartialPlacesWaitForTheIntervalAndAStillCamera() {
        let now = Date(timeIntervalSince1970: 1_000)
        let long = IndoorViewModel.applePlacesProgressInterval + 0.1
        let settled = IndoorViewModel.applePlacesSettle + 0.1
        XCTAssertTrue(IndoorViewModel.showsPartialPlaces(now: now, lastShown: .distantPast, lastCameraMotion: .distantPast))
        XCTAssertTrue(IndoorViewModel.showsPartialPlaces(now: now, lastShown: now - long, lastCameraMotion: now - settled))
        XCTAssertFalse(IndoorViewModel.showsPartialPlaces(now: now, lastShown: now - 1, lastCameraMotion: .distantPast),
                       "too soon after the last redraw")
        XCTAssertFalse(IndoorViewModel.showsPartialPlaces(now: now, lastShown: .distantPast, lastCameraMotion: now - 0.1),
                       "mid-pinch")
    }

    /// A building about 600 m across: several search circles.
    private let mall = [(40.0, -73.0), (40.0, -72.993), (40.005, -72.993), (40.005, -73.0), (40.0, -73.0)]
        .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }

    private actor Calls {
        var points: [CLLocationCoordinate2D] = []
        /// The first circle searched is refused this many times; the rest always answer.
        var failuresLeft: Int
        var failing: CLLocationCoordinate2D?
        init(failures: Int) { failuresLeft = failures }
        func search(_ point: CLLocationCoordinate2D) -> [IndoorPOI]? {
            points.append(point)
            if failing == nil { failing = point }
            if let failing, failing.latitude == point.latitude, failing.longitude == point.longitude, failuresLeft > 0 {
                failuresLeft -= 1
                return nil
            }
            return [IndoorPOI(id: "apple:\(points.count)", name: "Shop \(points.count)", category: .shop, level: nil,
                              coordinate: point)]
        }
    }

    @MainActor
    func testTheSearchGoesNearestFirstRetriesRefusalsAndCachesOnlyAFullAnswer() async {
        let centre = mall[0]
        let circles = AppleIndoorPlacesService.searchCentres(covering: mall, around: centre).count
        XCTAssertGreaterThan(circles, 6, "more than one batch")

        // Every search answers: nearest the centre first, progress between batches, then cached.
        let calls = Calls(failures: 0)
        let cache = ApplePlacesCache()
        var heard: [Int] = []
        let places = await AppleIndoorPlacesService.places(covering: mall, around: centre, search: { point, _ in
            await calls.search(point)
        }, cache: cache, progress: { heard.append($0.count) })
        let searched = await calls.points
        XCTAssertEqual(places.count, circles)
        let here = CLLocation(latitude: centre.latitude, longitude: centre.longitude)
        let firstBatch = searched.prefix(6).map { CLLocation(latitude: $0.latitude, longitude: $0.longitude).distance(from: here) }
        let rest = searched.dropFirst(6).map { CLLocation(latitude: $0.latitude, longitude: $0.longitude).distance(from: here) }
        XCTAssertLessThanOrEqual(firstBatch.max() ?? 0, rest.min() ?? .infinity, "the nearest circles go first")
        XCTAssertFalse(heard.isEmpty)
        XCTAssertLessThan(heard.last ?? .max, places.count, "progress never repeats the final answer")
        let kept = await cache.places(for: ApplePlacesCache.key(for: mall, around: centre))
        XCTAssertEqual(kept?.count, circles)

        // A refused search is tried again, at most `maxRetryRounds` times; one never answered
        // leaves the venue uncached, so the next visit searches again.
        let stubborn = Calls(failures: 1 + AppleIndoorPlacesService.maxRetryRounds)
        let uncached = ApplePlacesCache()
        var heardStubborn: [Int] = []
        let partial = await AppleIndoorPlacesService.places(covering: mall, around: centre, search: { point, _ in
            await stubborn.search(point)
        }, cache: uncached, progress: { heardStubborn.append($0.count) })
        XCTAssertEqual(heardStubborn, heardStubborn.sorted().reduce(into: [Int]()) { if $0.last != $1 { $0.append($1) } },
                       "progress only on news")
        // Shown before the retries (which wait on the pacer), then not again for the same places.
        XCTAssertEqual(heardStubborn.last, partial.count)
        let tries = await stubborn.points.count
        XCTAssertLessThanOrEqual(tries, circles + AppleIndoorPlacesService.maxRetryRounds)
        XCTAssertEqual(partial.count, circles - 1)
        let none = await uncached.places(for: ApplePlacesCache.key(for: mall, around: centre))
        XCTAssertNil(none)

        // Refused once, answered on the retry: everything found, and kept.
        let once = Calls(failures: 1)
        let retried = ApplePlacesCache()
        let full = await AppleIndoorPlacesService.places(covering: mall, around: centre, search: { point, _ in
            await once.search(point)
        }, cache: retried)
        XCTAssertEqual(full.count, circles)
        let keptAfterRetry = await retried.places(for: ApplePlacesCache.key(for: mall, around: centre))
        XCTAssertNotNil(keptAfterRetry)
    }

    func testAVenueAnsweredInFullIsKeptForTheSession() async {
        let cache = ApplePlacesCache()
        let ring = [(40.0, -73.0), (40.0, -72.99), (40.01, -72.99), (40.0, -73.0)]
            .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        let key = ApplePlacesCache.key(for: ring, around: ring[0])
        let now = Date(timeIntervalSince1970: 1_000)
        let place = IndoorPOI(id: "apple:x", name: "Shop", category: .shop, level: nil, coordinate: ring[0])
        await cache.store([place], for: key, now: now)
        let kept = await cache.places(for: key, now: now.addingTimeInterval(60))
        XCTAssertEqual(kept?.map(\.id), ["apple:x"])
        let expired = await cache.places(for: key, now: now.addingTimeInterval(ApplePlacesCache.lifetime + 1))
        XCTAssertNil(expired)
        XCTAssertNotEqual(key, ApplePlacesCache.key(for: Array(ring.dropLast()), around: ring[0]))
    }
}
