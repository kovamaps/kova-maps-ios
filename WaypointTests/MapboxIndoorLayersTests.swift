import CoreLocation
@_spi(Experimental) import MapboxMaps
import SwiftUI
import XCTest
@testable import Waypoint

/// The airport plan's layers: floors that cross-fade only when a building changes floor, one tier
/// per place, and expressions the renderer accepts.
@MainActor
final class MapboxIndoorLayersTests: XCTestCase {
    private func floor(_ id: String, _ structure: String, z: Int, isDefault: Bool = false, description: String = "") -> MapboxIndoorFloor {
        MapboxIndoorFloor(id: id, name: "\(z + 1)", description: description, structureIDs: [structure], zIndex: z, isDefault: isDefault,
                          connectedFloorIDs: [], conflictedFloorIDs: [])
    }

    private var floors: [MapboxIndoorFloor] {
        [floor("t4-1", "t4", z: 0, isDefault: true), floor("t4-2", "t4", z: 1, description: "Gates Level "), floor("t5-1", "t5", z: 0, isDefault: true)]
    }
    private let t4 = MapboxIndoorStructure(id: "t4", name: "JFK Terminal 4", center: .init(latitude: 40.643, longitude: -73.781))

    func testOnlyABuildingChangingFloorCrossFades() {
        var phase = MapboxIndoorPhase()
        phase.show(["t4-1"], among: floors)
        XCTAssertTrue(phase.front, "the first plan fades in with the zoom alone")
        phase.show(["t4-1", "t5-1"], among: floors)
        XCTAssertTrue(phase.front, "a terminal arriving with its tiles joins the set showing")
        XCTAssertEqual(phase.current, ["t4-1", "t5-1"])
        phase.show(["t4-2", "t5-1"], among: floors)
        XCTAssertFalse(phase.front)
        XCTAssertEqual(phase.previous, ["t4-1", "t5-1"], "the floor left stays to fade out")
        phase.show(["t4-2", "t5-1"], among: floors)
        XCTAssertFalse(phase.front, "nothing changed")
        phase.show([], among: [])
        XCTAssertFalse(phase.front, "zoomed out past the tiles")
    }

    func testTheModelsPhaseFollowsThePickedFloor() {
        let model = MapboxIndoorViewModel()
        model.update(floors: floors, structures: [t4], center: t4.center)
        XCTAssertEqual(model.visibleFloorIDs, ["t4-2", "t5-1"], "opens on its gates")
        model.pickedLevel = 1
        XCTAssertEqual(model.visibleFloorIDs, ["t4-1", "t5-1"])
        XCTAssertNil(model.selectedFloorDescription, "no description, no caption")
        model.pickedLevel = 2
        XCTAssertEqual(model.visibleFloorIDs, ["t4-2", "t5-1"])
        XCTAssertEqual(model.selectedLevel, 2)
        XCTAssertEqual(model.selectedFloorDescription, "Gates Level")
        XCTAssertTrue(model.phase.front)
        model.focus(at: t4.center, floors: [1])
        XCTAssertEqual(model.visibleFloorIDs, ["t4-1", "t5-1"], "a directory row's floor too")
        XCTAssertFalse(model.phase.front)
    }

    func testTiersComeInInOrderAndGatesWithThePlan() throws {
        let order = MapboxIndoorLayers.Tier.placementOrder
        XCTAssertEqual(Set(order), Set(MapboxIndoorLayers.Tier.allCases))
        XCTAssertEqual(order.last, .wayfinding, "checkpoints and baggage claim are placed first")
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: .shops)), try XCTUnwrap(order.firstIndex(of: .restrooms)), "a restroom beats a shop's name")
        XCTAssertGreaterThan(order.map(\.minZoom).min() ?? 0, IndoorPlanLayers.fadeIn.start, "the gates are first")
    }

    /// Mounted over geometry of our own with one place of each kind, in a style that needs no
    /// network: every layer is accepted (Mapbox drops one with a bad expression).
    func testEveryLayerIsAcceptedByTheRenderer() async throws {
        var phase = MapboxIndoorPhase()
        phase.show(["f1"], among: [])
        for is3D in [false, true] {
            let map = try await mounted(MapboxIndoorLayers(phase: phase, isDark: is3D, is3D: is3D, showsFarGates: !is3D))
            let ids = MapboxIndoorLayers.tapLayerIDs + MapboxIndoor.LayerSet.allCases.map(MapboxIndoor.floorplanLayerID)
                + ["waypoint-indoor-walls-a", "waypoint-indoor-walls-b", "waypoint-indoor-structure", "waypoint-indoor-block", "waypoint-indoor-room-walls"]
                + ["a", "b"].flatMap { ["waypoint-indoor-floor-\($0)", "waypoint-indoor-edge-\($0)"] }
                + [MapboxIndoorLayers.apronLayerID, MapboxIndoorLayers.standsLayerID, MapboxIndoorLayers.runwayLayerID]
            for id in ids { XCTAssertTrue(map.layerExists(withId: id), id) }
            XCTAssertTrue(map.layerExists(withId: MapboxIndoorLayers.farGateLayerID))
            XCTAssertEqual(try map.layer(withId: MapboxIndoorLayers.farGateLayerID, type: SymbolLayer.self).visibility,
                           .constant(is3D ? .none : .visible), "none over a trip or a route")
            XCTAssertFalse(MapboxIndoorLayers.tapLayerIDs.contains(MapboxIndoorLayers.farGateLayerID), "a tap from afar steps inside")
        }
    }

    /// None of the 66 badges is drawn until a place on the map needs it: drawn with the layers, they
    /// held up every launch.
    func testBadgesAreDrawnOnlyWhenTheMapNeedsThem() async throws {
        XCTAssertEqual(Set(MapboxIndoorLayers.imageIDs).count, 2 * (MapboxIndoorLayers.Kind.allCases.count + MapboxIndoorLayers.glyphs.count + 1),
                       "a badge of its own for every kind and glyph, and the gate plate, by day and by night")
        for id in MapboxIndoorLayers.imageIDs { XCTAssertEqual(MapboxIndoorLayers.image(named: id)?.id, id, "the image drawn is the one asked for") }
        XCTAssertNil(MapboxIndoorLayers.image(named: "kova-transit-badge"), "another layer's image is left to it")
        let gate = try XCTUnwrap(MapboxIndoorLayers.image(named: "\(MapboxIndoor.sourceID)-gate-night"))
        XCTAssertEqual(gate.contentInsets, UIEdgeInsets(top: 3, left: 4, bottom: 3, right: 4))

        var phase = MapboxIndoorPhase()
        phase.show(["f1"], among: [])
        let empty = try await mounted(MapboxIndoorLayers(phase: phase, isDark: true))
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(MapboxIndoorLayers.imageIDs.filter { empty.imageExists(withId: $0) }, [], "an empty map asks for none")

        var bar = Feature(geometry: .point(Point(.init(latitude: 40.643, longitude: -73.781))))
        bar.properties = ["id": "bar", "name": "Tigin", "floor_id": "f1", "shape_type": "occupant", "class": "restaurants", "type": "bar"]
        var stand = Feature(geometry: .point(Point(.init(latitude: 40.6434, longitude: -73.7816))))
        stand.properties = ["id": "b22", "name": "B22", "floor_id": "f1", "shape_type": "gate"]
        for isDark in [false, true] {
            let map = try await mounted(MapboxIndoorLayers(phase: phase, isDark: isDark), features: [bar, stand])
            func drawn() -> Set<String> { Set(MapboxIndoorLayers.imageIDs.filter { map.imageExists(withId: $0) }) }
            let deadline = Date().addingTimeInterval(10)
            while drawn().count < 2, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
            XCTAssertEqual(drawn().count, 2, "\(drawn())")
            XCTAssertTrue(drawn().contains("\(MapboxIndoor.sourceID)-gate" + (isDark ? "-night" : "")))
            XCTAssertTrue(drawn().allSatisfy { $0.hasSuffix("-night") == isDark })
        }
    }

    func testOnlyTheLastReadToStartCounts() {
        let reads = ReadTurns()
        let first = reads.next(), second = reads.next()
        XCTAssertFalse(reads.isLatest(first), "a slow answer for where the map was")
        XCTAssertTrue(reads.isLatest(second))
    }

    /// The renderer's own pixels, by night and by day: each kind of room in its colour, a checkpoint over the
    /// concourse it stands in, and the way out past it a walkway.
    func testRoomsAreDrawnInTheirNightColours() async throws {
        try await checkRoomColours(isDark: true, [0x8A97B2, 0xA77B94, 0x8A97B2, 0x855FAF, 0x5E6C88, 0x4B5465, 0x5E6C88, 0x50699A, 0x965C48, 0x316F7D])
    }

    func testRoomsAreDrawnInTheirDayColours() async throws {
        try await checkRoomColours(isDark: false, [0xFEFEFE, 0xE3D6DF, 0xFEFEFE, 0xD5D1E6, 0xD9DFE9, 0xC9D1DD, 0xD9DFE9, 0xD3DBE7, 0xDBDAE3, 0xCCDAE4])
    }

    private func checkRoomColours(isDark: Bool, _ colours: [UInt32]) async throws {
        func room(_ column: Int, _ properties: [String: String]) -> Feature {
            let west = Self.firstRoomWest + Double(column) * Self.roomWidth, south = 40.6426, north = 40.6434
            var feature = Feature(geometry: .polygon(Polygon([[
                .init(latitude: south, longitude: west), .init(latitude: south, longitude: west + Self.roomWidth),
                .init(latitude: north, longitude: west + Self.roomWidth), .init(latitude: north, longitude: west),
                .init(latitude: south, longitude: west)]])))
            feature.properties = ["floor_id": .string("f1"), "shape_type": .string("room")]
                .merging(properties.mapValues { .string($0) }) { _, new in new }
            return feature
        }
        let kinds: [[String: String]] = [
            ["class": "corridor"],
            ["class": "security", "shape_type": "area", "name": "Security"],
            ["class": "security", "shape_type": "area", "name": "SecurityZoneExit"],
            ["class": "venue_services", "type": "restrooms"],
            ["class": "travel", "type": "airport_lounges", "shape_type": "occupant"],
            ["class": "inaccessible", "id": "back"],
            ["class": "inaccessible", "id": "slab"],
            ["class": "retail"],
            ["class": "restaurants"],
            ["class": "services"],
        ]
        let cases = zip(kinds, colours).map { (properties: $0, colour: $1) }
        XCTAssertEqual(cases.count, kinds.count)
        // Listed first, the checkpoints would be painted over by a concourse in the order given.
        let features = cases.indices.map { room($0, cases[$0].properties) } + [1, 2].map { room($0, ["class": "corridor"]) }
        var phase = MapboxIndoorPhase()
        phase.show(["f1"], among: [])
        _ = try await mounted(MapboxIndoorLayers(phase: phase, isDark: isDark, backRoomIDs: ["back"]), features: features)
        let view = try XCTUnwrap(mapView)
        func pixels() throws -> [UInt32] {
            let image = try XCTUnwrap(view.snapshot().cgImage)
            return try cases.indices.map { column in
                try Self.pixel(at: .init(latitude: 40.6428, longitude: Self.firstRoomWest + (Double(column) + 0.5) * Self.roomWidth), in: view, image: image)
            }
        }
        func matches(_ drawn: [UInt32]) -> [Bool] {
            zip(drawn, cases).map { Self.isNear($0, $1.colour) }
        }
        let deadline = Date().addingTimeInterval(10)
        var drawn = try pixels()
        while matches(drawn).contains(false), Date() < deadline {
            try await Task.sleep(for: .milliseconds(200))
            drawn = try pixels()
        }
        for (index, isRight) in matches(drawn).enumerated() {
            XCTAssertTrue(isRight, "\(cases[index].properties): \(String(drawn[index], radix: 16)), not \(String(cases[index].colour, radix: 16))")
        }
    }

    /// Apple's navy stops at the airport's fence, and lies over the service roads where planes park.
    func testTheAirportsGroundStopsAtItsBoundary() async throws {
        func box(_ properties: [String: String], west: Double, east: Double) -> Feature {
            var feature = Feature(geometry: .polygon(Polygon([[
                .init(latitude: 40.642, longitude: west), .init(latitude: 40.642, longitude: east), .init(latitude: 40.644, longitude: east),
                .init(latitude: 40.644, longitude: west), .init(latitude: 40.642, longitude: west)]])))
            feature.properties = properties.mapValues { .string($0) }
            return feature
        }
        let ground = [box(["class": "airport"], west: -73.782, east: -73.781), box(["class": "park"], west: -73.781, east: -73.780)]
        for (isDark, colour) in [(true, UInt32(0x314E77)), (false, 0xEBF3F9)] {
            _ = try await mounted(MapboxIndoorLayers(phase: MapboxIndoorPhase(), isDark: isDark, showsApron: true), ground: ground)
            let view = try XCTUnwrap(mapView)
            let inside = CLLocationCoordinate2D(latitude: 40.643, longitude: -73.7813), outside = CLLocationCoordinate2D(latitude: 40.643, longitude: -73.7807)
            let deadline = Date().addingTimeInterval(10)
            while try !Self.isNear(Self.pixel(at: inside, in: view), colour), Date() < deadline { try await Task.sleep(for: .milliseconds(200)) }
            XCTAssertTrue(try Self.isNear(Self.pixel(at: inside, in: view), colour))
            XCTAssertFalse(try Self.isNear(Self.pixel(at: outside, in: view), colour), "the streets keep the map's own ground")
            window?.isHidden = true
        }
    }

    /// A tapped place's marker and card go by its badge's rules.
    func testATappedPlaceIsWhatItsBadgeSays() {
        func place(_ properties: [String: String]) -> IndoorPOI { MapboxIndoorLayers.place(for: properties.mapValues { .string($0) }) }
        XCTAssertEqual(place(["class": "restaurants", "type": "coffee"]).hint, "coffee")
        XCTAssertEqual(place(["class": "travel", "name": "Delta Sky Club Lounge"]).category, .lounge)
        XCTAssertEqual(place(["class": "travel", "type": "ticketing"]).category, .checkIn)
        XCTAssertEqual(place(["class": "travel"]).category, .info)
        XCTAssertEqual(place(["class": "venue_services", "type": "restrooms", "name": "Men's Restroom"]).hint, "mens")
        XCTAssertEqual(place([:]).category, .service)
        let gate = place(["shape_type": "gate", "name": "B31", "id": "g"])
        XCTAssertEqual([gate.category.rawValue, gate.name, gate.id], ["gate", "B31", "g"])
        let beauty = place(["class": "retail", "name": "DFS Duty Free Beauty"])
        XCTAssertEqual(IndoorPOIStyle.symbol(for: beauty), IndoorPOIStyle.symbol(for: .shop), "the marker keeps the badge's glyph")
        let spot = AirportSpot(place: beauty, whereabouts: "JFK Terminal 4, Level 3")
        XCTAssertEqual(spot.subtitle(kind: nil), "Shop · JFK Terminal 4, Level 3")
        XCTAssertEqual(spot.subtitle(kind: "Duty-Free Shop"), "Duty-Free Shop · JFK Terminal 4, Level 3")
        let plate = AirportSpot(place: place(["shape_type": "gate", "name": "42"]), whereabouts: "LGA Terminal B, Level 2")
        XCTAssertEqual([plate.title("42"), plate.title("Gate B5"), plate.subtitle(kind: "Place")], ["Gate 42", "Gate B5", "LGA Terminal B, Level 2"])
        XCTAssertEqual(spot.title("Hudson"), "Hudson")
        XCTAssertEqual(spot.subtitle(kind: "Place"), "Shop · JFK Terminal 4, Level 3")
        XCTAssertEqual(AirportSpot(place: place(["class": "security"]), whereabouts: nil).subtitle(kind: nil), "")
    }

    func testAFloorsWhereaboutsNameItsBuildingAndSign() {
        let model = MapboxIndoorViewModel()
        let mezzanine = MapboxIndoorFloor(id: "t4-3a", name: "3A", description: "", structureIDs: ["t4"], zIndex: 2, isDefault: false,
                                          connectedFloorIDs: [], conflictedFloorIDs: [])
        model.update(floors: floors + [mezzanine], structures: [t4], center: t4.center)
        XCTAssertEqual(model.whereabouts(ofFloor: "t4-2"), "JFK Terminal 4, Level 2")
        XCTAssertEqual(model.whereabouts(ofFloor: "t4-3a"), "JFK Terminal 4, Level 3A")
        XCTAssertNil(model.whereabouts(ofFloor: "elsewhere"))
    }

    /// "Inaccessible" is both a small back room, shaded dark, and the rest of a floor in one shape.
    func testOnlySmallRoomsAreBackRooms() {
        func square(_ metres: Double, hole: Double = 0) -> Geometry {
            func ring(_ side: Double) -> [CLLocationCoordinate2D] {
                let north = side / 111_320, east = north / cos(40.643 * .pi / 180)
                return [(0, 0), (0, east), (north, east), (north, 0), (0, 0)].map { .init(latitude: 40.643 + $0.0, longitude: -73.781 + $0.1) }
            }
            return .polygon(Polygon(hole > 0 ? [ring(metres), ring(hole)] : [ring(metres)]))
        }
        XCTAssertEqual(MapboxIndoorBackRooms.area(of: square(20)), 400, accuracy: 2)
        XCTAssertEqual(MapboxIndoorBackRooms.area(of: square(20, hole: 10)), 300, accuracy: 2)
        XCTAssertEqual(MapboxIndoorBackRooms.ids(in: [("room", square(20)), ("slab", square(200))]), ["room"])
        XCTAssertEqual(MapboxIndoorBackRooms.ids(in: [("cut", square(25)), ("cut", square(25))]), [], "two tiles' pieces of one shape")
        XCTAssertEqual(MapboxIndoorBackRooms.ids(in: [("point", .point(Point(.init())))]), [])
    }

    private static func isNear(_ a: UInt32, _ b: UInt32) -> Bool {
        [16, 8, 0].allSatisfy { abs(Int(a >> $0 & 0xFF) - Int(b >> $0 & 0xFF)) <= 2 }
    }

    private static func pixel(at coordinate: CLLocationCoordinate2D, in view: MapView) throws -> UInt32 {
        try pixel(at: coordinate, in: view, image: XCTUnwrap(view.snapshot().cgImage))
    }

    private static func pixel(at coordinate: CLLocationCoordinate2D, in view: MapView, image: CGImage) throws -> UInt32 {
        let point = view.mapboxMap.point(for: coordinate), scale = CGFloat(image.width) / view.bounds.width
        let pixel = try XCTUnwrap(image.cropping(to: CGRect(x: (point.x * scale).rounded(), y: (point.y * scale).rounded(), width: 1, height: 1)))
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return UInt32(bytes[0]) << 16 | UInt32(bytes[1]) << 8 | UInt32(bytes[2])
    }

    /// Seven rooms side by side within the narrowest screen.
    private static let roomWidth = 0.00009, firstRoomWest = -73.781 - 5 * roomWidth

    func testBadgesAreApples() {
        func hex(_ category: IndoorPOI.Category) -> String {
            IndoorPlanLayers.hex(UIColor(IndoorPOIStyle.color(for: category)))
        }
        XCTAssertEqual(hex(.gate), "#CFA416")
        XCTAssertEqual(hex(.food), "#E2874D")
        XCTAssertEqual(hex(.lounge), hex(.food), "a lounge is orange")
        XCTAssertEqual(hex(.info), hex(.service), "information and a currency exchange are both grey")
        func symbol(_ category: IndoorPOI.Category, _ hint: String?) -> String {
            IndoorPOIStyle.symbol(for: IndoorPOI(id: "", name: "", category: category, level: nil, coordinate: .init(), hint: hint))
        }
        XCTAssertEqual(symbol(.security, nil), "hand.raised.fill")
        XCTAssertNotEqual(symbol(.restroom, "mens"), symbol(.restroom, "womens"))
        XCTAssertEqual(symbol(.shop, "book"), "book.fill")
        XCTAssertEqual(symbol(.food, "bar"), "wineglass.fill")
    }

    /// What each tier draws, asked of the renderer: a restroom or a lift needs no name, a shop does,
    /// and nothing off the floor shown.
    func testBadgeOnlyPlacesDrawWithoutAName() async throws {
        func place(_ id: String, _ east: Double, _ properties: [String: String]) -> Feature {
            var feature = Feature(geometry: .point(Point(.init(latitude: 40.643, longitude: -73.781 + east * 0.00015))))
            feature.properties = ["id": .string(id), "shape_type": .string("poi"), "floor_id": .string("f1")]
                .merging(properties.mapValues { .string($0) }) { _, new in new }
            return feature
        }
        let features = [place("restroom", -3, ["class": "venue_services", "type": "restrooms"]),
                        place("blank", -2, ["class": "venue_services", "type": "restrooms", "name": ""]),
                        place("lift", -1, ["class": "connector", "type": "elevator"]),
                        place("shop", 0, ["class": "retail"]), place("named", 1, ["class": "retail", "name": "Hudson"]),
                        place("upstairs", 2, ["class": "venue_services", "type": "restrooms", "floor_id": "f2"])]
        var phase = MapboxIndoorPhase()
        phase.show(["f1"], among: [])
        let map = try await mounted(MapboxIndoorLayers(phase: phase, isDark: false), features: features)
        func drawn(_ tier: MapboxIndoorLayers.Tier) async -> Set<String> {
            await withCheckedContinuation { done in
                map.queryRenderedFeatures(with: CGRect(x: 0, y: 0, width: 2_000, height: 3_000),
                                          options: RenderedQueryOptions(layerIds: [tier.dotLayerID], filter: nil)) { result in
                    let found = (try? result.get()) ?? []
                    done.resume(returning: Set(found.compactMap { $0.queriedFeature.feature.properties?["id"]??.string }))
                }
            }
        }
        let deadline = Date().addingTimeInterval(10)
        while await drawn(.shops).isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        let shops = await drawn(.shops), restrooms = await drawn(.restrooms), connectors = await drawn(.connectors)
        XCTAssertEqual(shops, ["named"])
        XCTAssertEqual(restrooms, ["restroom", "blank"])
        XCTAssertEqual(connectors, ["lift"])
    }

    /// Terminals A and B share floor D. With A on its third floor, nothing of A's on D is drawn, and so
    /// nothing of it can be tapped; B keeps all of its own.
    func testASharedFloorIsDrawnAndTappedOnlyInTheTerminalStillOnIt() async throws {
        func ring(_ west: Double, _ east: Double, _ south: Double, _ north: Double) -> [CLLocationCoordinate2D] {
            [(south, west), (south, east), (north, east), (north, west), (south, west)].map { .init(latitude: $0.0, longitude: $0.1) }
        }
        func feature(_ geometry: Geometry, _ properties: [String: String]) -> Feature {
            var feature = Feature(geometry: geometry)
            feature.properties = properties.mapValues { .string($0) }
            return feature
        }
        let walls = ["a": ring(-73.7814, -73.7811, 40.6427, 40.6433), "b": ring(-73.7809, -73.7806, 40.6427, 40.6433)]
        var shapes: [Feature] = [], places: [Feature] = []
        for (building, floor) in [("a", "D"), ("b", "D"), ("a", "A3")] {
            let west = try XCTUnwrap(walls[building]?.first?.longitude), id = "\(building)-\(floor)"
            // A shop on A3 stands clear of the one under it on D, so neither hides the other.
            let up = floor == "D" ? 0 : 0.0002
            shapes.append(feature(.polygon(Polygon([try XCTUnwrap(walls[building])])), ["id": floor, "structure_id": building]))
            places.append(feature(.polygon(Polygon([ring(west + 0.00005, west + 0.00025, 40.6428 + up, 40.64295 + up)])),
                                  ["id": id + "-room", "floor_id": floor, "shape_type": "room", "class": "retail"]))
            places.append(feature(.point(Point(.init(latitude: 40.6429 + up, longitude: west + 0.00015))),
                                  ["id": id + "-shop", "floor_id": floor, "shape_type": "occupant", "class": "retail", "name": "Hudson"]))
            places.append(feature(.point(Point(.init(latitude: 40.6427 + up, longitude: west - 0.00003))),
                                  ["id": id + "-gate", "floor_id": floor, "shape_type": "gate", "class": "travel", "name": "7"]))
        }
        let floors = [MapboxIndoorFloor(id: "D", name: "1", description: "", structureIDs: ["a", "b"], zIndex: 0, isDefault: true,
                                        connectedFloorIDs: [], conflictedFloorIDs: ["A3"]),
                      MapboxIndoorFloor(id: "A3", name: "3", description: "", structureIDs: ["a"], zIndex: 2, isDefault: false,
                                        connectedFloorIDs: [], conflictedFloorIDs: ["D"])]
        let structures = MapboxIndoor.sharing(MapboxIndoorSharedFeature.merged(places), among: walls.map { id, ring in
            MapboxIndoorStructure(id: id, name: id, center: .init(latitude: 40.643, longitude: ring[0].longitude + 0.00015), outline: [[ring]])
        }, floors: floors)
        let model = MapboxIndoorViewModel()
        model.update(floors: floors, structures: structures, center: structures.first { $0.id == "a" }?.center)
        func drawn(_ map: MapboxMap, _ layer: String) async -> Set<String> {
            await withCheckedContinuation { done in
                map.queryRenderedFeatures(with: CGRect(x: 0, y: 0, width: 2_000, height: 3_000), options: RenderedQueryOptions(layerIds: [layer], filter: nil)) {
                    done.resume(returning: Set(((try? $0.get()) ?? []).compactMap { found in
                        let of = found.queriedFeature.feature.properties
                        return [of?["structure_id"]??.string, of?["id"]??.string].compactMap { $0 }.joined(separator: "-")
                    }))
                }
            }
        }
        for (level, shown) in [(1.0, ["a-D", "b-D"]), (3, ["a-A3", "b-D"])] {
            model.pickedLevel = level
            let set = model.phase.front ? MapboxIndoor.LayerSet.a : .b
            let map = try await mounted(MapboxIndoorLayers(phase: model.phase, isDark: false, is3D: true), features: shapes + places)
            let expected = [("waypoint-indoor-floor-\(set.rawValue)", ""), ("waypoint-indoor-edge-\(set.rawValue)", ""),
                            (MapboxIndoor.floorplanLayerID(set), "-room"), ("waypoint-indoor-walls-\(set.rawValue)", "-room"),
                            ("waypoint-indoor-room-walls", "-room"), (MapboxIndoorLayers.Tier.shops.dotLayerID, "-shop"),
                            (MapboxIndoorLayers.Tier.shops.layerID, "-shop"), (MapboxIndoorLayers.gateLayerID, "-gate")]
            for (layer, suffix) in expected {
                // GeoJSON has no layers of its own to tell a room's walls from its labels.
                let isWalls = layer.hasPrefix("waypoint-indoor-walls")
                let wanted = Set(shown.flatMap { place in (isWalls ? ["-room", "-shop", "-gate"] : [suffix]).map { place + $0 } })
                let deadline = Date().addingTimeInterval(10)
                var found = await drawn(map, layer)
                while found != wanted, Date() < deadline {
                    try await Task.sleep(for: .milliseconds(100))
                    found = await drawn(map, layer)
                }
                XCTAssertEqual(found, wanted, "\(layer), level \(level)")
            }
        }
    }

    /// A marked place's name is a view over the map: a shop's name just under it has to make way.
    func testNamesMakeWayForAMarkedPlace() async throws {
        var shop = Feature(geometry: .point(Point(.init(latitude: 40.64293, longitude: -73.781))))
        shop.properties = ["id": .string("shop"), "shape_type": .string("poi"), "floor_id": .string("f1"),
                           "class": .string("retail"), "name": .string("Hudson")]
        var phase = MapboxIndoorPhase()
        phase.show(["f1"], among: [])
        func badges(marked: (name: String, coordinate: CLLocationCoordinate2D)?) async throws -> Int {
            let map = try await mounted(MapboxIndoorLayers(phase: phase, isDark: true), features: [shop], marked: marked)
            func count(_ layer: String) async -> Int {
                await withCheckedContinuation { done in
                    map.queryRenderedFeatures(with: CGRect(x: 0, y: 0, width: 2_000, height: 3_000),
                                              options: RenderedQueryOptions(layerIds: [layer], filter: nil)) {
                        done.resume(returning: ((try? $0.get()) ?? []).count)
                    }
                }
            }
            // The dot under the badge always draws: once it's there and settled, so is the placement.
            let deadline = Date().addingTimeInterval(10)
            while await count(MapboxIndoorLayers.Tier.shops.dotLayerID) == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
            try await Task.sleep(for: .seconds(1))
            return await count(MapboxIndoorLayers.Tier.shops.layerID)
        }
        let alone = try await badges(marked: nil)
        let under = try await badges(marked: ("DFS Duty Free Beauty", .init(latitude: 40.643, longitude: -73.781)))
        XCTAssertGreaterThan(alone, 0)
        XCTAssertEqual(under, 0)
    }

    /// Places as JFK's, LaGuardia's and Newark's tiles have them, by the tier that should draw each:
    /// their class alone put check-in desks and lounges under a train, and left out checkpoints.
    func testRealPlacesComeInWithTheirKind() async throws {
        let expected: [MapboxIndoorLayers.Tier: [(String, [String: String])]] = [
            .wayfinding: [("Security", ["class": "security", "type": "security", "shape_type": "area"]),
                          ("Baggage Claim Area", ["class": "baggage_claim_area", "type": "baggage_claim_area", "shape_type": "area"]),
                          ("Finnair Check-In", ["class": "travel", "type": "ticketing"]), ("Self Check-In", ["class": "check-in", "type": "self_check-in"]),
                          ("Delta Air Lines Baggage Services", ["class": "travel", "type": "airline_services"]),
                          ("AirTrain", ["class": "train_station", "type": "train_station"]), ("Shuttle", ["class": "shuttle", "type": "shuttle"]),
                          ("Uber", ["class": "transportation", "type": "ride_sharing_services"])],
            .shops: [("United Club", ["class": "travel", "type": "airport_lounges"]), ("Hudson", ["class": "retail", "type": "retail"])],
            .services: [("TWA Hotel", ["class": "travel", "type": "lodging"]), ("ATM", ["class": "venue_services", "type": "atm"]),
                        ("AED", ["class": "healthcare", "type": "healthcare"]), ("Information", ["class": "information", "type": "information"]),
                        ("Animal Relief Area", ["class": "venue_services", "type": "pet_area", "shape_type": "area"])],
        ]
        let hidden: [(String, [String: String])] = [("SecurityZoneExit", ["class": "security", "type": "security", "shape_type": "area"]),
                                                    ("Post Security", ["class": "post_security", "type": "post_security", "shape_type": "area"]),
                                                    ("Navigation", ["class": "navigation", "type": "navigation", "shape_type": "area"]),
                                                    ("Vacant Space", ["class": "vacant", "type": "vacant"])]
        var features: [Feature] = []
        for (index, place) in (expected.values.flatMap { $0 } + hidden).enumerated() {
            var feature = Feature(geometry: .point(Point(.init(latitude: 40.6423 + Double(index / 5) * 0.0002, longitude: -73.7814 + Double(index % 5) * 0.0002))))
            feature.properties = ["shape_type": .string("occupant"), "floor_id": .string("f1"), "name": .string(place.0)]
                .merging(place.1.mapValues { .string($0) }) { _, new in new }
            features.append(feature)
        }
        var phase = MapboxIndoorPhase()
        phase.show(["f1"], among: [])
        let map = try await mounted(MapboxIndoorLayers(phase: phase, isDark: false), features: features)
        func drawn(_ tier: MapboxIndoorLayers.Tier) async -> Set<String> {
            await withCheckedContinuation { done in
                map.queryRenderedFeatures(with: CGRect(x: 0, y: 0, width: 2_000, height: 3_000),
                                          options: RenderedQueryOptions(layerIds: [tier.dotLayerID], filter: nil)) { result in
                    done.resume(returning: Set(((try? result.get()) ?? []).compactMap { $0.queriedFeature.feature.properties?["name"]??.string }))
                }
            }
        }
        let deadline = Date().addingTimeInterval(10)
        while await drawn(.shops).isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        for tier in MapboxIndoorLayers.Tier.allCases {
            let shown = await drawn(tier)
            XCTAssertEqual(shown, Set((expected[tier] ?? []).map(\.0)), tier.rawValue)
        }
    }

    /// Asked of the renderer itself: a filter it can't read is an exception, not an error.
    func testADirectoryRowIsFoundAmongTheLabelsOnAnyFloor() async throws {
        func label(_ name: String, _ floor: String, _ east: Double) -> Feature {
            var feature = Feature(geometry: .point(Point(.init(latitude: 40.643, longitude: -73.781 + east * 0.0002))))
            feature.properties = ["name": .string(name), "floor_id": .string(floor), "shape_type": .string("gate"), "class": .string("travel")]
            return feature
        }
        var phase = MapboxIndoorPhase()
        phase.show(["f1"], among: [])
        let map = try await mounted(MapboxIndoorLayers(phase: phase, isDark: false),
                                    features: [label("B31", "f3", 0), label("B32", "f1", 1), label("Peet’s Coffee", "f2", 2)])
        func floors(_ name: String) async -> [String] {
            let query = MapboxIndoorPlaceQuery(id: 1, names: MapboxIndoorPlaceQuery.names(for: name), latitude: 40.643, longitude: -73.781,
                                               expires: .distantFuture)
            return await withCheckedContinuation { done in
                MapboxIndoorPlaceSearch.find(query, on: map) { _, matches in done.resume(returning: Array(Set(matches.map(\.floorID)))) }
            }
        }
        let deadline = Date().addingTimeInterval(10)
        while await floors("B32").isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        let gate = await floors("Gate B31 · Terminal 4"), shop = await floors("Peet's Coffee"), none = await floors("B3")
        XCTAssertEqual(gate, ["f3"], "though floor 1 is the one drawn")
        XCTAssertEqual(shop, ["f2"])
        XCTAssertEqual(none, [])
    }

    private var window: UIWindow?
    private var mapView: MapView?
    override func tearDown() async throws { window?.isHidden = true; window = nil; mapView = nil }

    private func mounted(_ layers: MapboxIndoorLayers, features: [Feature] = [], ground: [Feature] = [],
                         marked: (name: String, coordinate: CLLocationCoordinate2D)? = nil) async throws -> MapboxMap {
        let view = MapReader { proxy in MapboxMaps.Map(initialViewport: .camera(center: .init(latitude: 40.643, longitude: -73.781), zoom: 17.8)) {
            GeoJSONSource(id: MapboxIndoor.sourceID).data(.featureCollection(FeatureCollection(features: features)))
            GeoJSONSource(id: MapboxIndoorLayers.groundSourceID).data(.featureCollection(FeatureCollection(features: ground)))
            layers.groundLayers
            layers.layers
            AirportPlaceClearing(marked: marked)
        }
        .mapStyle(MapStyle(json: #"{"version":8,"sources":{},"layers":[{"id":"bottom","type":"slot"},{"id":"middle","type":"slot"},{"id":"top","type":"slot"}]}"#))
        // As the app's own map does (`MapboxMapSurface`).
        .onStyleImageMissing { MapboxIndoorLayers.addMissingImage($0.imageId, to: proxy.map) } }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        self.window = window
        func mapView(in view: UIView) -> MapView? {
            view as? MapView ?? view.subviews.lazy.compactMap(mapView(in:)).first
        }
        // The gates are the last layer added.
        let deadline = Date().addingTimeInterval(20)
        while mapView(in: window)?.mapboxMap.layerExists(withId: MapboxIndoorLayers.gateLayerID) != true, Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        let found = try XCTUnwrap(mapView(in: window))
        self.mapView = found
        return found.mapboxMap
    }
}
